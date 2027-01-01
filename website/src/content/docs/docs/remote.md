---
title: Remote control
description: See and control a vintage Mac’s screen, show it yours, chat, copy files and more.
---

AfterTalk shows a vintage Mac’s screen in a window and sends it your clicks and keystrokes. It works with Macs running [Apple Network Assistant](https://macintoshgarden.org/apps/apple-network-assistant-401) 3.6–4.0, [Apple Remote Desktop 1.x](https://macintoshgarden.org/apps/apple-remote-desktop-1) (1.0–1.2), or [Timbuktu Pro](https://macintoshgarden.org/apps/timbuktu-pro-524-60) 3–5 over AppleTalk or IP.

## View or control a Mac

1. On the vintage Mac, turn on access in Network Assistant, Remote Desktop or Timbuktu, and allow what you want to do.
2. In AfterTalk, open **Chooser → Remote Control**. If the Mac isn’t there, click **Refresh**, or **Add IP…** to enter its address.
3. Select the Mac and click **Observe…** to watch its screen or **Control…** to use it. Then sign in.

To disconnect, close the window.

If a Mac offers only **Program Linking…**, you can’t see its screen, but you can [send it AppleScript commands](/AfterTalk/docs/linking/).

![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/light/remote.png)
![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/dark/remote.png)

*Remote Control in AfterTalk’s Chooser*

![Live Remote Control window in AfterTalk displaying a Mac OS 9.2.2 desktop with the single-row icon-only Platinum toolbar for Observe/Control, 1× Screenshot, GIF Recording, Send Keys, Clipboard, Lock Screen, and Actions](/AfterTalk/gui/light/remote-screen.png)
![Live Remote Control window in AfterTalk displaying a Mac OS 9.2.2 desktop with the single-row icon-only Platinum toolbar for Observe/Control, 1× Screenshot, GIF Recording, Send Keys, Clipboard, Lock Screen, and Actions](/AfterTalk/gui/dark/remote-screen.png)

*Controlling a Mac OS 9.2.2 desktop in AfterTalk’s Remote Control window*

## Remote Control toolbar

The buttons above the screen do the following:

- **Observe | Control** switches between watching and controlling without reconnecting. **⌘⇧O** goes back to watching. If a Timbuktu Mac only lets you watch, you can’t switch to **Control**.
- **Screenshot** (**⌘⇧S**) saves the screen as a PNG picture at its original size.
- **GIF Recording** (**⌘⇧R**) records the screen as an animated GIF. Click the button again to stop and save it. A recording can have 600 pictures, which is about 50 seconds of a screen that changes all the time. It then stops by itself and AfterTalk asks where to save it.
- **Keys ▾** sends key combinations that your own computer would otherwise catch, such as **⌘⌥Esc** to force an application to quit or **⌘⇧3** to take a screenshot on the Mac. It also has keys that modern keyboards lack, such as **Help** and **F13**.
- **Clipboard ▾** copies your clipboard to the Mac or the Mac’s clipboard to you. See [Clipboard sync](#clipboard-sync).

Timbuktu windows also have a button for sending a **FlashNote**. Network Assistant and Remote Desktop windows have buttons to lock the screen and for the actions below.

## Remote actions (`Actions…`)

Select a Mac in **Chooser → Remote Control** (or right-click it) and open **Actions…** to run remote administration tools.

### Share Screen (ANA & ARD 1.x)

Show your screen, a single window or a picture on the vintage Mac’s display. Choose what to share and click **Share**. If it’s too slow, pick fewer colors or a lower frame rate.

When you share one window on Linux, the other windows on your screen stay private. With Wayland (Sway or Hyprland), the picture on the Mac stands still while another window covers the shared one, but notifications and menus in front of it can be seen.

![Share Screen dialog in AfterTalk configured to project a modern display to a vintage Mac over Apple Network Assistant](/AfterTalk/gui/light/remote-share-screen.png)
![Share Screen dialog in AfterTalk configured to project a modern display to a vintage Mac over Apple Network Assistant](/AfterTalk/gui/dark/remote-share-screen.png)

*Showing your screen on a vintage Mac*

### Text Chat (ANA & ARD 1.x)

Write back and forth with the person at the Mac. Your messages appear there in a window of their own. Close the window when you’re done.

![Text Chat window in AfterTalk exchanging live messages with a classic Mac](/AfterTalk/gui/light/remote-text-chat.png)
![Text Chat window in AfterTalk exchanging live messages with a classic Mac](/AfterTalk/gui/dark/remote-text-chat.png)

*Chatting with someone at a vintage Mac*

### Copy Items (ANA & ARD 1.x)

Send files and folders to the Mac, even if its File Sharing is off. Under **Place items in**, choose where they go, such as the desktop or the Extensions folder, and choose what happens if an item is already there. Click **Copy**, or **Copy and Open** to open them right away. AfterTalk can unwrap MacBinary and BinHex files on the way.

![Copy Items dialog in AfterTalk pushing a MacBinary file to a vintage Mac’s Desktop Folder while preserving forks](/AfterTalk/gui/light/remote-copy-items.png)
![Copy Items dialog in AfterTalk pushing a MacBinary file to a vintage Mac’s Desktop Folder while preserving forks](/AfterTalk/gui/dark/remote-copy-items.png)

*Sending a file to a vintage Mac*

### Audio Announce & Talk (ANA & ARD 1.x)

Choose **Announce / Talk…** to speak to someone at the Mac. **Announce (One-Way)** plays your voice, a chime or a WAV file there. **Talk (Two-Way)** lets you both speak. The level meters show whether sound is going out and coming in. If it breaks up, choose the codec **MACE 6:1**, which sends the least data.

![Audio Announce and Talk dialog in AfterTalk configured for two-way MACE 3:1 audio with a vintage Mac and live level meters](/AfterTalk/gui/light/remote-audio.png)
![Audio Announce and Talk dialog in AfterTalk configured for two-way MACE 3:1 audio with a vintage Mac and live level meters](/AfterTalk/gui/dark/remote-audio.png)

*Talking with someone at a vintage Mac*

### Quit Applications (ANA & ARD 1.x)

**Quit Applications…** asks every open application on the Mac to quit, except the Finder. On Mac OS X, you can also log out the user.

![Quit Applications confirmation dialog in AfterTalk prompting before quitting all running applications on a remote Mac](/AfterTalk/gui/light/remote-quit-apps.png)
![Quit Applications confirmation dialog in AfterTalk prompting before quitting all running applications on a remote Mac](/AfterTalk/gui/dark/remote-quit-apps.png)

*AfterTalk asks before it quits applications*

### More actions

For Macs with Network Assistant or Remote Desktop 1.x:

- **Info…** shows what the Mac reports about its processor, memory, system, screen, network and disks.
- **Message…** shows a message in the middle of its screen.
- **Lock Screen…** covers the screen, with a message if you like. **Unlock Screen** uncovers it.
- **Open Application…**, **Empty Trash**, **Log Out User**, **Sleep Computer…**, **Restart Computer…** and **Shut Down Computer…** do what they say.

For Macs with Timbuktu Pro, **Send FlashNote…** sends a short message.

### Clipboard sync

You can copy text and pictures between your computer and a vintage Mac. In the remote window’s **Clipboard ▾** menu, or by right-clicking the Mac on the [Network Map](/AfterTalk/docs/network-map/):

- **Pull Clipboard from Mac** copies what’s on the Mac’s clipboard to yours.
- **Push Clipboard to Mac** does the opposite.
- **Type Clipboard as Keystrokes** types your text on the Mac, which works wherever you could type it yourself.

Turn on **Auto-Sync Clipboard** to keep both the same while the window is open.

Timbuktu supports all of this. With Network Assistant and Remote Desktop, only typing works, unless [Program Linking](/AfterTalk/docs/linking/#clipboard-sync) is also on for that Mac.

## Run from Terminal

Replace `en0` with your AppleTalk interface (or pass `--transport udp` for ANA/ARD and `--transport tcp` for Timbuktu):

```bash
aft ana list --interface en0
aft ana observe --transport udp 192.168.1.50 --password-stdin --out mac9.png
aft timbuktu list --interface en0
aft timbuktu clipboard get --interface en0 "Macintosh SE/30"
aft timbuktu clipboard set --interface en0 "Macintosh SE/30" "Hello from AfterTalk"
```

See [`aft ana` & `aft timbuktu`](/AfterTalk/docs/cli/#aft-ana--aft-timbuktu--remote-control--administration) in the [CLI reference](/AfterTalk/docs/cli/) for everything else you can do, including waking a Mac over the network with `aft ana wol`.
