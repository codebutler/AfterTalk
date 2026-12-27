---
title: AppleTalk Router
description: Let Macs on different AppleTalk networks find one another in the Chooser.
---

AfterTalk can route AppleTalk between two networks, such as a LocalTalk network and an Ethernet network. Macs on each network can then use the servers and printers on the other, and each network appears as a zone in the Chooser.

## Connect two networks

1. Open **Settings → Router → Ports**. If the router is running, click **Stop** before editing.
2. Select an existing port or click **Add Port**. For the Ethernet side, choose **EtherTalk** under **Type** and select the wired **Interface**.
3. For a network you’re setting up from scratch, set **Mode** to **Seed**. Give this port a **Network** range, such as `100` to `105`, and a zone name such as `Studio`.
4. Add a second port. For a USB LocalTalk adapter, choose **TashTalk (LocalTalk)** and select the **USB Device**. For an emulator using **LocalTalk over UDP**, match its multicast address and port. Assign a different network number, such as `200`, and a zone such as `Workshop`.
5. Click **Start**, then **Activity…** to check the ports and zones. On the vintage Mac, open the Chooser, select AppleShare and look for a server in the other zone.

![Router settings in AfterTalk with an EtherTalk port and a LocalTalk over UDP port](/AfterTalk/gui/light/12a-router-ports.png)
![Router settings in AfterTalk with an EtherTalk port and a LocalTalk over UDP port](/AfterTalk/gui/dark/12a-router-ports.png)

*Router ports in AfterTalk*

## Join a network that already has a router

Select **Non-Seed** to learn network numbers and zones from the existing router. **Soft-Seed** looks for a router first and uses the numbers and zones you entered if it finds none. Keep the number ranges on different networks separate.

For a connection to a remote [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router), open **AURP Tunnels**. To connect to another AfterTalk user over the internet, see [Internet peering](/AfterTalk/docs/peers/).

## Start a router from Terminal

This example joins Ethernet to LocalTalk over UDP. Replace `en0` with your Ethernet interface and use network numbers available in your setup.

```bash
aft router start --port en0:100-105:Studio --port ltoudp:200:Workshop
```

See [`aft router`](/AfterTalk/docs/cli/#aft-router--phase-2-appletalk-internet-router) in the [CLI reference](/AfterTalk/docs/cli/) for all port specifications and AURP peering options.
