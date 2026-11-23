#!/usr/bin/env python3
"""Build ProtectPop.icns from the (git-ignored) security-cameras.svg source.

The SVG is just an embedded PNG of a black camera glyph on white.  We turn the
glyph's darkness into an alpha mask and place it on a macOS-style app icon
background, then let iconutil produce every required size.

Usage: python3 Assets/make_icon.py [path/to/security-cameras.svg]
Requires Pillow and the Xcode command line tools (iconutil).
"""
import base64
import re
import subprocess
import sys
import tempfile
from collections import deque
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
SVG = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "security-cameras.svg"
OUT = ROOT / "Assets" / "ProtectPop.icns"

SIZES = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
         (256, 1), (256, 2), (512, 1), (512, 2)]
BASE = 1024  # render master at the largest size, downsample for the rest


def glyph_mask():
    svg = SVG.read_text()
    b64 = re.search(r"base64,\s*([A-Za-z0-9+/=\s]+)", svg).group(1)
    raw = base64.b64decode(re.sub(r"\s", "", b64))
    with tempfile.NamedTemporaryFile(suffix=".png") as tmp:
        tmp.write(raw)
        tmp.flush()
        src = Image.open(tmp.name).convert("L")
    # Black glyph on white -> opaque glyph, transparent background.
    mask = src.point(lambda p: 255 - p)
    # The Pixelmator export has faint guide lines at the edges; keep only the
    # largest connected component (the camera itself).
    w, h = mask.size
    core = bytearray(1 if p >= 110 else 0 for p in mask.tobytes())
    seen = bytearray(w * h)
    best = (0, None)
    for start in range(w * h):
        if not core[start] or seen[start]:
            continue
        q = deque([start])
        seen[start] = 1
        count = 0
        minx, miny, maxx, maxy = w, h, 0, 0
        while q:
            j = q.popleft()
            count += 1
            y, x = divmod(j, w)
            minx, maxx = min(minx, x), max(maxx, x)
            miny, maxy = min(miny, y), max(maxy, y)
            for k in (j - 1, j + 1, j - w, j + w):
                if 0 <= k < w * h and core[k] and not seen[k] and abs(k % w - x) <= 1:
                    seen[k] = 1
                    q.append(k)
        if count > best[0]:
            best = (count, (max(0, minx - 2), max(0, miny - 2),
                            min(w, maxx + 3), min(h, maxy + 3)))
    mask = mask.crop(best[1]).point(lambda p: p if p >= 40 else 0)
    return mask


def render(n, mask):
    # Vertical gradient, dark slate blue -> near-black navy.
    top, bottom = (44, 62, 92), (12, 19, 34)
    strip = Image.new("RGB", (1, n))
    for y in range(n):
        t = y / (n - 1)
        strip.putpixel((0, y), tuple(round(a + (b - a) * t) for a, b in zip(top, bottom)))
    img = strip.resize((n, n)).convert("RGBA")

    # Soft cool glow behind the glyph.
    glow = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    r = int(n * 0.40)
    cx, cy = n // 2, int(n * 0.47)
    gd.ellipse((cx - r, cy - r, cx + r, cy + r), fill=(90, 160, 235, 105))
    glow = glow.filter(ImageFilter.GaussianBlur(n * 0.13))
    img = Image.alpha_composite(img, glow)

    # Scale glyph to ~58% width, optically centred a touch above the middle.
    gw = int(n * 0.58)
    gh = round(mask.height * gw / mask.width)
    glyph = mask.resize((gw, gh), Image.LANCZOS)
    x = (n - gw) // 2
    y = int(n * 0.50 - gh * 0.52)

    # Drop shadow under the glyph.
    shadow = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    shadow.paste((0, 0, 0, 120), (x, y + max(2, n // 80)), glyph)
    shadow = shadow.filter(ImageFilter.GaussianBlur(n * 0.012))
    img = Image.alpha_composite(img, shadow)

    white = Image.new("RGBA", (n, n), (255, 255, 255, 0))
    white.paste((255, 255, 255, 255), (x, y), glyph)
    return Image.alpha_composite(img, white)


def main():
    mask = glyph_mask()
    with tempfile.TemporaryDirectory() as td:
        iconset = Path(td) / "ProtectPop.iconset"
        iconset.mkdir()
        for size, scale in SIZES:
            px = size * scale
            name = f"icon_{size}x{size}" + (f"@{scale}x" if scale > 1 else "") + ".png"
            render(px, mask).save(iconset / name)
        if OUT.exists():
            OUT.unlink()
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(OUT)], check=True)
    print(f"Wrote {OUT} ({OUT.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
