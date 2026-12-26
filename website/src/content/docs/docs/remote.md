---
title: "Remote control"
description: "Observe and control a Mac with Apple Network Assistant or early Apple Remote Desktop."
---

Use AfterTalk’s Remote Control window to observe a Mac, send a message or take control of its mouse and keyboard.

![The Chooser identifies machines offering Apple Network Assistant and Program Linking.](/AfterTalk/gui/light/chooser-remote-control.png)
![The Chooser identifies machines offering Apple Network Assistant and Program Linking.](/AfterTalk/gui/dark/chooser-remote-control.png)

*The Chooser identifies machines offering Apple Network Assistant and Program Linking.*

## Prepare the Mac

1. Use a Mac you administer. Install the client software for Apple Network Assistant 3.6–4.0 or Apple Remote Desktop 1.0–1.2. Enable its extension in Extensions Manager and restart after installation.
2. In the client’s access settings, grant the administrator permission to observe the screen. Enable control separately if you need input.
3. Put the computers on the same AppleTalk network or check that the Mac has an IP address in **TCP/IP**. For IP access, allow UDP 3283 between them.

## Observe a session

1. Choose **Chooser → Remote Control** in AfterTalk. Select a machine with an ANA or ARD service. A machine that only offers [Program Linking](/AfterTalk/docs/linking/) can receive events but cannot stream its display.
2. Click **Observe** and supply the administrator credentials. Move a window on the Mac and confirm that the display updates.
3. With the user’s permission, choose **Control** and try opening a folder. Close the remote window when finished.

![Full-color frame from a live Apple Network Assistant 4 session over UDP](/AfterTalk/test-matrix/artifacts/20261226-wave5b/ana003-after-udp-ana4-fullscreen.png)

*Full-color frame from a live Apple Network Assistant 4 session over UDP*

## Save a frame from the terminal

Use the name returned by discovery for AppleTalk, or specify the Mac’s IP address for UDP. Supply the password on standard input.

```sh
aft ana list --interface en0
aft ana observe --transport udp --password-stdin \
  --out screen.png 192.168.1.50
```

If discovery works but observation fails, check the administrator’s permissions on the client. A successful status query alone does not require observation privileges.

![An administrator message received on Mac OS 8.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/ana-message-macos81.png)

*An administrator message received on Mac OS 8.1*
