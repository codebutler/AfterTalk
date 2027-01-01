---
title: Chooser
description: Find file servers, printers, remote Macs and chat rooms in a list, organized like the Chooser on a classic Mac.
---

AfterTalk’s **Chooser** works like the one in the Apple menu of a classic Mac: pick what you’re looking for on the left, and see what’s on your network on the right. Press **⌘2** to open it, or click its button at the right end of the toolbar. Use it when you’d rather have a list than the [Network Map](/AfterTalk/docs/network-map/).

![AfterTalk’s Chooser with file servers found on the network, AppleTalk zones, and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk’s Chooser with file servers found on the network, AppleTalk zones, and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

## Choose a service

- **AppleShare** lists file servers, whether they use AppleTalk or TCP/IP, and the ones your [linked friends](/AfterTalk/docs/peers/) share with you. Double-click one to sign in and open its disks.
- **Printers** lists AppleTalk printers. Select one to check its status or click **Print File…** to print on it. Right-click a LaserWriter to open [LaserWriter Utility](/AfterTalk/docs/printing/#laserwriter-utility-pap). You’ll also see StyleWriters and LaserWriters 300 that a Mac shares; that Mac does the printing, so it has to stay on.
- **Remote Control** lists the Macs you can control with Apple Network Assistant, Apple Remote Desktop or Timbuktu, and the ones that accept [Program Linking](/AfterTalk/docs/linking/). Click **Observe…** to watch a screen or **Control…** to use it. See [Remote control](/AfterTalk/docs/remote/).
- **Chat** lists [chat rooms](/AfterTalk/docs/chat/), including your own. Double-click one to join.

![The Chooser listing vintage Macs that can be observed and controlled](/AfterTalk/gui/light/remote.png)
![The Chooser listing vintage Macs that can be observed and controlled](/AfterTalk/gui/dark/remote.png)

*Macs you can control, in the Chooser*

If your network has more than one AppleTalk zone, a list of zones appears on the left. Click a zone to see only what’s in it.

## Connect to a server that isn’t listed

Press **⌘K**, or click **Connect to Server…** in the toolbar, and enter the server’s IP address, hostname or AppleTalk address.

If you expected to see the server, check **Settings → Network**. That’s where you choose the networks AfterTalk searches. [Troubleshooting](/AfterTalk/docs/troubleshooting/) covers other causes.

## Saved Servers

AfterTalk remembers each server whose disk you open and lists it under **Saved Servers**, with your user name and, if you chose to save it, your password. Double-click a saved server to connect again. To remove one, right-click it and choose **Forget Server**.

You can also pick a saved server when you set up a [scheduled backup](/AfterTalk/docs/file-sharing/#scheduled-incremental-backups), or when you share a [remote server with your vintage Macs](/AfterTalk/docs/file-sharing/#as-a-server).

## Remote Computer Get Info (`⌘I`)

Select a Mac, server or printer in the Chooser or on the Network Map and press **⌘I** to see what AfterTalk can find out about it:

- **Identity & Network:** its name, zone, addresses, and how quickly it responds.
- **Services & Capabilities:** what it offers, such as file sharing, remote control, Program Linking, printing and games.
- **System & Software:** its model, system version, memory, screen, disks and running programs.

How much you see depends on the Mac. Some of this is only available after you sign in: open the **Actions** menu and choose **Deep Probe…**.

![Get Info for a classic Mac, with its network addresses, services, and system details](/AfterTalk/gui/light/remote-get-info.png)
![Get Info for a classic Mac, with its network addresses, services, and system details](/AfterTalk/gui/dark/remote-get-info.png)

*Get Info for a vintage Mac*

## Use the keyboard

Press the arrow keys to move through the list, or start typing a name to jump to it. **Return** opens the selected item.
