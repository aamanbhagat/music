#!/usr/bin/env python3
"""Render the Cadence app icon: the bar mark on a teal-to-indigo gradient.

Writes every size the asset catalog lists. Requires Pillow.
    python3 scripts/make-icon.py
"""
import math
from pathlib import Path

from PIL import Image, ImageDraw

OUT = Path(__file__).resolve().parent.parent / "apple/App/Assets.xcassets/AppIcon.appiconset"
TEAL = (18, 184, 176)
INDIGO = (84, 77, 219)
SIZES = [1024, 512, 256, 128, 64, 32, 16]


def render(size: int) -> Image.Image:
    # Draw at a multiple of the target size, then scale down for smooth edges.
    s = size * (2 if size >= 512 else 4)

    # Diagonal gradient, top-left teal to bottom-right indigo. Built small
    # and scaled up: a gradient loses nothing that way and it is far faster.
    small = Image.new("RGB", (64, 64))
    px = small.load()
    for y in range(64):
        for x in range(64):
            t = (x + y) / 126
            px[x, y] = tuple(round(a + (b - a) * t) for a, b in zip(TEAL, INDIGO))
    gradient = small.resize((s, s), Image.BICUBIC)

    # The mark: five rounded bars whose heights follow half a sine wave.
    mark = Image.new("L", (s, s), 0)
    draw = ImageDraw.Draw(mark)
    bars = 5
    left, right = s * 0.22, s * 0.78
    slot = (right - left) / bars
    width = slot * 0.52
    for i in range(bars):
        t = (i + 0.5) / bars
        height = s * 0.50 * (0.32 + 0.68 * math.sin(t * math.pi))
        x0 = left + slot * i + (slot - width) / 2
        y0 = s / 2 - height / 2
        draw.rounded_rectangle([x0, y0, x0 + width, y0 + height], radius=width / 2, fill=255)

    white = Image.new("RGB", (s, s), (255, 255, 255))
    return Image.composite(white, gradient, mark).resize((size, size), Image.LANCZOS)


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    for size in SIZES:
        render(size).save(OUT / f"icon-{size}.png", optimize=True)
        print(f"wrote icon-{size}.png")


if __name__ == "__main__":
    main()
