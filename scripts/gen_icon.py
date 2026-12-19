"""Generate the desktop icons: the tray glyph (amber ring + dot on the dark
panel) at 256x256 → clients/linux/packaging/opendive.png (the AppImage icon)
and clients/windows/packaging/opendive.ico.

    .venv/bin/python scripts/gen_icon.py
"""

from __future__ import annotations

from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
SIZE = 256
PANEL = (30, 30, 30, 255)  # #1e1e1e, the tray panel
BORDER = (60, 60, 60, 255)  # #3c3c3c
ACCENT = (255, 140, 38, 255)  # #ff8c26, the working dot


def glyph(size: int = SIZE) -> Image.Image:
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    radius = size // 4
    draw.rounded_rectangle(
        (4, 4, size - 4, size - 4), radius=radius, fill=PANEL, outline=BORDER, width=size // 32
    )
    centre = size // 2
    ring = int(size * 0.30)
    width = max(2, size // 18)
    draw.ellipse(
        (centre - ring, centre - ring, centre + ring, centre + ring),
        outline=ACCENT,
        width=width,
    )
    dot = int(size * 0.07)
    draw.ellipse((centre - dot, centre - dot, centre + dot, centre + dot), fill=ACCENT)
    return image


def main() -> int:
    icon = glyph(SIZE)
    png = ROOT / "clients" / "linux" / "packaging" / "opendive.png"
    png.parent.mkdir(parents=True, exist_ok=True)
    icon.save(png)
    ico = ROOT / "clients" / "windows" / "packaging" / "opendive.ico"
    ico.parent.mkdir(parents=True, exist_ok=True)
    icon.save(ico, sizes=[(256, 256), (48, 48), (32, 32), (16, 16)])
    print(f"wrote {png.relative_to(ROOT)} ({png.stat().st_size} bytes)")
    print(f"wrote {ico.relative_to(ROOT)} ({ico.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
