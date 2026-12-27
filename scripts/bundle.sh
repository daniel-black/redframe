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

# The old app goes first: Blood refuses the symbolic links in its Sparkle.framework.
rm -rf build/Redframe.app
blood build -o build/redframe

# The version comes from package.blood.
version=$(sed -n 's/^ *version: "\(.*\)"/\1/p' package.blood | head -1)
[ -n "$version" ] || { echo "No version in package.blood" >&2; exit 1; }

# The build number counts commits, so each build of a new commit is newer to macOS.
build_number=$(git rev-list --count HEAD 2>/dev/null || echo 1)

# Sparkle: the update feed (a file on the latest GitHub release) and the public half of the key
# that signs updates. The private half is in the release maker's Keychain (account "redframe").
FEED_URL="https://github.com/daniel-black/redframe/releases/latest/download/appcast.xml"
SPARKLE_PUBLIC_KEY="/77P45XLqh9a370RNMbvR2g4CVYiZuXy37NtRWM43Yk="

app="build/Redframe.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp build/redframe "$app/Contents/MacOS/redframe"
# The command-line tool: the same program at another path. macOS's screen capture hangs when two
# processes of one executable file capture at once, so the CLI never runs as the open app's file.
mkdir -p "$app/Contents/Helpers"
cp build/redframe "$app/Contents/Helpers/redframe"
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
    <string>io.github.daniel-black.redframe</string>
    <key>CFBundleVersion</key>
    <string>$build_number</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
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

# The first signing identity found: "Redframe Dev", or "Bloodshot Dev" (the app's old name).
# Releases must always use the same one, so macOS keeps the permissions across updates.
ident=""
for n in "Redframe Dev" "Bloodshot Dev"; do
    if security find-identity -v -p codesigning | grep -q "\"$n\""; then ident="$n"; break; fi
done
if [ -n "$ident" ]; then
    # Sparkle (in-app updates) comes with signed builds only: an update must be signed with the
    # same certificate as the app it replaces. Ad hoc builds keep the plain update check.
    sparkle=$(./scripts/sparkle.sh)
    mkdir -p "$app/Contents/Frameworks"
    ditto "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
    fw="$app/Contents/Frameworks/Sparkle.framework"
    # The XPC services are for sandboxed apps; Redframe is not sandboxed.
    rm -rf "$fw/Versions/B/XPCServices" "$fw/XPCServices"
    plist="$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" "$plist"
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$plist"
    # Redframe's own Settings switch decides about checks, so Sparkle does not ask.
    /usr/libexec/PlistBuddy -c "Add :SUEnableAutomaticChecks bool true" "$plist"
    codesign --force --sign "$ident" "$fw/Versions/B/Autoupdate"
    codesign --force --sign "$ident" "$fw/Versions/B/Updater.app"
    codesign --force --sign "$ident" "$fw"
    codesign --force --sign "$ident" "$app/Contents/Helpers/redframe"
    codesign --force --sign "$ident" "$app"
    echo "Signed with \"$ident\" (with Sparkle updates)"
else
    codesign --force --sign - "$app/Contents/Helpers/redframe" >/dev/null 2>&1 || true
    codesign --force --sign - "$app" >/dev/null 2>&1 || echo "note: codesign failed; the app still runs from Terminal"
    echo "Signed ad hoc (Screen Recording permission resets on each rebuild; see scripts/make-dev-cert.sh)"
fi

echo "Built $app ($version)"
