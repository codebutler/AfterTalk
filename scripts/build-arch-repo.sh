#!/usr/bin/env bash
#
# build-arch-repo.sh — Build and GPG-sign AfterTalk's self-hosted Arch Linux
# Pacman repository (`x86_64` and `aarch64`) from prebuilt Linux release tarballs.
#
# Intended to run inside an `archlinux:latest` container (or on an Arch host)
# with `makepkg`, `repo-add`, `fakeroot`, and `gnupg`.
#
# Required environment variables:
#   GPG_PRIVATE_KEY   ASCII-armored or base64-encoded GPG private key block
# Optional environment variables:
#   GPG_PASSPHRASE    Passphrase for GPG_PRIVATE_KEY (empty for unencrypted CI keys)
#
# Usage:
#   ./scripts/build-arch-repo.sh \
#     --version <ver> \
#     --tarball-dir <dir-with-AfterTalk-tarballs> \
#     --arch-packaging-dir <repo/packaging/arch> \
#     --out-dir <dist/arch-repo>

set -euo pipefail

VERSION=""
TARBALL_DIR=""
ARCH_PACKAGING_DIR=""
OUT_DIR=""

usage() {
  sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="$2"
      shift 2
      ;;
    --tarball-dir)
      TARBALL_DIR="$2"
      shift 2
      ;;
    --arch-packaging-dir)
      ARCH_PACKAGING_DIR="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$VERSION" || -z "$TARBALL_DIR" || -z "$ARCH_PACKAGING_DIR" || -z "$OUT_DIR" ]]; then
  echo "Error: --version, --tarball-dir, --arch-packaging-dir, and --out-dir are required." >&2
  usage >&2
  exit 2
fi

if [[ -z "${GPG_PRIVATE_KEY:-}" ]]; then
  echo "Error: GPG_PRIVATE_KEY environment variable must be set." >&2
  exit 1
fi

VERSION="${VERSION#v}"
# Arch pkgver forbids hyphens; normalize e.g. 1.0.0-rc.1 -> 1.0.0_rc.1
PKGVER="${VERSION//-/_}"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
TARBALL_DIR="$(cd "$TARBALL_DIR" && pwd)"
ARCH_PACKAGING_DIR="$(cd "$ARCH_PACKAGING_DIR" && pwd)"

# Install minimal packaging tools if running inside a fresh archlinux:latest container
if [[ "$(id -u)" -eq 0 ]] && command -v pacman >/dev/null 2>&1; then
  if ! command -v fakeroot >/dev/null 2>&1 || ! command -v gpg >/dev/null 2>&1 || ! command -v repo-add >/dev/null 2>&1; then
    # A full upgrade: new packages may not work with the older libraries of the pinned image.
    pacman -Syu --noconfirm --needed fakeroot binutils gnupg zstd tar gzip
  fi
fi

# makepkg refuses to run as root; create an unprivileged builder account when invoked as root
RUN_AS_BUILDER=0
if [[ "$(id -u)" -eq 0 ]]; then
  if ! id -u builder >/dev/null 2>&1; then
    useradd -m builder
  fi
  RUN_AS_BUILDER=1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-arch-repo.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

GNUPGHOME="${WORK_DIR}/gnupg"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"

cat > "${GNUPGHOME}/gpg.conf" <<'EOF'
batch
yes
no-tty
pinentry-mode loopback
digest-algo SHA256
EOF

cat > "${GNUPGHOME}/gpg-agent.conf" <<'EOF'
allow-loopback-pinentry
EOF

if [[ -n "${GPG_PASSPHRASE:-}" ]]; then
  printf '%s' "$GPG_PASSPHRASE" > "${GNUPGHOME}/passphrase"
  chmod 600 "${GNUPGHOME}/passphrase"
  printf 'passphrase-file %s/passphrase\n' "$GNUPGHOME" >> "${GNUPGHOME}/gpg.conf"
fi

if [[ "$RUN_AS_BUILDER" -eq 1 ]]; then
  chown -R builder:builder "$WORK_DIR"
fi

# Runs a program in the folder $1, as the builder account when this script runs as root.
run_in() {
  local dir="$1"
  shift
  if [[ "$RUN_AS_BUILDER" -eq 1 ]]; then
    (cd "$dir" && runuser -u builder -- env HOME="$(getent passwd builder | cut -d: -f6)" GNUPGHOME="$GNUPGHOME" "$@")
  else
    (cd "$dir" && GNUPGHOME="$GNUPGHOME" "$@")
  fi
}

# Import signing key
KEY_FILE="${WORK_DIR}/signing-key.asc"
if printf '%s' "$GPG_PRIVATE_KEY" | grep -q "BEGIN PGP PRIVATE KEY BLOCK"; then
  printf '%s\n' "$GPG_PRIVATE_KEY" > "$KEY_FILE"
else
  printf '%s' "$GPG_PRIVATE_KEY" | base64 --decode > "$KEY_FILE"
fi
chmod 600 "$KEY_FILE"
if [[ "$RUN_AS_BUILDER" -eq 1 ]]; then
  chown builder:builder "$KEY_FILE"
fi

run_in "$WORK_DIR" gpg --batch --import "${KEY_FILE}"
rm -f "$KEY_FILE"

KEY_ID="$(run_in "$WORK_DIR" gpg --list-secret-keys --with-colons | awk -F: '/^sec/ { print $5; exit }')"
if [[ -z "$KEY_ID" ]]; then
  echo "Error: Failed to locate secret GPG key after import." >&2
  exit 1
fi
echo "==> Using GPG signing key: ${KEY_ID}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
run_in "$WORK_DIR" "${SCRIPT_DIR}/check-signing-key.sh" "${KEY_ID}"

# Export public keyring in both ASCII-armored and binary formats
run_in "$WORK_DIR" gpg --armor --export "${KEY_ID}" > "${OUT_DIR}/aftertalk-archive-keyring.asc"
run_in "$WORK_DIR" gpg --export "${KEY_ID}" > "${OUT_DIR}/aftertalk-archive-keyring.gpg"

BUILT_ANY=0
for arch in x86_64 aarch64; do
  tarball_name="AfterTalk-${VERSION}-linux-${arch}.tar.gz"
  tarball_path="${TARBALL_DIR}/${tarball_name}"
  if [[ ! -f "$tarball_path" ]]; then
    echo "Warning: Skipping ${arch} — tarball not found: ${tarball_path}"
    continue
  fi

  echo "==> Building signed Pacman package for ${arch} (${tarball_name})..."
  build_dir="${WORK_DIR}/build-${arch}"
  mkdir -p "$build_dir"
  cp "${ARCH_PACKAGING_DIR}/PKGBUILD-bin" "${build_dir}/PKGBUILD"
  cp "${ARCH_PACKAGING_DIR}/aftertalk.desktop" "${build_dir}/aftertalk.desktop"
  cp "${ARCH_PACKAGING_DIR}/aftertalk.install" "${build_dir}/aftertalk.install"
  if [[ -d "${ARCH_PACKAGING_DIR}/icons" ]]; then
    cp -a "${ARCH_PACKAGING_DIR}/icons" "${build_dir}/icons"
  fi
  cp "$tarball_path" "${build_dir}/${tarball_name}"

  tarball_sha256="$(sha256sum "${build_dir}/${tarball_name}" | awk '{print $1}')"
  desktop_sha256="$(sha256sum "${build_dir}/aftertalk.desktop" | awk '{print $1}')"

  # Rewrite PKGBUILD for this release version and local tarball source
  awk \
    -v pkgver="$PKGVER" \
    -v version="$VERSION" \
    -v arch="$arch" \
    -v tb="$tarball_name" \
    -v tb_sha="$tarball_sha256" \
    -v desk_sha="$desktop_sha256" '
    /^pkgver=/ { print "pkgver=" pkgver; next }
    /^source_x86_64=/ && arch == "x86_64" { print "source_x86_64=(\"" tb "\")"; next }
    /^source_aarch64=/ && arch == "aarch64" { print "source_aarch64=(\"" tb "\")"; next }
    /^sha256sums=/ { print "sha256sums=(\"" desk_sha "\")"; next }
    /^sha256sums_x86_64=/ && arch == "x86_64" { print "sha256sums_x86_64=(\"" tb_sha "\")"; next }
    /^sha256sums_aarch64=/ && arch == "aarch64" { print "sha256sums_aarch64=(\"" tb_sha "\")"; next }
    {
      gsub(/AfterTalk-\$\{pkgver\}-linux-\$\{CARCH\}/, "AfterTalk-" version "-linux-${CARCH}")
      print
    }
  ' "${build_dir}/PKGBUILD" > "${build_dir}/PKGBUILD.tmp"
  mv "${build_dir}/PKGBUILD.tmp" "${build_dir}/PKGBUILD"

  # Create an architecture-specific makepkg.conf so both x86_64 and aarch64
  # prebuilt binary packages can be assembled cleanly on an x86_64 runner.
  makepkg_conf="${WORK_DIR}/makepkg-${arch}.conf"
  cp /etc/makepkg.conf "$makepkg_conf"
  cat >> "$makepkg_conf" <<EOF
CARCH="${arch}"
CHOST="${arch}-unknown-linux-gnu"
PKGEXT='.pkg.tar.zst'
EOF

  if [[ "$RUN_AS_BUILDER" -eq 1 ]]; then
    chown -R builder:builder "$build_dir" "$makepkg_conf"
  fi

  run_in "${build_dir}" makepkg --config "${makepkg_conf}" --nodeps --noconfirm --clean

  pkg_file="$(find "$build_dir" -maxdepth 1 -name "aftertalk-bin-*-${arch}.pkg.tar.zst" -print -quit)"
  if [[ -z "$pkg_file" || ! -f "$pkg_file" ]]; then
    echo "Error: makepkg did not produce an ${arch} .pkg.tar.zst package." >&2
    ls -la "$build_dir" >&2
    exit 1
  fi

  # Sign package with detached GPG signature
  run_in "$WORK_DIR" gpg --batch --yes --detach-sign --local-user "${KEY_ID}" -o "${pkg_file}.sig" "${pkg_file}"

  arch_out="${OUT_DIR}/${arch}"
  mkdir -p "$arch_out"
  pkg_base="$(basename "$pkg_file")"
  cp "$pkg_file" "${arch_out}/${pkg_base}"
  cp "${pkg_file}.sig" "${arch_out}/${pkg_base}.sig"

  # Run repo-add in a builder-owned directory. The database is always a new one: Pacman keeps only
  # the newest version of a package in it, which is the one built above.
  db_work="${WORK_DIR}/db-${arch}"
  mkdir -p "$db_work"
  cp "${arch_out}/${pkg_base}" "${arch_out}/${pkg_base}.sig" "$db_work/"
  if [[ "$RUN_AS_BUILDER" -eq 1 ]]; then
    chown -R builder:builder "$db_work"
  fi

  run_in "${db_work}" repo-add --sign --key "${KEY_ID}" aftertalk.db.tar.gz "${pkg_base}"

  # S3/R2 object storage does not preserve POSIX symlinks; materialize
  # aftertalk.db{,.sig} and aftertalk.files{,.sig} as concrete files.
  for link_name in aftertalk.db aftertalk.db.sig aftertalk.files aftertalk.files.sig; do
    if [[ -L "${db_work}/${link_name}" ]]; then
      cp -L "${db_work}/${link_name}" "${db_work}/${link_name}.concrete"
      mv -f "${db_work}/${link_name}.concrete" "${db_work}/${link_name}"
    fi
  done

  # Ensure .sig files exist for the concrete db/files names as well
  if [[ ! -f "${db_work}/aftertalk.db.sig" && -f "${db_work}/aftertalk.db.tar.gz.sig" ]]; then
    cp "${db_work}/aftertalk.db.tar.gz.sig" "${db_work}/aftertalk.db.sig"
  fi
  if [[ ! -f "${db_work}/aftertalk.files.sig" && -f "${db_work}/aftertalk.files.tar.gz.sig" ]]; then
    cp "${db_work}/aftertalk.files.tar.gz.sig" "${db_work}/aftertalk.files.sig"
  fi

  # Remove old backup DB files emitted by repo-add (*.old)
  rm -f "${db_work}"/*.old "${db_work}"/*.old.sig

  rm -rf "$arch_out"
  mkdir -p "$arch_out"
  cp -a "${db_work}/." "$arch_out/"
  BUILT_ANY=1
  echo "  OK: ${arch_out} updated with ${pkg_base}"
done

if [[ "$BUILT_ANY" -eq 0 ]]; then
  echo "Error: No Arch Linux packages were built (no matching release tarballs found in ${TARBALL_DIR})." >&2
  exit 1
fi

echo "==> Signed Arch Linux Pacman repository ready in ${OUT_DIR}"
ls -la "$OUT_DIR" "$OUT_DIR"/*/
