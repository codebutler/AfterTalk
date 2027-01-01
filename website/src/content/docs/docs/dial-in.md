---
title: Dial-In & MacIP
description: Connect a vintage Mac by serial cable, modem, or emulator (ARAP & PPP), or give LocalTalk and AppleTalk-only Macs IPv4 internet access with MacIP.
---

AfterTalk gives Macs without Ethernet — or Macs on AppleTalk-only networks — full network and internet connectivity in two ways: **Dial-In** (ARAP 1.0/2.0 and PPP over serial, modem, or TCP) and **MacIP** (IPv4 over AppleTalk with zero-root userspace NAT).

## Dial-In (ARAP & PPP)

AfterTalk answers calls from a vintage Mac’s modem or serial port. A Mac connecting with **PPP** gets routed IPv4 internet access, while a Mac connecting with **Apple Remote Access (ARAP)** joins your AppleTalk network.

### Configure the server

1. Open **Settings → Dial-In** and choose **Auto (ARAP & PPP)** under **Protocol** to accept both.
2. For a physical cable, connect the Mac to a USB serial adapter with a null-modem cable, select **Enable Async Serial / Modem Port**, pick the **Serial Port**, and match the Mac’s **Baud Rate**. Select **Answer Real Modem (ATA)** only for a real modem answering phone calls.
3. For an emulator or WiModem232, select **Enable TCP Listener (WiModem232 / Emulators)** (default port `2323`). The listener accepts connections from this computer only. To let a WiModem232 or another computer connect, select **Allow connections from other computers** (`--tcp-host 0.0.0.0` on the command line, `tcp_bind_host` in the MCP and daemon configuration), and set up a user account first.
4. Set a **Username** and **Password** (**Allow Guest Dial-In Access** is off in a new installation; the server does not start with neither an account nor guest access). With an account, PPP callers are asked to log in; a caller without a password continues as a guest only if guest access is on. Dial-in does not start while an account's password is empty. After 10 wrong passwords, a caller is locked out for up to 5 minutes. Choose a **PPP Subnet** distinct from your LAN (`192.168.200.0/24` by default), and verify the ARAP **Network** number and **Zone**.
5. Click **Start**, then **Activity…** to monitor live calls.

![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/light/dial-in.png)
![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/dark/dial-in.png)

*Dial-In settings in AfterTalk*

### Call from the Mac

Connect with [FreePPP](https://macintoshgarden.org/apps/freeppp-262) or [Open Transport](https://macintoshgarden.org/apps/open-transport) PPP for internet access, or [Apple Remote Access](https://macintoshgarden.org/apps/apple-remote-access-client-2x) for AppleTalk. With the default PPP subnet, AfterTalk is reachable at `192.168.200.1` (for [Retro Proxy & TLS Bridge](/AfterTalk/docs/retro-proxy/) or TCP/IP AFP).

![The Remote Access control panel on Mac OS 9.2.2 configured for a Registered User dial-in connection](/AfterTalk/classic/remote-access.png)

*The Remote Access control panel on Mac OS 9.2.2*

![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/light/dial-in-activity.png)
![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/dark/dial-in-activity.png)

*Dial-In Activity showing connected ARAP and PPP clients*

```bash
# List serial ports, then start an Auto ARAP/PPP dial-in server
aft talk dialin --list-serial-ports
aft talk dialin --tcp-port 2323 --user alex --password-stdin

# Accept callers from other computers, such as a WiModem232
aft talk dialin --tcp-port 2323 --tcp-host 0.0.0.0 --user alex --password-stdin
```

See [`aft talk dialin`](/AfterTalk/docs/cli/#aft-talk--appletalk-diagnostics--dial-in) in the [CLI reference](/AfterTalk/docs/cli/) for all serial, modem, ARAP, and PPP options.

## MacIP

**MacIP** carries IPv4 over AppleTalk (DDP type `22`), giving LocalTalk-only Macs (such as a Mac Plus, SE, or PowerBook connected via TashTalk) or AppleTalk-only Ethernet Macs an IP address and internet access without root privileges or kernel `tun`/`tap` devices.

### Start the gateway

1. Open **Settings → MacIP**.
2. Set **Gateway Name**, keep **Subnet** at `192.168.199.0/24` (or another unused private range), and set a **DNS** server (such as `1.1.1.1`).
3. Click **Start**. The gateway runs on every network that AfterTalk uses: Ethernet, LocalTalk over UDP, and TashTalk. The gateway address is `192.168.199.1` by default — use that address for [Retro Proxy & TLS Bridge](/AfterTalk/docs/retro-proxy/) or TCP/IP AppleShare from the vintage Mac. Only AfterTalk’s own services are reachable there (their standard ports, and the ports set in Settings when the gateway starts), not other services on your computer. Under `aft daemon`, the ports of its own file sharing, printing, and Retro Proxy services count, and `"additional_host_ports": [8080]` in the `macip` or `arap` (dial-in) service adds others.

![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/light/06-macip.png)
![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/dark/06-macip.png)

*MacIP settings in AfterTalk*

### Set up the Mac

- **[Open Transport](https://macintoshgarden.org/apps/open-transport) (Mac OS 7.6 through 9):** Open the **TCP/IP** control panel, set **Connect via** to **AppleTalk (MacIP)** and **Configure** to **Using MacIP Server**, then close and save.
- **[MacTCP](https://macintoshgarden.org/apps/mactcp-206) (System 6 and System 7):** Open the **MacTCP** control panel, select LocalTalk or EtherTalk, click **More…**, and set **Obtain Address** to **Server**.

Open any TCP/IP app to trigger lease assignment, and click **Leases…** in MacIP settings to view active leases.

![The Mac OS 9.2.2 TCP/IP control panel connected through MacIP](/AfterTalk/classic/macip-tcpip.png)

*The TCP/IP control panel on Mac OS 9.2.2 with an address from AfterTalk*

```bash
aft macip start --subnet 192.168.199.0/24 --dns 1.1.1.1
```

Without `--interface`, it runs on every Ethernet network and on LocalTalk over UDP.

See [`aft macip`](/AfterTalk/docs/cli/#aft-macip--macip-gateway) in the [CLI reference](/AfterTalk/docs/cli/) for all subnet, lease pool, DNS, and MTU flags.
