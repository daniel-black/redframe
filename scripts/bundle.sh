#!/bin/sh
# Builds Bloodshot and wraps it in build/Bloodshot.app.
#
# Signing: if a code-signing identity named "Bloodshot Dev" exists (see scripts/make-dev-cert.sh),
# the app is signed with it, so macOS keeps the Screen Recording permission across rebuilds.
# Otherwise the app gets an ad-hoc signature, and macOS asks for permission again after each
# rebuild.
set -eu

cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"

blood build -o build/bloodshot

# The build number counts commits, so each build of a new commit is newer to macOS.
build_number=$(git rev-list --count HEAD 2>/dev/null || echo 1)

app="build/Bloodshot.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp build/bloodshot "$app/Contents/MacOS/bloodshot"
cp assets/Bloodshot.icns "$app/Contents/Resources/Bloodshot.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Bloodshot</string>
    <key>CFBundleDisplayName</key>
    <string>Bloodshot</string>
    <key>CFBundleIdentifier</key>
    <string>local.bloodshot.app</string>
    <key>CFBundleVersion</key>
    <string>$build_number</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHumanReadableCopyright</key>
    <string>Bloodshot</string>
    <key>CFBundleIconFile</key>
    <string>Bloodshot</string>
    <key>CFBundleExecutable</key>
    <string>bloodshot</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Bloodshot records your microphone with the screen when you turn the microphone on.</string>
    <key>NSCameraUsageDescription</key>
    <string>Bloodshot shows your camera on your recordings when you turn it on.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Bloodshot records your screen and takes screenshots of the displays, windows and areas you choose.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Bloodshot turns what you say in a recording into captions. Your audio stays on this Mac.</string>
</dict>
</plist>
PLIST

if security find-identity -v -p codesigning | grep -q '"Bloodshot Dev"'; then
    codesign --force --sign "Bloodshot Dev" "$app"
    echo "Signed with \"Bloodshot Dev\""
else
    codesign --force --sign - "$app" >/dev/null 2>&1 || echo "note: codesign failed; the app still runs from Terminal"
    echo "Signed ad hoc (Screen Recording permission resets on each rebuild; see scripts/make-dev-cert.sh)"
fi

echo "Built $app"
