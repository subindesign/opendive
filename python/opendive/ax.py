"""Accessibility element table: the frontmost window's controls as #1..#N.

`click #N` in the grammar is resolved here: the N-th interactive element of
the frontmost window (AXButton, AXTextField, …) → its centre in screenshot
pixels. Coordinates are screen points from the AX API, mapped into the frame.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from .macos import AppKit, Quartz
from .macos import ApplicationServices as AS

INTERACTIVE = frozenset(
    {
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXLink",
        "AXCheckBox",
        "AXRadioButton",
        "AXComboBox",
        "AXPopUpButton",
        "AXMenuItem",
        "AXTab",
        "AXSlider",
        "AXSwitch",
    }
)
MAX_ELEMENTS = 40
MAX_DEPTH = 8


@dataclass(frozen=True)
class Element:
    index: int
    role: str
    title: str
    x: float  # screen points
    y: float
    width: float
    height: float

    def centre(self) -> tuple[float, float]:
        return self.x + self.width / 2, self.y + self.height / 2


def _attr(element: object, name: str) -> object | None:
    try:
        err, value = AS.AXUIElementCopyAttributeValue(element, name, None)
    except Exception:
        return None
    return value if err == 0 else None


def _rect(element: object) -> tuple[float, float, float, float] | None:
    position = _attr(element, "AXPosition")
    size = _attr(element, "AXSize")
    if position is None or size is None:
        return None
    ok, point = AS.AXValueGetValue(position, AS.kAXValueCGPointType, None)
    ok2, extent = AS.AXValueGetValue(size, AS.kAXValueCGSizeType, None)
    if not (ok and ok2):
        return None
    return float(point.x), float(point.y), float(extent.width), float(extent.height)


def _as_list(value: object) -> list[object]:
    """AX returns an NSArray (not a Python list): materialise it, or give []."""
    if value is None:
        return []
    try:
        items: list[object] = list(value)  # type: ignore[call-overload]
    except TypeError:
        return []
    return items


def _walk(node: object, out: list[Element], *, limit: int, depth: int) -> None:
    if len(out) >= limit or depth > MAX_DEPTH:
        return
    role = _attr(node, "AXRole")
    if role in INTERACTIVE:
        rect = _rect(node)
        if rect is not None and rect[2] > 0 and rect[3] > 0:
            title = _attr(node, "AXTitle") or _attr(node, "AXDescription") or ""
            out.append(Element(len(out) + 1, str(role), str(title)[:60], *rect))
    children = _attr(node, "AXChildren")
    for child in _as_list(children):
        _walk(child, out, limit=limit, depth=depth + 1)
        if len(out) >= limit:
            return


def _frontmost_pid() -> int | None:
    if Quartz is None:
        return None
    options = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    windows = Quartz.CGWindowListCopyWindowInfo(options, Quartz.kCGNullWindowID) or []
    for window in windows:
        if window.get("kCGWindowLayer") == 0 and window.get("kCGWindowOwnerPID") is not None:
            return int(window["kCGWindowOwnerPID"])
    return None


def frontmost_app() -> str | None:
    """The name of the frontmost app (its AXTitle), or None when it cannot be read."""
    if AS is None:
        return None
    pid = _frontmost_pid()
    if pid is None:
        return None
    title = _attr(AS.AXUIElementCreateApplication(pid), "AXTitle")
    if not title:
        return None
    return str(title).strip() or None


def _running_app(app: str) -> Any:
    """The running NSRunningApplication with bundle id `app`, or None."""
    target = app.strip()
    if AppKit is None or not target:
        return None
    try:
        running = AppKit.NSWorkspace.sharedWorkspace().runningApplications() or []
    except Exception:
        return None
    for candidate in running:
        try:
            identifier = candidate.bundleIdentifier()
            pid = candidate.processIdentifier()
        except Exception:
            continue
        if str(identifier or "") == target and int(pid) > 0:
            return candidate
    return None


def _app_pid(app: str) -> int | None:
    """The pid of the running app whose bundle identifier is `app`, or None."""
    candidate = _running_app(app)
    if candidate is None:
        return None
    try:
        return int(candidate.processIdentifier())
    except Exception:
        return None


def app_pid(app: str) -> int | None:
    """The pid of the running app whose bundle identifier is `app`, or None."""
    return _app_pid(app)


def app_name(app: str) -> str | None:
    """The running app's display name for bundle id `app`, or None.

    Used by a private session to recognise an `open "App"` target: the app is
    only allowed to name the private app itself (bundle id or this name).
    """
    candidate = _running_app(app)
    if candidate is None:
        return None
    try:
        name = str(candidate.localizedName() or "").strip()
    except Exception:
        return None
    return name or None


def _app_name_for_pid(pid: int) -> str | None:
    """The localized display name of the running app with `pid`, or None."""
    if AppKit is None:
        return None
    candidate: Any = None
    try:
        cls = getattr(AppKit, "NSRunningApplication", None)
        if cls is not None:
            candidate = cls.runningApplicationWithProcessIdentifier_(pid)
    except Exception:
        candidate = None
    if candidate is None:
        try:
            running = AppKit.NSWorkspace.sharedWorkspace().runningApplications() or []
        except Exception:
            return None
        for app in running:
            try:
                if int(app.processIdentifier()) == pid:
                    candidate = app
                    break
            except Exception:
                continue
    if candidate is None:
        return None
    try:
        name = str(candidate.localizedName() or "").strip()
    except Exception:
        return None
    return name or None


def focused_context(app: str | None = None) -> str | None:
    """A short description of the focused element, e.g. `"AXTextArea Message in Terminal"`.

    The gate's context rules (a Return in a message field, a URL typed in the
    address bar) judge a command by it. The owning app's localized name is
    appended as ` in <App>` so the gate can recognise a terminal's focused
    element. Without `app` the frontmost app is read. With `app` (a bundle
    identifier) the focused element of that app is read instead; an app that
    is not running gives None — the frontmost app is never read in its place.
    None when the accessibility API cannot answer.
    """
    if AS is None:
        return None
    if app is not None:
        target = app.strip()
        if not target:
            return None
        pid = _app_pid(target)
    else:
        pid = _frontmost_pid()
    if pid is None:
        return None
    focused = _attr(AS.AXUIElementCreateApplication(pid), "AXFocusedUIElement")
    if focused is None:
        return None
    parts: list[str] = []
    for name in ("AXRole", "AXTitle", "AXDescription", "AXPlaceholderValue"):
        value = _attr(focused, name)
        if value:
            text = str(value).strip()
            if text:
                parts.append(text)
    if not parts:
        return None
    context = " ".join(parts)
    owner = _app_name_for_pid(pid)
    if owner:
        return f"{context} in {owner}"
    return context


def element_table(limit: int = MAX_ELEMENTS, app: str | None = None) -> list[Element]:
    """Number the interactive elements of the frontmost app's front window.

    With `app` (a bundle identifier) the walk covers every window of that app
    instead; an app that is not running gives an empty table. An explicit
    `app` never falls back to the frontmost app.
    """
    if AS is None:
        return []
    if app is not None:
        target = app.strip()
        if not target:
            return []
        pid = _app_pid(target)
        if pid is None:
            return []
        every_window = True
    else:
        pid = _frontmost_pid()
        if pid is None:
            return []
        every_window = False
    root = AS.AXUIElementCreateApplication(pid)
    elements: list[Element] = []
    for window in _as_list(_attr(root, "AXWindows")):
        _walk(window, elements, limit=limit, depth=0)
        if elements and not every_window:
            break
    return elements


def element_point(
    element: Element, frame_width: int, frame_height: int, screen_size: tuple[int, int]
) -> tuple[int, int] | None:
    """The centre of an element in screenshot pixels for a frame this size."""
    screen_width, screen_height = screen_size
    if frame_width <= 0 or frame_height <= 0 or screen_width <= 0 or screen_height <= 0:
        return None
    centre_x, centre_y = element.centre()
    return (
        round(centre_x * frame_width / screen_width),
        round(centre_y * frame_height / screen_height),
    )


def resolve_element(
    index: int, frame_width: int, frame_height: int, app: str | None = None
) -> tuple[int, int] | None:
    """The centre of element #index in screenshot pixels, or None."""
    from .capture import display_size

    if frame_width <= 0 or frame_height <= 0:
        return None
    table = element_table(app=app)
    if index < 1 or index > len(table):
        return None
    return element_point(table[index - 1], frame_width, frame_height, display_size())


def table_text(
    limit: int = MAX_ELEMENTS,
    app: str | None = None,
    frame_size: tuple[int, int] | None = None,
) -> str:
    """The table as prompt lines: `#1 AXButton "Send" @734,144`, or "" when empty.

    With `frame_size`, `@x,y` is the element's centre in screenshot pixels —
    the space `click X Y` uses. Without it no coordinates are shown: screen
    points beside frame pixels is how a click from this table lands elsewhere.
    """
    rows = element_table(limit=limit, app=app)
    if not rows:
        return ""
    from .capture import display_size

    screen = display_size() if frame_size is not None else (0, 0)
    lines = []
    for element in rows:
        title = element.title.replace("\n", " ")[:40]
        suffix = f" {title!r}" if title else ""
        where = ""
        if frame_size is not None:
            point = element_point(element, frame_size[0], frame_size[1], screen)
            if point is not None:
                where = f" @{point[0]},{point[1]}"
        lines.append(f"#{element.index} {element.role}{suffix}{where}")
    return "\n".join(lines)
