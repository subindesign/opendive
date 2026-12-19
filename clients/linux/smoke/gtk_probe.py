"""A GTK3 window for the Linux smoke test: a button and an entry that log.

Runs under Xvfb in the smoke container (no real desktop). Writes one line per
event to PROBE_LOG (default /tmp/opendive-probe.log): ``ready``, ``clicked``
and ``text:<entry text>`` so the XTEST click / type checks can be asserted.
"""

from __future__ import annotations

import os
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk  # noqa: E402

LOG = os.environ.get("PROBE_LOG", "/tmp/opendive-probe.log")


def log(line: str) -> None:
    with open(LOG, "a", encoding="utf-8") as fh:
        fh.write(line + "\n")


class Probe(Gtk.Window):
    def __init__(self) -> None:
        super().__init__(title="OpenDive Probe")
        self.set_default_size(420, 180)
        self.move(40, 40)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.add(box)
        self.button = Gtk.Button(label="Probe Button")
        self.button.connect("clicked", self.on_clicked)
        box.pack_start(self.button, False, False, 0)
        self.entry = Gtk.Entry()
        self.entry.connect("changed", self.on_changed)
        box.pack_start(self.entry, False, False, 0)
        self.connect("destroy", Gtk.main_quit)
        self.show_all()
        self.present()
        log("ready")

    def on_clicked(self, _button: Gtk.Button) -> None:
        log("clicked")

    def on_changed(self, entry: Gtk.Entry) -> None:
        log("text:" + entry.get_text())


def _quit() -> bool:
    Gtk.main_quit()
    return False


if __name__ == "__main__":
    GLib.timeout_add_seconds(120, _quit)
    Probe()
    Gtk.main()
    sys.exit(0)
