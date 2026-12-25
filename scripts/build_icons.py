#!/usr/bin/env python3
"""
Generate production platform icons from Resources/icon_master_1024.png:
  1) macOS  -> Resources/AppIcon.icns (Apple HIG 824/1024 superellipse squircle + rim + shadow)
  2) Windows -> windows/app.ico (multi-res 16..256 ICO for Win32 PE32+ resource)
  3) Android -> android/res/mipmap-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}/ic_launcher{,_fg,_bg}.png
  4) Web UI -> Resources/ui/icon.png (128x128 favicon & sidebar badge)
Also generates a contact-sheet preview in scratch/icon_preview.png for visual QA at 1024/128/64/32 px.
"""

import math
import os
import shutil
import subprocess
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
MASTER = ROOT / "Resources" / "icon_master_1024.png"
MAC_ICNS = ROOT / "Resources" / "AppIcon.icns"
WIN_ICO = ROOT / "windows" / "app.ico"
UI_ICON = ROOT / "Resources" / "ui" / "icon.png"
ANDROID_RES = ROOT / "android" / "res"


def superellipse_mask(size: int, margin: int, exponent: float = 4.6) -> Image.Image:
    """High-precision supersampled Apple-style continuous squircle mask."""
    ss = 2
    w = size * ss
    m = margin * ss
    inner = w - 2 * m
    half = inner / 2.0
    cx = w / 2.0
    cy = w / 2.0

    mask = Image.new("L", (w, w), 0)
    px = mask.load()
    inv_half = 1.0 / half
    for y in range(m, w - m):
        dy = abs(y + 0.5 - cy) * inv_half
        dy_e = dy ** exponent
        if dy_e >= 1.0:
            continue
        max_dx = (1.0 - dy_e) ** (1.0 / exponent)
        x0 = max(m, int(math.floor(cx - max_dx * half)))
        x1 = min(w - m, int(math.ceil(cx + max_dx * half)))
        for x in range(x0, x1):
            dx = abs(x + 0.5 - cx) * inv_half
            val = dx ** exponent + dy_e
            if val <= 1.0:
                px[x, y] = 255
            elif val < 1.02:
                # Smooth anti-aliased edge
                alpha = max(0, min(255, int(255 * (1.02 - val) / 0.02)))
                px[x, y] = alpha
    return mask.resize((size, size), Image.Resampling.LANCZOS)


def make_squircle_icon(master: Image.Image, size: int = 1024, margin: int = 100, with_shadow: bool = True) -> Image.Image:
    """Apply continuous squircle mask, subtle specular rim, and macOS dock drop shadow."""
    inner = size - 2 * margin
    art = master.convert("RGBA").resize((inner, inner), Image.Resampling.LANCZOS)

    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    mask_full = superellipse_mask(size, margin)

    # Subtle shadow underneath squircle for native macOS Dock depth
    if with_shadow:
        shadow_alpha = mask_full.point(lambda a: int(a * 0.36))
        shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        shadow.paste((0, 0, 0, 255), (0, 0), shadow_alpha)
        shadow = shadow.filter(ImageFilter.GaussianBlur(radius=max(2, int(size * 0.022))))
        canvas.alpha_composite(shadow, dest=(0, max(1, int(size * 0.013))))

    # Masked artwork
    body = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    body.paste(art, (margin, margin))
    clipped = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    clipped.paste(body, (0, 0), mask_full)

    # Subtle 1.5px inner rim bevel (top catchlight fading toward bottom)
    inner_mask = superellipse_mask(size, margin + max(1, int(size * 0.0025)))
    rim_alpha = Image.new("L", (size, size), 0)
    m_px = mask_full.load()
    i_px = inner_mask.load()
    r_px = rim_alpha.load()
    for y in range(size):
        t = y / max(1, size - 1)
        weight = max(0.05, 0.24 * (1.0 - t) + 0.04 * t)
        for x in range(size):
            diff = m_px[x, y] - i_px[x, y]
            if diff > 0:
                r_px[x, y] = min(255, int(diff * weight))
    rim = Image.new("RGBA", (size, size), (255, 255, 255, 0))
    rim.putalpha(rim_alpha)
    clipped.alpha_composite(rim)

    canvas.alpha_composite(clipped)
    return canvas


def build_macos_icns(mac_1024: Image.Image):
    iconset = ROOT / ".build_master_icon.iconset"
    if iconset.exists():
        shutil.rmtree(iconset)
    iconset.mkdir(parents=True)

    specs = [
        (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
        (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
        (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
        (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
        (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
    ]
    for px, name in specs:
        resized = mac_1024.resize((px, px), Image.Resampling.LANCZOS)
        resized.save(iconset / name, "PNG")

    subprocess.check_call(["iconutil", "-c", "icns", str(iconset), "-o", str(MAC_ICNS)])
    shutil.rmtree(iconset)
    print(f"[macOS]   {MAC_ICNS} ({MAC_ICNS.stat().st_size:,} B)")


def build_windows_ico(master: Image.Image):
    # Windows icons look crispest with tighter 4% margin and no fuzzy drop-shadow clipping at 16px/32px
    win_512 = make_squircle_icon(master, size=512, margin=20, with_shadow=False)
    sizes = [(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)]
    WIN_ICO.parent.mkdir(parents=True, exist_ok=True)
    win_512.save(WIN_ICO, format="ICO", sizes=sizes)
    print(f"[Windows] {WIN_ICO} ({WIN_ICO.stat().st_size:,} B, sizes={len(sizes)})")


def build_ui_icon(master: Image.Image):
    ui_128 = make_squircle_icon(master, size=128, margin=4, with_shadow=False)
    ui_128.save(UI_ICON, "PNG")
    print(f"[Web UI]  {UI_ICON} ({UI_ICON.stat().st_size:,} B)")


def build_android_icons(master: Image.Image):
    # Remove old vector drawable foreground/background XMLs so mipmap PNGs resolve cleanly
    for old_xml in [
        ANDROID_RES / "drawable" / "ic_launcher_fg.xml",
        ANDROID_RES / "drawable" / "ic_launcher_bg.xml",
    ]:
        if old_xml.exists():
            old_xml.unlink()

    # Sample corner background color from master so adaptive bg blends seamlessly with zero seam!
    m_rgb = master.convert("RGBA")
    bg_col = m_rgb.getpixel((12, 12))[:3] + (255,)

    # Adaptive icon XML pointing to mipmap PNGs
    anydpi = ANDROID_RES / "mipmap-anydpi-v26"
    anydpi.mkdir(parents=True, exist_ok=True)
    (anydpi / "ic_launcher.xml").write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@mipmap/ic_launcher_bg" />\n'
        '    <foreground android:drawable="@mipmap/ic_launcher_fg" />\n'
        '</adaptive-icon>\n',
        encoding="utf-8",
    )

    # Adaptive foreground: scale master artwork into ~76% of the 108dp canvas so nothing clips on circular masks
    densities = [
        ("mdpi", 108, 48),
        ("hdpi", 162, 72),
        ("xhdpi", 216, 96),
        ("xxhdpi", 324, 144),
        ("xxxhdpi", 432, 192),
    ]
    legacy_512 = make_squircle_icon(master, size=512, margin=24, with_shadow=False)

    for tag, ad_px, leg_px in densities:
        d = ANDROID_RES / f"mipmap-{tag}"
        d.mkdir(parents=True, exist_ok=True)

        bg = Image.new("RGBA", (ad_px, ad_px), bg_col)
        bg.save(d / "ic_launcher_bg.png", "PNG")

        fg = Image.new("RGBA", (ad_px, ad_px), (0, 0, 0, 0))
        inner = int(round(ad_px * 0.74))
        pad = (ad_px - inner) // 2
        scaled = m_rgb.resize((inner, inner), Image.Resampling.LANCZOS)
        # Soft feather edge on foreground tile so it blends invisibly into bg_col
        f_mask = Image.new("L", (inner, inner), 255)
        draw = ImageDraw.Draw(f_mask)
        border = max(2, int(inner * 0.04))
        draw.rectangle([0, 0, inner - 1, inner - 1], outline=0, width=border)
        f_mask = f_mask.filter(ImageFilter.GaussianBlur(radius=border))
        fg.paste(scaled, (pad, pad), f_mask)
        fg.save(d / "ic_launcher_fg.png", "PNG")

        legacy_512.resize((leg_px, leg_px), Image.Resampling.LANCZOS).save(d / "ic_launcher.png", "PNG")

    print(f"[Android] Generated adaptive + legacy mipmaps (mdpi..xxxhdpi) in {ANDROID_RES}")


def build_contact_sheet(master: Image.Image, mac_1024: Image.Image, out_path: Path):
    sheet = Image.new("RGBA", (780, 320), (24, 26, 30, 255))
    # Light & dark backing strips to test edge contrast at small sizes
    draw = ImageDraw.Draw(sheet)
    draw.rectangle([0, 0, 780, 160], fill=(242, 243, 246, 255))
    draw.rectangle([0, 160, 780, 320], fill=(22, 23, 25, 255))

    x_pos = 24
    for px in [128, 64, 48, 32]:
        im = mac_1024.resize((px, px), Image.Resampling.LANCZOS)
        sheet.alpha_composite(im, (x_pos, 16 + (128 - px) // 2))
        sheet.alpha_composite(im, (x_pos, 176 + (128 - px) // 2))
        x_pos += px + 24

    # Also show circular Android mask preview at 128px
    circ_sz = 128
    circ_mask = Image.new("L", (circ_sz * 2, circ_sz * 2), 0)
    ImageDraw.Draw(circ_mask).ellipse([0, 0, circ_sz * 2 - 1, circ_sz * 2 - 1], fill=255)
    circ_mask = circ_mask.resize((circ_sz, circ_sz), Image.Resampling.LANCZOS)
    scaled_full = master.convert("RGBA").resize((circ_sz, circ_sz), Image.Resampling.LANCZOS)
    circ_im = Image.new("RGBA", (circ_sz, circ_sz), (0, 0, 0, 0))
    circ_im.paste(scaled_full, (0, 0), circ_mask)
    sheet.alpha_composite(circ_im, (x_pos + 16, 16))
    sheet.alpha_composite(circ_im, (x_pos + 16, 176))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out_path, "PNG")
    print(f"[Preview] {out_path}")


def main():
    if not MASTER.exists():
        print(f"ERROR: Missing master icon {MASTER}", file=sys.stderr)
        sys.exit(1)
    master = Image.open(MASTER).convert("RGBA")
    mac_1024 = make_squircle_icon(master, size=1024, margin=100, with_shadow=True)
    build_macos_icns(mac_1024)
    build_windows_ico(master)
    build_ui_icon(master)
    build_android_icons(master)
    preview = ROOT / "build" / "icon_contact_sheet.png"
    build_contact_sheet(master, mac_1024, preview)


if __name__ == "__main__":
    main()
