---
title: NetBoot
description: Start a compatible PowerPC Mac or Apple IIgs / Apple IIe from a system image on your network.
---

AfterTalk can start compatible **New World PowerPC Macs** (via ProxyDHCP BSDP, TFTP, and AFP-over-TCP) and **Apple IIgs / Apple IIe Workstation Card** machines (via the `a2boot` AppleTalk NBP/ATP responder and paired AFP 1.1/2.0 server with ProDOS metadata) from your network with zero floppy rot.

## PowerPC Macs (BSDP / TFTP / AFP)

AfterTalk keeps each booting Mac’s changes in a separate per-client shadow file, so the shared system image itself stays unchanged. The server keeps shadow files for up to 256 Macs and never deletes one that has been written to or whose folder holds other files; delete old `client-…` folders yourself to make room.

1. Connect the Mac and the computer running AfterTalk to the same Ethernet network. For a standard NetBoot setup, leave your network’s DHCP server running to assign addresses.
2. On the host, put a compatible `.nbi` bundle or a matching `Mac OS ROM` file and `.img` system disk image in your NetBoot images folder.
3. Open **Settings → NetBoot → PowerPC Macs**. Click **Choose…** beside **Images Folder** and select the folder. Click **Rescan** and check the **NetBoot Images** list for the expected system.
4. Set **Server IP** to the host’s address on that Ethernet network. Check that AfterTalk can use UDP ports `67` and `69` and TCP port `548`. The host may require special permission to open these ports.

![NetBoot settings in AfterTalk showing the PowerPC Macs tab with two discovered Mac OS 9 NetBoot images and BSDP, TFTP, AFP, and a2boot running](/AfterTalk/gui/light/netboot.png)
![NetBoot settings in AfterTalk showing the PowerPC Macs tab with two discovered Mac OS 9 NetBoot images and BSDP, TFTP, AFP, and a2boot running](/AfterTalk/gui/dark/netboot.png)

*NetBoot settings — PowerPC Macs tab in AfterTalk*

Click **Start** in NetBoot settings, then **Activity…**. Hold **N** as you power on the Mac, or select **Network Disk** in the **Startup Disk** control panel and click **Restart**. Watch **NetBoot Activity** for the Mac’s request, the transfer of its startup files, and the connection to its system disk.

![The Startup Disk control panel on Mac OS 9.2.2 with Network Disk selected for NetBoot](/AfterTalk/classic/startup-disk.png)

*Selecting Network Disk in the Mac OS 9.2.2 Startup Disk control panel*

Some early iMac G3 and blue-and-white Power Mac G3 models need NetBoot 1.0. For those machines, stop the server, select **Enable filtered NetBoot 1.0 BOOTP responder** and enter a reservation in **MAC=IP List**. Use an unused address outside your DHCP pool, check the subnet mask and restart the server.

## Apple IIgs & Apple IIe (`a2boot` / ProDOS & GS/OS)

AfterTalk implements the Apple II Workstation Card and Apple IIgs ROM 01/03 diskless boot protocol (`a2boot`) over AppleTalk NBP and ATP (default DDP socket `3`), paired with AfterTalk’s built-in AppleTalk AFP 1.1/2.0 server (`ProDOS Info` + `HasConfigInfo`). It works over **TashTalk** USB LocalTalk, zero-privilege **LToUDP** (e.g., GSport / KEGS), or **EtherTalk** — with no Linux kernel `atalkd` required.

1. Place your AppleShare Stage 0–2 boot block files in a boot folder (for example `~/NetBoot/a2boot`):
   - `ProDOS16 Boot Blocks` — advertised as NBP `Apple //gs` (Apple IIgs Stage 0/1)
   - `Apple //e Boot Blocks` (or Netatalk’s `Apple :2f:2fe Boot Blocks`) — advertised as NBP `Apple //e Boot` (Apple IIe Workstation Card / Mac LC //e Card)
   - `ProDOS16 Image` — advertised as NBP `ProDOS16 Image` (Apple IIgs Stage 2 “Fizzy”)
2. Place your ProDOS 8 or GS/OS startup files in an `A2FILES` subfolder (or choose a custom **Volume Folder**). Without either, the boot folder itself is shared read-only. The volume is named `A2BOOT`; if you change that, ProDOS 8 needs a letter followed by up to 14 letters, digits or periods.

   To start ProDOS 8, each user needs a startup settings file at `USERS/<name>/SETUP/ATINIT`, where the folder for guests is literally named `<ANY USER>`. The file names the program to start, such as `/A2BOOT/BASIC.SYSTEM`.
3. Open **Settings → NetBoot → Apple IIgs / IIe**, select **Enable Apple IIgs / Apple IIe NetBoot (a2boot over AppleTalk ATP)**, pick your **Boot Folder** and AppleTalk **Interface**, and click **Rescan** to verify the Stage 0–2 boot files.
4. Keep **Pair AppleTalk AFP 1.1/2.0 startup volume (ProDOS Info + HasConfigInfo)** checked. With **Allow Guest** checked and **Username** / **Password** left blank, the startup volume advertises strictly Guest (`No User Authent`) with no built-in fallback user. To require authenticated login instead, uncheck **Allow Guest** and enter a custom non-default **Username** and **Password** (up to 8 ASCII characters, stored in Keychain / encrypted vault). Click **Start**, and in the Apple IIgs Control Panel → **Slots** set **Slot 1** (or **Slot 2**) to **AppleTalk**, **Slot 7** to **AppleTalk**, and **StartUp** to **AppleTalk**.

> **Live-verified on Apple IIgs ROM 03:** Diskless `a2boot` Stage 0–2 (`ProDOS16 Boot Blocks` + `ProDOS16 Image`) through *File Server Log On V1.5*, AFP 2.0 Guest login, `ATINIT` startup, `BASIC.SYSTEM` boot, `CAT` listing, and bidirectional ProDOS file reads/writes have been verified live end-to-end in headless GSport over LToUDP (`239.192.76.84:1954`).

![NetBoot settings in AfterTalk showing the Apple IIgs / IIe tab with a2boot NBP/ATP configuration and Stage 0–2 boot block files](/AfterTalk/gui/light/netboot-apple2.png)
![NetBoot settings in AfterTalk showing the Apple IIgs / IIe tab with a2boot NBP/ATP configuration and Stage 0–2 boot block files](/AfterTalk/gui/dark/netboot-apple2.png)

*NetBoot settings — Apple IIgs / IIe (`a2boot`) tab in AfterTalk*

## Monitor live boot activity

Open **NetBoot Activity** (click **Activity…** in Settings) to watch PowerPC BSDP/BOOTP, TFTP, and Apple II `a2boot` Stage 0–2 boot transfers in real time, and filter by protocol (`All`, `BSDP`, `TFTP`, `NetBoot 1.0`, or `Apple II`).

![NetBoot Activity window in AfterTalk showing live a2boot, TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/light/netboot-activity.png)
![NetBoot Activity window in AfterTalk showing live a2boot, TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/dark/netboot-activity.png)

*NetBoot Activity tracking PowerPC BSDP/TFTP and Apple II `a2boot` transfers*

## Run from Terminal

To inspect discovered PowerPC `.nbi` bundles and Apple II `a2boot` files before starting the server:

```bash
aft netboot list --images-dir ~/NetBoot
```

To run standalone Apple IIgs / Apple IIe diskless NetBoot over TashTalk or LToUDP (without binding privileged UDP ports `67`/`69`):

```bash
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot --interface ltoudp
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot --interface tashtalk:/dev/cu.usbserial-FT1234
```

See [`aft netboot`](/AfterTalk/docs/cli/#aft-netboot--classic-mac--apple-ii-netboot-server) in the [CLI reference](/AfterTalk/docs/cli/) for every PowerPC and Apple II option.
