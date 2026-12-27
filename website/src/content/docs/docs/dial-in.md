---
title: "ARAP and PPP dial-in"
description: "Get a Mac online with a serial cable, a modem or an emulator."
---

A Mac without Ethernet can still reach a shared disk or browse the web. Connect a serial cable or dial in with a modem and let AfterTalk answer the call.

Choose **Auto** to detect ARAP 1.0/2.0 or PPP on the same line. Use Apple Remote Access for AppleTalk zones and services. Use PPP for direct TCP/IP and Internet access.

## Set up the answering host

1. Connect a null-modem cable between the Mac and a USB serial adapter. In **Settings → Dial-In**, choose the adapter and set both ends to the same speed, such as 57,600 bps.
2. For a real answering modem, enable modem answer instead. For WiModem232 or a serial-to-TCP emulator, enable a TCP listener and point the emulator at the host and port.
3. Choose an unused network number and a zone. Set a user and password, start the service and open **Dial-In Activity**.

For a temporary guest session on an isolated emulator network only, run the following.

```sh
aft talk dialin --tcp-port 2323 --guest --network 500 --zone Dial-In
```

## Connect with ARAP

1. Install Apple Remote Access and restart with its extensions enabled. Open Remote Access Setup, choose the serial port and select a script matching the modem or direct cable.
2. Create a connection, fill in the login details and dial. Wait for the connection timer before opening Chooser.
3. To reach a physical LAN, add an Ethernet bridge port with the correct network range and zone. Check for the remote zone in Chooser. Disconnect in Remote Access before stopping AfterTalk.

![Remote Access Setup on System 7.6.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-arap-live/01-sys761-remote-access-setup-usr.png)

*Remote Access Setup on System 7.6.1*

![Two zones visible over an ARAP connection](/AfterTalk/test-matrix/artifacts/20261226-m68k-arap-live/04-sys761-chooser-two-zones-over-arap.png)

*Two zones visible over an ARAP connection*

## Connect with PPP

1. Choose a PPP subnet that does not overlap your LAN and supply a DNS server. Use a named account and match the PAP or CHAP authentication setting on the client and server.
2. On the Mac, select PPP in **TCP/IP** and use server-supplied addressing. Connect from Remote Access using the same cable or modem settings.
3. Check **Dial-In Activity** for an assigned IP address. Try a host name in the browser. If you have an address but names fail, check DNS.

PPP uses asynchronous HDLC framing, LCP link negotiation, PAP or CHAP-MD5 authentication and IPCP address negotiation. It reuses the MacIP Gateway’s userspace NAT. A PPP client can reach the Internet without a separate AppleTalk bridge or MacIP client.

## Browse through the gateway

Start [Retro Proxy](/AfterTalk/docs/web/) on the host. With gateway forwarding, point the browser’s HTTP proxy to `<gatewayIP>:1984` for either PPP or MacIP. For a gateway at `192.168.223.1`, use `192.168.223.1:1984`. Substitute the actual gateway for your connection and check **Proxy Activity** after loading a page.
