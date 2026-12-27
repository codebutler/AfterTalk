---
title: Install AfterTalk
description: Pick a download for your Mac, Linux desktop or Raspberry Pi and make your first connection.
---

Install AfterTalk on your Mac or Linux computer, then make your first connection to a vintage Mac.

## Choose a download

Open [AfterTalk releases](https://github.com/codebutler/AfterTalk/releases) and look under **Assets**.

- **Mac running macOS 14 or later** — Open the Mac disk image (`.dmg`), drag AfterTalk to Applications and open it there.
- **Debian or Raspberry Pi OS** — Open the `aftertalk` desktop package (`.deb`) in your software installer. Pick `arm64` for a 64-bit Pi or `amd64` for an Intel or AMD PC.
- **Linux without a desktop** — Choose `aftertalk-cli` for just the [command-line tools](/AfterTalk/docs/cli/). The Linux downloads also include tar archives for systems that don't use Debian packages.

## Set up the desktop app

1. In **Setup Assistant**, click **Continue**. Under **System Integration**, Mac users can install the helper for physical Ethernet access. You can browse files inside AfterTalk without setting up a Finder mount.
2. Choose the services you want to offer. For a first visit to another Mac's disk, you can leave sharing on your own computer off.
3. Review **Ready to Go** and click **Finish**. On macOS, **File → Setup Assistant…** takes you back through these choices.

## Decide which computer holds the files

- **They're on the vintage Mac.** Turn on file sharing there, then [open its disk in AfterTalk](/AfterTalk/docs/desktop/).
- **They're on this computer.** [Share a folder](/AfterTalk/docs/file-sharing/) so the vintage Mac can open it from its own Chooser.
