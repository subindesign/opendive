"""V2.0: the protocol v1 spec matches the server and the app."""

from __future__ import annotations

import json
import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = json.loads((ROOT / "protocol" / "opendive-protocol.v1.json").read_text())


def test_envelope_and_media_header_match_the_server() -> None:
    from opendive import server

    assert SPEC["x-version"] == server.PROTOCOL_VERSION
    assert SPEC["x-endpoint"]["path"] == server.SESSION_PATH
    assert SPEC["x-media"]["header_struct"] == ">BdI"
    assert SPEC["x-media"]["header_bytes"] == struct.calcsize(">BdI") == server.HEADER.size


def test_every_event_in_the_spec_is_implemented_by_the_server() -> None:
    from opendive import server

    package = Path(server.__file__).parent
    source = "\n".join(path.read_text() for path in sorted(package.glob("*.py")))
    for name in SPEC["client_to_brain"] + SPEC["brain_to_client"]:
        assert f'"{name}"' in source, name


def test_every_brain_event_is_handled_by_the_app() -> None:
    swift = (ROOT / "app" / "Sources" / "OpenDive" / "BrainModel.swift").read_text()
    for name in SPEC["brain_to_client"]:
        assert f'"{name}"' in swift, name


def test_session_create_spec_lists_capabilities() -> None:
    entry = SPEC["x-event-data"]["client_to_brain"]["session.create"]
    assert "capabilities" in entry["optional"]
    assert "capabilities" in entry["description"]
    assert {"ax.query", "ax.elements"} <= set(SPEC["x-capabilities"])


def test_the_app_advertises_ax_query_and_ax_elements() -> None:
    swift = (ROOT / "app" / "Sources" / "OpenDive" / "BrainModel.swift").read_text()
    assert '"capabilities": ["ax.query", "ax.elements"]' in swift


def test_the_floating_command_panel_hosts_popover_view_with_the_model() -> None:
    """Regression: the command panel crashed in PopoverView.model (SwiftUI
    EnvironmentObject.error) because the hosted view had no BrainModel."""
    swift = (ROOT / "app" / "Sources" / "OpenDive" / "AppDelegate.swift").read_text()
    marker = "rootView: commandView(on: target)"
    at = swift.find(marker)
    assert at >= 0
    assert ".environmentObject(model)" in swift[at : at + 300]


def test_the_command_box_and_the_main_window_do_not_stack() -> None:
    """One surface at a time: a Dock reopen shows the main window (not the
    command box on top of it), and opening the box hides the window."""
    swift = (ROOT / "app" / "Sources" / "OpenDive" / "AppDelegate.swift").read_text()
    i = swift.index("func applicationShouldHandleReopen")
    block = swift[i : i + 700]
    assert "CommandBox.reopen(" in block
    assert "showWindow(nil)" in block
    j = swift.index("private func showCommandBox()")
    box = swift[j : j + 1200]
    assert "window?.orderOut(nil)" in box
