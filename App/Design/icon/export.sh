#!/bin/bash
# Exports the app icon's three SVGs (light, dark, tinted) to 1024x1024 PNGs in the asset catalog.
# Runs on the Mac (rsvg-convert and magick from Homebrew). The SVGs are the source: change them, then
# run this and commit both.
set -euo pipefail
export PATH="/opt/homebrew/bin:$PATH"
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../../Trike/Assets.xcassets/AppIcon.appiconset"

rsvg-convert -w 1024 -h 1024 "$here/icon.svg" -o "$out/icon-1024.png"
rsvg-convert -w 1024 -h 1024 "$here/icon-dark.svg" -o "$out/icon-1024-dark.png"
rsvg-convert -w 1024 -h 1024 "$here/icon-tinted.svg" -o "$out/icon-1024-tinted.png"
# The light icon must have no alpha channel (App Store requirement). No date or time chunks, so
# an unchanged icon exports to the same file.
magick "$out/icon-1024.png" -alpha off -define png:exclude-chunks=date,time "$out/icon-1024.png"
echo "exported to $out"
