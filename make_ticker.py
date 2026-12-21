#!/usr/bin/env python3
"""Render the ticker headline to a transparent PNG strip.

FFmpeg's drawtext cannot shape Bengali conjuncts and vowel signs, so the
headline is rendered here with Pillow/libraqm (proper complex-text
layout) and scrolled by FFmpeg as an image overlay instead.

Usage: make_ticker.py TEXTFILE FONT FONTSIZE HEIGHT OUTFILE
Prints the strip width in pixels.
"""

import sys

from PIL import Image, ImageDraw, ImageFont, features

GAP = 160  # blank pixels after the text before it repeats


def main() -> int:
    if not features.check("raqm"):
        print("libraqm unavailable, cannot shape text", file=sys.stderr)
        return 2
    text_file, font_file, font_size, height, out_file = sys.argv[1:6]
    with open(text_file, encoding="utf-8") as fh:
        text = fh.read().strip()
    if not text:
        return 1

    font = ImageFont.truetype(font_file, int(font_size))
    height = int(height)
    probe = ImageDraw.Draw(Image.new("RGBA", (1, 1)))
    left, top, right, bottom = probe.textbbox(
        (0, 0), text, font=font, language="bn"
    )

    width = (right - left) + GAP
    strip = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    draw = ImageDraw.Draw(strip)
    y = (height - (bottom - top)) // 2 - top
    draw.text((-left, y), text, font=font, fill="white", language="bn")
    strip.save(out_file)
    print(width)
    return 0


if __name__ == "__main__":
    sys.exit(main())
