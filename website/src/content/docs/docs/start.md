---
title: "Installation"
description: "Install AfterTalk and find your first vintage Mac on the network."
---

Install AfterTalk on your modern Mac, Linux PC or Raspberry Pi. Then open the Chooser and look for your vintage Mac.

Choose a package from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases) and check the download against the release’s SHA256SUMS.txt. For a Raspberry Pi without a display, choose the command-line package.

## Choose a package

- **macOS 14 or later** — Open the signed and notarized disk image and drag AfterTalk to Applications. The desktop uses Metal. The app includes `aft` in Contents/MacOS. [Finder mounts](/AfterTalk/docs/mounts/) require macOS 26 or later.
- **Debian and Raspberry Pi OS** — Install the desktop `aftertalk` or headless `aftertalk-cli` package with your package manager. Use arm64 on a 64-bit Pi and amd64 on Intel or AMD. The prebuilt packages require glibc 2.36 or later.
- **Arch Linux** — In [packaging/arch](https://github.com/codebutler/AfterTalk/tree/main/packaging/arch), run `makepkg -si`. Launch AfterTalk from your desktop.
- **AppImage** — Where provided, mark the image executable and launch it. Builders can request this format with `scripts/package-linux.sh --appimage` and appimagetool.

The Linux desktop uses SDL3 with Wayland or X11, OpenGL 3.3 and libpng. Raspberry Pi 4 and 5 can fall back to OpenGL ES 3.0. Install FUSE 3 for Linux mounts.

![AfterTalk on Linux under Sway](/AfterTalk/gui/light/aftertalk-linux.png)
![AfterTalk on Linux under Sway](/AfterTalk/gui/dark/aftertalk-linux.png)

*AfterTalk on native Wayland under Sway*

## Connect the computers

1. Plug both computers into the same Ethernet network. For a VM, choose a network that carries Ethernet frames. An IP-only NAT connection won’t carry AppleTalk broadcasts.
2. On the Classic Mac, open **Control Panels → AppleTalk** and choose Ethernet. Older systems use **Network → EtherTalk**. Open **Chooser** and make AppleTalk active.
3. If AppleShare is missing from Chooser, check for the AppleShare extension in the System Folder. Enable it in Extensions Manager if available, then restart.
4. In AfterTalk, choose **File → Setup Assistant**. Review the services before starting them. Leave the router off on an existing routed network and enable only the services you need.
5. In **Settings → Network**, select the interface connected to the Mac. Allow the helper to access Ethernet on macOS. On Linux, use the package’s network capabilities for raw Ethernet.

![AppleTalk and Extensions Manager in System 7.5.5 Control Panels](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/03-sys755-control-panels.png)

*AppleTalk and Extensions Manager in System 7.5.5 Control Panels*

## Check discovery

Turn on [File Sharing](/AfterTalk/docs/file-sharing/) on the classic machine, then look for its name in AfterTalk’s Chooser. From a terminal, replace `en0` with your Ethernet interface.

```sh
aft talk discover --interface en0
```

No results? Check the selected zone and the network interface on each computer. For an emulator using LocalTalk over UDP, try `aft talk discover --ltoudp` instead. For a server with AFP over TCP, [connect by IP address](/AfterTalk/docs/cli/) even if discovery is unavailable.

## Build from source

Install Swift 6.2 or later. The following builds the CLI on either platform.

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build --product aft
export PATH="$PWD/.build/debug:$PATH"
```

For the signed macOS app with its helper and FSKit extension, install XcodeGen, run `xcodegen generate`, then open the generated project in Xcode and build the AfterTalk scheme. For more build options, see the [technical reference](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md).
