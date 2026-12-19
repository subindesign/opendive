//! The X11 overlay against the real display — Xvfb in the smoke container
//! (`scripts/linux_smoke.sh`); skipped when `DISPLAY` is unset (the Mac).
//!
//! One sequential test: it drives the pointer with XTEST and captures the
//! screen, so the cases must not run concurrently with each other.

use std::thread::sleep;
use std::time::Duration;

use opendive_linux::overlay::{
    COMPANION_HEIGHT, COMPANION_WIDTH, CONFIRM_HEIGHT, CONFIRM_WIDTH, NO_BUTTON, Overlay,
    RING_HEIGHT, RING_LIFETIME, RING_WIDTH, Status, X11Overlay, YES_BUTTON, companion_place,
};
use opendive_linux::plan::Button;
use opendive_linux::x11::X11;
use x11rb::protocol::xproto::{ConnectionExt as _, MapState};

#[test]
fn override_redirect_windows_are_drawn_and_a_click_answers() {
    let x11 = match X11::connect() {
        Ok(x11) => x11,
        Err(error) => {
            eprintln!("skipping the overlay test: no X display ({error})");
            return;
        }
    };
    let (screen_w, screen_h) = (x11.width, x11.height);
    let cx = i16::try_from(screen_w / 2).expect("screen width");
    let cy = i16::try_from(screen_h / 2).expect("screen height");
    x11.move_pointer(cx, cy).expect("move pointer");

    let mut overlay = X11Overlay::connect().expect("overlay connect");
    overlay.state(Status::Working, "Hello overlay", "working");
    sleep(Duration::from_millis(60));

    // --- the companion strip: an override-redirect window at the right size
    let win = overlay.companion_window().expect("companion window");
    let attrs = x11
        .conn()
        .get_window_attributes(win)
        .expect("attrs")
        .reply()
        .expect("attrs reply");
    assert!(
        attrs.override_redirect,
        "the companion is override-redirect"
    );
    assert_eq!(attrs.map_state, MapState::VIEWABLE);
    let geo = x11
        .conn()
        .get_geometry(win)
        .expect("geometry")
        .reply()
        .expect("geometry reply");
    assert_eq!((geo.width, geo.height), (COMPANION_WIDTH, COMPANION_HEIGHT));
    let (want_x, want_y) = companion_place((cx, cy), (screen_w, screen_h));
    assert_eq!((geo.x, geo.y), (want_x, want_y));

    // The panel, the border and the working dot are painted (24-bit TrueColor).
    let frame = x11.capture().expect("capture");
    let pixel = |x: i16, y: i16| -> [u8; 3] {
        let offset = (usize::from(y as u16) * usize::from(screen_w) + usize::from(x as u16)) * 3;
        [
            frame.rgb[offset],
            frame.rgb[offset + 1],
            frame.rgb[offset + 2],
        ]
    };
    assert_eq!(pixel(geo.x, geo.y), [0x3c, 0x3c, 0x3c], "panel border");
    assert_eq!(
        pixel(geo.x + 5, geo.y + 5),
        [0x1e, 0x1e, 0x1e],
        "panel fill"
    );
    assert_eq!(
        pixel(geo.x + 17, geo.y + 19),
        [0xff, 0x8c, 0x26],
        "working status dot"
    );

    // --- an action ring for a click line at the screen centre
    overlay.command(
        &format!("click {cx} {cy}"),
        Some((u32::from(screen_w), u32::from(screen_h))),
    );
    sleep(Duration::from_millis(60));
    let rings = overlay.ring_windows();
    assert_eq!(rings.len(), 1);
    let ring_geo = x11
        .conn()
        .get_geometry(rings[0])
        .expect("ring geometry")
        .reply()
        .expect("ring reply");
    assert_eq!((ring_geo.width, ring_geo.height), (RING_WIDTH, RING_HEIGHT));
    assert_eq!(
        (ring_geo.x, ring_geo.y),
        (cx - RING_WIDTH as i16 / 2, cy - 26),
        "the ring is centred on the click point"
    );

    // --- the confirmation strip: a click on "Yes, run it" answers true
    assert!(overlay.confirm(
        "press cmd+q",
        "confirm_quit",
        "press cmd+q closes or quits an app"
    ));
    sleep(Duration::from_millis(60));
    let pill = overlay.confirm_window().expect("confirm window");
    let attrs = x11
        .conn()
        .get_window_attributes(pill)
        .expect("pill attrs")
        .reply()
        .expect("pill attrs reply");
    assert!(attrs.override_redirect, "the strip is override-redirect");
    let pill_geo = x11
        .conn()
        .get_geometry(pill)
        .expect("pill geometry")
        .reply()
        .expect("pill reply");
    assert_eq!(
        (pill_geo.width, pill_geo.height),
        (CONFIRM_WIDTH, CONFIRM_HEIGHT)
    );
    let yes = (
        pill_geo.x + YES_BUTTON.x + i16::try_from(YES_BUTTON.width / 2).expect("yes width"),
        pill_geo.y + YES_BUTTON.y + i16::try_from(YES_BUTTON.height / 2).expect("yes height"),
    );
    x11.move_pointer(yes.0, yes.1).expect("move to yes");
    x11.button(Button::Left, true).expect("press");
    x11.button(Button::Left, false).expect("release");
    let mut answer = None;
    for _ in 0..100 {
        overlay.tick();
        answer = overlay.poll_answer();
        if answer.is_some() {
            break;
        }
        sleep(Duration::from_millis(20));
    }
    assert_eq!(answer, Some(true), "a click on Yes answers true");

    // ... and a click on "No" answers false.
    assert!(overlay.confirm("press cmd+q", "confirm_quit", "again"));
    sleep(Duration::from_millis(60));
    let pill = overlay.confirm_window().expect("second confirm window");
    let pill_geo = x11
        .conn()
        .get_geometry(pill)
        .expect("pill geometry")
        .reply()
        .expect("pill reply");
    let no = (
        pill_geo.x + NO_BUTTON.x + i16::try_from(NO_BUTTON.width / 2).expect("no width"),
        pill_geo.y + NO_BUTTON.y + i16::try_from(NO_BUTTON.height / 2).expect("no height"),
    );
    x11.move_pointer(no.0, no.1).expect("move to no");
    x11.button(Button::Left, true).expect("press");
    x11.button(Button::Left, false).expect("release");
    let mut answer = None;
    for _ in 0..100 {
        overlay.tick();
        answer = overlay.poll_answer();
        if answer.is_some() {
            break;
        }
        sleep(Duration::from_millis(20));
    }
    assert_eq!(answer, Some(false), "a click on No answers false");

    overlay.hide_confirm();
    assert!(
        overlay.confirm_window().is_none(),
        "the strip is gone after an answer"
    );

    // --- rings expire after their lifetime
    sleep(RING_LIFETIME + Duration::from_millis(100));
    overlay.tick();
    assert!(overlay.ring_windows().is_empty(), "the ring expired");
}
