---
title: Quick start
description: Download AfterTalk, finish Setup Assistant, and make your first connection to a vintage Mac.
---

Install AfterTalk on your Mac or Linux computer, connect your vintage Mac, and transfer your first files.

## 1. Download and install

Download AfterTalk from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases):

- **macOS 26 or later (Apple Silicon & Intel)** — Open `AfterTalk-<version>-macOS.dmg`, drag **AfterTalk** to Applications and open it. (On macOS 15+, see [Build from source](/AfterTalk/docs/install/#build-from-source).)
- **Debian, Ubuntu & Raspberry Pi OS** — Add AfterTalk’s self-hosted APT repository (not in upstream Debian/Ubuntu repos) and install `aftertalk` (desktop + CLI) or `aftertalk-cli` (headless CLI only), or download a `.deb` from GitHub Releases. See [Debian, Ubuntu & Raspberry Pi OS](/AfterTalk/docs/install/#debian-ubuntu--raspberry-pi-os) for the exact repository setup steps.
- **Arch Linux & Omarchy** — Add AfterTalk’s self-hosted Pacman repository (`[aftertalk]`) and install `aftertalk` with `pacman`. See [Arch Linux and Omarchy](/AfterTalk/docs/install/#arch-linux-and-omarchy-pacman).
- **Linux AppImage or source builds** — Portable AppImage (`x86_64` / `aarch64`) and Swift 6.2+ source builds are also available.

Need full repository setup commands, checksum verification, build-from-source instructions, or update options? See [Installation](/AfterTalk/docs/install/).

## 2. Finish Setup Assistant

1. In **Setup Assistant**, click **Continue**. On macOS, install the **AfterTalk Helper** under **System Integration** so AfterTalk can use physical Ethernet for AppleTalk.
2. Choose any services you want to start right away (file sharing, virtual printers, or Retro Proxy). If you only want to browse a vintage Mac’s disk first, leave them off.
3. Click **Finish**. You can reopen the assistant anytime from **File → Setup Assistant…**.

![AfterTalk Setup Assistant welcome window listing the guided setup steps](/AfterTalk/gui/light/wizard-welcome.png)
![AfterTalk Setup Assistant welcome window listing the guided setup steps](/AfterTalk/gui/dark/wizard-welcome.png)

*AfterTalk Setup Assistant*

## 3. Connect your vintage Mac

Connect over Ethernet, a TashTalk USB LocalTalk adapter, LocalTalk over UDP (for emulators), or TCP/IP — see [Connections](/AfterTalk/docs/transports/) for wiring and setup details.

## 4. Pick your first task

- **Browse a vintage Mac’s files:** Turn on file sharing on the Mac, then [connect to it as a client in AfterTalk](/AfterTalk/docs/file-sharing/#as-a-client).
- **Share a folder to the vintage Mac:** [Run AfterTalk as an AppleShare server](/AfterTalk/docs/file-sharing/#as-a-server) so your folder appears in the Mac’s Chooser.
- **Browse modern websites or print:** Try [Retro Proxy](/AfterTalk/docs/retro-proxy/) or [Printing](/AfterTalk/docs/printing/).
