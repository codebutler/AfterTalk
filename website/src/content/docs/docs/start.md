---
title: Quick start
description: Download AfterTalk, finish Setup Assistant, and make your first connection to a vintage Mac.
---

Install AfterTalk on your Mac or Linux computer, connect your vintage Mac, and transfer your first files.

## 1. Download and install

Follow the [Installation guide](/AfterTalk/docs/install/) to install AfterTalk on macOS or Linux.

## 2. Finish Setup Assistant

1. In **Setup Assistant**, check the **Computer Name**. Others see it on everything you share and in chats. Then click **Continue**. On macOS, install the **AfterTalk Helper** under **System Integration** so AfterTalk can use physical Ethernet for AppleTalk.
2. Choose any services you want to start right away (file sharing, virtual printers, or Retro Proxy). If you only want to browse a vintage Mac’s disk first, leave them off.
3. On the **Peer Sharing** page, you can already [link up with a friend](/AfterTalk/docs/peers/#link-with-a-friend): click **Copy Invite Link** and send them the link, or paste the one they sent you.
4. On the **Chat** page, choose whether to open a [chat room](/AfterTalk/docs/chat/) on your network and whether to show the Lobby, where you can meet other AfterTalk users. Both are on unless you turn them off.
5. Click **Finish**. You can reopen the assistant anytime from **File → Setup Assistant…**.

![AfterTalk Setup Assistant welcome window choosing between setting up this computer or connecting to a remote host](/AfterTalk/gui/light/wizard-welcome.png)
![AfterTalk Setup Assistant welcome window choosing between setting up this computer or connecting to a remote host](/AfterTalk/gui/dark/wizard-welcome.png)

*AfterTalk Setup Assistant*

## 3. Connect your vintage Mac

Connect over Ethernet, a TashTalk USB LocalTalk adapter, LocalTalk over UDP (for emulators), or TCP/IP — see [Connections](/AfterTalk/docs/transports/) for wiring and setup details.

## 4. Explore the AfterTalk window

The main window shows the [Network Map](/AfterTalk/docs/network-map/): your computer, the networks it’s connected to, and the vintage Macs and printers on them. If you prefer a list, press **⌘2** for the [Chooser](/AfterTalk/docs/chooser/). **⌘1** brings the map back.

On Linux, hold **Ctrl** wherever this guide says **⌘**. If a shortcut also needs **⇧** or **⌥**, use the **Super** (Windows) key instead. While you control another computer, all keys go to that computer.

The toolbar above it has buttons for connecting to a server, for mounted disks and utilities, and for each service you run, such as file sharing.

![AfterTalk main window showing the unified icon-only top toolbar and live 3-level orthogonal Network Map across EtherTalk, LocalTalk, and Peer Sharing](/AfterTalk/gui/light/network-map.png)
![AfterTalk main window showing the unified icon-only top toolbar and live 3-level orthogonal Network Map across EtherTalk, LocalTalk, and Peer Sharing](/AfterTalk/gui/dark/network-map.png)

*AfterTalk’s main window*

## 5. Pick your first task

- **Browse a vintage Mac’s files:** Turn on file sharing on the Mac, then click it on the **Network Map** or [connect to it as a client in AfterTalk](/AfterTalk/docs/file-sharing/#as-a-client).
- **Share a folder or disk image to the vintage Mac:** [Run AfterTalk as an AppleShare server](/AfterTalk/docs/file-sharing/#as-a-server) so your folders and classic disk images appear in the Mac’s Chooser.
- **Browse modern websites or print:** Try [Retro Proxy](/AfterTalk/docs/retro-proxy/) or [Printing](/AfterTalk/docs/printing/).
