---
title: Network Map
description: See every Mac, server and printer on your networks in one picture, and open, control or copy files to them from there.
---

The **Network Map** is the first thing you see when you open AfterTalk. It shows your computer at the top, the networks it’s connected to below that, and the vintage Macs, file servers and printers found on each one. If you’ve switched to the [Chooser](/AfterTalk/docs/chooser/), press **⌘1** to come back.

![AfterTalk’s Network Map with this computer at the top, Ethernet, LocalTalk and a linked friend below it, and the Macs and printers on each network](/AfterTalk/gui/light/network-map.png)
![AfterTalk’s Network Map with this computer at the top, Ethernet, LocalTalk and a linked friend below it, and the Macs and printers on each network](/AfterTalk/gui/dark/network-map.png)

*The Network Map in AfterTalk*

Devices appear by themselves as AfterTalk finds them. Press **⌘R** to scan again. Networks with nothing on them and friends who are offline are left out, so if a Mac is missing, see [Troubleshooting](/AfterTalk/docs/troubleshooting/#the-mac-is-missing-from-the-chooser).

## Open something on the map

- **Click a small icon** under a Mac’s name to use that service, such as file sharing, remote control or Program Linking.
- **Right-click** a device to see everything you can do with it, from sending it your clipboard to watching its traffic in [Packet Monitor](/AfterTalk/docs/network-tools/#packet-monitor).
- **Double-click** a device for [Get Info](/AfterTalk/docs/chooser/#remote-computer-get-info-i), which tells you what the Mac is, what it’s running and what it offers.

## Drag-and-drop onto map nodes

You can drag files and folders onto the map from Finder, your Linux file manager, or any file window in AfterTalk. What happens depends on where you drop them:

- **On a Mac or file server:** AfterTalk copies the files there, with their resource forks and Finder information. If more than one disk is available, it asks which to use. If the Mac offers only Apple Network Assistant, **Copy Items** opens instead.
- **On a printer:** The Print dialog opens for that printer. You can drop PDF, PostScript, text and image files. If you drop several, they print one after another.
- **On your own computer:** A disk image opens so you can browse it, and an archive such as a `.sit` or `.hqx` opens so you can look inside. While File Sharing is on, AfterTalk offers to share the disk image, and copies ordinary files into your shared folder.

![A file being dragged onto a Quadra 800 on the Network Map, with the label Upload to Quadra 800](/AfterTalk/gui/light/network-map-drop.png)
![A file being dragged onto a Quadra 800 on the Network Map, with the label Upload to Quadra 800](/AfterTalk/gui/dark/network-map-drop.png)

*Dropping files on a Mac to copy them there*

## Read the map

The lines show how each network is connected:

- **Solid:** a network your computer is attached to.
- **Dashed:** a direct connection to somewhere else, such as a linked friend, an AURP router or a Mac that has dialed in.
- **Dotted:** a friend you’re connected to through a relay server, because a direct connection wasn’t possible.

A light in the corner of each device blinks green when it sends and amber when it receives. Small squares travel along the lines to show where the traffic is going, including between two vintage Macs when AfterTalk can see it.

![The Network Map with green and amber activity lights and small squares moving along the lines between devices](/AfterTalk/gui/light/network-map-activity.png)
![The Network Map with green and amber activity lights and small squares moving along the lines between devices](/AfterTalk/gui/dark/network-map-activity.png)

*Traffic on the Network Map*

## Networks behind a router

When another AppleTalk router is on your network, the map shows it there, with the Macs behind it below. To hide them, click the triangle on the router’s card. If the router leads to three or more zones, the map lists the zones first, and you open one to see what’s in it.

If you’ve set up three or more [AURP tunnels](/AfterTalk/docs/routing/#aurp-tunnels), for GlobalTalk for example, they share one card called **AURP Tunnels**. It tells you how many zones and devices there are. Click its triangle to list the zones, then open a zone to see its Macs and printers. While the map is open, AfterTalk looks into one zone after the other, so a large network takes a minute or two to fill in.

![The Network Map with the AURP Tunnels card open, showing its zones, and the Macs of one of them](/AfterTalk/gui/light/network-map-tunnels.png)
![The Network Map with the AURP Tunnels card open, showing its zones, and the Macs of one of them](/AfterTalk/gui/dark/network-map-tunnels.png)

*Zones behind three AURP tunnels*

To give the card a name of your own, right-click it and choose **Rename...**. AfterTalk remembers the name and which cards you left open. While a card is closed, traffic to the Macs inside it shows on the card.

## Change a device’s icon

AfterTalk picks an icon that matches the model when it can tell, and one that fits the system version when it can’t. To choose your own, double-click the device and click its icon in **Get Info**.

![The Choose Icon dialog with pictures of vintage Macs and printers](/AfterTalk/gui/light/choose-icon.png)
![The Choose Icon dialog with pictures of vintage Macs and printers](/AfterTalk/gui/dark/choose-icon.png)

*Choosing an icon*

## Find network games

When someone on your network, or a linked friend, is hosting an AppleTalk game such as Marathon, Bolo, Spectre Supreme, NetTrek or Warcraft II, a joystick appears under their Mac. Point to it to see which game it is. **Get Info** shows how quickly that Mac responds and warns you if the connection is likely to cause stalls.

![The Network Map with joystick icons under a Quadra 800 hosting Bolo and a PowerBook G3 hosting Marathon 2](/AfterTalk/gui/light/network-map-games.png)
![The Network Map with joystick icons under a Quadra 800 hosting Bolo and a PowerBook G3 hosting Marathon 2](/AfterTalk/gui/dark/network-map-games.png)

*Two Macs hosting games*

## Move around

The buttons in the bottom-left corner arrange the map from top to bottom or from left to right, and zoom in and out. You can also:

- Drag an empty area to move the map, or double-click it to fit everything in the window.
- Zoom with a pinch on a trackpad, or hold **⌘** (**Ctrl** on Linux) and scroll. The keys **+** and **-** work too, and **0** fits the map to the window.
- Use the keyboard: the arrow keys move between devices, **Tab** also steps through their small icons, and **Return** opens the selected one. **Space** opens or closes a card with a triangle, as **⌘→** and **⌘←** do. **Shift-F10** opens its menu and **Escape** clears the selection.

The toolbar above the map is the same in every view. See [Customization](/AfterTalk/docs/customization/#toolbar) to choose its buttons.
