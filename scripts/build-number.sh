#!/usr/bin/env bash
#
# build-number.sh: prints the build number (CFBundleVersion, sparkle:version) of a release.
#
# Sparkle compares only this number. It comes from the version, so that a fix for an older version
# that is built later does not look newer: 1.1.0 is 1010099, 1.1.0-rc.2 is 1010002 and 1.0.3 is 1000399.
#
# Usage: ./scripts/build-number.sh <version>

set -euo pipefail

version="${1:-}"
version="${version#v}"
if ! [[ "$version" =~ ^([0-9]{1,3})\.([0-9]{1,2})\.([0-9]{1,2})(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "build-number.sh: '${1:-}' has no build number. Minor and patch versions go up to 99." >&2
  exit 1
fi
major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}" suffix="${BASH_REMATCH[4]:-}"

build=99
if [[ -n "$suffix" ]]; then
  # The last number of a prerelease, such as 2 of "-rc.2".
  build=1
  if [[ "$suffix" =~ ([0-9]+)$ ]]; then
    build=98
    if (( ${#BASH_REMATCH[1]} <= 2 && 10#${BASH_REMATCH[1]} < 98 )); then
      build=$(( 10#${BASH_REMATCH[1]} ))
    fi
  fi
fi
echo $(( (10#$major * 10000 + 10#$minor * 100 + 10#$patch) * 100 + build ))
