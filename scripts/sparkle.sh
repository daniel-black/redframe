#!/bin/sh
# Downloads Sparkle (the update framework, https://sparkle-project.org) once, checks it, and
# prints the folder it is in. bundle.sh puts Sparkle.framework in the app; release.sh uses its
# sign_update tool.
set -eu

VERSION="2.11.1"
SHA256="d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98"
URL="https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz"

dir="${XDG_CACHE_HOME:-$HOME/.cache}/redframe/sparkle-$VERSION"
if [ ! -d "$dir/Sparkle.framework" ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL "$URL" -o "$tmp/sparkle.tar.xz"
    sum=$(shasum -a 256 "$tmp/sparkle.tar.xz" | cut -d' ' -f1)
    if [ "$sum" != "$SHA256" ]; then
        echo "Sparkle download has the wrong checksum ($sum)" >&2
        exit 1
    fi
    mkdir -p "$tmp/x"
    tar -xJf "$tmp/sparkle.tar.xz" -C "$tmp/x"
    rm -rf "$dir"
    mkdir -p "$(dirname "$dir")"
    mv "$tmp/x" "$dir"
fi
echo "$dir"
