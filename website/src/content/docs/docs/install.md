---
title: Installation
description: Install AfterTalk on macOS, Debian, Ubuntu, Raspberry Pi OS, Linux AppImage, Arch Linux, or build it from source.
---

AfterTalk publishes prebuilt, checksummed downloads on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases) for macOS, Debian/Ubuntu, Raspberry Pi OS, Linux AppImage, Arch Linux, and WebAssembly.

## macOS

The prebuilt macOS app (`AfterTalk-<version>-macOS.dmg`) requires **macOS 26 or later** (**Apple Silicon & Intel**, Universal) and includes the desktop app, bundled `aft` CLI, background **AfterTalk Helper**, and native Finder FSKit mounting.

1. Download `AfterTalk-<version>-macOS.dmg` from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases). The disk image is signed and notarized by Apple.
2. Open the disk image, drag **AfterTalk** to your **Applications** folder, and open it from there.
3. Follow **Setup Assistant** to install the background **AfterTalk Helper** (needed for physical Ethernet AppleTalk access and Finder mounts) and choose which services to start. You can reopen Setup Assistant later from **File → Setup Assistant…**.

The `aft` command-line tool is bundled inside the app at `/Applications/AfterTalk.app/Contents/MacOS/aft`. You can install a `/usr/local/bin/aft` symlink onto your `PATH` with one click by opening **File → Setup Assistant…** and clicking **Install Command…** under **System Integration**.

If you are on **macOS 15**, you can build the `aft` CLI and SwiftPM desktop app from source (see [Build from source](#build-from-source) below; native Finder FSKit mounting requires macOS 26+).

## Debian, Ubuntu & Raspberry Pi OS

Prebuilt Linux packages statically link the Swift runtime and target a Debian 12 Bookworm (`glibc 2.36`) baseline, so no Swift installation is required. They run on Debian 12+, Ubuntu 22.04/24.04+, and 64-bit Raspberry Pi OS Bookworm and Trixie (Pi 3, 4, 5, and Zero 2 W).

Choose the package that matches your system:

- **Desktop app + CLI (`aftertalk`):** Full desktop app (Wayland and X11, OpenGL 3.3 Core with automatic OpenGL ES 3.0 fallback on Raspberry Pi 4 and 5) plus `aft` and FUSE 3 mounting.
- **Headless CLI (`aftertalk-cli`):** Only the `aft` command-line tool, with zero GUI dependencies. Recommended for Raspberry Pi OS Lite and headless servers.

### Self-hosted APT repository (recommended)

Add AfterTalk’s GPG-signed APT repository (`amd64` and `arm64`) to install and receive upgrades with `apt`:

```bash
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/apt/aftertalk-archive-keyring.gpg \
  | sudo tee /etc/apt/keyrings/aftertalk-archive-keyring.gpg >/dev/null

sudo tee /etc/apt/sources.list.d/aftertalk.sources >/dev/null <<'EOF'
Types: deb
URIs: https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/apt
Suites: stable
Components: main
Signed-By: /etc/apt/keyrings/aftertalk-archive-keyring.gpg
EOF

sudo apt update

# Desktop app + CLI
sudo apt install aftertalk

# Or headless CLI only (Raspberry Pi OS Lite / servers)
sudo apt install aftertalk-cli
```

### Manual `.deb` download

If you prefer to download a `.deb` directly from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases), pick `amd64` for Intel or AMD PCs, or `arm64` for 64-bit ARM and Raspberry Pi:

```bash
# Desktop package (x86_64)
sudo apt install ./aftertalk_<version>_amd64.deb

# Headless CLI package (Raspberry Pi / 64-bit ARM)
sudo apt install ./aftertalk-cli_<version>_arm64.deb
```

Both `.deb` packages configure `cap_net_raw` and `cap_net_admin` on install so native Ethernet AppleTalk works without `sudo`.

Standalone tarballs (`AfterTalk-<version>-linux-<arch>.tar.gz` and `AfterTalk-CLI-<version>-linux-<arch>.tar.gz`) are also included on each release for distributions that don’t use `.deb` packages.

## Linux AppImage

For a portable desktop build that bundles SDL3 and runs without installing system packages, download `AfterTalk-<version>-linux-<arch>.AppImage` (`x86_64` or `aarch64`):

```bash
chmod +x AfterTalk-<version>-linux-x86_64.AppImage
./AfterTalk-<version>-linux-x86_64.AppImage
```

LocalTalk over UDP, AURP, TCP/IP, and Internet Peering work with zero privileges inside the AppImage. For native raw Ethernet (`AF_PACKET`), use the `.deb` or Arch package, or grant capabilities to an unpacked binary.

## Arch Linux and Omarchy (Pacman)

### Self-hosted Pacman repository (recommended)

Install GPG-signed prebuilt packages for both `x86_64` and `aarch64` directly with `pacman` — no AUR helper required:

```bash
# 1. Import and trust the AfterTalk signing key
curl -fsSL https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/aftertalk-archive-keyring.gpg \
  -o /tmp/aftertalk-archive-keyring.gpg
KEY_FPR="$(gpg --show-keys --with-colons /tmp/aftertalk-archive-keyring.gpg | awk -F: '/^fpr/ { print $10; exit }')"
sudo pacman-key --add /tmp/aftertalk-archive-keyring.gpg
sudo pacman-key --lsign-key "$KEY_FPR"
rm -f /tmp/aftertalk-archive-keyring.gpg

# 2. Add the [aftertalk] repository to /etc/pacman.conf
sudo tee -a /etc/pacman.conf >/dev/null <<'EOF'

[aftertalk]
SigLevel = Required DatabaseOptional
Server = https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/arch/$arch
EOF

# 3. Install AfterTalk (and upgrade later with `sudo pacman -Syu`)
sudo pacman -Syu aftertalk
```

### Local `PKGBUILD`

Ready-to-build packaging files also live in [`packaging/arch/`](https://github.com/codebutler/AfterTalk/tree/main/packaging/arch) for both `x86_64` and `aarch64`:

- **`PKGBUILD` (`aftertalk`):** Builds from source (requires Swift 6.2+, `sdl3`, `libgl`, `libpng`, and `fuse3`).
- **`PKGBUILD-bin` (`aftertalk-bin`):** Packages the prebuilt release tarball (`AfterTalk-<version>-linux-<arch>.tar.gz`) without needing a Swift toolchain.

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk/packaging/arch
makepkg -si
```

The install script automatically runs `setcap cap_net_raw,cap_net_admin=eip` for rootless Ethernet AppleTalk, installs the desktop entry and icons, and picks up Omarchy’s active theme accent color when **System** is selected under **Settings → Application → Appearance**.

## Verify downloads

Every release includes `SHA256SUMS.txt`. Check your download before installing:

```bash
# Linux
sha256sum -c SHA256SUMS.txt --ignore-missing

# macOS
shasum -a 256 -c SHA256SUMS.txt --ignore-missing
```

## Updates

- **macOS:** Signed `.dmg` builds check for and install updates automatically via **Sparkle 2**. Open **Settings → Application → General → Software Update** to toggle **Check for updates automatically** or click **Check Now…** (also available from the toolbar menu under **Check for Updates…**).
- **Linux (APT & Pacman):** Upgrade through your system package manager (`sudo apt update && sudo apt upgrade` or `sudo pacman -Syu`). AppImage and tarball installs check GitHub Releases and print channel-specific upgrade instructions.
- **Terminal:** Run [`aft update`](/AfterTalk/docs/cli/#aft-update--check-for-updates) (add `--json` for scripts). Set `AFTERTALK_NO_UPDATE_CHECK=1` to disable all update checks.

## Appearance & Customize Toolbar

Open **Settings → Application → Appearance** to customize the desktop app:

- **Theme:** Choose **System**, **Light**, or **Dark** Platinum chrome.
- **Platinum Variation:** Select **System** (follows your macOS accent color, or Linux Omarchy/GNOME desktop accent with a **Refresh** button) or any of the 21 classic Mac OS 9 highlight schemes (`Silver`, `Lavender`, `Bondi`, `French Blue`, `Crimson`, `Emerald`, `Gold`, `Poppy`, `Teal`, and more).
- **Customize Toolbar…:** Pin which of the 10 service buttons always appear in the toolbar (`File Sharing`, `Print Server`, and `Peers` are pinned by default; unchecked services still appear automatically while running). Click **Reset to Defaults** to restore the default set.

Startup options (**Launch AfterTalk automatically at login**, **Open AfterTalk window on launch**, and **Start in compact toolbar mode**) live under **Settings → Application → General**.

## Privacy & crash reports

AfterTalk collects minimal, privacy-preserving diagnostics that can be turned off at any time under **Settings → Application → General → Privacy**:

- **Send anonymous telemetry:** Sends anonymous launch and 24-hour heartbeat signals (app version, OS version, and CPU architecture) to TelemetryDeck with no personal data or IP addresses stored.
- **Send anonymous crash reports:** Sends anonymized crash stack traces (with file paths, IP addresses, server names, and personal data scrubbed) to Sentry when AfterTalk crashes.

To opt out via environment variables (for CLI scripts, headless daemons, or managed deployments):

- `AFTERTALK_NO_TELEMETRY=1` or `DO_NOT_TRACK=1` — disables both telemetry and crash reports.
- `AFTERTALK_NO_CRASH_REPORTS=1` — disables crash reports only.

## Build from source

Building AfterTalk requires **Swift 6.2 or later** (on **macOS 15 or later**, or Linux).

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build -c release --product aft
```

The compiled CLI is placed at `.build/release/aft`.

- **macOS app with Finder support (macOS 26+):** Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), run `xcodegen generate`, and build the `AfterTalk` scheme in `AfterTalk.xcodeproj`.
- **macOS 15+ SwiftPM build (CLI + desktop app without Finder FSKit):** Run `swift build -c release` directly.
- **Linux desktop app:** Install the development packages for SDL3, OpenGL, `libpng`, and `fuse3`, then run `swift build -c release` to build both `aft` and the desktop app.
- **Linux raw Ethernet permissions (source builds only):** Prebuilt `.deb` and Arch packages grant network capabilities automatically on install. If you built from source on Linux and want rootless native Ethernet AppleTalk, grant capabilities to your compiled binary:

```bash
sudo setcap cap_net_raw,cap_net_admin=eip .build/release/aft
```

For WebAssembly builds, see [WebAssembly](/AfterTalk/docs/embed/). For all command-line subcommands, see the [CLI reference](/AfterTalk/docs/cli/). Once installed, continue with [Connecting vintage Macs](/AfterTalk/docs/transports/) or [Quick start](/AfterTalk/docs/start/).
