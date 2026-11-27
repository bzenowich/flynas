#!/bin/sh
# Build a Go toolchain that can cross-compile GOOS=dragonfly GOARCH=arm64
# (our DragonFly arm64 port), see docs/go-dragonfly-arm64.md.
#
#   tools/goport/build.sh WORKDIR
#
# Clones go1.27.4 into WORKDIR/go-src, applies the patch, downloads the
# go1.27.4 linux-amd64 release as the bootstrap toolchain, runs make.bash.
# Then:  PATH=WORKDIR/go-src/bin:$PATH GOOS=dragonfly GOARCH=arm64 \
#        CGO_ENABLED=0 go build -o prog ./cmd/prog
set -e
W=${1:?usage: build.sh WORKDIR}
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$W" && cd "$W"
[ -d go-src ] || git clone -q --depth 1 -b go1.27.4 https://go.googlesource.com/go go-src
if [ ! -x boot/go/bin/go ]; then
	mkdir -p boot && (cd boot && curl -sSfL https://go.dev/dl/go1.27.4.linux-amd64.tar.gz | tar xzf -)
fi
cd go-src
git apply --check "$HERE/go1.27.4-dragonfly-arm64.patch" 2>/dev/null && git apply "$HERE/go1.27.4-dragonfly-arm64.patch"
cd src
GOROOT_BOOTSTRAP="$W/boot/go" GOMAXPROCS=2 flock /tmp/claude-1000/build.lock ./make.bash
