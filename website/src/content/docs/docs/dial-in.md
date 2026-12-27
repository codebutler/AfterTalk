---
title: Dial-In
description: Connect a Mac through its serial port, a modem or an emulator’s virtual cable.
---

AfterTalk answers calls from a vintage Mac’s modem or serial port. A Mac that connects with PPP gets an internet connection, and a Mac that connects with Apple Remote Access joins your AppleTalk network.

## Choose a connection

1. Open **Settings → Dial-In**. Choose **Auto (ARAP & PPP)** under **Protocol** to accept either type of call.
2. For a direct cable, connect the Mac to a USB serial adapter with a null-modem cable. Select **Enable Async Serial / Modem Port**, choose **Serial Port** and match the Mac’s **Baud Rate**. Only select **Answer Real Modem (ATA)** for a modem answering phone calls.
3. For an emulator or WiModem232 instead, select **Enable TCP Listener (WiModem232 / Emulators)**. Set the device’s destination to the host computer’s address and the **TCP Port** shown here, normally `2323`.
4. Enter a **Username** and **Password** for the Mac and clear **Allow Guest Dial-In Access**. For PPP, choose a **PPP Subnet** distinct from your local network. For AppleTalk, check the **Network** number and **Zone**.
5. Click **Start**, then **Activity…** to watch for the call.

![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/light/dial-in.png)
![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/dark/dial-in.png)

*Dial-In settings in AfterTalk*

## Call from the Mac

Connect with [FreePPP](https://macintoshgarden.org/apps/freeppp-262) or [Open Transport](https://macintoshgarden.org/apps/open-transport) PPP for internet access, or [Apple Remote Access](https://macintoshgarden.org/apps/apple-remote-access-client-2x) for AppleTalk. Use the account you set up in AfterTalk. Dial-In Activity shows the assigned address and the amount of data transferred.

With the default PPP subnet, the Mac can reach AfterTalk at `192.168.200.1`. If [Retro Proxy](/AfterTalk/docs/retro-proxy/) is running, use that address and port `1984` in the browser’s web proxy settings.

![The Remote Access control panel on Mac OS 9.2.2 configured for a Registered User dial-in connection](/AfterTalk/classic/remote-access.png)

*The Remote Access control panel on Mac OS 9.2.2*

![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/light/dial-in-activity.png)
![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/dark/dial-in-activity.png)

*Dial-In Activity showing connected ARAP and PPP clients*

## Identify a serial adapter from Terminal

Run this before and after plugging in the adapter. The extra entry is the port to choose in Dial-In settings.

```bash
aft talk dialin --list-serial-ports
```
