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

swift build -c release --disable-index-store --product AfterTalkEmbed --scratch-path "$scratch" "${sdk_args[@]}" ${SWIFTPM_FLAGS:-}
raw="$(swift build -c release --disable-index-store --product AfterTalkEmbed --scratch-path "$scratch" "${sdk_args[@]}" ${SWIFTPM_FLAGS:-} --show-bin-path)/AfterTalkEmbed.wasm"
cp "$raw" "$out/AfterTalkEmbed.raw.wasm"
# FoundationEssentials keeps the unstripped module (including DWARF debug
# symbols) around 35 MB raw; full Foundation (an unconditional
# `import Foundation` on WASI) links ICU and jumps past 65–70 MB raw.
raw_bytes=$(wc -c < "$raw")
if (( raw_bytes > 45000000 )); then
  echo "AfterTalkEmbed.wasm is $raw_bytes bytes raw: is full Foundation (ICU) linked?" >&2
  exit 1
fi
"${WASM_OPT:-wasm-opt}" -Oz --strip-debug --strip-producers "$raw" -o "$out/AfterTalkEmbed.wasm"
# Stripped baseline sits near 10.9 MB; guard against real runtime bloat above 15 MB.
opt_bytes=$(wc -c < "$out/AfterTalkEmbed.wasm")
if (( opt_bytes > 15000000 )); then
  echo "AfterTalkEmbed.wasm is $opt_bytes bytes stripped: unexpected runtime bloat (limit 15000000)" >&2
  exit 1
fi

node --check scripts/wasm/web/p2p-client.js
node scripts/wasm/test/sizes.mjs "$out/AfterTalkEmbed.raw.wasm" "$out/AfterTalkEmbed.wasm"

# Run the six independent in-memory Node.js WASI station proofs in parallel,
# buffering each script's output so logs remain clean and deterministic.
proofs=(
  scripts/wasm/test/two-stations.mjs
  scripts/wasm/test/four-stations.mjs
  scripts/wasm/test/server-ops.mjs
  scripts/wasm/test/client-ops.mjs
  scripts/wasm/test/mac-responder.mjs
  scripts/wasm/test/p2p-ops.mjs
)
log_dir="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-wasm-proofs.XXXXXX")"
trap 'rm -rf "$log_dir"' EXIT
pids=()
for i in "${!proofs[@]}"; do
  node "${proofs[$i]}" "$out/AfterTalkEmbed.wasm" >"$log_dir/$i.log" 2>&1 &
  pids+=("$!")
done

status=0
for i in "${!proofs[@]}"; do
  if ! wait "${pids[$i]}"; then
    status=1
  fi
  cat "$log_dir/$i.log"
done
exit "$status"
