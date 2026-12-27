---
title: MacIP
description: Give a vintage Mac on an AppleTalk network, including LocalTalk, an internet connection.
---

MacIP gives a vintage Mac TCP/IP access over an AppleTalk connection. Use it for a Mac that reaches AfterTalk over LocalTalk, or over an Ethernet network that only carries AppleTalk. AfterTalk gives the Mac an IP address and passes its traffic to the internet through the computer running AfterTalk.

## Start the gateway

1. In AfterTalk, open **Settings → MacIP**.
2. Enter a **Gateway Name**. Choose the **Interface** connected to the Mac, such as your Ethernet port or a LocalTalk adapter.
3. Leave **Subnet** set to `192.168.199.0/24` unless your network already uses those addresses. Enter a **DNS** server, such as `1.1.1.1`.
4. Click **Start**. The tab shows the gateway address, which is `192.168.199.1` by default.

![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/light/06-macip.png)
![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/dark/06-macip.png)

*MacIP settings in AfterTalk*

## Set up the Mac

- **[Open Transport](https://macintoshgarden.org/apps/open-transport) (Mac OS 7.6 through 9):** Open the **TCP/IP** control panel. Set **Connect via** to **AppleTalk (MacIP)** and **Configure** to **Using MacIP Server**. Close the control panel and save your changes.
- **[MacTCP](https://macintoshgarden.org/apps/mactcp-206) (System 6 and System 7):** Open the **MacTCP** control panel and select the LocalTalk or EtherTalk icon. Click **More…** and set **Obtain Address** to **Server**.

Open a TCP/IP application, such as a web browser. The Mac asks AfterTalk for an address the first time it connects. Click **Leases…** in MacIP settings to see the address it received.

![The Mac OS 9.2.2 TCP/IP control panel connected through MacIP](/AfterTalk/classic/macip-tcpip.png)

*The TCP/IP control panel on Mac OS 9.2.2, with an address from AfterTalk*

## Reach AfterTalk from the Mac

The gateway address also connects to the computer running AfterTalk. Use `192.168.199.1` and port `1984` as the browser’s web proxy for [Retro Proxy](/AfterTalk/docs/retro-proxy/). To open a [shared folder](/AfterTalk/docs/file-sharing/) over TCP/IP, click **Server IP Address…** in the Chooser and enter the same address.

## Start the gateway from Terminal

Replace `en0` with the Ethernet interface connected to the Mac. For an emulator using LocalTalk over UDP, use `--interface ltoudp`.

```bash
aft macip start --interface en0 --subnet 192.168.199.0/24 --dns 1.1.1.1
```
