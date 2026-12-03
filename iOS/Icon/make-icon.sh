#!/bin/bash
set -euo pipefail
# Regenerates the iPhone app icons in Lekon/Assets.xcassets from AppIcon.svg and AppIcon-dark.svg.
# The PNGs are committed, so builds do not need resvg or ImageMagick; run this only after changing an SVG.
cd "$(dirname "$0")"
command -v resvg >/dev/null || { printf 'resvg is not installed. Install it with: brew install resvg\n' >&2; exit 1; }
OUT="../Lekon/Assets.xcassets/AppIcon.appiconset"
resvg --width 1024 --height 1024 AppIcon.svg "$OUT/AppIcon.png"
resvg --width 1024 --height 1024 AppIcon-dark.svg "$OUT/AppIcon-dark.png"
for png in "$OUT"/AppIcon*.png; do magick "$png" -background "#FBF6EA" -alpha remove -alpha off "$png"; done  # App Store icons must be opaque
printf 'Wrote %s\n' "$OUT"
