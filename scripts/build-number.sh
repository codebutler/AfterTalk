#!/usr/bin/env bash
#
# build-number.sh: prints the build number (CFBundleVersion, sparkle:version) of a release.
#
# Sparkle compares only this number. It comes from the version, so that a fix for an older version
# that is built later does not look newer: 1.1.0 is 1010099, 1.1.0-rc.2 is 1010062, 1.1.0-beta.2 is
# 1010032 and 1.0.3 is 1000399.
#
# Usage: ./scripts/build-number.sh <version>

set -euo pipefail

version="${1:-}"
version="${version#v}"
fail() {
  echo "build-number.sh: '${version}' has no build number. $1" >&2
  exit 1
}

[[ "$version" =~ ^([0-9]{1,3})\.([0-9]{1,2})\.([0-9]{1,2})(-([a-z]+)(\.([0-9]{1,2}))?)?$ ]] \
  || fail "It must look like 1.2.0 or 1.2.0-beta.1, with minor and patch versions up to 99."
major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
stage="${BASH_REMATCH[5]:-}" number=$(( 10#${BASH_REMATCH[7]:-0} ))

# Every stage has its own range, so that the first release candidate comes after the last beta.
case "$stage" in
  '')    build=99 ;;
  alpha) build="$number" ;;
  beta)  build=$(( 30 + number )) ;;
  rc)    build=$(( 60 + number )) ;;
  *)     fail "Prereleases are alpha, beta or rc." ;;
esac
(( number < 30 )) || fail "A prerelease number goes up to 29."
echo $(( (10#$major * 10000 + 10#$minor * 100 + 10#$patch) * 100 + build ))
