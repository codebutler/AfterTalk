---
title: "Dial-in with ARAP"
description: "Set up Apple Remote Access using a serial adapter, modem or emulator."
---

An Apple Remote Access client can dial into AfterTalk and browse an AppleTalk network. Start by testing the connection without a router bridge.

![Dial-In settings with an active ARAP service](/AfterTalk/gui/light/arap-settings-active.png)
![Dial-In settings with an active ARAP service](/AfterTalk/gui/dark/arap-settings-active.png)

*Dial-In settings with an active ARAP service*

## Set up the answering host

1. Connect a null-modem cable between the Mac and a USB serial adapter. In **Settings → Dial-In**, choose the adapter and set both ends to the same speed, such as 57,600 bps.
2. For a real answering modem, enable modem answer instead. For a serial-to-TCP emulator, enable a TCP listener and point the emulator at the host and port.
3. Choose an unused network number and a zone. Set a user and password, start the service and open **Dial-In Activity**.

For a temporary guest session on an isolated emulator network only, run the following.

```sh
aft talk arap --tcp-port 2323 --guest --network 500 --zone Dial-In
```

## Connect the Mac

1. Install Apple Remote Access and restart with its extensions enabled. Open Remote Access Setup, choose the serial port and select a script matching the modem or direct cable.
2. Create a connection, fill in the login details and dial. Wait for the connection timer before opening Chooser.
3. To reach a physical LAN, add an Ethernet bridge port with the correct network range and zone. Check for the remote zone in Chooser. Disconnect in Remote Access before stopping AfterTalk.

![Remote Access Setup on System 7.6.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-arap-live/01-sys761-remote-access-setup-usr.png)

*Remote Access Setup on System 7.6.1*

![Two zones visible over an ARAP connection](/AfterTalk/test-matrix/artifacts/20261226-m68k-arap-live/04-sys761-chooser-two-zones-over-arap.png)

*Two zones visible over an ARAP connection*
