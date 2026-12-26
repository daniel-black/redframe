#!/bin/sh
# Builds Redframe and wraps it in build/Redframe.app.
#
# Signing: if a code-signing identity named "Redframe Dev" exists (see scripts/make-dev-cert.sh),
# the app is signed with it, so macOS keeps the Screen Recording permission across rebuilds.
# Otherwise the app gets an ad-hoc signature, and macOS asks for permission again after each
# rebuild.
set -eu

cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"

blood build -o build/redframe

# The build number counts commits, so each build of a new commit is newer to macOS.
build_number=$(git rev-list --count HEAD 2>/dev/null || echo 1)

app="build/Redframe.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp build/redframe "$app/Contents/MacOS/redframe"
cp assets/Redframe.icns "$app/Contents/Resources/Redframe.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Redframe</string>
    <key>CFBundleDisplayName</key>
    <string>Redframe</string>
    <key>CFBundleIdentifier</key>
    <string>local.bloodshot.app</string>
    <key>CFBundleVersion</key>
    <string>$build_number</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHumanReadableCopyright</key>
    <string>Redframe</string>
    <key>CFBundleIconFile</key>
    <string>Redframe</string>
    <key>CFBundleExecutable</key>
    <string>redframe</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Redframe records your microphone with the screen when you turn the microphone on.</string>
    <key>NSCameraUsageDescription</key>
    <string>Redframe shows your camera on your recordings when you turn it on.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Redframe records your screen and takes screenshots of the displays, windows and areas you choose.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Redframe turns what you say in a recording into captions. Your audio stays on this Mac.</string>
</dict>
</plist>
PLIST

# The app was called Bloodshot before: its bundle id and its certificate keep that name, so the
# permissions macOS gave it carry over.
ident=""
for n in "Redframe Dev" "Bloodshot Dev"; do
    if security find-identity -v -p codesigning | grep -q "\"$n\""; then ident="$n"; break; fi
done
if [ -n "$ident" ]; then
    codesign --force --sign "$ident" "$app"
    echo "Signed with \"$ident\""
else
    codesign --force --sign - "$app" >/dev/null 2>&1 || echo "note: codesign failed; the app still runs from Terminal"
    echo "Signed ad hoc (Screen Recording permission resets on each rebuild; see scripts/make-dev-cert.sh)"
fi

echo "Built $app"
