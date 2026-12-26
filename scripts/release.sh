#!/bin/sh
# Builds a release: build/Redframe-VERSION.zip, signed with your signing certificate.
#
#   ./scripts/release.sh            build the zip and print the command that publishes it
#   ./scripts/release.sh --publish  also create the GitHub release (needs the gh tool)
#
# Before a release, raise `version` in package.blood and commit. Every release must be signed
# with the same certificate (see scripts/make-dev-cert.sh): macOS then keeps people's
# permissions when they update. Back that certificate up; a new one resets them.
set -eu

cd "$(dirname "$0")/.."

publish=0
[ "${1:-}" = "--publish" ] && publish=1

if [ -n "$(git status --porcelain)" ]; then
    echo "Commit your changes first: a release is built from a clean tree." >&2
    exit 1
fi

./scripts/bundle.sh
app="build/Redframe.app"
if codesign -dv "$app" 2>&1 | grep -q "Signature=adhoc"; then
    echo "The app is signed ad hoc. Run scripts/make-dev-cert.sh once, then try again." >&2
    exit 1
fi

version=$(sed -n 's/^ *version: "\(.*\)"/\1/p' package.blood | head -1)
tag="v$version"
zip="build/Redframe-$version.zip"
rm -f "$zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
sum=$(shasum -a 256 "$zip" | cut -d' ' -f1)
echo "Wrote $zip"
echo "SHA-256 $sum"

# What is new: notes/VERSION.md (a list of "- " lines), if there is one. It goes in the update
# window and on the release page.
news=""
[ -f "notes/$version.md" ] && news=$(cat "notes/$version.md")

notes="${news:+$news

}Download Redframe-$version.zip, unzip it and move Redframe to Applications. See the README for the first launch. If you already have Redframe 0.1.3 or later, it updates itself.

SHA-256: \`$sum\`"

# The Sparkle feed: one item, this release, signed with the key in the Keychain.
sparkle=$(./scripts/sparkle.sh)
sig=$("$sparkle/bin/sign_update" --account redframe "$zip")
build_number=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app/Contents/Info.plist")
min_os=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$app/Contents/Info.plist")
pub_date=$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")
html=$(printf '%s\n' "$news" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' | sed -n 's/^- \(.*\)/<li>\1<\/li>/p')
description=""
[ -n "$html" ] && description="      <description><![CDATA[<ul>$html</ul>]]></description>"
appcast="build/appcast.xml"
cat > "$appcast" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Redframe</title>
    <item>
      <title>Redframe $version</title>
      <pubDate>$pub_date</pubDate>
      <sparkle:version>$build_number</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$min_os</sparkle:minimumSystemVersion>
$description
      <enclosure url="https://github.com/daniel-black/redframe/releases/download/$tag/Redframe-$version.zip" type="application/octet-stream" $sig />
    </item>
  </channel>
</rss>
XML
echo "Wrote $appcast"

if [ "$publish" = 1 ]; then
    if git rev-parse "$tag" >/dev/null 2>&1; then
        echo "The tag $tag already exists. Raise the version in package.blood." >&2
        exit 1
    fi
    git tag "$tag"
    git push origin "$tag"
    gh release create "$tag" "$zip" "$appcast" --title "Redframe $version" --notes "$notes"
else
    echo
    echo "To publish it:"
    echo "  ./scripts/release.sh --publish"
fi
