---
title: AppleTalk Router
description: Connect AppleTalk networks with each other, such as LocalTalk with Ethernet, or over the internet with AURP and GlobalTalk.
---

AfterTalk can connect AppleTalk networks with each other. For example, a Mac Plus on a LocalTalk cable can use a file server on Ethernet, and a Mac in an emulator can print on a real LaserWriter. Each network appears as a zone in the Chooser. AfterTalk can also connect your network to others over the internet, with AURP or GlobalTalk.

## Network numbers, zones and modes

An AppleTalk router needs to know three things about each network:

- **Network number:** Every network needs a number between `1` and `65279` that no other network uses. A LocalTalk network has one number, such as `200`. An Ethernet network can have a range, such as `100–105`, with room for 253 devices per number.
- **Zone:** A name that groups devices in the Chooser, such as `Studio` or `Workshop`. If you leave it empty, AfterTalk uses your [Computer Name](/AfterTalk/docs/transports/#computer-name).
- **Mode:** Where the number and zone come from. Choose **Seed** if AfterTalk is the only router on that network, so it decides. Choose **Non-Seed** if there’s already a router to learn them from. **Soft-Seed** learns them if there is a router, and otherwise uses what you entered.

## Connect local networks

Each network you connect is a *port* of the router.

1. Open **Settings → Router → Ports**. If the router is running, click **Stop**.
2. Click **Add…**. For Ethernet, choose **EtherTalk** under **Type** and select the **Interface**. Set **Mode** to **Seed**, and enter a **Network** range such as `100` to `105` and a zone such as `Studio`.
3. Click **Add…** again for the second network:
   - **TashTalk (LocalTalk)** for a USB LocalTalk adapter. Select its **USB Device**.
   - **LocalTalk over UDP** for emulators such as Mini vMac. The address and port have to match the emulator’s.
   - **UDP Ethernet (QEMU)** for a Mac in QEMU. Enter its **UDP Endpoint**, such as `udp://127.0.0.1:15000`.

   Give it a number that isn’t taken yet and a zone such as `Workshop`. LocalTalk networks have a single number, and **UDP Ethernet (QEMU)** has a range.
4. Click **Start**.

On a vintage Mac, open the Chooser. Both zones should be there, each with the servers and printers of that network.

The Web Demo offers only **EtherTalk** ports and AURP tunnels, because browsers can’t open the others.

![Router settings in AfterTalk showing EtherTalk, UDP Ethernet (QEMU), and LocalTalk over UDP ports](/AfterTalk/gui/light/12a-router-ports.png)
![Router settings in AfterTalk showing EtherTalk, UDP Ethernet (QEMU), and LocalTalk over UDP ports](/AfterTalk/gui/dark/12a-router-ports.png)

*Router Ports settings in AfterTalk*

### Very old Ethernet Macs

Early AppleTalk on Ethernet, known as Phase 1, can’t talk to the later Phase 2 directly. If you have Macs that still use it, select **Phase 1 transition routing** under **Settings → Router → Advanced**. AfterTalk then connects them with the others. LocalTalk networks need no setting for this.

### Join a network that already has a router

Set **Mode** to **Non-Seed** for the port on that network, and leave the numbers and zones to the other router. Use numbers for your other networks that it doesn’t use yet. This also works when LocalTalk is what joins the two routers.

## AURP tunnels

**AURP** connects AppleTalk networks over the internet or any other IP network. Use it to join [GlobalTalk](https://marchintosh.com/globaltalk.html), or to connect with [Apple Internet Router](https://macintoshgarden.org/apps/apple-internet-router) (with its AppleTalk/IP Wide Area Extension) or [jrouter](https://drjosh.dev/jrouter/). It also helps with a vintage Mac [on Wi-Fi](/AfterTalk/docs/troubleshooting/#appletalk-over-wi-fi).

1. Open **Settings → Router → AURP Tunnels** (click **Stop** first if the router is running).
2. Enter the other router’s hostname or IP address and click **Add**. AURP normally uses UDP port `387` on both sides.
3. Click **Start**. When the other side has added you as well, its zones appear in your Chooser.

If the other router can’t be reached, your own networks still work, and AfterTalk keeps trying. The tab and **Router Activity** say what is wrong.

![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/light/router-aurp.png)
![Router AURP Tunnels settings in AfterTalk showing a configured GlobalTalk peer over UDP port 387](/AfterTalk/gui/dark/router-aurp.png)

*AURP tunnel configuration in Settings → Router → AURP Tunnels*

If the other person also uses AfterTalk, [Peer Sharing](/AfterTalk/docs/peers/) is easier. It needs no open ports, fixed address or router settings, and it works whether or not your router is on.

## Monitor ports, routes & zones

Click **Activity…** in **Settings → Router** to see what the router is doing:

- **Ports** shows each network and how much traffic it has.
- **Routing Table** and **Zones** list the networks and zones it has learned about.
- **Log** shows what happened and when.
- **Firewall** shows what was [blocked](#protection-for-old-macs).

![Router Activity window in AfterTalk showing active EtherTalk, LocalTalk over UDP, and AURP ports with the Phase column and live packet counters](/AfterTalk/gui/light/router-activity.png)
![Router Activity window in AfterTalk showing active EtherTalk, LocalTalk over UDP, and AURP ports with the Phase column and live packet counters](/AfterTalk/gui/dark/router-activity.png)

*Router Activity*

## Protection for old Macs

Classic Mac OS was written for networks where everyone could be trusted. AfterTalk therefore checks what comes from peers, AURP tunnels such as GlobalTalk, and dial-in callers before it reaches your Macs, and drops:

- **Malformed packets:** DDP, NBP, RTMP, ZIP, AEP, ATP, ADSP, and MacIP packets with names, lengths, or numbers that the protocol doesn’t allow.
- **Forged senders:** packets from a tunnel that claim to come from a Mac on your own network or behind another tunnel, or that send the answers to one.
- **Changes to your network from outside:** routing tables and zone changes, which only a router on the same cable may send. A broken zone change also crashes Mac OS X 10.5.6 and earlier.
- **Echo requests to a whole network**, which make every Mac answer at once.
- **Known attacks inside MacIP and between dial-in callers:** the ping of death, which crashes System 7; packets with the same sender and receiver (LAND), which crash MacTCP and Mac OS 8.0; and floods of new TCP connections, which crash MacTCP.
- **Uninvited connections from the internet** to Macs that MacIP [connects directly to your network](/AfterTalk/docs/dial-in/#connect-directly-to-your-network). Computers in your own network can reach them.

There is nothing to set up. **Router Activity → Firewall** shows the reason, sender, receiver, and number of blocked packets, also when the router is off. `aft router start` prints them with its status.

![Router Activity window in AfterTalk with the Firewall tab open, listing the reason, sender, receiver, port and number of blocked packets](/AfterTalk/gui/light/router-firewall.png)
![Router Activity window in AfterTalk with the Firewall tab open, listing the reason, sender, receiver, port and number of blocked packets](/AfterTalk/gui/dark/router-firewall.png)

Only clear violations are blocked, because some old software bends the rules. A harmful packet that follows the rules and isn’t a known attack still gets through. Macs on the same cable can also reach each other without AfterTalk, so it can’t protect them from one another. Computers on the internet can’t open connections to Macs that use MacIP or dial in with PPP.

## Start a router from Terminal

This example connects Ethernet, including Phase 1 Macs, with a Mac in QEMU and with LocalTalk over UDP. Replace `en0` with your Ethernet interface, and use numbers that are free on your network:

```bash
aft router start --phase1-transition \
  --port en0:100-105:Studio \
  --port udp-eth://127.0.0.1:15000:110-115:QEMU \
  --port ltoudp:200:Workshop
```

To look at a network on the other side of an AURP tunnel without running a router, add `--aurp` to an `aft talk`, `aft afp` or `aft print` command:

```bash
aft talk discover --aurp router.example.com --all
```

See [`aft router`](/AfterTalk/docs/cli/#aft-router--phase-12-appletalk-internet-router) in the [CLI reference](/AfterTalk/docs/cli/) for all options.
