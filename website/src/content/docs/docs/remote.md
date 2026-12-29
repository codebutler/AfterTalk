---
title: Remote control
description: View and control a vintage Mac’s screen, project your screen onto it, chat, send audio, push files, and run remote admin actions over Apple Network Assistant, ARD 1.x, or Timbuktu Pro.
---

AfterTalk shows a vintage Mac’s screen in a window and sends it your clicks and keystrokes. It works with Macs running [Apple Network Assistant](https://macintoshgarden.org/apps/apple-network-assistant-401) 3.6–4.0, [Apple Remote Desktop 1.x](https://macintoshgarden.org/apps/apple-remote-desktop-1) (1.0–1.2), or [Timbuktu Pro](https://macintoshgarden.org/apps/timbuktu-pro-524-60) 3–5 over AppleTalk or IP.

## View or control a Mac

1. On the vintage Mac, enable remote access in Apple Network Assistant 3.6–4.0, Apple Remote Desktop 1.0–1.2, or Timbuktu Pro 3–5 and allow the privileges you need.
2. In AfterTalk, open **Chooser → Remote Control**. Click **Refresh** to scan again, or **Add IP…** to add a host by IP address (`ANA / ARD`, `Timbuktu`, or `Program Linking`).
3. Select the Mac and click **Observe…** (view-only) or **Control…** (keyboard and mouse), then authenticate.
4. Inside a live ANA/ARD screen window, use the top strip to switch between **Observe** and **Control** (**⌘⇧O** drops back to Observe), toggle **Lock…** / **Unlock**, open **Copy…**, or open **Actions…**. Inside a live Timbuktu screen window, use **FlashNote…** or **Disconnect**.

If only **Program Linking…** is available for a Mac, you can [send AppleScript commands](/AfterTalk/docs/linking/) rather than viewing its screen.

![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/light/remote.png)
![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/dark/remote.png)

*Remote Control in AfterTalk’s Chooser*

![Live Remote Control window in AfterTalk displaying a Mac OS 9.2.2 desktop with Observe, Control, Lock, Copy, and Actions toolbar buttons](/AfterTalk/gui/light/remote-screen.png)
![Live Remote Control window in AfterTalk displaying a Mac OS 9.2.2 desktop with Observe, Control, Lock, Copy, and Actions toolbar buttons](/AfterTalk/gui/dark/remote-screen.png)

*Controlling a Mac OS 9.2.2 desktop in AfterTalk’s Remote Control window*

## Remote actions (`Actions…`)

Select a Mac in **Chooser → Remote Control** (or right-click it) and open **Actions…** to run remote administration tools.

### Share Screen (ANA & ARD 1.x)

Project a **Display**, **Window**, **Active Remote Screen**, or **Image File…** (PNG/PPM) from your modern computer onto the vintage Mac’s display. Choose color depth (**Auto (Recommended)**, **Thousands (16-bit Tiles)**, or **256 Colors (8-bit Classic CLUT)**), frame rate (**2–15 fps**), and **Scale to fit Classic Mac display**, then click **Share** (**Stop Sharing** when finished).

![Share Screen dialog in AfterTalk configured to project a modern display to a vintage Mac over Apple Network Assistant](/AfterTalk/gui/light/remote-share-screen.png)
![Share Screen dialog in AfterTalk configured to project a modern display to a vintage Mac over Apple Network Assistant](/AfterTalk/gui/dark/remote-share-screen.png)

*Projecting your display onto a vintage Mac with Share Screen*

### Text Chat (ANA & ARD 1.x)

Open a live two-way **Text Chat** window — messages appear immediately in the Mac’s *Text Chat With Administrator* window. Press Return or click **Send**, and **End Chat** when done.

![Text Chat window in AfterTalk exchanging live messages with a classic Mac](/AfterTalk/gui/light/remote-text-chat.png)
![Text Chat window in AfterTalk exchanging live messages with a classic Mac](/AfterTalk/gui/dark/remote-text-chat.png)

*Live two-way Text Chat with a vintage Mac*

### Copy Items (ANA & ARD 1.x)

Push local files or folders directly to the Mac while preserving dual forks and FinderInfo (with optional **Unwrap MacBinary (.bin) and BinHex (.hqx) archives**). Choose a target under **Place items in** (`Desktop Folder`, `Top Folder of the Disk`, `System Folder`, `Extensions Folder`, `Control Panels Folder`, `Preferences Folder`, `Apple Menu Items Folder`, `Documents Folder`, `Fonts Folder`, `Startup Items Folder`, `Shutdown Items Folder`, `Same Relative Location`, or `Specify full path…`), set conflict handling (**Cancel copy** or **Replace existing item**), and click **Copy** or **Copy and Open**.

![Copy Items dialog in AfterTalk pushing a MacBinary file to a vintage Mac’s Desktop Folder while preserving forks](/AfterTalk/gui/light/remote-copy-items.png)
![Copy Items dialog in AfterTalk pushing a MacBinary file to a vintage Mac’s Desktop Folder while preserving forks](/AfterTalk/gui/dark/remote-copy-items.png)

*Pushing files directly to a vintage Mac with Copy Items*

### Audio Announce & Talk (ANA & ARD 1.x)

Choose **Announce / Talk…** to open **Audio Announce & Talk** for one-way broadcasts (**Announce (One-Way)**) or two-way voice intercom (**Talk (Two-Way)**). Select a codec (**MACE 3:1**, **8-bit PCM**, or **MACE 6:1**), pick an audio source (**Attention Chime**, **WAV File**, or **Live Microphone**), monitor **Send (TX)** and **Receive (RX)** level meters, and click **Start Announce** or **Start Talk**.

![Audio Announce and Talk dialog in AfterTalk configured for two-way MACE 3:1 audio with a vintage Mac and live level meters](/AfterTalk/gui/light/remote-audio.png)
![Audio Announce and Talk dialog in AfterTalk configured for two-way MACE 3:1 audio with a vintage Mac and live level meters](/AfterTalk/gui/dark/remote-audio.png)

*Two-way Audio Announce & Talk with a vintage Mac*

### Quit Applications (ANA & ARD 1.x)

Choose **Quit Applications…** to send a Quit Apple Event to every running application on Classic Mac OS (Finder stays open), or log out the console user on Mac OS X ARD.

![Quit Applications confirmation dialog in AfterTalk prompting before quitting all running applications on a remote Mac](/AfterTalk/gui/light/remote-quit-apps.png)
![Quit Applications confirmation dialog in AfterTalk prompting before quitting all running applications on a remote Mac](/AfterTalk/gui/dark/remote-quit-apps.png)

*Quit Applications confirmation alert for a remote Mac*

### Workstation controls & Timbuktu

- **Info… & Message… (ANA & ARD 1.x)** — Inspect remote hardware, network, running apps, and mounted volumes (**Computer Info**), or pop up an administrator alert dialog (**Send Message**).
- **Lock Screen… / Unlock Screen (ANA & ARD 1.x)** — Engage or release the Screen Curtain with an optional custom message.
- **Workstation management (ANA & ARD 1.x):** **Open Application…**, **Empty Trash**, **Log Out User**, **Sleep Computer…**, **Restart Computer…**, and **Shut Down Computer…**.
- **Send FlashNote… (Timbuktu Pro 3–5)** — Send an instant FlashNote message to a Timbuktu host (from **Chooser → Actions…**, right-click, or **FlashNote…** in the live Timbuktu remote screen strip).

*(Hosts that also advertise `PPCToolBox` include **Program Linking…** in the same menu.)*

### Clipboard sync

Exchange text and QuickDraw `PICT` / PNG graphics directly between your modern desktop clipboard and a vintage Mac’s Scrap Manager (`'TEXT'` MacRoman + CR ↔ UTF-8 + LF, `'PICT'` ↔ PNG, `'utxt'`/`'utf8'`, and raw Scrap Manager flavors):

- **Timbuktu Pro 3–5 (Service 4):** Native bidirectional clipboard sync over AppleTalk or TCP/IP using the **Clipboard** controls in the remote window (**Pull**, **Push**, **Type** in Control Mode, and **Auto-Sync**).
- **ANA & ARD 1.x:** Use **Type** (or **Type Clipboard as Keystrokes**) in Control Mode to inject clipboard text as ADB keystrokes — and whenever a companion [Program Linking](/AfterTalk/docs/linking/#clipboard-sync) (`PPCToolBox`) host is discovered for the same Mac, AfterTalk automatically unlocks native **Pull**, **Push**, and **Auto-Sync** too.
- **Network Map & Edit menu:** Right-click any capable Mac on the **Network Map** (or open its **Get Info → Actions** menu), or use the global **Edit** menu (**Pull Clipboard from Mac**, **Push Clipboard to Mac**, **Type Clipboard as Keystrokes**).

## Run from Terminal

Replace `en0` with your AppleTalk interface (or pass `--transport udp` for ANA/ARD and `--transport tcp` for Timbuktu):

```bash
aft ana list --interface en0
aft ana observe --transport udp 192.168.1.50 --password-stdin --out mac9.png
aft timbuktu list --interface en0
aft timbuktu clipboard get --interface en0 "Macintosh SE/30"
aft timbuktu clipboard set --interface en0 "Macintosh SE/30" "Hello from AfterTalk"
```

See [`aft ana` & `aft timbuktu`](/AfterTalk/docs/cli/#aft-ana--aft-timbuktu--remote-control--administration) in the [CLI reference](/AfterTalk/docs/cli/) for all 25 ANA/ARD subcommands (including Wake-on-LAN via `aft ana wol`) and Timbuktu subcommands.
