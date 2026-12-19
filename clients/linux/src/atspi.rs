//! The Linux element table: interactive AT-SPI elements as `#1..#N`.
//!
//! The macOS brain walks the AX tree (`python/opendive/ax.py`); on Linux the
//! same table comes from AT-SPI over D-Bus: the registry's applications →
//! their windows → interactive children (push button, entry, check box, …).
//! `opendive-linux elements` prints it; feeding it back to the brain so
//! `click #N` resolves on Linux is still to come.

use std::collections::VecDeque;

use nexaccess_atspi::proxy::accessible::{AccessibleProxy, ObjectRefExt};
use nexaccess_atspi::proxy::proxy_ext::ProxyExt;
use nexaccess_atspi::{AccessibilityConnection, CoordType, ObjectRefOwned, Role};

/// The most elements [`table`] returns.
pub const MAX_ELEMENTS: usize = 40;

/// How deep the walk goes below each application.
pub const MAX_DEPTH: usize = 12;

/// The most accessible nodes the walk visits (a budget against huge trees).
pub const MAX_NODES: usize = 4000;

/// One interactive element: its AT-SPI role, name and screen rectangle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Element {
    /// 1-based index in the table (`#1` is the first).
    pub index: usize,
    /// The AT-SPI role name, e.g. `push button`.
    pub role: String,
    /// The accessible name (the button's label), truncated to 60 chars.
    pub name: String,
    /// Screen x of the element's top-left corner.
    pub x: i32,
    /// Screen y of the element's top-left corner.
    pub y: i32,
    /// Element width in pixels.
    pub width: i32,
    /// Element height in pixels.
    pub height: i32,
}

impl Element {
    /// The element's centre on screen.
    pub fn centre(&self) -> (i32, i32) {
        (self.x + self.width / 2, self.y + self.height / 2)
    }

    /// One table line: `#1  push button  "Probe Button"  80,60 140x34`.
    pub fn line(&self) -> String {
        format!(
            "#{:<2} {:<16} {:?}  {},{} {}x{}",
            self.index, self.role, self.name, self.x, self.y, self.width, self.height
        )
    }
}

/// Roles the table counts as interactive — the Linux counterpart of the
/// macOS `INTERACTIVE` set in `python/opendive/ax.py`.
pub fn is_interactive(role: Role) -> bool {
    matches!(
        role,
        Role::Button
            | Role::Entry
            | Role::Text
            | Role::PasswordText
            | Role::Link
            | Role::CheckBox
            | Role::RadioButton
            | Role::ComboBox
            | Role::MenuItem
            | Role::CheckMenuItem
            | Role::RadioMenuItem
            | Role::PageTab
            | Role::Slider
            | Role::ToggleButton
            | Role::SpinButton
    )
}

/// The interactive elements on screen, at most `limit`.
pub fn table(limit: usize) -> Result<Vec<Element>, String> {
    zbus::block_on(table_async(limit))
}

/// The number of applications the AT-SPI registry knows (for `doctor`).
pub fn applications() -> Result<usize, String> {
    zbus::block_on(async {
        let accessibility = AccessibilityConnection::new()
            .await
            .map_err(|error| format!("at-spi bus: {error}"))?;
        let root = accessibility
            .root_accessible_on_registry()
            .await
            .map_err(|error| format!("at-spi registry: {error}"))?;
        let apps = root
            .get_children()
            .await
            .map_err(|error| format!("at-spi registry children: {error}"))?;
        Ok(apps.len())
    })
}

async fn extents(proxy: &AccessibleProxy<'_>) -> Option<(i32, i32, i32, i32)> {
    let proxies = proxy.proxies().await.ok()?;
    let component = proxies.component().await.ok()?;
    component.get_extents(CoordType::Screen).await.ok()
}

fn truncate(text: &str, limit: usize) -> String {
    text.chars().take(limit).collect()
}

async fn table_async(limit: usize) -> Result<Vec<Element>, String> {
    let accessibility = AccessibilityConnection::new()
        .await
        .map_err(|error| format!("at-spi bus: {error}"))?;
    let conn = accessibility.connection();
    let root = accessibility
        .root_accessible_on_registry()
        .await
        .map_err(|error| format!("at-spi registry: {error}"))?;
    let apps = root
        .get_children()
        .await
        .map_err(|error| format!("at-spi registry children: {error}"))?;
    let mut queue: VecDeque<(ObjectRefOwned, usize)> =
        apps.into_iter().map(|app| (app, 0)).collect();
    let mut out = Vec::new();
    let mut visited = 0usize;
    while let Some((object, depth)) = queue.pop_front() {
        if out.len() >= limit || visited >= MAX_NODES {
            break;
        }
        if object.is_null() || depth > MAX_DEPTH {
            continue;
        }
        visited += 1;
        let Ok(proxy) = object.as_accessible_proxy(conn).await else {
            continue;
        };
        let Ok(role) = proxy.get_role().await else {
            continue;
        };
        if is_interactive(role) {
            let name = proxy.name().await.unwrap_or_default();
            if let Some((x, y, width, height)) = extents(&proxy).await
                && width > 0
                && height > 0
            {
                out.push(Element {
                    index: out.len() + 1,
                    role: role.name().to_string(),
                    name: truncate(&name, 60),
                    x,
                    y,
                    width,
                    height,
                });
            }
        }
        if out.len() >= limit {
            break;
        }
        if let Ok(children) = proxy.get_children().await {
            for child in children {
                queue.push_back((child, depth + 1));
            }
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interactive_roles_match_the_macos_set() {
        assert!(is_interactive(Role::Button));
        assert!(is_interactive(Role::Entry));
        assert!(is_interactive(Role::CheckBox));
        assert!(is_interactive(Role::PageTab));
        assert!(!is_interactive(Role::Frame));
        assert!(!is_interactive(Role::Label));
        assert!(!is_interactive(Role::Application));
    }

    #[test]
    fn elements_format_and_centre() {
        let element = Element {
            index: 1,
            role: "push button".to_string(),
            name: "Probe Button".to_string(),
            x: 80,
            y: 60,
            width: 140,
            height: 34,
        };
        assert_eq!(element.centre(), (150, 77));
        let line = element.line();
        assert!(line.starts_with("#1  push button"));
        assert!(line.contains("\"Probe Button\""));
        assert!(line.contains("80,60 140x34"));
    }

    #[test]
    fn long_names_are_truncated() {
        assert_eq!(truncate(&"가".repeat(80), 60).chars().count(), 60);
    }
}
