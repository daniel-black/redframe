#!/bin/sh
# Regenerates assets/Reel.icns from scripts/make-icon.m. Run it after changing the icon design.
# scripts/bundle.sh copies the .icns into the app; it does not need this script.
set -eu

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

clang -fobjc-arc -O1 -o "$tmp/make-icon" scripts/make-icon.m -framework AppKit
"$tmp/make-icon" "$tmp/Reel.iconset"
mkdir -p assets
iconutil -c icns "$tmp/Reel.iconset" -o assets/Reel.icns
echo "Wrote assets/Reel.icns"
