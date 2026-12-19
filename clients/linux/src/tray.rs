//! The Linux tray icon — the counterpart of the macOS menu-bar item in
//! `app/Sources/OpenDive/AppDelegate.swift`: a StatusNotifierItem (SNI) on the
//! session D-Bus with a `com.canonical.dbusmenu` menu ("Show OpenDive",
//! separator, "Quit OpenDive").
//!
//! SNI is the protocol KDE's tray, GNOME's AppIndicator extension, Waybar and
//! the Xfce panel all watch: the item owns the bus name
//! `org.kde.StatusNotifierItem-<pid>-1`, serves `/StatusNotifierItem` and
//! `/MenuBar`, and calls `RegisterStatusNotifierItem` on
//! `org.kde.StatusNotifierWatcher` while a host is running (retried every
//! [`REGISTER_RETRY`] when one appears later). The icon is an ARGB32 pixmap
//! drawn here — a ring and a dot coloured by [`Status`] — so no icon theme is
//! needed, and the tooltip carries the run state.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use zbus::{OwnedVariant, Type, Variant};

use crate::overlay::{Overlay, Status};

/// The tray item's bus name prefix: the item owns
/// `org.kde.StatusNotifierItem-<pid>-1` (the SNI convention).
pub const BUS_PREFIX: &str = "org.kde.StatusNotifierItem";

/// The SNI object path on the item's connection.
pub const ITEM_PATH: &str = "/StatusNotifierItem";

/// The dbusmenu object path on the item's connection.
pub const MENU_PATH: &str = "/MenuBar";

/// The watcher well-known name (KDE, AppIndicator, Waybar, …).
pub const WATCHER_NAME: &str = "org.kde.StatusNotifierWatcher";

/// The watcher object path.
pub const WATCHER_PATH: &str = "/StatusNotifierWatcher";

/// The watcher interface.
pub const WATCHER_INTERFACE: &str = "org.kde.StatusNotifierWatcher";

/// The tray item interface.
pub const ITEM_INTERFACE: &str = "org.kde.StatusNotifierItem";

/// The menu interface (`com.canonical.dbusmenu`).
pub const MENU_INTERFACE: &str = "com.canonical.dbusmenu";

/// The icon's edge in pixels (22 px is the usual panel icon size).
pub const ICON_SIZE: i32 = 22;

/// How often an unregistered item retries `RegisterStatusNotifierItem`.
pub const REGISTER_RETRY: Duration = Duration::from_secs(2);

/// The dbusmenu root id.
pub const MENU_ROOT: i32 = 0;

/// The "Show OpenDive" item id.
pub const MENU_SHOW: i32 = 1;

/// The separator item id.
pub const MENU_SEPARATOR: i32 = 2;

/// The "Quit OpenDive" item id.
pub const MENU_QUIT: i32 = 3;

/// The "Show OpenDive" label (the macOS `show` item).
pub const LABEL_SHOW: &str = "Show OpenDive";

/// The "Quit OpenDive" label (the macOS `quit` item).
pub const LABEL_QUIT: &str = "Quit OpenDive";

/// What the tray item saw.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayEvent {
    /// A left click on the icon (SNI `Activate`).
    Activate,
    /// A middle click (SNI `SecondaryActivate`).
    SecondaryActivate,
    /// A scroll on the icon (SNI `Scroll`): positive is up / right.
    Scroll(i32),
    /// A right click (SNI `ContextMenu`): the host shows the menu itself.
    ContextMenu,
    /// A menu item was clicked.
    MenuItem(MenuAction),
}

/// A menu entry that does something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuAction {
    /// "Show OpenDive".
    Show,
    /// "Quit OpenDive".
    Quit,
}

/// One SNI `IconPixmap` entry: (width, height, ARGB32 bytes).
pub type IconPixmap = (i32, i32, Vec<u8>);

/// The SNI `ToolTip` property: (icon name, pixmaps, title, description).
pub type ToolTip = (String, Vec<IconPixmap>, String, String);

/// The tray icon as SNI `IconPixmap`: a `size`×`size` canvas in ARGB32
/// network byte order (A, R, G, B) with a ring and a centre dot in `colour`
/// (`0xRRGGBB`, see [`Status::dot`]) on a transparent background.
pub fn icon_pixmap(size: i32, colour: u32) -> Vec<IconPixmap> {
    let side = usize::try_from(size.max(1)).unwrap_or(1);
    let red = ((colour >> 16) & 0xff) as u8;
    let green = ((colour >> 8) & 0xff) as u8;
    let blue = (colour & 0xff) as u8;
    let centre = (side as f32 - 1.0) / 2.0;
    let outer = side as f32 * 0.42;
    let inner = side as f32 * 0.26;
    let dot = side as f32 * 0.14;
    let mut bytes = Vec::with_capacity(side * side * 4);
    for y in 0..side {
        for x in 0..side {
            // 4x4 supersampling so the ring's edge is anti-aliased.
            let mut covered = 0u32;
            for sy in 0..4 {
                for sx in 0..4 {
                    let px = x as f32 + (sx as f32 + 0.5) / 4.0 - 0.5;
                    let py = y as f32 + (sy as f32 + 0.5) / 4.0 - 0.5;
                    let distance = ((px - centre).powi(2) + (py - centre).powi(2)).sqrt();
                    if distance <= dot || (distance >= inner && distance <= outer) {
                        covered += 1;
                    }
                }
            }
            let alpha = (covered * 255 / 16) as u8;
            bytes.extend_from_slice(&[alpha, red, green, blue]);
        }
    }
    vec![(size, size, bytes)]
}

/// The item's mutable state: the interface getters and [`Tray::set_state`]
/// share it behind one mutex.
#[derive(Debug, Clone)]
struct TrayShared {
    title: String,
    status: Status,
    caption: String,
    detail: String,
    icon: Vec<IconPixmap>,
    revision: u32,
}

impl TrayShared {
    fn new(title: &str) -> Self {
        let status = Status::Idle;
        Self {
            title: title.to_string(),
            status,
            caption: String::new(),
            detail: String::new(),
            icon: icon_pixmap(ICON_SIZE, status.dot()),
            revision: 0,
        }
    }

    /// The tooltip's description: `working · write an email — click 40 60`.
    fn tooltip_description(&self) -> String {
        let caption = if self.caption.is_empty() {
            self.title.as_str()
        } else {
            self.caption.as_str()
        };
        let mut text = format!("{} · {caption}", self.status.as_str());
        if !self.detail.is_empty() {
            text.push_str(" — ");
            text.push_str(&self.detail);
        }
        text
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// The pixmaps as an `OwnedVariant` (for the variant-carrying property maps).
fn icon_value(icon: Vec<IconPixmap>) -> OwnedVariant {
    OwnedVariant::try_from(Variant::from(icon)).expect("an icon value")
}

/// The tooltip tuple as an `OwnedVariant`.
fn tooltip_value(tooltip: ToolTip) -> OwnedVariant {
    OwnedVariant::try_from(Variant::from(tooltip)).expect("a tooltip value")
}

fn string_value(text: &str) -> OwnedVariant {
    OwnedVariant::try_from(Variant::new(text)).expect("a string is a value")
}

/// The SNI object: `/StatusNotifierItem`.
struct StatusNotifierItem {
    shared: Arc<Mutex<TrayShared>>,
    events: Arc<Mutex<VecDeque<TrayEvent>>>,
}

impl StatusNotifierItem {
    fn snapshot(&self) -> TrayShared {
        lock(&self.shared).clone()
    }

    fn push(&self, event: TrayEvent) {
        lock(&self.events).push_back(event);
    }
}

#[zbus::interface(name = "org.kde.StatusNotifierItem")]
impl StatusNotifierItem {
    /// The item's category: an indicator, not another app's status.
    #[zbus(property)]
    fn category(&self) -> String {
        "ApplicationStatus".to_string()
    }

    /// The item id (`opendive`).
    #[zbus(property)]
    fn id(&self) -> String {
        "opendive".to_string()
    }

    /// The item's title ("OpenDive").
    #[zbus(property)]
    fn title(&self) -> String {
        self.snapshot().title
    }

    /// `Active`: the icon stays visible; the dot colour and the tooltip carry
    /// the run state.
    #[zbus(property)]
    fn status(&self) -> String {
        "Active".to_string()
    }

    /// The X11 window id (0: the item has no window).
    #[zbus(property)]
    fn window_id(&self) -> u32 {
        0
    }

    /// No theme icon name: the pixmap is the icon.
    #[zbus(property)]
    fn icon_name(&self) -> String {
        String::new()
    }

    /// The drawn icon: a ring and a dot in the status colour.
    #[zbus(property)]
    fn icon_pixmap(&self) -> Vec<IconPixmap> {
        self.snapshot().icon
    }

    /// No overlay icon.
    #[zbus(property)]
    fn overlay_icon_name(&self) -> String {
        String::new()
    }

    /// No overlay pixmap.
    #[zbus(property)]
    fn overlay_icon_pixmap(&self) -> Vec<IconPixmap> {
        Vec::new()
    }

    /// No attention icon.
    #[zbus(property)]
    fn attention_icon_name(&self) -> String {
        String::new()
    }

    /// No attention pixmap.
    #[zbus(property)]
    fn attention_icon_pixmap(&self) -> Vec<IconPixmap> {
        Vec::new()
    }

    /// No attention movie.
    #[zbus(property)]
    fn attention_movie_name(&self) -> String {
        String::new()
    }

    /// The tooltip: (icon name, icon pixmaps, title, description).
    #[zbus(property)]
    fn tool_tip(&self) -> ToolTip {
        let shared = self.snapshot();
        let description = shared.tooltip_description();
        (String::new(), shared.icon, shared.title, description)
    }

    /// A left click opens the menu (false: `Activate` does something).
    #[zbus(property)]
    fn item_is_menu(&self) -> bool {
        false
    }

    /// The dbusmenu object path (`/MenuBar`).
    #[zbus(property)]
    fn menu(&self) -> zbus::OwnedObjectPath {
        zbus::OwnedObjectPath::try_from(MENU_PATH).expect("a valid object path")
    }

    /// A right click: the host should show the menu.
    fn context_menu(&self, _x: i32, _y: i32) {
        self.push(TrayEvent::ContextMenu);
    }

    /// A left click on the icon.
    fn activate(&self, _x: i32, _y: i32) {
        self.push(TrayEvent::Activate);
    }

    /// A middle click on the icon.
    fn secondary_activate(&self, _x: i32, _y: i32) {
        self.push(TrayEvent::SecondaryActivate);
    }

    /// A scroll on the icon: `delta` is positive up / right.
    fn scroll(&self, delta: i32, _orientation: String) {
        self.push(TrayEvent::Scroll(delta));
    }
}

/// One node of the dbusmenu layout tree: `(i a{sv} av)` — an id, the item's
/// properties and the children (each a variant-wrapped node).
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize, Type)]
pub struct MenuNode {
    /// The item id (`0` is the root).
    pub id: i32,
    /// The item's properties: `label`, `enabled`, `visible`, `type`,
    /// `children-display`.
    pub properties: HashMap<String, OwnedVariant>,
    /// Child nodes (an `OwnedVariant` per child: the `av` on the wire).
    pub children: Vec<OwnedVariant>,
}

/// The `(i a{sv} av)` structure of one node, as a variant.
fn node_value(node: MenuNode) -> OwnedVariant {
    let MenuNode {
        id,
        properties,
        children,
    } = node;
    let structure = zbus::Structure::from((id, properties, children));
    OwnedVariant::try_from(Variant::from(structure)).expect("a node is a value")
}

/// The dbusmenu properties of one item id.
fn node_properties(id: i32) -> HashMap<String, OwnedVariant> {
    let mut properties = HashMap::new();
    match id {
        MENU_ROOT => {
            properties.insert("children-display".to_string(), string_value("submenu"));
        }
        MENU_SEPARATOR => {
            properties.insert("type".to_string(), string_value("separator"));
            properties.insert("visible".to_string(), OwnedVariant::from(true));
        }
        MENU_SHOW | MENU_QUIT => {
            properties.insert(
                "label".to_string(),
                string_value(if id == MENU_SHOW {
                    LABEL_SHOW
                } else {
                    LABEL_QUIT
                }),
            );
            properties.insert("enabled".to_string(), OwnedVariant::from(true));
            properties.insert("visible".to_string(), OwnedVariant::from(true));
        }
        _ => {}
    }
    properties
}

/// The dbusmenu layout for `id`, with the children included when
/// `recursion_depth` is not 0 (`-1` is "all levels"); `None` for an unknown id.
pub fn menu_node(id: i32, recursion_depth: i32) -> Option<MenuNode> {
    if !(MENU_ROOT..=MENU_QUIT).contains(&id) {
        return None;
    }
    let mut children = Vec::new();
    if id == MENU_ROOT && recursion_depth != 0 {
        let child_depth = if recursion_depth > 0 {
            recursion_depth - 1
        } else {
            recursion_depth
        };
        for child in [MENU_SHOW, MENU_SEPARATOR, MENU_QUIT] {
            let node = menu_node(child, child_depth).expect("a child of the root");
            children.push(node_value(node));
        }
    }
    Some(MenuNode {
        id,
        properties: node_properties(id),
        children,
    })
}

/// The dbusmenu object: `/MenuBar`.
struct MenuBar {
    shared: Arc<Mutex<TrayShared>>,
    events: Arc<Mutex<VecDeque<TrayEvent>>>,
}

impl MenuBar {
    fn push(&self, event: TrayEvent) {
        lock(&self.events).push_back(event);
    }

    fn clicked(&self, id: i32, event_id: &str) {
        if event_id != "clicked" {
            return;
        }
        match id {
            MENU_SHOW => self.push(TrayEvent::MenuItem(MenuAction::Show)),
            MENU_QUIT => self.push(TrayEvent::MenuItem(MenuAction::Quit)),
            _ => {}
        }
    }
}

#[zbus::interface(name = "com.canonical.dbusmenu")]
impl MenuBar {
    /// The dbusmenu protocol version (3).
    #[zbus(property)]
    fn version(&self) -> u32 {
        3
    }

    /// Left-to-right text.
    #[zbus(property)]
    fn text_direction(&self) -> String {
        "ltr".to_string()
    }

    /// `normal`: the menu is shown as usual.
    #[zbus(property)]
    fn status(&self) -> String {
        "normal".to_string()
    }

    /// No icon theme path.
    #[zbus(property)]
    fn icon_theme_path(&self) -> Vec<String> {
        Vec::new()
    }

    /// The layout below `parent_id` at `recursion_depth` (`-1`: every level).
    fn get_layout(
        &self,
        parent_id: i32,
        recursion_depth: i32,
        _property_names: Vec<String>,
    ) -> (u32, MenuNode) {
        let revision = lock(&self.shared).revision;
        let node = menu_node(parent_id, recursion_depth).unwrap_or(MenuNode {
            id: parent_id,
            properties: HashMap::new(),
            children: Vec::new(),
        });
        (revision, node)
    }

    /// The properties of several items at once.
    fn get_group_properties(
        &self,
        ids: Vec<i32>,
        _property_names: Vec<String>,
    ) -> Vec<(i32, HashMap<String, OwnedVariant>)> {
        ids.into_iter()
            .map(|id| (id, node_properties(id)))
            .collect()
    }

    /// One property of one item.
    fn get_property(&self, id: i32, name: String) -> zbus::fdo::Result<OwnedVariant> {
        node_properties(id)
            .remove(&name)
            .ok_or_else(|| zbus::fdo::Error::UnknownProperty(format!("{id}.{name}")))
    }

    /// A menu event: `clicked` on an item does something.
    fn event(&self, id: i32, event_id: String, _data: OwnedVariant, _timestamp: u32) {
        self.clicked(id, &event_id);
    }

    /// Several events; none is deferred, so the returned list is empty.
    fn event_group(&self, events: Vec<(i32, String, OwnedVariant, u32)>) -> Vec<i32> {
        for (id, event_id, _data, _timestamp) in events {
            self.clicked(id, &event_id);
        }
        Vec::new()
    }

    /// Nothing is deferred until the menu opens.
    fn about_to_show(&self, _id: i32) -> bool {
        false
    }

    /// No deferred updates.
    fn about_to_show_group(&self, _ids: Vec<i32>) -> (Vec<i32>, Vec<i32>) {
        (Vec::new(), Vec::new())
    }
}

/// The tray item: the session-bus connection that serves it, its shared state
/// and the events it saw.
pub struct Tray {
    conn: zbus::Connection,
    shared: Arc<Mutex<TrayShared>>,
    events: Arc<Mutex<VecDeque<TrayEvent>>>,
    name: String,
    registered: AtomicBool,
    last_attempt: Mutex<Option<Instant>>,
}

impl Tray {
    /// Serve the tray item on the session bus under
    /// `org.kde.StatusNotifierItem-<pid>-1` and register with the
    /// StatusNotifierWatcher when one is running (no watcher is not an error:
    /// [`Tray::poll`] keeps retrying).
    pub fn connect(title: &str) -> Result<Tray, String> {
        let name = format!("{BUS_PREFIX}-{}-1", std::process::id());
        let shared = Arc::new(Mutex::new(TrayShared::new(title)));
        let events: Arc<Mutex<VecDeque<TrayEvent>>> = Arc::new(Mutex::new(VecDeque::new()));
        let item = StatusNotifierItem {
            shared: Arc::clone(&shared),
            events: Arc::clone(&events),
        };
        let menu = MenuBar {
            shared: Arc::clone(&shared),
            events: Arc::clone(&events),
        };
        let conn = zbus::block_on(async {
            zbus::connection::Builder::session()
                .name(name.as_str())
                .serve_at(ITEM_PATH, item)
                .serve_at(MENU_PATH, menu)
                .build()
                .await
        })
        .map_err(|error| format!("the session bus: {error}"))?;
        let tray = Tray {
            conn,
            shared,
            events,
            name,
            registered: AtomicBool::new(false),
            last_attempt: Mutex::new(None),
        };
        let _ = tray.register();
        Ok(tray)
    }

    /// The bus name the item owns.
    pub fn bus_name(&self) -> &str {
        &self.name
    }

    /// Whether a StatusNotifierWatcher accepted the item.
    pub fn registered(&self) -> bool {
        self.registered.load(Ordering::Relaxed)
    }

    /// Update the state: the icon colour, the tooltip and the menu revision;
    /// then tell the host (`PropertiesChanged`, `NewIcon`, `NewToolTip`,
    /// `NewStatus`).
    pub fn set_state(&self, status: Status, caption: &str, detail: &str) {
        let (icon, tooltip) = {
            let mut shared = lock(&self.shared);
            shared.status = status;
            shared.caption = caption.to_string();
            shared.detail = detail.to_string();
            shared.icon = icon_pixmap(ICON_SIZE, status.dot());
            shared.revision = shared.revision.wrapping_add(1);
            let tooltip = (
                String::new(),
                shared.icon.clone(),
                shared.title.clone(),
                shared.tooltip_description(),
            );
            (shared.icon.clone(), tooltip)
        };
        let mut changed: HashMap<String, OwnedVariant> = HashMap::new();
        changed.insert("IconPixmap".to_string(), icon_value(icon));
        changed.insert("ToolTip".to_string(), tooltip_value(tooltip));
        let _ = zbus::block_on(async {
            self.conn
                .emit_signal(
                    None::<&str>,
                    ITEM_PATH,
                    "org.freedesktop.DBus.Properties",
                    "PropertiesChanged",
                    &(ITEM_INTERFACE, changed, Vec::<String>::new()),
                )
                .await?;
            self.conn
                .emit_signal(None::<&str>, ITEM_PATH, ITEM_INTERFACE, "NewIcon", &())
                .await?;
            self.conn
                .emit_signal(None::<&str>, ITEM_PATH, ITEM_INTERFACE, "NewToolTip", &())
                .await?;
            self.conn
                .emit_signal(
                    None::<&str>,
                    ITEM_PATH,
                    ITEM_INTERFACE,
                    "NewStatus",
                    &("Active",),
                )
                .await
        });
    }

    /// Call `RegisterStatusNotifierItem` on the watcher; `true` when a watcher
    /// took the item.
    pub fn register(&self) -> bool {
        *lock(&self.last_attempt) = Some(Instant::now());
        let ok = zbus::block_on(async {
            self.conn
                .call_method(
                    Some(WATCHER_NAME),
                    WATCHER_PATH,
                    Some(WATCHER_INTERFACE),
                    "RegisterStatusNotifierItem",
                    &(self.name.as_str(),),
                )
                .await
        })
        .is_ok();
        self.registered.store(ok, Ordering::Relaxed);
        ok
    }

    /// The events since the last poll. While no watcher has accepted the item
    /// this retries registration every [`REGISTER_RETRY`].
    pub fn poll(&self) -> Vec<TrayEvent> {
        if !self.registered() {
            let due = lock(&self.last_attempt)
                .map(|at| at.elapsed() >= REGISTER_RETRY)
                .unwrap_or(true);
            if due {
                let _ = self.register();
            }
        }
        lock(&self.events).drain(..).collect()
    }
}

/// Check the session bus for `doctor`: a connection can be made? is a
/// StatusNotifierWatcher (a tray host) running?
pub fn probe() -> Result<String, String> {
    zbus::block_on(async {
        let conn = zbus::connection::Builder::session()
            .build()
            .await
            .map_err(|error| format!("no session bus: {error}"))?;
        let reply = conn
            .call_method(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                Some("org.freedesktop.DBus"),
                "NameHasOwner",
                &(WATCHER_NAME,),
            )
            .await
            .map_err(|error| format!("the session bus: {error}"))?;
        let has_watcher: bool = reply
            .body()
            .deserialize::<bool>()
            .map_err(|error| format!("the session bus: {error}"))?;
        Ok(if has_watcher {
            format!("session bus; {WATCHER_NAME} present")
        } else {
            format!("session bus; no {WATCHER_NAME} (the icon appears once a tray host runs)")
        })
    })
}

/// An overlay that also mirrors the run in the tray icon: the inner overlay
/// draws the companion strip; the tray's "Show OpenDive" (or a left click)
/// re-shows the strip, and "Quit OpenDive" asks the run to stop.
pub struct TrayOverlay {
    inner: Box<dyn Overlay>,
    tray: Tray,
    last: (Status, String, String),
    quit: bool,
}

impl TrayOverlay {
    /// Wrap `inner` with `tray`.
    pub fn new(inner: Box<dyn Overlay>, tray: Tray) -> Self {
        Self {
            inner,
            tray,
            last: (Status::Idle, String::new(), String::new()),
            quit: false,
        }
    }

    /// The tray item underneath.
    pub fn tray(&self) -> &Tray {
        &self.tray
    }
}

impl Overlay for TrayOverlay {
    fn state(&mut self, status: Status, caption: &str, detail: &str) {
        self.last = (status, caption.to_string(), detail.to_string());
        self.tray.set_state(status, caption, detail);
        self.inner.state(status, caption, detail);
    }

    fn command(&mut self, line: &str, frame: Option<(u32, u32)>) {
        self.inner.command(line, frame);
    }

    fn rejected(&mut self, code: &str, message: &str) {
        self.inner.rejected(code, message);
    }

    fn confirm(&mut self, line: &str, code: &str, reason: &str) -> bool {
        self.inner.confirm(line, code, reason)
    }

    fn hide_confirm(&mut self) {
        self.inner.hide_confirm();
    }

    fn poll_answer(&mut self) -> Option<bool> {
        self.inner.poll_answer()
    }

    fn outcome(&mut self, line: &str, ran: bool, note: &str) {
        self.inner.outcome(line, ran, note);
    }

    fn finished(&mut self, stop: &str, turns: u32, commands: u32) {
        self.tray.set_state(
            Status::Done,
            &format!("stop: {stop}"),
            &format!("{turns} turns · {commands} commands"),
        );
        self.inner.finished(stop, turns, commands);
    }

    fn tick(&mut self) {
        for event in self.tray.poll() {
            match event {
                TrayEvent::Activate | TrayEvent::MenuItem(MenuAction::Show) => {
                    let (status, caption, detail) =
                        (self.last.0, self.last.1.clone(), self.last.2.clone());
                    self.inner.state(status, &caption, &detail);
                }
                TrayEvent::MenuItem(MenuAction::Quit) => self.quit = true,
                TrayEvent::SecondaryActivate | TrayEvent::Scroll(_) | TrayEvent::ContextMenu => {}
            }
        }
        self.inner.tick();
    }

    fn stop_requested(&mut self) -> bool {
        self.quit
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_icon_is_a_ring_and_a_dot_in_argb32() {
        let pixmaps = icon_pixmap(ICON_SIZE, 0xff8c26);
        assert_eq!(pixmaps.len(), 1);
        let (width, height, bytes) = &pixmaps[0];
        assert_eq!((*width, *height), (ICON_SIZE, ICON_SIZE));
        assert_eq!(bytes.len(), (ICON_SIZE * ICON_SIZE * 4) as usize);
        // The centre dot is opaque and orange (A, R, G, B).
        let centre = ((ICON_SIZE / 2) * ICON_SIZE + ICON_SIZE / 2) as usize * 4;
        assert_eq!(&bytes[centre..centre + 4], &[255, 0xff, 0x8c, 0x26]);
        // The ring (at radius ~0.34 * side, centre row) is opaque too.
        let ring = ((ICON_SIZE / 2) as usize * ICON_SIZE as usize + 3) * 4;
        assert_eq!(bytes[ring], 255);
        assert_eq!(&bytes[ring..ring + 4], &[255, 0xff, 0x8c, 0x26]);
        // The corners stay transparent.
        assert_eq!(bytes[0], 0);
        assert_eq!(bytes[bytes.len() - 4], 0);
    }

    #[test]
    fn each_status_has_its_own_icon_colour() {
        let centre = |status: Status| {
            let pixmaps = icon_pixmap(ICON_SIZE, status.dot());
            let bytes = &pixmaps[0].2;
            let at = ((ICON_SIZE / 2) * ICON_SIZE + ICON_SIZE / 2) as usize * 4;
            (bytes[at + 1], bytes[at + 2], bytes[at + 3])
        };
        assert_eq!(centre(Status::Working), (0xff, 0x8c, 0x26));
        assert_eq!(centre(Status::Done), (0x4d, 0xd9, 0x80));
        assert_ne!(centre(Status::Idle), centre(Status::Working));
        assert_ne!(centre(Status::Listening), centre(Status::Done));
    }

    #[test]
    fn the_tooltip_carries_the_run_state() {
        let mut shared = TrayShared::new("OpenDive");
        assert_eq!(shared.tooltip_description(), "idle · OpenDive");
        shared.status = Status::Working;
        shared.caption = "write an email".to_string();
        assert_eq!(shared.tooltip_description(), "working · write an email");
        shared.detail = "click 40 60".to_string();
        assert_eq!(
            shared.tooltip_description(),
            "working · write an email — click 40 60"
        );
    }

    #[test]
    fn the_menu_mirrors_the_macos_menu_bar_item() {
        let root = menu_node(MENU_ROOT, -1).expect("root");
        assert_eq!(root.id, MENU_ROOT);
        assert_eq!(
            String::try_from(root.properties["children-display"].clone()).expect("string"),
            "submenu"
        );
        assert_eq!(root.children.len(), 3);

        let show = menu_node(MENU_SHOW, 0).expect("show");
        assert_eq!(
            String::try_from(show.properties["label"].clone()).expect("label"),
            "Show OpenDive"
        );
        assert!(bool::try_from(show.properties["enabled"].clone()).expect("enabled"));
        assert!(show.children.is_empty());

        let separator = menu_node(MENU_SEPARATOR, 0).expect("separator");
        assert_eq!(
            String::try_from(separator.properties["type"].clone()).expect("type"),
            "separator"
        );

        let quit = menu_node(MENU_QUIT, 0).expect("quit");
        assert_eq!(
            String::try_from(quit.properties["label"].clone()).expect("label"),
            "Quit OpenDive"
        );

        // No recursion: the root alone; unknown ids are None.
        assert!(menu_node(MENU_ROOT, 0).expect("root").children.is_empty());
        assert!(menu_node(99, -1).is_none());
    }

    #[test]
    fn a_layout_node_has_the_dbusmenu_signature() {
        let root = menu_node(MENU_ROOT, -1).expect("root");
        assert_eq!(
            MenuNode::SIGNATURE.to_string(),
            "(ia{sv}av)",
            "the dbusmenu layout struct"
        );
        let node = node_value(root);
        assert_eq!(node.value_signature().to_string(), "(ia{sv}av)");
    }
}
