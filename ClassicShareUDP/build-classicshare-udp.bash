#!/bin/bash
set -euo pipefail

# Set this to the root of your Retro68 build folder.
RETRO68_PATH=/Users/eric/Sources/Retro68-build

BUILD_PARALLEL=
if command -v nproc >/dev/null 2>&1; then
  BUILD_PARALLEL="--parallel $(nproc)"
fi

rm -rf build-m68k
mkdir build-m68k

cmake -S . -B build-m68k -DCMAKE_TOOLCHAIN_FILE="$RETRO68_PATH/toolchain/m68k-apple-macos/cmake/retro68.toolchain.cmake"
cmake --build build-m68k $BUILD_PARALLEL

SetFile -t 'BIN ' -c 'SITx' build-m68k/ClassicShareUDP.bin
SetFile -t 'dImg' -c 'ddsk' build-m68k/ClassicShareUDP.dsk

echo "done."
