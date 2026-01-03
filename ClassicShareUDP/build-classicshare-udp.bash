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

# set_finderinfo() {
#   local path="$1"
#   local type_hex="$2"
#   local creator_hex="$3"
#   local info_hex="${type_hex}${creator_hex}000000000000000000000000000000000000000000000000"
#   if command -v xattr >/dev/null 2>&1; then
#     xattr -wx com.apple.FinderInfo "$info_hex" "$path" || true
#   fi
# }
# 
# set_finderinfo build-m68k/ClassicShareUDP.bin 61646576 52434232
# set_finderinfo build-m68k/ClassicShareUDP.dsk 64496d67 6464736b

set_finderinfo() {
  local path="$1"
  local type="$2"
  local creator="$3"

  # convert 4-char ASCII → hex
  local type_hex
  local creator_hex
  type_hex=$(printf '%s' "$type" | xxd -p | tr -d '\n')
  creator_hex=$(printf '%s' "$creator" | xxd -p | tr -d '\n')

  local info_hex="${type_hex}${creator_hex}000000000000000000000000000000000000000000000000"

  if command -v xattr >/dev/null 2>&1; then
    xattr -wx com.apple.FinderInfo "$info_hex" "$path" || true
  fi
}

#set_finderinfo build-m68k/ClassicShareUDP.bin adev RCB2
#set_finderinfo build-m68k/ClassicShareUDP.bin APPL 'SIT!'
#set_finderinfo build-m68k/ClassicShareUDP.dsk dImg ddsk

SetFile -t 'BIN ' -c 'SITx' build-m68k/ClassicShareUDP.bin
SetFile -t 'dImg' -c 'ddsk' build-m68k/ClassicShareUDP.dsk


echo "done."
