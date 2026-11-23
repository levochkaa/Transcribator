#!/usr/bin/env python3
"""Builds Resources/AppIcon.icon (Icon Composer format) from Resources/AppIcon-source.png.

The source is a 1024x1024 full-bleed icon: a blue background with a white-to-cyan waveform.
The script cuts the waveform out by its green channel (the background has almost none) and
writes it as a glass layer over a blue fill, so macOS 26 and iOS 26 render it with Liquid Glass
and derive the dark and tinted variants. Older systems get a flat icon that actool renders from
the same file.

Run after changing the source: python3 scripts/make-icons.py (needs Pillow).
"""
import json
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Resources/AppIcon-source.png"
ICON = ROOT / "Resources/AppIcon.icon"
FOREGROUND = "waveform.png"

# Background pixels have G up to ~60 (the glow around the waveform), the waveform 240+.
G_BACKGROUND = 45
G_FOREGROUND = 235
BACKGROUND = (0, 20, 250)


def foreground(source: Image.Image) -> Image.Image:
    out = Image.new("RGBA", source.size)
    src = source.load()
    dst = out.load()
    span = G_FOREGROUND - G_BACKGROUND
    for y in range(source.height):
        for x in range(source.width):
            r, g, b = src[x, y]
            a = min(max((g - G_BACKGROUND) / span, 0.0), 1.0)
            if a == 0:
                continue
            # Unblend from the background so anti-aliased edges keep the stroke color.
            color = tuple(
                round(min(max((c - (1 - a) * bg) / a, 0), 255)) for c, bg in zip((r, g, b), BACKGROUND)
            )
            dst[x, y] = (*color, round(a * 255))
    return out


ICON_JSON = {
    "fill-specializations": [
        {"value": {"automatic-gradient": "srgb:0.00000,0.08000,0.98000,1.00000"}},
        {"appearance": "dark", "value": "automatic"},
    ],
    "groups": [
        {
            "layers": [{"glass": True, "image-name": FOREGROUND, "name": "waveform"}],
            "shadow": {"kind": "neutral", "opacity": 0.5},
            "specular": True,
            "translucency": {"enabled": True, "value": 0.1},
        }
    ],
    "supported-platforms": {"squares": "shared"},
}


def main() -> None:
    source = Image.open(SOURCE).convert("RGB")
    assert source.size == (1024, 1024), f"{SOURCE} must be 1024x1024"
    (ICON / "Assets").mkdir(parents=True, exist_ok=True)
    foreground(source).save(ICON / "Assets" / FOREGROUND)
    (ICON / "icon.json").write_text(json.dumps(ICON_JSON, indent=2) + "\n")
    print(f"Wrote {ICON.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
