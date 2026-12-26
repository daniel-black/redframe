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

notes="Download Redframe-$version.zip, unzip it and move Redframe to Applications. See the README for the first launch.

SHA-256: \`$sum\`"

if [ "$publish" = 1 ]; then
    if git rev-parse "$tag" >/dev/null 2>&1; then
        echo "The tag $tag already exists. Raise the version in package.blood." >&2
        exit 1
    fi
    git tag "$tag"
    git push origin "$tag"
    gh release create "$tag" "$zip" --title "Redframe $version" --notes "$notes"
else
    echo
    echo "To publish it:"
    echo "  ./scripts/release.sh --publish"
fi
