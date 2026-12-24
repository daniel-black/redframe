#!/bin/sh
# Regenerates assets/Bloodshot.icns from scripts/make-icon.m. Run it after changing the icon design.
# scripts/bundle.sh copies the .icns into the app; it does not need this script.
set -eu

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

clang -fobjc-arc -O1 -o "$tmp/make-icon" scripts/make-icon.m -framework AppKit
"$tmp/make-icon" "$tmp/Bloodshot.iconset"
mkdir -p assets
iconutil -c icns "$tmp/Bloodshot.iconset" -o assets/Bloodshot.icns
echo "Wrote assets/Bloodshot.icns"
