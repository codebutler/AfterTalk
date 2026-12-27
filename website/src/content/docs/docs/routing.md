---
title: AppleTalk Router
description: Route AppleTalk between local networks and tunnel AppleTalk over IP with AURP and GlobalTalk.
---

AfterTalk can route AppleTalk between local networks — such as a LocalTalk cable and an Ethernet network — and tunnel AppleTalk over IP with **AURP**. Macs on each network can use the file servers and printers on the other, and each network appears as a zone in the Chooser.

## Connect local networks

1. Open **Settings → Router → Ports**. If the router is running, click **Stop** before editing.
2. Select an existing port or click **Add Port**. For the Ethernet side, choose **EtherTalk** under **Type** and select the wired **Interface**.
3. For a network you’re setting up from scratch, set **Mode** to **Seed**. Give this port a **Network** range, such as `100` to `105`, and a zone name such as `Studio`.
4. Add a second port. For a USB LocalTalk adapter, choose **TashTalk (LocalTalk)** and select the **USB Device**. For an emulator using **LocalTalk over UDP**, match its multicast address and port. Assign a different network number, such as `200`, and a zone such as `Workshop`.
5. Click **Start**, then **Activity…** to check the ports and zones. On the vintage Mac, open the Chooser, select AppleShare, and look for a server in the other zone.

![Router settings in AfterTalk with an EtherTalk port and a LocalTalk over UDP port](/AfterTalk/gui/light/12a-router-ports.png)
![Router settings in AfterTalk with an EtherTalk port and a LocalTalk over UDP port](/AfterTalk/gui/dark/12a-router-ports.png)

*Router ports in AfterTalk*

### Join a network that already has a router

Select **Non-Seed** to learn network numbers and zones from the existing router. **Soft-Seed** looks for a router first and uses the numbers and zones you entered if it finds none. Keep the number ranges on different networks separate.

## AURP tunnels

**AURP** (AppleTalk Update-Based Routing Protocol, UDP port `387`) tunnels AppleTalk networks over IP. Use it to peer with [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router) (with the AppleTalk/IP Wide Area Extension), [jrouter](https://drjosh.dev/jrouter/), or [GlobalTalk](https://marchintosh.com/globaltalk.html) routers — or to tunnel AppleTalk over Wi-Fi from a vintage Mac.

1. Open **Settings → Router → AURP Tunnels** (click **Stop** first if the router is running).
2. Enter your remote peer’s hostname or IP address (defaults to UDP port `387`), verify the **Local** UDP port, and click **Add**.
3. Click **Start** to exchange routes and zones with the remote peer. Open **Activity…** to inspect learned routes and zones.

![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/light/router-aurp.png)
![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/dark/router-aurp.png)

*AURP tunnel configuration in Settings → Router → AURP Tunnels*

To connect directly with another AfterTalk user without manual port forwarding or static IPs, use [Internet Peering](/AfterTalk/docs/peers/) instead.

## Start a router from Terminal

This example joins Ethernet to LocalTalk over UDP. Replace `en0` with your Ethernet interface and use network numbers available in your setup:

```bash
aft router start --port en0:100-105:Studio --port ltoudp:200:Workshop
```

You can also query or connect directly over an AURP peer from any `aft talk`, `aft afp`, or `aft print` command using `--aurp`:

```bash
aft talk discover --aurp router.example.com --all
```

See [`aft router`](/AfterTalk/docs/cli/#aft-router--phase-2-appletalk-internet-router) in the [CLI reference](/AfterTalk/docs/cli/) for all port specifications and AURP peering options.
