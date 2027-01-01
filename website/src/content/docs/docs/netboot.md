---
title: NetBoot
description: Start a PowerPC Mac or an Apple II from a disk image on your network, without a startup disk.
---

AfterTalk can start a computer over the network, even if it has no working disk of its own. This works with PowerPC Macs that support NetBoot, from the first iMac on, and with the Apple IIgs and the Apple IIe with a Workstation Card.

## PowerPC Macs (BSDP / TFTP / AFP)

Each Mac gets its own copy of any changes it makes, so the disk image itself never changes and several Macs can use it at once.

1. Connect the Mac and the computer running AfterTalk to the same Ethernet network. Leave your router’s DHCP server on.
2. Put a NetBoot image in a folder on your computer. That’s either an `.nbi` folder, or a `Mac OS ROM` file with its `.img` disk image.
3. In AfterTalk, open **Settings → NetBoot → PowerPC Macs**. Click **Choose…** beside **Images Folder**, select the folder and click **Rescan**. Your image should appear under **NetBoot Images**.
4. Set **Server IP** to your computer’s address on that network.
5. Click **Start**. NetBoot uses UDP ports `67` and `69` and TCP port `548`, so your computer may ask for permission.

![NetBoot settings in AfterTalk showing the PowerPC Macs tab with two discovered Mac OS 9 NetBoot images and BSDP, TFTP, AFP, and a2boot running](/AfterTalk/gui/light/netboot.png)
![NetBoot settings in AfterTalk showing the PowerPC Macs tab with two discovered Mac OS 9 NetBoot images and BSDP, TFTP, AFP, and a2boot running](/AfterTalk/gui/dark/netboot.png)

*NetBoot settings for PowerPC Macs*

Now hold down **N** while you switch on the Mac. Or select **Network Disk** in its **Startup Disk** control panel and click **Restart**.

![The Startup Disk control panel on Mac OS 9.2.2 with Network Disk selected for NetBoot](/AfterTalk/classic/startup-disk.png)

*Selecting Network Disk in the Mac OS 9.2.2 Startup Disk control panel*

Some early iMac G3 and blue-and-white Power Mac G3 models need an older version of NetBoot. Stop the server, select **Enable filtered NetBoot 1.0 BOOTP responder** and click **Edit…** beside **Reservations** to add the Mac, with an address that your DHCP server doesn’t give out. Then start the server again.

AfterTalk keeps the changes of up to 256 Macs. It doesn’t delete them, so remove old `client-…` folders yourself when you need the space.

## Apple IIgs & Apple IIe (`a2boot` / ProDOS & GS/OS)

An Apple II can start from AfterTalk over LocalTalk with a [TashTalk adapter](/AfterTalk/docs/transports/#tashtalk-usb-localtalk), or over Ethernet. Emulators such as GSport and KEGS can use LocalTalk over UDP. You need the startup files from Apple’s AppleShare software, which AfterTalk doesn’t include.

1. Put the startup files in a folder, such as `~/NetBoot/a2boot`:

   | File | Used by |
   | --- | --- |
   | `ProDOS16 Boot Blocks` and `ProDOS16 Image` | Apple IIgs |
   | `Apple //e Boot Blocks` | Apple IIe, or a Mac LC with the Apple IIe Card |

   Netatalk’s name for the last one, `Apple :2f:2fe Boot Blocks`, works too.
2. Put the files for ProDOS 8 or GS/OS in a folder named `A2FILES` inside it. This becomes the disk `A2BOOT`, which the Apple II starts from. Without that folder, AfterTalk uses the startup folder itself.
3. For ProDOS 8, each user needs a file at `USERS/<name>/SETUP/ATINIT` on that disk, which names the program to start, such as `/A2BOOT/BASIC.SYSTEM`. For guests, the folder is called `<ANY USER>`, including the brackets.
4. In AfterTalk, open **Settings → NetBoot → Apple IIgs / IIe** and select **Enable Apple IIgs / Apple IIe NetBoot (a2boot over AppleTalk ATP)**. Choose your **Boot Folder** and click **Rescan** to check that the files are found.
5. Leave **Pair AppleTalk AFP 1.1/2.0 startup volume (ProDOS Info + HasConfigInfo)** and **Allow Guest** selected. Guests can read this disk but not change it, because other computers start from it too. To save files on it, enter a **User Name** and a **Password** of up to 8 characters, and log in with them. Clear **Allow Guest** if everyone should need the password.
6. Click **Start**.

On an Apple IIgs, open the Control Panel, choose **Slots**, and set **Slot 1** or **Slot 2**, **Slot 7** and **StartUp** to **AppleTalk**. Then restart it.

If you rename the disk, note that ProDOS 8 allows only 15 characters: a letter, followed by letters, digits or periods.

![NetBoot settings in AfterTalk showing the Apple IIgs / IIe tab with a2boot NBP/ATP configuration and Stage 0–2 boot block files](/AfterTalk/gui/light/netboot-apple2.png)
![NetBoot settings in AfterTalk showing the Apple IIgs / IIe tab with a2boot NBP/ATP configuration and Stage 0–2 boot block files](/AfterTalk/gui/dark/netboot-apple2.png)

*NetBoot settings for the Apple IIgs and IIe*

## See what’s happening

Click **Activity…** to follow a computer as it starts. You’ll see it ask for a server, load its startup files and connect to its disk. If it stops partway, the last entry tells you where.

![NetBoot Activity window in AfterTalk showing live a2boot, TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/light/netboot-activity.png)
![NetBoot Activity window in AfterTalk showing live a2boot, TFTP, BSDP SELECT, BSDP LIST, and NetBoot 1.0 client events](/AfterTalk/gui/dark/netboot-activity.png)

*NetBoot Activity*

## Run from Terminal

Check which images and startup files AfterTalk finds:

```bash
aft netboot list --images-dir ~/NetBoot
```

Serve only Apple II computers, on every network or through a TashTalk adapter. This doesn’t need special permission for ports:

```bash
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot
aft netboot serve --apple2 --boot-dir ~/NetBoot/a2boot --interface tashtalk:/dev/cu.usbserial-FT1234
```

See [`aft netboot`](/AfterTalk/docs/cli/#aft-netboot--classic-mac--apple-ii-netboot-server) in the [CLI reference](/AfterTalk/docs/cli/) for all options.
