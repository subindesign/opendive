//! The Windows element table: interactive UI Automation (UIA) elements as
//! `#1..#N`.
//!
//! The macOS brain walks the AX tree (`python/opendive/ax.py`); on Linux the
//! table comes from AT-SPI; on Windows it comes from UI Automation: the
//! frontmost window's control view (`ControlViewWalker`) → interactive
//! controls (button, edit, check box, hyperlink, …) with their names and
//! screen rectangles. `opendive-windows elements` prints it.

/// The most elements [`table`] returns.
pub const MAX_ELEMENTS: usize = 40;

/// How deep the walk goes below the front window.
pub const MAX_DEPTH: usize = 12;

/// The most UIA nodes the walk visits (a budget against huge trees).
pub const MAX_NODES: usize = 4000;

/// UIA control type ids (the `UIA_*ControlTypeId` constants from `UIAutomationClient.h`).
pub const CTRL_BUTTON: i32 = 50_000;
/// Check box.
pub const CTRL_CHECKBOX: i32 = 50_002;
/// Combo box.
pub const CTRL_COMBOBOX: i32 = 50_003;
/// Edit (text field).
pub const CTRL_EDIT: i32 = 50_004;
/// Hyperlink.
pub const CTRL_HYPERLINK: i32 = 50_005;
/// List item.
pub const CTRL_LISTITEM: i32 = 50_007;
/// Menu item.
pub const CTRL_MENUITEM: i32 = 50_011;
/// Radio button.
pub const CTRL_RADIOBUTTON: i32 = 50_013;
/// Slider.
pub const CTRL_SLIDER: i32 = 50_015;
/// Spinner.
pub const CTRL_SPINNER: i32 = 50_016;
/// Tab item.
pub const CTRL_TABITEM: i32 = 50_019;
/// Tree item.
pub const CTRL_TREEITEM: i32 = 50_024;
/// Split button.
pub const CTRL_SPLITBUTTON: i32 = 50_031;

/// One interactive element: its role, name and screen rectangle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Element {
    /// 1-based index in the table (`#1` is the first).
    pub index: usize,
    /// The role name, e.g. `button`.
    pub role: String,
    /// The element's name (the button's label), truncated to 60 chars.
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

    /// One table line: `#1  button  "Probe Button"  80,60 140x34`.
    pub fn line(&self) -> String {
        format!(
            "#{:<2} {:<16} {:?}  {},{} {}x{}",
            self.index, self.role, self.name, self.x, self.y, self.width, self.height
        )
    }
}

/// The table's name for a UIA control type id (`button`, `edit`, …).
pub fn control_type_name(control_type: i32) -> Option<&'static str> {
    Some(match control_type {
        50_000 => "button",
        50_001 => "calendar",
        CTRL_CHECKBOX => "checkbox",
        CTRL_COMBOBOX => "combobox",
        CTRL_EDIT => "edit",
        CTRL_HYPERLINK => "link",
        50_006 => "image",
        CTRL_LISTITEM => "listitem",
        50_008 => "list",
        50_009 => "menu",
        50_010 => "menubar",
        CTRL_MENUITEM => "menuitem",
        50_012 => "progressbar",
        CTRL_RADIOBUTTON => "radio",
        50_014 => "scrollbar",
        CTRL_SLIDER => "slider",
        CTRL_SPINNER => "spinner",
        50_017 => "statusbar",
        50_018 => "tab",
        CTRL_TABITEM => "tabitem",
        50_020 => "text",
        50_021 => "toolbar",
        50_022 => "tooltip",
        50_023 => "tree",
        CTRL_TREEITEM => "treeitem",
        50_025 => "custom",
        50_026 => "group",
        50_027 => "thumb",
        50_028 => "datagrid",
        50_029 => "dataitem",
        50_030 => "document",
        CTRL_SPLITBUTTON => "splitbutton",
        50_032 => "window",
        50_033 => "pane",
        50_034 => "header",
        50_035 => "headeritem",
        50_036 => "table",
        50_037 => "titlebar",
        50_038 => "separator",
        _ => return None,
    })
}

/// Control types the table counts as interactive — the Windows counterpart
/// of the macOS `INTERACTIVE` set in `python/opendive/ax.py`.
pub fn is_interactive(control_type: i32) -> bool {
    matches!(
        control_type,
        CTRL_BUTTON
            | CTRL_CHECKBOX
            | CTRL_COMBOBOX
            | CTRL_EDIT
            | CTRL_HYPERLINK
            | CTRL_LISTITEM
            | CTRL_MENUITEM
            | CTRL_RADIOBUTTON
            | CTRL_SLIDER
            | CTRL_SPINNER
            | CTRL_TABITEM
            | CTRL_TREEITEM
            | CTRL_SPLITBUTTON
    )
}

/// `text` cut to at most `limit` characters.
pub fn truncate(text: &str, limit: usize) -> String {
    text.chars().take(limit).collect()
}

/// One raw element as the UIA walk finds it (before indexing and filtering).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Raw {
    /// UIA control type id.
    pub control_type: i32,
    /// The element's name.
    pub name: String,
    /// Screen rectangle (x, y, width, height).
    pub rect: (i32, i32, i32, i32),
}

/// The table from a flat list of raw elements: interactive, on-screen, at
/// most `limit`, indexed from 1. Pure, so the filtering is testable without
/// Windows.
#[allow(dead_code)]
pub fn from_raw(raw: &[Raw], limit: usize) -> Vec<Element> {
    let mut out = Vec::new();
    for item in raw {
        if out.len() >= limit {
            break;
        }
        if !is_interactive(item.control_type) {
            continue;
        }
        let (x, y, width, height) = item.rect;
        if width <= 0 || height <= 0 {
            continue;
        }
        let Some(role) = control_type_name(item.control_type) else {
            continue;
        };
        out.push(Element {
            index: out.len() + 1,
            role: role.to_string(),
            name: truncate(&item.name, 60),
            x,
            y,
            width,
            height,
        });
    }
    out
}

#[cfg(target_os = "windows")]
pub use native::table;

/// On non-Windows hosts there is no UI Automation client: the table fails.
#[cfg(not(target_os = "windows"))]
pub fn table(_limit: usize) -> Result<Vec<Element>, String> {
    Err("UI Automation needs Windows".to_string())
}

#[cfg(target_os = "windows")]
mod native {
    use super::{
        Element, MAX_DEPTH, MAX_ELEMENTS, MAX_NODES, Raw, from_raw, is_interactive, truncate,
    };
    use std::collections::VecDeque;
    use windows::Win32::System::Com::{
        CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
    };
    use windows::Win32::UI::Accessibility::{CUIAutomation, IUIAutomation, IUIAutomationElement};
    use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;

    /// The interactive elements of the frontmost window, at most `limit`.
    pub fn table(limit: usize) -> Result<Vec<Element>, String> {
        // UIA is COM; RPC_E_CHANGED_MODE from an already-initialised thread
        // is fine (the apartment is just already set).
        let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        let uia: IUIAutomation =
            unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }
                .map_err(|error| format!("uia: {error}"))?;
        let hwnd = unsafe { GetForegroundWindow() };
        let root =
            unsafe { uia.ElementFromHandle(hwnd) }.map_err(|error| format!("uia: {error}"))?;
        let walker = unsafe { uia.ControlViewWalker() }.map_err(|error| format!("uia: {error}"))?;
        let mut queue: VecDeque<(IUIAutomationElement, usize)> = VecDeque::new();
        if let Ok(child) = unsafe { walker.GetFirstChildElement(&root) } {
            queue.push_back((child, 0));
        }
        let mut raw: Vec<Raw> = Vec::new();
        let mut visited = 0usize;
        while let Some((element, depth)) = queue.pop_front() {
            if raw.len() >= limit.saturating_mul(4) || visited >= MAX_NODES {
                break;
            }
            visited += 1;
            let control_type = unsafe { element.CurrentControlType() }
                .map(|id| id.0)
                .unwrap_or(0);
            if is_interactive(control_type) {
                let name = unsafe { element.CurrentName() }
                    .map(|name| name.display().to_string())
                    .unwrap_or_default();
                let offscreen = unsafe { element.CurrentIsOffscreen() }
                    .map(|flag| flag.as_bool())
                    .unwrap_or(false);
                let rect = unsafe { element.CurrentBoundingRectangle() }
                    .map(|r| (r.left, r.top, r.right - r.left, r.bottom - r.top))
                    .unwrap_or((0, 0, 0, 0));
                if !offscreen {
                    raw.push(Raw {
                        control_type,
                        name: truncate(&name, 60),
                        rect,
                    });
                }
            }
            if depth < MAX_DEPTH
                && let Ok(child) = unsafe { walker.GetFirstChildElement(&element) }
            {
                queue.push_back((child, depth + 1));
            }
            if let Ok(sibling) = unsafe { walker.GetNextSiblingElement(&element) } {
                queue.push_back((sibling, depth));
            }
        }
        Ok(from_raw(&raw, limit.min(MAX_ELEMENTS)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_type_names_cover_the_uia_ids() {
        assert_eq!(control_type_name(CTRL_BUTTON), Some("button"));
        assert_eq!(control_type_name(CTRL_EDIT), Some("edit"));
        assert_eq!(control_type_name(CTRL_CHECKBOX), Some("checkbox"));
        assert_eq!(control_type_name(50_032), Some("window"));
        assert_eq!(control_type_name(1), None);
    }

    #[test]
    fn interactive_types_match_the_macos_set() {
        assert!(is_interactive(CTRL_BUTTON));
        assert!(is_interactive(CTRL_EDIT));
        assert!(is_interactive(CTRL_CHECKBOX));
        assert!(is_interactive(CTRL_TABITEM));
        assert!(!is_interactive(50_026), "group is not interactive");
        assert!(!is_interactive(50_020), "text is not interactive");
        assert!(!is_interactive(50_032), "window is not interactive");
    }

    #[test]
    fn elements_format_and_centre() {
        let element = Element {
            index: 1,
            role: "button".to_string(),
            name: "Probe Button".to_string(),
            x: 80,
            y: 60,
            width: 140,
            height: 34,
        };
        assert_eq!(element.centre(), (150, 77));
        let line = element.line();
        assert!(line.starts_with("#1  button"));
        assert!(line.contains("\"Probe Button\""));
        assert!(line.contains("80,60 140x34"));
    }

    #[test]
    fn long_names_are_truncated() {
        assert_eq!(truncate(&"가".repeat(80), 60).chars().count(), 60);
    }

    #[test]
    fn the_table_filters_interactive_on_screen_elements_and_limits() {
        let raw = vec![
            Raw {
                control_type: 50_032,
                name: "Window".into(),
                rect: (0, 0, 800, 600),
            },
            Raw {
                control_type: CTRL_EDIT,
                name: "Search".into(),
                rect: (10, 10, 200, 30),
            },
            Raw {
                control_type: CTRL_BUTTON,
                name: "Offscreen".into(),
                rect: (0, 0, 0, 0),
            },
            Raw {
                control_type: CTRL_BUTTON,
                name: "Probe Button".into(),
                rect: (80, 60, 140, 34),
            },
        ];
        let table = from_raw(&raw, 10);
        assert_eq!(table.len(), 2);
        assert_eq!(table[0].index, 1);
        assert_eq!(table[0].role, "edit");
        assert_eq!(table[1].index, 2);
        assert_eq!(table[1].name, "Probe Button");
        assert_eq!(from_raw(&raw, 1).len(), 1);
    }
}
