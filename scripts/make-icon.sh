#!/bin/sh
# Regenerates assets/Redframe.icns from scripts/make-icon.m. Run it after changing the icon design.
# scripts/bundle.sh copies the .icns into the app; it does not need this script.
set -eu

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

clang -fobjc-arc -O1 -o "$tmp/make-icon" scripts/make-icon.m -framework AppKit
"$tmp/make-icon" "$tmp/Redframe.iconset"
mkdir -p assets
iconutil -c icns "$tmp/Redframe.iconset" -o assets/Redframe.icns
echo "Wrote assets/Redframe.icns"
