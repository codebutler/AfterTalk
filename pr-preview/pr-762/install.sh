#!/bin/sh
# AfterTalk one-line Linux installer
# https://codebutler.github.io/AfterTalk/docs/install/
#
# Usage:
#   curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh
#   curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh -s -- --cli
#   curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh -s -- --dry-run
#
# Environment variables:
#   AFTERTALK_CLI_ONLY=1   Install headless CLI-only package (`aftertalk-cli` on APT)

set -eu

R2_BASE_URL="https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev"
APT_REPO_URL="${R2_BASE_URL}/apt"
APT_KEYRING_URL="${APT_REPO_URL}/aftertalk-archive-keyring.gpg"
APT_KEYRING_PATH="/etc/apt/keyrings/aftertalk-archive-keyring.gpg"
APT_SOURCES_PATH="/etc/apt/sources.list.d/aftertalk.sources"
ARCH_KEYRING_URL="${R2_BASE_URL}/aftertalk-archive-keyring.gpg"
ARCH_REPO_URL="${R2_BASE_URL}/arch/\$arch"
RELEASES_URL="https://github.com/codebutler/AfterTalk/releases/latest"
INSTALL_DOCS_URL="https://codebutler.github.io/AfterTalk/docs/install/"

# Expected full fingerprint of the AfterTalk repository signing key, uppercase hex, no spaces.
# When set, the downloaded keyring must match it or the install aborts, so a swapped key on the
# download host is caught instead of trusted on first use. Leave empty only until the release key is
# published; an empty value keeps the install working but warns that the key is unpinned.
EXPECTED_KEY_FPR=""

CLI_ONLY=0
DRY_RUN=0
SUDO=""
DOWNLOADER=""
TMP_DIR=""
OS_ID=""
OS_ID_LIKE=""
OS_PRETTY_NAME=""
ARCH=""
DEB_ARCH=""

usage() {
  cat <<'EOF'
AfterTalk Linux Installer

Usage:
  curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh
  curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh -s -- [OPTIONS]

Options:
  --cli        Install the headless CLI-only package (`aftertalk-cli` on Debian/Ubuntu/Pi)
               instead of the full desktop package (`aftertalk`).
  --dry-run    Print the commands that would be executed without making any changes.
  -h, --help   Show this help message and exit.

Environment:
  AFTERTALK_CLI_ONLY=1   Equivalent to --cli.

Supported platforms:
  - Debian, Ubuntu, Raspberry Pi OS (64-bit amd64 & arm64) via signed APT repository
  - Arch Linux, Omarchy (x86_64 & aarch64) via signed Pacman repository
  - Other Linux distros: AppImage and .tar.gz downloads on GitHub Releases
  - macOS: Homebrew Cask (`brew install --cask codebutler/tap/aftertalk`) or signed .dmg
EOF
}

info() {
  printf '%s\n' "$*"
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

err() {
  printf 'Error: %s\n' "$*" >&2
}

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

setup_tmp_dir() {
  if [ -z "$TMP_DIR" ]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-install.XXXXXX")"
  fi
}

parse_env_bool() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

parse_args() {
  if parse_env_bool "${AFTERTALK_CLI_ONLY:-0}"; then
    CLI_ONLY=1
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cli)
        CLI_ONLY=1
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        break
        ;;
      *)
        err "Unknown option: $1"
        printf 'Run with --help for usage.\n' >&2
        exit 2
        ;;
    esac
    shift
  done

  if [ "$#" -gt 0 ]; then
    err "Unexpected argument: $1"
    printf 'Run with --help for usage.\n' >&2
    exit 2
  fi
}

format_root_cmd() {
  if [ -n "$SUDO" ]; then
    printf '%s %s' "$SUDO" "$*"
  else
    printf '%s' "$*"
  fi
}

run_root() {
  if [ -n "$SUDO" ]; then
    "$SUDO" "$@"
  else
    "$@"
  fi
}

detect_privilege() {
  if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
  elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  elif [ "$DRY_RUN" -eq 1 ]; then
    SUDO="sudo"
  else
    err "Root privileges or 'sudo' are required to configure repositories and install packages."
    info "Re-run this script as root, or install sudo and try again."
    exit 1
  fi
}

detect_downloader() {
  if command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
  elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
  elif [ "$DRY_RUN" -eq 1 ]; then
    DOWNLOADER="curl"
  else
    err "Neither 'curl' nor 'wget' was found. Install one of them and try again."
    exit 1
  fi
}

download_file() {
  url="$1"
  dest="$2"
  case "$DOWNLOADER" in
    curl)
      curl -fsSL "$url" -o "$dest"
      ;;
    wget)
      wget -qO "$dest" "$url"
      ;;
    *)
      err "No downloader available."
      exit 1
      ;;
  esac
}

# Read the primary key fingerprint from a downloaded keyring file and, when EXPECTED_KEY_FPR is set,
# abort unless it matches. APT and pacman trust every key in the file, so it may hold only one.
# Echoes the fingerprint on success. Requires gpg when a fingerprint is pinned.
verify_key_fingerprint() {
  keyring_file="$1"
  if ! command -v gpg >/dev/null 2>&1; then
    if [ -n "$EXPECTED_KEY_FPR" ]; then
      err "'gpg' is required to verify the repository signing key against the pinned fingerprint."
      exit 1
    fi
    return 0
  fi
  _vkf_gnupg="${TMP_DIR}/gnupg-verify"
  mkdir -p "$_vkf_gnupg"
  chmod 700 "$_vkf_gnupg"
  _vkf_keys="$(GNUPGHOME="$_vkf_gnupg" gpg --quiet --batch --no-tty --show-keys --with-colons "$keyring_file" 2>/dev/null || true)"
  _vkf_fpr="$(printf '%s\n' "$_vkf_keys" | awk -F: '/^fpr/ { print $10; exit }')"
  if [ -z "$_vkf_fpr" ]; then
    err "Could not read the signing key fingerprint from the downloaded keyring."
    exit 1
  fi
  if [ "$(printf '%s\n' "$_vkf_keys" | grep -cE '^(pub|sec):')" -ne 1 ]; then
    err "The downloaded keyring holds more than one signing key; aborting."
    exit 1
  fi
  if [ -n "$EXPECTED_KEY_FPR" ]; then
    # Compare case-insensitively; gpg prints uppercase hex.
    if [ "$(printf '%s' "$_vkf_fpr" | tr 'a-f' 'A-F')" != "$(printf '%s' "$EXPECTED_KEY_FPR" | tr 'a-f' 'A-F')" ]; then
      err "Signing key fingerprint ${_vkf_fpr} does not match the expected ${EXPECTED_KEY_FPR}; aborting."
      exit 1
    fi
  else
    warn "Repository signing key is not pinned; trusting the downloaded key (${_vkf_fpr}) on first use."
  fi
  printf '%s' "$_vkf_fpr"
}

detect_arch() {
  raw_arch="$(uname -m)"
  # 32-bit Raspberry Pi OS often runs on a 64-bit kernel, and apt installs for the system, not the kernel.
  if is_debian_like && command -v dpkg >/dev/null 2>&1; then
    raw_arch="$(dpkg --print-architecture)"
  fi
  case "$raw_arch" in
    x86_64|amd64)
      ARCH="x86_64"
      DEB_ARCH="amd64"
      ;;
    aarch64|arm64)
      ARCH="aarch64"
      DEB_ARCH="arm64"
      ;;
    armv7l|armv6l|armhf|arm*)
      err "32-bit ARM (${raw_arch}) is not supported."
      info "AfterTalk provides 64-bit Linux packages (aarch64/arm64 and x86_64/amd64)."
      info "On Raspberry Pi 3, Zero 2 W, 4, or 5, install 64-bit Raspberry Pi OS, or build from source:"
      info "  ${INSTALL_DOCS_URL}#build-from-source"
      exit 1
      ;;
    *)
      err "Unsupported Linux architecture: ${raw_arch}."
      info "Supported architectures are x86_64 (amd64) and aarch64 (arm64)."
      info "See releases or source build instructions: ${INSTALL_DOCS_URL}#build-from-source"
      exit 1
      ;;
  esac
}

strip_quotes() {
  val="$1"
  case "$val" in
    \"*\")
      val="${val#\"}"
      val="${val%\"}"
      ;;
    \'*\')
      val="${val#\'}"
      val="${val%\'}"
      ;;
  esac
  printf '%s' "$val"
}

read_os_release() {
  if [ ! -r /etc/os-release ]; then
    return
  fi

  while IFS='=' read -r key value; do
    case "$key" in
      ID)
        OS_ID="$(strip_quotes "$value")"
        ;;
      ID_LIKE)
        OS_ID_LIKE="$(strip_quotes "$value")"
        ;;
      PRETTY_NAME)
        OS_PRETTY_NAME="$(strip_quotes "$value")"
        ;;
    esac
  done < /etc/os-release
}

is_debian_like() {
  case " ${OS_ID} ${OS_ID_LIKE} " in
    *" debian "*|*" ubuntu "*|*" raspbian "*) return 0 ;;
    *) return 1 ;;
  esac
}

is_arch_like() {
  case " ${OS_ID} ${OS_ID_LIKE} " in
    *" arch "*|*" omarchy "*|*" cachyos "*|*" endeavouros "*|*" manjaro "*) return 0 ;;
    *) return 1 ;;
  esac
}

install_apt() {
  if [ "$CLI_ONLY" -eq 1 ]; then
    pkg="aftertalk-cli"
  else
    pkg="aftertalk"
  fi

  info "Detected ${OS_PRETTY_NAME:-Debian/Ubuntu Linux} (${DEB_ARCH})."

  if [ "$DRY_RUN" -eq 1 ]; then
    info "Dry run — the following commands would be executed to install '${pkg}':"
    info ""
    info "  $(format_root_cmd install -d -m 0755 /etc/apt/keyrings)"
    if [ "$DOWNLOADER" = "wget" ]; then
      info "  wget -qO- ${APT_KEYRING_URL} | $(format_root_cmd tee "${APT_KEYRING_PATH}") >/dev/null"
    else
      info "  curl -fsSL ${APT_KEYRING_URL} | $(format_root_cmd tee "${APT_KEYRING_PATH}") >/dev/null"
    fi
    info "  $(format_root_cmd chmod 0644 "${APT_KEYRING_PATH}")"
    info "  $(format_root_cmd tee "${APT_SOURCES_PATH}") >/dev/null <<'EOF'"
    info "Types: deb"
    info "URIs: ${APT_REPO_URL}"
    info "Suites: stable"
    info "Components: main"
    info "Signed-By: ${APT_KEYRING_PATH}"
    info "EOF"
    info "  $(format_root_cmd chmod 0644 "${APT_SOURCES_PATH}")"
    info "  $(format_root_cmd apt-get update)"
    info "  $(format_root_cmd apt-get install -y "${pkg}")"
    return 0
  fi

  setup_tmp_dir
  keyring_tmp="${TMP_DIR}/aftertalk-archive-keyring.gpg"
  sources_tmp="${TMP_DIR}/aftertalk.sources"

  info "Installing AfterTalk APT signing key..."
  download_file "$APT_KEYRING_URL" "$keyring_tmp"
  if [ ! -s "$keyring_tmp" ]; then
    err "Downloaded APT keyring is empty."
    exit 1
  fi
  verify_key_fingerprint "$keyring_tmp" >/dev/null
  run_root install -d -m 0755 /etc/apt/keyrings
  run_root install -m 0644 "$keyring_tmp" "$APT_KEYRING_PATH"

  info "Configuring APT repository (${APT_SOURCES_PATH})..."
  cat > "$sources_tmp" <<EOF
Types: deb
URIs: ${APT_REPO_URL}
Suites: stable
Components: main
Signed-By: ${APT_KEYRING_PATH}
EOF
  run_root install -m 0644 "$sources_tmp" "$APT_SOURCES_PATH"

  info "Updating package lists..."
  run_root apt-get update

  info "Installing ${pkg}..."
  if ! run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg"; then
    err "apt could not install ${pkg}. AfterTalk needs Debian 12, Ubuntu 24.04 or a later version."
    exit 1
  fi

  info ""
  if [ "$CLI_ONLY" -eq 1 ]; then
    info "AfterTalk CLI (${pkg}) is installed. Run 'aft --help' to get started."
  else
    info "AfterTalk (${pkg}) is installed. Launch AfterTalk from your application menu or run 'aft --help'."
  fi
}

install_arch() {
  info "Detected ${OS_PRETTY_NAME:-Arch Linux} (${ARCH})."

  pacman_flags="--needed"
  noconfirm=""
  if [ ! -t 0 ]; then
    pacman_flags="--needed --noconfirm"
    noconfirm=" --noconfirm"
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$CLI_ONLY" -eq 1 ]; then
      info "Dry run — the following commands would be executed (installs 'aftertalk-cli' if available, otherwise 'aftertalk' which includes the 'aft' CLI):"
    else
      info "Dry run — the following commands would be executed to install 'aftertalk':"
    fi
    info ""
    if [ "$DOWNLOADER" = "wget" ]; then
      info "  wget -qO /tmp/aftertalk-archive-keyring.gpg ${ARCH_KEYRING_URL}"
    else
      info "  curl -fsSL ${ARCH_KEYRING_URL} -o /tmp/aftertalk-archive-keyring.gpg"
    fi
    info "  KEY_FPR=\"\$(gpg --show-keys --with-colons /tmp/aftertalk-archive-keyring.gpg | awk -F: '/^fpr/ { print \$10; exit }')\""
    info "  $(format_root_cmd pacman-key --add /tmp/aftertalk-archive-keyring.gpg)"
    info "  $(format_root_cmd pacman-key --lsign-key \"\$KEY_FPR\")"
    if [ -r /etc/pacman.conf ] && grep -Eq '^[[:space:]]*\[aftertalk\][[:space:]]*$' /etc/pacman.conf; then
      info "  # [aftertalk] is already configured in /etc/pacman.conf (would skip appending)"
    else
      info "  $(format_root_cmd tee -a /etc/pacman.conf) >/dev/null <<'EOF'"
      info ""
      info "[aftertalk]"
      info "SigLevel = Required DatabaseOptional"
      info "Server = ${ARCH_REPO_URL}"
      info "EOF"
    fi
    if [ "$CLI_ONLY" -eq 1 ]; then
      info "  $(format_root_cmd pacman -Syu${noconfirm})"
      info "  $(format_root_cmd pacman -S "${pacman_flags}" aftertalk-cli)  # falls back to 'aftertalk' if 'aftertalk-cli' is not in [aftertalk]"
    else
      info "  $(format_root_cmd pacman -Syu "${pacman_flags}" aftertalk)"
    fi
    return 0
  fi

  if ! command -v gpg >/dev/null 2>&1; then
    err "'gpg' is required to inspect the AfterTalk repository signing key."
    exit 1
  fi
  if ! command -v pacman-key >/dev/null 2>&1; then
    err "'pacman-key' is required to trust the AfterTalk repository signing key."
    exit 1
  fi

  setup_tmp_dir
  keyring_tmp="${TMP_DIR}/aftertalk-archive-keyring.gpg"

  info "Downloading AfterTalk Pacman signing key..."
  download_file "$ARCH_KEYRING_URL" "$keyring_tmp"
  if [ ! -s "$keyring_tmp" ]; then
    err "Downloaded Pacman keyring is empty."
    exit 1
  fi

  key_fpr="$(verify_key_fingerprint "$keyring_tmp")"

  info "Importing and trusting signing key (${key_fpr})..."
  run_root pacman-key --add "$keyring_tmp"
  run_root pacman-key --lsign-key "$key_fpr"

  if [ -r /etc/pacman.conf ] && grep -Eq '^[[:space:]]*\[aftertalk\][[:space:]]*$' /etc/pacman.conf; then
    info "Pacman repository [aftertalk] is already configured in /etc/pacman.conf."
  else
    info "Adding [aftertalk] repository to /etc/pacman.conf..."
    cat <<EOF | run_root tee -a /etc/pacman.conf >/dev/null

[aftertalk]
SigLevel = Required DatabaseOptional
Server = ${ARCH_REPO_URL}
EOF
  fi

  # -Syu, never -Sy alone: Arch does not support new packages on a system that is not up to date.
  info "Updating the system, as Arch requires before it installs new packages..."
  if [ "$CLI_ONLY" -eq 1 ]; then
    # shellcheck disable=SC2086 # no argument at all when it is empty
    run_root pacman -Syu $noconfirm
    if pacman -Si aftertalk-cli >/dev/null 2>&1; then
      pkg="aftertalk-cli"
    else
      info "Note: The Arch [aftertalk] repository currently provides the combined 'aftertalk' package (which includes the 'aft' CLI)."
      info "For a standalone CLI-only tarball without GUI dependencies, see: ${RELEASES_URL}"
      pkg="aftertalk"
    fi
    info "Installing ${pkg}..."
    if [ ! -t 0 ]; then
      run_root pacman -S --needed --noconfirm "$pkg"
    else
      run_root pacman -S --needed "$pkg"
    fi
  else
    pkg="aftertalk"
    info "Installing ${pkg}..."
    if [ ! -t 0 ]; then
      run_root pacman -Syu --needed --noconfirm "$pkg"
    else
      run_root pacman -Syu --needed "$pkg"
    fi
  fi

  info ""
  info "AfterTalk (${pkg}) is installed. Launch AfterTalk from your application menu or run 'aft --help'."
}

print_other_linux_instructions() {
  distro_label="${OS_PRETTY_NAME:-${OS_ID:-Linux}}"
  info "Automatic repository setup is currently available for Debian/Ubuntu/Raspberry Pi OS (apt) and Arch Linux/Omarchy (pacman)."
  info "Detected: ${distro_label} (${ARCH})."
  info ""
  info "Download the portable AppImage or standalone .tar.gz archive from GitHub Releases:"
  info "  ${RELEASES_URL}"
  if [ "$CLI_ONLY" -eq 1 ]; then
    info "For headless systems, download AfterTalk-CLI-<version>-linux-${ARCH}.tar.gz."
  else
    info "Look for AfterTalk-<version>-linux-${ARCH}.AppImage or AfterTalk-<version>-linux-${ARCH}.tar.gz."
  fi
}

main() {
  trap cleanup EXIT INT TERM HUP
  parse_args "$@"

  os_name="$(uname -s)"
  case "$os_name" in
    Darwin)
      info "macOS detected — install AfterTalk with Homebrew: brew install --cask codebutler/tap/aftertalk"
      info "Or download the signed .dmg from: ${RELEASES_URL}"
      exit 0
      ;;
    Linux)
      ;;
    *)
      err "Unsupported operating system: ${os_name}."
      info "Download AfterTalk from GitHub Releases: ${RELEASES_URL}"
      exit 1
      ;;
  esac

  read_os_release
  detect_arch

  if is_debian_like && command -v apt-get >/dev/null 2>&1; then
    detect_privilege
    detect_downloader
    install_apt
  elif is_arch_like && command -v pacman >/dev/null 2>&1; then
    detect_privilege
    detect_downloader
    install_arch
  elif command -v apt-get >/dev/null 2>&1; then
    detect_privilege
    detect_downloader
    install_apt
  elif command -v pacman >/dev/null 2>&1; then
    detect_privilege
    detect_downloader
    install_arch
  else
    print_other_linux_instructions
    exit 1
  fi
}

main "$@"
