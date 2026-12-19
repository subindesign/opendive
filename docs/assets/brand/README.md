# OpenDive artwork

| File | Use |
| --- | --- |
| [Light banner](banner-1280x640.png) and [dark banner](banner-dark-1280x640.png) | 1280 × 640 artwork for the [project README](../../../README.md). The browser selects a version based on the colour scheme. |
| [App icon](icon-1024.png) | 1024 × 1024 master for the macOS Dock icon. |
| [Large](logo-1024.png) and [small](logo-512.png) transparent logos | Dive character artwork used alongside the SwiftUI [character](../../../app/Sources/OpenDive/DiveCharacter.swift). |

Run `.venv/bin/python scripts/make_brand_assets.py` on macOS to regenerate the transparent logos and `AppIcon.icns`. The banners are independent files. Replace them as a pair and update the image alt text if the message changes.
