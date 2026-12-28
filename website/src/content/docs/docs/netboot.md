---
title: NetBoot
description: Start a compatible PowerPC Mac from a system image on your network.
---

AfterTalk can start compatible PowerPC Macs from a system image on your network instead of their internal disks. It keeps each Mac’s changes in a separate file, so the image itself stays unchanged.

## Prepare a startup image

1. Connect the Mac and the computer running AfterTalk to the same Ethernet network. For a standard NetBoot setup, leave your network’s DHCP server running to assign addresses.
2. On the host, put a compatible `.nbi` bundle or a matching `Mac OS ROM` file and `.img` system disk image in your NetBoot images folder.
3. Open **Settings → NetBoot**. Click **Choose…** beside **Images Folder** and select the folder. Click **Rescan** and check the **NetBoot Images** list for the expected system.
4. Set **Server IP** to the host’s address on that Ethernet network. Check that AfterTalk can use UDP ports `67` and `69` and TCP port `548`. The host may require special permission to open these ports.

![NetBoot settings in AfterTalk showing two discovered Mac OS 9 PowerPC NetBoot images with BSDP, TFTP, and AFP running](/AfterTalk/gui/light/netboot.png)
![NetBoot settings in AfterTalk showing two discovered Mac OS 9 PowerPC NetBoot images with BSDP, TFTP, and AFP running](/AfterTalk/gui/dark/netboot.png)

*NetBoot settings in AfterTalk*

## Start the Mac

Click **Start** in NetBoot settings, then **Activity…**. Hold **N** as you power on the Mac, or select **Network Disk** in the **Startup Disk** control panel and click **Restart**. Watch NetBoot Activity for the Mac’s request, the transfer of its startup files and the connection to its system disk.

![NetBoot Activity window in AfterTalk showing live TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/light/netboot-activity.png)
![NetBoot Activity window in AfterTalk showing live TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/dark/netboot-activity.png)

*NetBoot Activity tracking BSDP, NetBoot 1.0, and TFTP transfers*

![The Startup Disk control panel on Mac OS 9.2.2 with Network Disk selected for NetBoot](/AfterTalk/classic/startup-disk.png)

*Selecting Network Disk in the Mac OS 9.2.2 Startup Disk control panel*

Some early iMac G3 and blue-and-white Power Mac G3 models need NetBoot 1.0. For those machines, stop the server, select **Enable filtered NetBoot 1.0 BOOTP responder** and enter a reservation in **MAC=IP List**. Use an unused address outside your DHCP pool, check the subnet mask and restart the server.

## Inspect images from Terminal

To check which systems AfterTalk recognizes before starting the server, run this with your images folder.

```bash
aft netboot list --images-dir ~/NetBoot
```

See [`aft netboot`](/AfterTalk/docs/cli/#aft-netboot--classic-mac-netboot-1020-server) in the [CLI reference](/AfterTalk/docs/cli/) for serving NetBoot 1.0/2.0 and inspecting client shadow images.
