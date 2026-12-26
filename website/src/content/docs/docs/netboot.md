---
title: "NetBoot 2.0"
description: "Start a New World PowerPC Mac from a Mac OS 9 network image."
---

NetBoot lets a compatible PowerPC Mac load its startup files over Ethernet. Supply your own Mac OS ROM and system image. Each client gets a writable shadow file for its changes.

![Boot images and server settings in AfterTalk](/AfterTalk/gui/light/08-netboot.png)
![Boot images and server settings in AfterTalk](/AfterTalk/gui/dark/08-netboot.png)

*Boot images and server settings in AfterTalk*

## Prepare the server

1. Use an isolated wired network with a DHCP server. The default NetBoot 2.0 service supplies boot information alongside DHCP. Keep the older NetBoot 1.0 option off unless the client needs it.
2. Put a compatible `.nbi` bundle or a boot set containing `Mac OS ROM` and a system `.img` in a folder such as `~/NetBoot`. Leave space for client shadows.
3. Choose that folder in **Settings → NetBoot** and check that the image appears. If another AFP service is listening on TCP 548, stop it before starting the integrated server.
4. Start NetBoot and open **NetBoot Activity**. Alternatively, list the images and run the service from a terminal. Binding UDP 67 and 69 may require elevated privileges.

```sh
aft netboot list --images-dir "$HOME/NetBoot"
sudo aft netboot serve --images-dir "$HOME/NetBoot"
```

## Boot the client

Connect a supported New World Mac by Ethernet. Hold **N** during startup. Watch for a boot request, a ROM download and an AFP connection, in that order.

![Mac OS 9 starting over the network](/AfterTalk/test-matrix/artifacts/20261226-socket-vmnet-netboot/04-netboot-macos9-starting-up.png)

*Mac OS 9 starting over the network*

![The Mac OS 9 NetBoot desktop with the network startup disk open](/AfterTalk/test-matrix/artifacts/20261226-socket-vmnet-netboot/05-netboot-macos9-desktop.png)

*The Mac OS 9 NetBoot desktop with the network startup disk open*

If no request appears, check the network segment and firmware support. If the ROM loads but startup stalls, check the image’s compatibility with the Mac and access to TCP 548. Shut down the clients before stopping the server.
