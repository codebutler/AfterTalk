#!/usr/bin/env bash
# Build AfterTalkEmbed.wasm, shrink it, and run the station proofs.
#
#   scripts/build-wasm.sh [out-dir]
#
# Needs the swift.org Swift 6.4.4 toolchain (Xcode's cannot link wasm) with
# the swift-6.4.4-RELEASE_wasm SDK installed (`swift sdk install`), Node 22+
# (node:wasi), and binaryen's wasm-opt on PATH (or WASM_OPT=…). SWIFT_SDKS_PATH
# points SwiftPM at a non-default SDK directory.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${SCRATCH_PATH:-.build-wasm}"
out="${1:-$scratch/dist}"
mkdir -p "$out"
sdk_args=(--swift-sdk swift-6.4.4-RELEASE_wasm)
[[ -n "${SWIFT_SDKS_PATH:-}" ]] && sdk_args+=(--swift-sdks-path "$SWIFT_SDKS_PATH")

swift build -c release --product AfterTalkEmbed --scratch-path "$scratch" "${sdk_args[@]}" ${SWIFTPM_FLAGS:-}
raw="$(swift build -c release --product AfterTalkEmbed --scratch-path "$scratch" "${sdk_args[@]}" ${SWIFTPM_FLAGS:-} --show-bin-path)/AfterTalkEmbed.wasm"
cp "$raw" "$out/AfterTalkEmbed.raw.wasm"
# FoundationEssentials keeps the module near 22 MB raw; full Foundation (an
# unconditional `import Foundation` on WASI) links ICU and roughly triples it.
raw_bytes=$(wc -c < "$raw")
if (( raw_bytes > 35000000 )); then
  echo "AfterTalkEmbed.wasm is $raw_bytes bytes raw: is full Foundation (ICU) linked?" >&2
  exit 1
fi
"${WASM_OPT:-wasm-opt}" -Oz --strip-debug --strip-producers "$raw" -o "$out/AfterTalkEmbed.wasm"

node --check scripts/wasm/web/p2p-client.js
node scripts/wasm/test/sizes.mjs "$out/AfterTalkEmbed.raw.wasm" "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/two-stations.mjs "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/four-stations.mjs "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/server-ops.mjs "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/client-ops.mjs "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/mac-responder.mjs "$out/AfterTalkEmbed.wasm"
node scripts/wasm/test/p2p-ops.mjs "$out/AfterTalkEmbed.wasm"
