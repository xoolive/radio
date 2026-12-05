#!/usr/bin/env -S uv run -q --with pillow --with numpy python
"""Resources/AppIcon.icns from desperado's logo: the art on a rounded square
at the size of macOS icons (no grey plate behind it).

    scripts/make-icon.py   # needs ../desperado/logo.png
"""
import subprocess, tempfile, pathlib
ROOT = pathlib.Path(__file__).resolve().parent.parent
from PIL import Image, ImageDraw, ImageFilter
import numpy as np
src = np.array(Image.open(str(ROOT.parent / 'desperado/logo.png')).convert('RGB')).astype(float)
h = src.shape[0]; c = h / 2
yy, xx = np.mgrid[0:h, 0:h]
inside = np.hypot(xx - c, yy - c) < 0.86 * c        # the disc, not its white ring
white = np.clip((src.mean(axis=2) - 90) / (230 - 90), 0, 1) * inside
ys, xs = np.nonzero(white > 0.5)
box = (xs.min(), ys.min(), xs.max() + 1, ys.max() + 1)
art = Image.fromarray((white * 255).astype(np.uint8)).crop(box)

S = 1024
# Apple's grid: an 824 pt rounded square centred in 1024, corner ~185.
shape = Image.new('L', (S * 4, S * 4), 0)
ImageDraw.Draw(shape).rounded_rectangle((100 * 4, 100 * 4, 924 * 4, 924 * 4), radius=185 * 4, fill=255)
shape = shape.resize((S, S), Image.LANCZOS)
icon = Image.new('RGBA', (S, S), (0, 0, 0, 0))
icon.paste(Image.new('RGBA', (S, S), (88, 27, 33, 255)), (0, 0), shape)

# The art at about 74 % of the square's width, centred (optically a bit up).
width = int(824 * 0.74)
height = int(art.height * width / art.width)
art = art.resize((width, height), Image.LANCZOS)
x, y = (S - width) // 2, (S - height) // 2 - 8
icon.paste(Image.new('RGBA', art.size, (255, 255, 255, 255)), (x, y), art)
ICON = icon

with tempfile.TemporaryDirectory() as work:
    iconset = pathlib.Path(work) / "AppIcon.iconset"
    iconset.mkdir()
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            name = f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
            ICON.resize((size * scale, size * scale), Image.LANCZOS).save(iconset / name)
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", ROOT / "Resources/AppIcon.icns"], check=True)
