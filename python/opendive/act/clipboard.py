"""Put a picture on the macOS clipboard (`copy X Y W H`).

The AppKit module is loaded lazily by `opendive.macos`; off macOS (or without
it) the call returns False and the caller reports that the copy failed.
"""

from __future__ import annotations

from ..macos import AppKit


def set_clipboard_png(png: bytes) -> bool:
    """Replace the general pasteboard with `png` as an image. False when it fails."""
    if AppKit is None:
        return False
    try:
        data = AppKit.NSData.dataWithBytes_length_(png, len(png))
        pasteboard = AppKit.NSPasteboard.generalPasteboard()
        pasteboard.clearContents()
        return bool(pasteboard.setData_forType_(data, AppKit.NSPasteboardTypePNG))
    except Exception:
        return False
