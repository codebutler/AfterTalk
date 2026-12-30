---
title: Quick start
description: Download AfterTalk, finish Setup Assistant, and make your first connection to a vintage Mac.
---

Install AfterTalk on your Mac or Linux computer, connect your vintage Mac, and transfer your first files.

## 1. Download and install

Follow the [Installation guide](/AfterTalk/docs/install/) to install AfterTalk on macOS or Linux.

## 2. Finish Setup Assistant

1. In **Setup Assistant**, click **Continue**. On macOS, install the **AfterTalk Helper** under **System Integration** so AfterTalk can use physical Ethernet for AppleTalk.
2. Choose any services you want to start right away (file sharing, virtual printers, or Retro Proxy). If you only want to browse a vintage Mac’s disk first, leave them off.
3. Click **Finish**. You can reopen the assistant anytime from **File → Setup Assistant…**.

![AfterTalk Setup Assistant welcome window choosing between setting up this computer or connecting to a remote host](/AfterTalk/gui/light/wizard-welcome.png)
![AfterTalk Setup Assistant welcome window choosing between setting up this computer or connecting to a remote host](/AfterTalk/gui/dark/wizard-welcome.png)

*AfterTalk Setup Assistant*

## 3. Connect your vintage Mac

Connect over Ethernet, a TashTalk USB LocalTalk adapter, LocalTalk over UDP (for emulators), or TCP/IP — see [Connections](/AfterTalk/docs/transports/) for wiring and setup details.

## 4. Explore the AfterTalk window

AfterTalk opens to a single Platinum window with an icon-only top toolbar and a live **Network Map** showing your local ports, peers, routers, vintage Macs, and AppleTalk printers at a glance:

- **Top toolbar:** Click **Connect to Server…** (**⌘K**) for direct TCP/IP or AppleTalk connections, **Mounts** to view or reveal mounted volumes, **Utilities** for diagnostic tools, Program Linking, Script Editor, and LaserWriter Utility, and 1:1 service buttons for your hosted services (running services display in full color; a small top-right status dot appears only when a service is stopped, starting, or has an error).
- **Map & Chooser views:** Switch between [Network Map](/AfterTalk/docs/network-map/) (**⌘1**) and the classic [Chooser](/AfterTalk/docs/chooser/) (**⌘2**) using the toggle on the right side of the toolbar, or press **⌘0** (or click the titlebar zoom box) to collapse into compact mini toolbar mode.

![AfterTalk main window showing the unified icon-only top toolbar and live 3-level orthogonal Network Map across EtherTalk, LocalTalk, and Internet Peering](/AfterTalk/gui/light/network-map.png)
![AfterTalk main window showing the unified icon-only top toolbar and live 3-level orthogonal Network Map across EtherTalk, LocalTalk, and Internet Peering](/AfterTalk/gui/dark/network-map.png)

*AfterTalk’s main window with the unified toolbar and live Network Map*

## 5. Pick your first task

- **Browse a vintage Mac’s files:** Turn on file sharing on the Mac, then click it on the **Network Map** or [connect to it as a client in AfterTalk](/AfterTalk/docs/file-sharing/#as-a-client).
- **Share a folder or disk image to the vintage Mac:** [Run AfterTalk as an AppleShare server](/AfterTalk/docs/file-sharing/#as-a-server) so your folders and classic disk images appear in the Mac’s Chooser.
- **Browse modern websites or print:** Try [Retro Proxy](/AfterTalk/docs/retro-proxy/) or [Printing](/AfterTalk/docs/printing/).
