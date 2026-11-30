#!/bin/bash
set -euo pipefail
# Regenerates Resources/AppIcon.icns from Resources/AppIcon.svg. The .icns is committed,
# so builds do not need resvg; run this only after changing the SVG.
# ImageMagick renders this SVG black, so resvg is required.
cd "$(dirname "$0")/.."
SOURCE="Resources/AppIcon.svg"
OUTPUT="Resources/AppIcon.icns"
command -v resvg >/dev/null || { printf 'resvg is not installed. Install it with: brew install resvg\n' >&2; exit 1; }
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
ICONSET="$WORK_DIR/AppIcon.iconset"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
    resvg --width "$size" --height "$size" "$SOURCE" "$ICONSET/icon_${size}x${size}.png"
    resvg --width "$((size * 2))" --height "$((size * 2))" "$SOURCE" "$ICONSET/icon_${size}x${size}@2x.png"
done
iconutil --convert icns --output "$OUTPUT" "$ICONSET"
printf 'Wrote %s\n' "$OUTPUT"
