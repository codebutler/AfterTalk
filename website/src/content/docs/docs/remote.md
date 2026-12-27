---
title: "Remote control"
description: "See another Mac’s screen, send files and talk someone through a task."
---

Watch a vintage Mac’s screen in a window or use your own keyboard and mouse to control it. To help someone at the other end, you can chat, send a file or share your own screen.

Open **Chooser → Remote Control** to find Apple Network Assistant (ANA), Apple Remote Desktop (ARD) and Timbuktu Pro hosts. On a System 7.5.5 Mac, start with [Timbuktu Pro](#timbuktu-pro).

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

## Work with Network Assistant 4.0

Select the workstation and open **Actions**. Available actions depend on client version and administrator privileges.

- **Send Message** displays a notice. Choose **Text Chat** for a real-time two-way conversation. The ANA chat messages use `0x0035` and `0x0036`.
- **Lock Screen** places a Screen Curtain over the remote display. Unlock it at the end of the session.
- **Copy Items** sends files and folders with both forks intact, even with File Sharing off. Choose a destination such as the desktop. Select **Copy and Open** to launch a trusted file on arrival.
- **Quit Applications** closes applications across the session. Ask the user to save work first. To address just one application, use [Program Linking](/AfterTalk/docs/linking/).
- **Inventory** reports hardware and software. Review the target before issuing a log out, restart or shutdown.

## Share a screen

Choose **Share Screen** on the receiving Mac’s entry in AfterTalk. Start with **Image File** and a PNG. For a single host window, save a screenshot of that window as a PNG first.

For a live demonstration, choose **This Screen** and grant screen recording access on macOS. To relay another Classic Mac, open its Observe window first, then select **Active Remote Screen** and choose that window. Start sharing, confirm the image on the receiver and stop sharing when done.

## Announce or talk

In **Announce / Talk**, choose **Audio Announce** for a one-way announcement or **Voice Talk** for a two-way intercom. Check the microphone and speakers on both ends. Audio options include 8-bit PCM, MACE 3:1 and MACE 6:1.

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

## Timbuktu Pro

For a 68k or PowerPC Mac running System 7.5.5, 7.6.1 or later, enable Observe and Control access for your account in Timbuktu Pro 3.0–5.0. Select the Timbuktu host in **Remote Control** or use **Add IP** with `timbuktu://` and the address. AppleTalk uses ATP and ADSP. IP discovery uses UDP 407.

Start with **Observe**, then use **Control** to operate the keyboard and mouse. Choose **FlashNote** to send a short message with an optional file attachment. Confirm that the recipient can open it.
