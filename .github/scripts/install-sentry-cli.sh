#!/usr/bin/env bash
# Install a pinned sentry-cli into "$1", refusing a download whose checksum differs.
#
# The binaries are the ones Sentry publishes to npm (@sentry/cli-<platform>); the archives are
# fetched directly, so no install script runs. To update: change VERSION and the three sums.
set -euo pipefail

DEST="${1:?usage: install-sentry-cli.sh <directory>}"
VERSION="2.58.6"

case "$(uname -s)-$(uname -m)" in
  Darwin-*)
    PLATFORM=darwin
    SHA256=3188ddfeb1112c88647899814ba2916f4f7c76cd42863c3481c407dd10158ef2 ;;
  Linux-x86_64)
    PLATFORM=linux-x64
    SHA256=27077d54416df56b750157048859fe25e7a4d007ad456f6ce28e99a571ad41d5 ;;
  Linux-aarch64)
    PLATFORM=linux-arm64
    SHA256=98de4236957bf5447d732912b44ff17405732e5338722cd2cde119c7e340899b ;;
  *) echo "::error::No pinned sentry-cli for $(uname -sm)" >&2; exit 1 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/cli.tgz" \
  "https://registry.npmjs.org/@sentry/cli-${PLATFORM}/-/cli-${PLATFORM}-${VERSION}.tgz"
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$WORK/cli.tgz")"
else
  ACTUAL="$(shasum -a 256 "$WORK/cli.tgz")"
fi
if [ "${ACTUAL%% *}" != "$SHA256" ]; then
  echo "::error::sentry-cli ${VERSION} checksum mismatch" >&2
  exit 1
fi
tar -xzf "$WORK/cli.tgz" -C "$WORK" package/bin/sentry-cli
mkdir -p "$DEST"
install -m 755 "$WORK/package/bin/sentry-cli" "$DEST/sentry-cli"
