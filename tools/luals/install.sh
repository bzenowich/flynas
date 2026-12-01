#!/bin/sh
# Install the pinned lua-language-server (LuaLS) and the pinned OpenResty
# LuaCATS definitions that bin/check type-checks against (docs/drive.md §7).
#
#   tools/luals/install.sh          install into tools/luals/ (gitignored)
#
# Everything lands under tools/luals/; nothing is installed system-wide.
# Bumping a version is a commit here: change the pin AND its sha256, then
# run bin/check and fix what the new release reports.
#
# The OpenResty definitions (github.com/LuaCATS/openresty) carry no licence
# file, so they are fetched at a pinned commit rather than vendored into
# types/. types/ holds only our own definitions.
set -eu

LUALS_VERSION=3.19.2
LUALS_SHA256=93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947

OPENRESTY_DEFS_COMMIT=3376d52b3e061f40751f5d12505a610b898d13ce
OPENRESTY_DEFS_SHA256=8416c7cc66e017d7a46c5adfa34edfe559a15e7eaa4eff65a18fb045efc78c1d

HERE=$(cd "$(dirname "$0")" && pwd)
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)  plat=linux-x64 ;;
    Linux-aarch64) plat=linux-arm64 ;;
    *) echo "install.sh: no pinned LuaLS build for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

fetch() {   # url sha256 dest
    curl -fsSL -o "$3" "$1"
    got=$(sha256sum "$3" | cut -d' ' -f1)
    if [ "$got" != "$2" ]; then
        echo "install.sh: sha256 mismatch for $1" >&2
        echo "  want $2" >&2
        echo "  got  $got" >&2
        rm -f "$3"
        exit 1
    fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

dest="$HERE/$LUALS_VERSION"
if [ ! -x "$dest/bin/lua-language-server" ]; then
    # Only the linux-x64 hash is pinned; other platforms must add theirs.
    [ "$plat" = linux-x64 ] || { echo "install.sh: pin a sha256 for $plat first" >&2; exit 1; }
    fetch "https://github.com/LuaLS/lua-language-server/releases/download/$LUALS_VERSION/lua-language-server-$LUALS_VERSION-$plat.tar.gz" \
        "$LUALS_SHA256" "$tmp/luals.tgz"
    mkdir -p "$dest"
    tar -xzf "$tmp/luals.tgz" -C "$dest"
fi
ln -sfn "$LUALS_VERSION" "$HERE/current"

defs="$HERE/defs/openresty-$OPENRESTY_DEFS_COMMIT"
if [ ! -d "$defs/library" ]; then
    fetch "https://codeload.github.com/LuaCATS/openresty/tar.gz/$OPENRESTY_DEFS_COMMIT" \
        "$OPENRESTY_DEFS_SHA256" "$tmp/openresty.tgz"
    mkdir -p "$defs"
    tar -xzf "$tmp/openresty.tgz" -C "$defs" --strip-components=1
fi
ln -sfn "openresty-$OPENRESTY_DEFS_COMMIT" "$HERE/defs/openresty"

echo "LuaLS $("$HERE/current/bin/lua-language-server" --version) and OpenResty defs ${OPENRESTY_DEFS_COMMIT%"${OPENRESTY_DEFS_COMMIT#???????}"} installed in $HERE"
