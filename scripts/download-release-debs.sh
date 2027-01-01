#!/usr/bin/env bash
#
# download-release-debs.sh: fetches the .deb packages of all stable GitHub releases, so that the APT
# index can list them. Each file must have the SHA-256 that GitHub recorded when it was uploaded.
#
# Usage: ./scripts/download-release-debs.sh --repo <owner/name> --out-dir <dir> [--skip-tag <tag>]
#   --skip-tag   Leave out this release: the one being built, whose packages are added separately.
# Needs `gh` with GH_TOKEN, and `jq`.

set -euo pipefail

REPO="" OUT_DIR="" SKIP_TAG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --skip-tag) SKIP_TAG="$2"; shift 2 ;;
    *) echo "Error: Unknown option: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$REPO" || -z "$OUT_DIR" ]]; then
  echo "Error: --repo and --out-dir are required." >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
listing="$(mktemp)"
trap 'rm -f "$listing"' EXIT

# Each page is one array; jq joins them. A release without a digest is not usable, so it fails below.
gh api --paginate "repos/${REPO}/releases?per_page=100" \
  | jq -r --arg skip "$SKIP_TAG" '
      .[] | select((.draft or .prerelease) | not) | select(.tag_name != $skip)
      | .assets[] | select(.name | endswith(".deb"))
      | [.id, .name, (.digest // "")] | @tsv' > "$listing"

while IFS=$'\t' read -r id name digest; do
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.deb$ ]]; then
    echo "Error: Unexpected package name: ${name}" >&2
    exit 1
  fi
  if [[ "$digest" != sha256:* ]]; then
    echo "Error: GitHub has no SHA-256 for ${name}." >&2
    exit 1
  fi
  gh api -H "Accept: application/octet-stream" "repos/${REPO}/releases/assets/${id}" > "${OUT_DIR}/${name}"
  printf '%s  %s\n' "${digest#sha256:}" "${OUT_DIR}/${name}" | sha256sum --check --quiet -
  echo "OK: ${name}"
done < "$listing"
