---
title: Dial-In & MacIP
description: Connect a vintage Mac by serial cable or modem, or give a Mac that has only AppleTalk access to the internet.
---

AfterTalk can bring old Macs onto your network and the internet in two ways. With **Dial-In**, a Mac calls AfterTalk through its modem or serial port. With **MacIP**, a Mac that is already on your AppleTalk network gets an internet connection through it.

## Dial-In (ARAP & PPP)

Your vintage Mac can dial in to AfterTalk through its modem or serial port, or from an emulator. With **PPP** it gets on the internet. With **Apple Remote Access (ARAP)** it joins your AppleTalk network, so it can use your file servers and printers.

### Configure the server

1. Open **Settings → Dial-In**. Leave **Protocol** on **Auto (ARAP & PPP)** to accept both.
2. Choose how the Mac connects:
   - **Serial cable:** Connect the Mac to a USB serial adapter with a null-modem cable. Select **Enable Async Serial / Modem Port**, pick the **Serial Port** and set the same **Baud Rate** as on the Mac.
   - **Modem:** Do the same, and also select **Answer Real Modem (ATA)**.
   - **Emulator or WiModem232:** Select **Enable TCP Listener (WiModem232 / Emulators)**. It uses port `2323` and accepts only connections from your own computer. For a WiModem232 or another computer, set up an account in the next step and then select **Allow connections from other computers**.
3. Enter a **User Name** and **Password**, or select **Allow Guest Dial-In Access** to let anyone in. AfterTalk needs one or the other to start.
4. Click **Start**. Click **Activity…** to see who’s connected.

If AfterTalk can’t open the serial port, for example because the adapter isn’t plugged in, the settings say so. AfterTalk tries again every few seconds, so you can plug it in later.

The **PPP Subnet** has to be different from your local network. The default, `192.168.200.0/24`, is fine for most. After 10 wrong passwords, a caller has to wait for up to 5 minutes.

![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/light/dial-in.png)
![Dial-In settings in AfterTalk configured for Auto ARAP and PPP on a USB serial port and TCP port 2323](/AfterTalk/gui/dark/dial-in.png)

*Dial-In settings in AfterTalk*

### Call from the Mac

Connect with [FreePPP](https://macintoshgarden.org/apps/freeppp-262) or [Open Transport](https://macintoshgarden.org/apps/open-transport) PPP for internet access, or [Apple Remote Access](https://macintoshgarden.org/apps/apple-remote-access-client-2x) for AppleTalk. Over PPP, the Mac reaches AfterTalk itself at `192.168.200.1`. Use that address for [Retro Proxy](/AfterTalk/docs/retro-proxy/) or for file sharing over TCP/IP.

![The Remote Access control panel on Mac OS 9.2.2 configured for a Registered User dial-in connection](/AfterTalk/classic/remote-access.png)

*The Remote Access control panel on Mac OS 9.2.2*

![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/light/dial-in-activity.png)
![Dial-In Activity window in AfterTalk showing connected ARAP 2.0 and PPP clients and the live session log](/AfterTalk/gui/dark/dial-in-activity.png)

*Dial-In Activity*

```bash
# List serial ports, then start an Auto ARAP/PPP dial-in server
aft talk dialin --list-serial-ports
aft talk dialin --tcp-port 2323 --user alex --password-stdin

# Accept callers from other computers, such as a WiModem232
aft talk dialin --tcp-port 2323 --tcp-host 0.0.0.0 --user alex --password-stdin
```

See [`aft talk dialin`](/AfterTalk/docs/cli/#aft-talk--appletalk-diagnostics--dial-in) in the [CLI reference](/AfterTalk/docs/cli/) for all options.

## MacIP

Some Macs have AppleTalk but no internet connection of their own, such as a Mac Plus, SE or PowerBook on a LocalTalk cable. **MacIP** gives them an IP address and access to the internet through AfterTalk. By default, they share this computer’s connection.

Only your own Macs can use it: those on the same AppleTalk network as AfterTalk, and those on a network that a router connects directly to it. Macs that reach you through GlobalTalk, another tunnel or a peer can’t.

### Start the gateway

1. Open **Settings → MacIP**.
2. Leave **Subnet** at `192.168.199.0/24`, or enter another private range that your network doesn’t use. Leave **DNS** empty to use the same DNS server as this computer, also after you move to another network, or enter one, such as `1.1.1.1`.
3. Click **Start**. Macs on all your AppleTalk networks can now use it.

Macs reach AfterTalk itself at `192.168.199.1`. Use that address for [Retro Proxy](/AfterTalk/docs/retro-proxy/) or for file sharing over TCP/IP. Other programs on your computer can’t be reached there. To open more ports with `aft daemon`, add for example `"additional_host_ports": [8080]` to its `macip` or `arap` (dial-in) service.

![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/light/06-macip.png)
![MacIP settings in AfterTalk with the gateway running](/AfterTalk/gui/dark/06-macip.png)

*MacIP settings in AfterTalk*

### Connect directly to your network

Macs that share this computer’s connection are hidden behind it, so other computers can’t reach them. If you want to open a Mac’s Personal Web Sharing page from another computer, for example, choose **Connect directly to the network**. Each Mac then gets an address in your own network.

![MacIP settings with a direct connection to the network](/AfterTalk/gui/light/06b-macip-direct.png)
![MacIP settings with a direct connection to the network](/AfterTalk/gui/dark/06b-macip-direct.png)

*MacIP settings for a direct connection*

Your router normally gives out the addresses. To choose them yourself, enter a range that nothing else uses, such as `192.168.1.200-192.168.1.220`. On a Mac, this needs the AfterTalk helper. On Linux, run AfterTalk as root.

Some things to know:

- Most Wi-Fi networks should work, but guest networks and those that keep their devices apart may not. Use a cable there, or share this computer’s connection.
- The computer that runs AfterTalk can’t open connections to the Macs. Other computers in your network can.
- Computers on the internet can’t open connections to the Macs. See [Protection for old Macs](/AfterTalk/docs/routing/#protection-for-old-macs).

```bash
sudo aft macip start --direct
```

### Set up the Mac

- **[Open Transport](https://macintoshgarden.org/apps/open-transport) (Mac OS 7.6 through 9):** Open the **TCP/IP** control panel, set **Connect via** to **AppleTalk (MacIP)** and **Configure** to **Using MacIP Server**, then close and save.
- **[MacTCP](https://macintoshgarden.org/apps/mactcp-206) (System 6 and System 7):** Open the **MacTCP** control panel, select LocalTalk or EtherTalk, click **More…**, and set **Obtain Address** to **Server**.

Open any TCP/IP app to trigger lease assignment, and click **Leases…** in MacIP settings to view active leases.

![The Mac OS 9.2.2 TCP/IP control panel connected through MacIP](/AfterTalk/classic/macip-tcpip.png)

*The TCP/IP control panel on Mac OS 9.2.2 with an address from AfterTalk*

```bash
aft macip start --subnet 192.168.199.0/24
```

Without `--interface`, it runs on every Ethernet network and on LocalTalk over UDP.

See [`aft macip`](/AfterTalk/docs/cli/#aft-macip--macip-gateway) in the [CLI reference](/AfterTalk/docs/cli/) for all subnet, lease pool, DNS, and MTU flags.
