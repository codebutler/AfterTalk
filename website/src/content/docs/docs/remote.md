---
title: Remote control and screen sharing
description: View and control a vintage Mac’s screen, or show a window from your computer on it.
---

AfterTalk shows a vintage Mac’s screen in a window and sends it your clicks and keystrokes. It works with Macs running [Apple Network Assistant](https://macintoshgarden.org/apps/apple-network-assistant-401), [Apple Remote Desktop 1.x](https://macintoshgarden.org/apps/apple-remote-desktop-1) or [Timbuktu Pro](https://macintoshgarden.org/apps/timbuktu-pro-524-60).

## View or control a Mac

1. On the vintage Mac, enable remote access in Apple Network Assistant 3.6–4.0, Apple Remote Desktop 1.0–1.2 or Timbuktu Pro 3–5. Allow the actions you intend to use.
2. In AfterTalk, open **Chooser → Remote Control**. Click **Refresh** to scan again, or **Add IP…** to specify the service and address yourself.
3. Select the Mac. Choose **Observe…** to watch without sending input, or **Control…** to operate the Mac. Sign in when prompted.
4. In Control mode, try opening a folder by double-clicking its icon in the remote screen.

If only **Program Linking…** is available, you can [send AppleScript commands](/AfterTalk/docs/linking/). Viewing the desktop requires one of the remote control services above.

![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/light/remote.png)
![The Remote Control list in AfterTalk with five vintage Macs and the Observe and Control buttons](/AfterTalk/gui/dark/remote.png)

*Remote Control in AfterTalk’s Chooser*

## Show your screen on the vintage Mac

For a demonstration, you can send a single window to a Mac running a compatible Apple Network Assistant or Apple Remote Desktop client.

1. Select the receiving Mac in **Remote Control** and choose **Actions… → Share Screen…**.
2. Set **Source** to **Window** and select the window. For a still picture, choose **Image File…** and open a PNG or PPM file.
3. Select **Scale to fit Classic Mac display**, then click **Share**. Click **Stop Sharing** when you’re done.

## Find Macs from Terminal

Replace `en0` with the AppleTalk interface and run the command for the software on the Mac.

```bash
aft ana list --interface en0
aft timbuktu list --interface en0
```
