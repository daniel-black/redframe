#!/bin/sh
# Builds Reel and wraps it in build/Reel.app.
#
# Signing: if a code-signing identity named "Reel Dev" exists (see scripts/make-dev-cert.sh),
# the app is signed with it, so macOS keeps the Screen Recording permission across rebuilds.
# Otherwise the app gets an ad-hoc signature, and macOS asks for permission again after each
# rebuild.
set -eu

cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"

blood build -o build/reel

# The build number counts commits, so each build of a new commit is newer to macOS.
build_number=$(git rev-list --count HEAD 2>/dev/null || echo 1)

app="build/Reel.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp build/reel "$app/Contents/MacOS/reel"
cp assets/Reel.icns "$app/Contents/Resources/Reel.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Reel</string>
    <key>CFBundleDisplayName</key>
    <string>Reel</string>
    <key>CFBundleIdentifier</key>
    <string>local.reel.recorder</string>
    <key>CFBundleVersion</key>
    <string>$build_number</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHumanReadableCopyright</key>
    <string>Reel</string>
    <key>CFBundleIconFile</key>
    <string>Reel</string>
    <key>CFBundleExecutable</key>
    <string>reel</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Reel records your microphone with the screen when you turn the microphone on.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Reel records your screen and takes screenshots of the displays, windows and areas you choose.</string>
</dict>
</plist>
PLIST

if security find-identity -v -p codesigning | grep -q '"Reel Dev"'; then
    codesign --force --sign "Reel Dev" "$app"
    echo "Signed with \"Reel Dev\""
else
    codesign --force --sign - "$app" >/dev/null 2>&1 || echo "note: codesign failed; the app still runs from Terminal"
    echo "Signed ad hoc (Screen Recording permission resets on each rebuild; see scripts/make-dev-cert.sh)"
fi

echo "Built $app"
