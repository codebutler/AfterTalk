---
title: AppleTalk Router
description: Route AppleTalk between Phase 1 and Phase 2 local networks and tunnel AppleTalk over IP with AURP and GlobalTalk.
---

AfterTalk can route AppleTalk between local networks — bridging non-extended **Phase 1** LocalTalk or EtherTalk Phase 1 segments transparently with extended **Phase 2** Ethernet and zero-root **UDP Ethernet (QEMU)** virtual switches — and tunnel AppleTalk over IP with **AURP** or **Internet Peering**. Macs on each network can use the file servers and printers on the other, and each network appears as a zone in the Chooser.

## Network numbers, Phase 1/2 & zone names

Before configuring ports, it helps to know the concepts AppleTalk routers use:

- **Network numbers (and ranges):** Every AppleTalk network segment needs a unique network number between `1` and `65279`. Non-extended **Phase 1** networks (such as **LocalTalk**) use a single network number (for example `200`) and a single zone name, while extended **EtherTalk Phase 2** uses a cable range (for example `100–105`, where each number holds up to 253 devices) and can carry multiple zones. Never assign overlapping numbers to two ports on the same router.
- **Zone names:** Friendly labels — such as `Studio`, `Workshop`, or `Engineering` — that group Macs, file servers, and printers in the Classic Mac **Chooser**.
- **Seed, Soft-Seed & Non-Seed:** Choose **Seed** when AfterTalk is the only router on that cable, **Non-Seed** to learn network numbers and zones from an existing router, or **Soft-Seed** to learn from an existing router if one is present and seed your configured values otherwise.

## Connect local networks

1. Open **Settings → Router → Ports**. If the router is running, click **Stop** before editing.
2. Select an existing port or click **Add…**. For the Ethernet side, choose **EtherTalk** under **Type** and select the wired **Interface**.
3. For a network you’re setting up from scratch, set **Mode** to **Seed**. Give this port a **Network** range, such as `100` to `105`, and a zone name such as `Studio`.
4. Add a second port. For a USB LocalTalk adapter, choose **TashTalk (LocalTalk)** and select the **USB Device**. For an emulator using **LocalTalk over UDP**, match its multicast address and port. For a zero-root QEMU Classic Mac VM (`-netdev dgram` / `l2_hub.py`), choose **UDP Ethernet (QEMU)**, enter its **UDP Endpoint** (such as `udp://127.0.0.1:15000`), and assign a Phase 2 network range (such as `110` to `115`) and zone. Assign a different single network number to each Phase 1 LocalTalk port, such as `200`, and a zone such as `Workshop`. The Web Demo offers only **EtherTalk** ports and AURP tunnels, because browsers can’t open the others.
5. Click **Start**, then **Activity…** to check the ports and zones. On the vintage Mac, open the Chooser, select AppleShare, and look for a server in the other zone.

![Router settings in AfterTalk showing EtherTalk, UDP Ethernet (QEMU), and LocalTalk over UDP ports](/AfterTalk/gui/light/12a-router-ports.png)
![Router settings in AfterTalk showing EtherTalk, UDP Ethernet (QEMU), and LocalTalk over UDP ports](/AfterTalk/gui/dark/12a-router-ports.png)

*Router Ports settings in AfterTalk*

### Phase 1 ↔ Phase 2 transition routing

AfterTalk includes built-in AppleTalk Phase 1 ↔ Phase 2 transition routing so older System 6 / Phase 1 Macs can interoperate seamlessly with Phase 2 networks:

- **LocalTalk ports are Phase 1 automatically:** **TashTalk (LocalTalk)** and **LocalTalk over UDP** ports always run as non-extended Phase 1 networks (single network number, single zone) and translate transparently to extended Phase 2 EtherTalk, AURP, and [Internet Peering](/AfterTalk/docs/peers/) segments. Two routers can also be joined by LocalTalk: each learns all networks and zones of the other.
- **EtherTalk Phase 1 on Ethernet:** Enable **Phase 1 transition routing** under **Settings → Router → Advanced** to serve **EtherTalk Phase 1** (Ethernet II `0x809B` DDP / `0x80F3` AARP) alongside Phase 2 (IEEE 802.3 LLC/SNAP) on your Ethernet ports.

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

To connect directly with another AfterTalk user without manual port forwarding, static IPs, or manual router setup, use [Internet Peering](/AfterTalk/docs/peers/) instead — enabling **Bridge Local Macs** on a trusted peer automatically attaches a safe **soft-seed** local LAN bridge when the router is off, and seamlessly hands off to your configured **AppleTalk Router** whenever you start it.

## Monitor ports, routes & zones

Click **Activity…** in **Settings → Router** (or choose **Activity…** from the toolbar’s **Router** menu) to open **Router Activity**. Inspect live port status, the **Phase** column (`Phase 1`, `Phase 1/2`, or `Phase 2`), and packet counters under **Ports**; learned RTMP/AURP networks and their **Phase** (`Phase 1` or `Phase 2`) under **Routing Table**; ZIP zone mappings under **Zones**; router lifecycle events under **Log**; and what was blocked under **Firewall**.

![Router Activity window in AfterTalk showing active EtherTalk, LocalTalk over UDP, and AURP ports with the Phase column and live packet counters](/AfterTalk/gui/light/router-activity.png)
![Router Activity window in AfterTalk showing active EtherTalk, LocalTalk over UDP, and AURP ports with the Phase column and live packet counters](/AfterTalk/gui/dark/router-activity.png)

*Router Activity showing live ports, Phase 1/2 status, routes, zones, and packet counters*

## Protection for old Macs

Classic Mac OS was written for networks where everyone could be trusted. AfterTalk therefore checks what comes from peers, AURP tunnels such as GlobalTalk, and dial-in callers before it reaches your Macs, and drops:

- **Malformed packets:** DDP, NBP, RTMP, ZIP, AEP, ATP, ADSP, and MacIP packets with names, lengths, or numbers that the protocol doesn’t allow.
- **Forged senders:** packets from a tunnel that claim to come from a Mac on your own network, or that send the answers to one.
- **Changes to your network from outside:** routing tables and zone changes, which only a router on the same cable may send. A broken zone change also crashes Mac OS X 10.5.6 and earlier.
- **Echo requests to a whole network**, which make every Mac answer at once.
- **Known attacks inside MacIP and between dial-in callers:** the ping of death, which crashes System 7; packets with the same sender and receiver (LAND), which crash MacTCP and Mac OS 8.0; and floods of new TCP connections, which crash MacTCP.
- **Uninvited connections from the internet** to Macs that MacIP [connects directly to your network](/AfterTalk/docs/dial-in/#connect-directly-to-your-network). Computers in your own network can reach them.

There is nothing to set up. **Router Activity → Firewall** shows the reason, sender, receiver, and number of blocked packets, also when the router is off. `aft router start` prints them with its status.

![Router Activity window in AfterTalk with the Firewall tab open, listing the reason, sender, receiver, port and number of blocked packets](/AfterTalk/gui/light/router-firewall.png)
![Router Activity window in AfterTalk with the Firewall tab open, listing the reason, sender, receiver, port and number of blocked packets](/AfterTalk/gui/dark/router-firewall.png)

Only clear violations are blocked, because some old software bends the rules. A harmful packet that follows the rules and isn’t a known attack still gets through. Macs on the same cable can also reach each other without AfterTalk, so it can’t protect them from one another. MacIP Macs that share this computer's connection and PPP Macs are behind network address translation, so computers on the internet can’t open connections to them.

## Start a router from Terminal

This example joins Ethernet (with EtherTalk Phase 1 transition routing enabled), a zero-root QEMU UDP Ethernet switch, and LocalTalk over UDP. Replace `en0` with your Ethernet interface and use network numbers available in your setup:

```bash
aft router start --phase1-transition \
  --port en0:100-105:Studio \
  --port udp-eth://127.0.0.1:15000:110-115:QEMU \
  --port ltoudp:200:Workshop
```

You can also query or connect directly over an AURP peer from any `aft talk`, `aft afp`, or `aft print` command using `--aurp`:

```bash
aft talk discover --aurp router.example.com --all
```

See [`aft router`](/AfterTalk/docs/cli/#aft-router--phase-12-appletalk-internet-router) in the [CLI reference](/AfterTalk/docs/cli/) for all port specifications, Phase 1 transition flags, and AURP peering options.
