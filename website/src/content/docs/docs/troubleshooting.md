---
title: Troubleshooting
description: Solutions for common AfterTalk issues including AppleTalk over Wi-Fi, Chooser discovery, authentication, OS mounting, and the macOS Helper daemon.
---

Common connection, discovery, and mounting fixes for vintage Macs running with AfterTalk.

## AppleTalk over Wi-Fi

Most Wi-Fi routers and access points drop raw EtherTalk frames, so AppleTalk discovery does not cross Wi-Fi natively — even when your vintage Mac and modern computer are on the same home network.

To run AppleTalk over Wi-Fi, tunnel it over IP with **AURP** (UDP port `387`):

1. Install [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router) with the **AppleTalk/IP Wide Area Extension** on the vintage Mac, and configure it to peer with your modern computer’s IP address.
2. In AfterTalk, open **Settings → Router → AURP Tunnels**, add the vintage Mac’s IP address, and start the router (see [AURP tunnels](/AfterTalk/docs/routing/#aurp-tunnels)).

If you would rather skip router setup, bypass Wi-Fi by connecting the two computers directly with an Ethernet cable (or an unmanaged Ethernet switch).

## The Mac is missing from the Chooser

1. Verify the vintage Mac is awake with File Sharing enabled, and that both machines share a network segment or are linked by an [AppleTalk Router](/AfterTalk/docs/routing/).
2. In **Settings → Network → Interfaces**, confirm the wired Ethernet interface is active (or enable **Automatically use all active interfaces**).
3. Use [AppleTalk Tools](/AfterTalk/docs/network-tools/) (or `aft talk discover --interface en0 --all`) to verify whether NBP packets are reaching your computer.
4. Try connecting directly via **Connect to Server… (⌘K)** on the top toolbar using either the Mac’s IP address (**TCP/IP**) or full AppleTalk `net.node.socket` address. If you reach the login prompt, the network path works and only discovery is blocked.

## AfterTalk Helper not connected (macOS)

macOS restricts raw Ethernet packet capture (`/dev/bpf`) and native Finder mounting to the background **AfterTalk Helper** daemon.

1. Open **Network → Helper Monitor…** (or **Settings → Finder**) and click **Install Helper** / **Enable Helper**.
2. Approve AfterTalk under **System Settings → General → Login Items & Extensions**.
3. If you replaced `AfterTalk.app` with a new build, toggle the AfterTalk file system extension off and back on in System Settings.

## Login rejected or missing volumes

- Use **Registered User** with an account configured on the vintage Mac’s **Users & Groups** control panel (note that Classic Mac OS limits passwords to 8 characters).
- A second password prompt after choosing a disk is requesting a per-volume password.

## Can browse in AfterTalk, but OS mount fails

If the volume opens in AfterTalk’s built-in file browser, the AFP connection is healthy — check [Mounting shared disks](/AfterTalk/docs/file-sharing/#mounting-shared-disks) to verify the macOS FSKit extension approval or Linux `fuse3` setup.

## Missed a server message or shutdown notice

Right-click empty space in an open volume window and choose **Connection & Volume Info…** to view the last server greeting, broadcast message, or shutdown notice.
