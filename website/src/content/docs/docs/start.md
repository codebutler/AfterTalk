---
title: "Installation"
description: "Install AfterTalk on macOS, Linux or Raspberry Pi and find a Classic Mac on your network."
---

Use AfterTalkGUI to browse a network from the Chooser. For a Raspberry Pi with no display, install the `aft` command-line tool.

![AfterTalk Setup Assistant on macOS](/AfterTalk/gui/light/01-wizard-welcome.png)
![AfterTalk Setup Assistant on macOS](/AfterTalk/gui/dark/01-wizard-welcome.png)

*AfterTalk Setup Assistant on macOS*

## Build from source

Install Swift 6.2 or later. On Linux, install SDL3, OpenGL and libpng development files for the GUI, plus FUSE 3 for mounts. On macOS, use macOS 14 or later for the GUI and CLI.

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift build --product aft
export PATH="$PWD/.build/debug:$PATH"
swift run AfterTalkGUI
```

On a headless machine, omit the last line. For the full macOS app with its helper and FSKit extension, install XcodeGen, run `xcodegen generate`, then open `AfterTalk.xcodeproj` and build the AfterTalk scheme with signing configured.

## Package options

When a matching package is available on [GitHub Releases](https://github.com/codebutler/AfterTalk/releases), use the instructions for your platform.

- **macOS** — Open the disk image and copy AfterTalk to Applications. Finder mounts require macOS 26 and the signed extension. For the standalone Platinum interface on macOS 14 or later, run `swift run AfterTalkGUI` in the checkout.
- **Debian or Raspberry Pi OS** — Choose the desktop `aftertalk` package or the smaller `aftertalk-cli` package. Use `arm64` on a 64-bit Pi and `amd64` on Intel or AMD. Run `sudo apt install ./package.deb` with the downloaded filename. The desktop package needs SDL3, OpenGL, libpng and FUSE 3.
- **Arch Linux** — From the repository, run `cd packaging/arch` followed by `makepkg -si`. Launch `AfterTalkGUI` from your desktop.

![AfterTalkGUI running in a native Wayland session under Sway](/AfterTalk/test-matrix/artifacts/20261226-linux-wasm/wayland-sway-multiwindow.png)

*AfterTalkGUI running in a native Wayland session under Sway*

## Connect the computers

1. Plug both computers into the same Ethernet network. For a VM, choose a network that carries Ethernet frames. An IP-only NAT connection won’t carry AppleTalk broadcasts.
2. On the Classic Mac, open **Control Panels → AppleTalk** and choose Ethernet. Older systems use **Network → EtherTalk**. Open **Chooser** and make AppleTalk active.
3. If AppleShare is missing from Chooser, check for the AppleShare extension in the System Folder. Enable it in Extensions Manager if available, then restart.
4. In AfterTalkGUI, choose **File → Setup Assistant**. Review the services before starting them. Leave the router off on an existing routed network and enable only the services you need.
5. In **Settings → Network**, select the interface connected to the Mac. Allow the helper to access Ethernet on macOS. On Linux, use the package’s network capabilities for raw Ethernet.

![AppleTalk and Extensions Manager in System 7.5.5 Control Panels](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/03-sys755-control-panels.png)

*AppleTalk and Extensions Manager in System 7.5.5 Control Panels*

## Check discovery

Turn on [File Sharing](/AfterTalk/docs/file-sharing/) on the classic machine, then look for its name in AfterTalk’s Chooser. From a terminal, replace `en0` with your Ethernet interface.

```sh
aft talk discover --interface en0
```

No results? Check the selected zone and the network interface on each computer. For an emulator using LocalTalk over UDP, try `aft talk discover --ltoudp` instead. For a server with AFP over TCP, [connect by IP address](/AfterTalk/docs/cli/) even if discovery is unavailable.
