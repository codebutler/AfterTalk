---
title: Troubleshoot a connection
description: Find out whether discovery, login or disk access is keeping you from your files.
---

If a Mac is missing from the Chooser, try connecting to it directly. The point where the connection stops tells you what to check next.

## The Mac is missing

1. Check that the vintage Mac is awake and file sharing is on. For AppleTalk, check that both computers are using the same network or that a [router](/AfterTalk/docs/routing/) connects them.
2. In AfterTalk, open **Settings → Network**. Check the status of the interface connected to the Mac. If you're unsure which one to select, try **Automatically use all active interfaces**.
3. In the **Chooser**, select **AppleShare → Server Address…**. If the Mac offers file sharing over **TCP/IP**, choose that option and enter its address under **Server**. For **AppleTalk**, select the interface and enter the server's AppleTalk address instead.
4. Click **Connect**. If you get a login screen, the server is reachable even if its name didn't appear.

To look up a server’s AppleTalk address in Terminal, run `aft talk discover --interface en0` with your Ethernet interface in place of `en0`. Use the full address from the result, including the socket number. For deeper cable, zone, packet, and Helper diagnostics, see [Network Inspector & Packet Monitor](/AfterTalk/docs/network-tools/) and [Connecting vintage Macs](/AfterTalk/docs/transports/).

## My vintage Mac (or laptop) is on Wi-Fi and doesn't show up in the Chooser

Most Wi-Fi routers and access points drop raw EtherTalk and AppleTalk multicast frames, so AppleTalk discovery stops at the wireless link. Pick whichever setup fits your gear:

1. **Use TCP/IP instead (Mac OS 7.5–9 and Mac OS X):** In the Chooser, open **AppleShare → Server IP Address…** (port `548`). **LPR** printing (port `515`), IP/UDP remote control (ANA/ARD `3283`, Timbuktu `407`), Program Linking (`eppc://` `3031`), [Retro Proxy](/AfterTalk/docs/retro-proxy/) (`1984`), and [TLS Bridge](/AfterTalk/docs/tls-bridge/) all work over Wi-Fi.
2. **Bridge with a wired Raspberry Pi or Mac/PC:** Put a wired computer running AfterTalk on Ethernet next to the vintage Mac and link it to your Wi-Fi laptop with [Internet Peering](/AfterTalk/docs/peers/) (or [AURP](/AfterTalk/docs/routing/)). Your Wi-Fi laptop gets full AppleTalk Chooser access without raw EtherTalk crossing Wi-Fi.
3. **BlueSCSI Wi-Fi:** Connect over **AURP** (UDP `387`, using AfterTalk’s passive LAN AURP mode) or over TCP/IP.
4. **Plug in directly over Ethernet:** Connect the vintage Mac directly to your modern computer with an Ethernet cable (and a USB-C Ethernet adapter if needed), or plug both into a cheap unmanaged switch — no router required.

See [Using Wi-Fi](/AfterTalk/docs/transports/#using-wi-fi) for the full transport guide.

## The server rejects my login

Choose **Registered User** and use an account on the server. A password prompt after you select a disk can be asking for a separate **Volume Password**. Check the sharing permissions on the vintage Mac if you can sign in but the folder you want is missing.

## I can browse but can't mount the disk

Open the volume with **AfterTalk** first. If the files appear, check the [Finder or FUSE setup](/AfterTalk/docs/mounts/) on your modern computer.

## A server message disappeared

Right-click empty space in the open volume and choose **Connection & Volume Info…**. Look for a shutdown notice or a message from the server administrator.
