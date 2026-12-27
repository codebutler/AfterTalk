---
title: "Router, zones and AURP"
description: "Help Macs on different networks find the same shared disks and printers."
---

A Mac on LocalTalk can use a printer on Ethernet. AfterTalk connects the two networks so you can pick the printer in Chooser. The names you see there for groups of devices are called zones.

The Phase 2 AppleTalk Router connects EtherTalk, LocalTalk over UDP, TashTalk USB adapters and AURP tunnels. Give each network a distinct number range.

![Port configuration in AfterTalk’s Router settings](/AfterTalk/gui/light/12a-router-ports.png)
![Port configuration in AfterTalk’s Router settings](/AfterTalk/gui/dark/12a-router-ports.png)

*Port configuration in AfterTalk’s Router settings*

## Connect two networks

1. On an existing network, check **Network Inspector** for routes and zones. Match the existing seed router’s settings. Use the example below only on an isolated lab network.
2. In **Settings → Router → Ports**, add the Ethernet interface. Assign range 100–105 and zones Engineering and QA.
3. Add LocalTalk over UDP for the emulator. Assign network 200 and zone LocalTalk. For physical LocalTalk hardware, choose the TashTalk serial adapter instead.
4. Start the router and open **Router Activity**. Check both ports, then inspect Routes and Zones.

```sh
aft router start --port en0:100-105:Engineering,QA \
  --port ltoudp:200-200:LocalTalk
```

## Verify a cross-zone mount

Open **Chooser → AppleShare** on a Mac. Select the other zone, then connect to a server there. If the zone list is missing, check that the router advertises more than one zone and that the Mac uses the correct interface.

![Selecting a zone in the System 7.6.1 Chooser](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/rtr-chooser-multizone-sys761.png)

*Selecting a zone in the System 7.6.1 Chooser*

## Add an AURP peer

Agree on non-overlapping ranges with the peer’s administrator. In **Router → AURP**, add their hostname and UDP port (normally 387). Configure the reciprocal peer at the far end. Use a trusted network path.

```sh
aft router start --port en0:softseed:100-105:Engineering \
  --aurp-peer router.example.com:387
```

Replace the example hostname. Verify remote routes in Router Activity and check `aft talk zones --interface en0`. If the route exists but hosts are missing, look up the exact zone with `aft talk discover --interface en0 --zone Engineering`.

**Exterior isolation** applies to every route. The router never forwards traffic between two AURP tunnels, between AURP and a [trusted peer](/AfterTalk/docs/peers/), or between two peers. Configure a direct connection for each required pairing.
