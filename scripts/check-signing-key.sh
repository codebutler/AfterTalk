#!/usr/bin/env bash
#
# check-signing-key.sh: checks that packages are signed with the key that users install, which is
# website/public/aftertalk-archive-keyring.gpg. Uses the secret keys in GNUPGHOME.
#
# Usage: ./scripts/check-signing-key.sh <key-id>

set -euo pipefail

KEYRING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/website/public/aftertalk-archive-keyring.gpg"
fingerprint() { awk -F: '/^fpr/ { print $10; exit }'; }

if [[ ! -f "$KEYRING" ]]; then
  echo "::warning::website/public/aftertalk-archive-keyring.gpg is missing, so the signing key was not checked."
  exit 0
fi

signing="$(gpg --batch --list-secret-keys --with-colons "$1" | fingerprint)"
published="$(gpg --batch --show-keys --with-colons "$KEYRING" | fingerprint)"
if [[ -z "$signing" || "$signing" != "$published" ]]; then
  echo "Error: The signing key (${signing:-none}) is not the one in website/public/aftertalk-archive-keyring.gpg (${published:-none})." >&2
  echo "If the key was changed on purpose, replace that file with the output of: gpg --export ${signing}" >&2
  exit 1
fi
echo "OK: Signing key ${signing} is the published one."
