#!/usr/bin/env python3
"""Build the app icon and transparent Dive logos. README banners are standalone artwork."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "docs" / "assets" / "brand"
APP_RES = ROOT / "app" / "Resources"

CREAM_TOP = (255, 246, 228)
CREAM_LOW = (238, 199, 158)
INK = (43, 36, 33)
BLUSH = (245, 164, 142)
TEAL = (23, 97, 94)
BRASS = (232, 168, 71)
WHITE = (255, 255, 255)


def vertical_gradient(size: tuple[int, int], top: tuple[int, int, int], bottom: tuple[int, int, int]) -> Image.Image:
    width, height = size
    column = Image.new("RGB", (1, height))
    for y in range(height):
        t = y / max(1, height - 1)
        column.putpixel((0, y), tuple(round(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return column.resize((width, height)).convert("RGBA")


def rounded_mask(size: tuple[int, int], radius: int) -> Image.Image:
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size[0] - 1, size[1] - 1], radius=radius, fill=255)
    return mask


def character(size: int, goggles: bool = True) -> Image.Image:
    """The Dive character on a transparent square, drawn to fill the box."""
    s = size
    img = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # body: a cream squircle, inset a little for the sonar rings
    inset = round(s * 0.06)
    body_size = s - 2 * inset
    body = vertical_gradient((body_size, body_size), CREAM_TOP, CREAM_LOW)
    body.putalpha(rounded_mask((body_size, body_size), round(body_size * 0.42)))
    img.alpha_composite(body, (inset, inset))

    d = ImageDraw.Draw(img)
    # outline
    d.rounded_rectangle(
        [inset, inset, s - inset - 1, s - inset - 1],
        radius=round(body_size * 0.42),
        outline=(43, 36, 33, 30),
        width=max(2, round(s * 0.012)),
    )
    # top-left sheen
    sheen = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    ImageDraw.Draw(sheen).ellipse(
        [s * 0.22, s * 0.14, s * 0.56, s * 0.32], fill=(255, 255, 255, 90)
    )
    img.alpha_composite(sheen.filter(ImageFilter.GaussianBlur(s * 0.03)))

    # cheeks
    cheeks = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    cd = ImageDraw.Draw(cheeks)
    for cx in (0.27, 0.73):
        cd.ellipse(
            [s * cx - s * 0.085, s * 0.60 - s * 0.055, s * cx + s * 0.085, s * 0.60 + s * 0.055],
            fill=(*BLUSH, 150),
        )
    img.alpha_composite(cheeks.filter(ImageFilter.GaussianBlur(s * 0.03)))

    # eyes: dark capsules with a glint
    d = ImageDraw.Draw(img)
    for cx in (0.385, 0.615):
        d.ellipse(
            [s * cx - s * 0.0575, s * 0.465 - s * 0.0775, s * cx + s * 0.0575, s * 0.465 + s * 0.0775],
            fill=INK + (255,),
        )
        d.ellipse(
            [s * cx + s * 0.012 - s * 0.022, s * 0.465 - s * 0.035 - s * 0.022,
             s * cx + s * 0.012 + s * 0.022, s * 0.465 - s * 0.035 + s * 0.022],
            fill=WHITE + (240,),
        )

    # smile
    d.arc(
        [s * 0.42, s * 0.545, s * 0.58, s * 0.625],
        start=25, end=155, fill=INK + (255,), width=max(2, round(s * 0.045)),
    )

    # goggles on the forehead
    if goggles:
        gx, gy, gw, gh = 0.5 * s, 0.215 * s, 0.52 * s, 0.22 * s
        d.rounded_rectangle(
            [gx - gw / 2, gy - gh / 2, gx + gw / 2, gy + gh / 2],
            radius=round(gh / 2), fill=TEAL + (230,),
        )
        d.rounded_rectangle(
            [gx - gw / 2, gy - gh / 2, gx + gw / 2, gy + gh / 2],
            radius=round(gh / 2), outline=BRASS + (255,), width=max(3, round(s * 0.045)),
        )
        d.rounded_rectangle(
            [gx - gw * 0.28, gy - gh * 0.22, gx + gw * 0.02, gy - gh * 0.05],
            radius=round(gh * 0.08), fill=(255, 255, 255, 110),
        )

    return img


def write_icns(icon: Image.Image) -> None:
    APP_RES.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(suffix=".iconset") as tmp:
        iconset = Path(tmp)
        for pts, scale in ((16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
                           (256, 1), (256, 2), (512, 1), (512, 2)):
            px = pts * scale
            name = f"icon_{pts}x{pts}{'@2x' if scale == 2 else ''}.png"
            icon.resize((px, px), Image.Resampling.LANCZOS).save(iconset / name)
        out = APP_RES / "AppIcon.icns"
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(out)], check=True)
        print("wrote", out.relative_to(ROOT))


def main() -> None:
    BRAND.mkdir(parents=True, exist_ok=True)
    # The app icon is the committed Maltipoo-Slate master — never redrawn here.
    master = BRAND / "icon-1024.png"
    if not master.is_file():
        raise SystemExit(f"missing app-icon master: {master}")
    icon = Image.open(master).convert("RGBA")
    character(1024).save(BRAND / "logo-1024.png")
    character(512).save(BRAND / "logo-512.png")
    write_icns(icon)
    print("wrote docs/assets/brand/{logo-1024,logo-512}.png")
    if shutil.which("iconutil") is None:
        print("iconutil missing: AppIcon.icns not built")


if __name__ == "__main__":
    main()
