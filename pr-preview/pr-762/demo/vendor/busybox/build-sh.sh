#!/usr/bin/env bash
# Builds sh.wasm, the shell of the web demo's Terminal: BusyBox 1.36.1 ash with the changes of Yore
# (https://github.com/codebutler/yore, vendor/busybox) and those in aftertalk.patch.
#
# busybox.wasm and applets.json are Yore's own, unchanged. Needs git, gcc, make, bison, python3 and node,
# and about 1 GB for wasi-sdk. Set WASI_SDK to use one that is installed.
set -euo pipefail

YORE_COMMIT="eb1b030e5dd371e0f64eac072d77d57e9a48c511"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git clone --quiet --filter=blob:none --no-checkout https://github.com/codebutler/yore "$WORK/yore"
git -C "$WORK/yore" checkout --quiet "$YORE_COMMIT" -- vendor/busybox vendor/curl-wasi/wasi-compat
patch -d "$WORK/yore" -p1 < "$HERE/aftertalk.patch"

mkdir "$WORK/out"
BUSYBOX_WORK="$WORK/build" BUSYBOX_OUT="$WORK/out" "$WORK/yore/vendor/busybox/build.sh"
cp "$WORK/out/sh.wasm" "$HERE/sh.wasm"
