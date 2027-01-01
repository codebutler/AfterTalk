---
title: Internet Peering
description: Link your vintage Mac network directly to a friend’s over the internet with a single invite code.
---

Link your vintage Mac network directly to a friend’s over the internet with a single invite code — no port forwarding, VPN, or central server required. Their Macs show up right in your Chooser so you can share files, print across town, or play classic LAN games like [Marathon](https://macintoshgarden.org/games/marathon) and [Bolo](https://macintoshgarden.org/games/bolo).

Connections are end-to-end encrypted, also against future quantum computers, and isolated per peer. Friends who connect to you can’t reach one another through your computer, and you control which folders, printers, and local Macs each person can access. When local AppleTalk network linking is enabled, AfterTalk only shares directly connected local segments and never leaks remote networks learned from external routers such as Apple Internet Router or GlobalTalk.

## Link with a friend

1. Both of you open **Settings → Peers**. Check **Display Name**, **Zone** and **Visibility**, then click **Start** if Peer Sharing is off.
2. Click **Create Invite Link…** to generate a single-use invite, or **Copy My Peer Code** to share your peer code directly, and send it to your friend privately.
3. Have your friend click **Add Peer…**, paste the invite link or peer code, and click **Send Request**.
4. In **Requests**, double-click the incoming request. Compare the public key fingerprint with your friend over the phone or another separate channel before approving it.
5. Choose what to share: **AppleShare** for shared folders, **Printing** for virtual printers, or **Bridge Local Macs** so your friend’s Macs and your local Macs appear in each other’s Chooser. Click **Approve**.

### Visit a public peer

**Settings → Peers → Directory** lists people who are online now. Select one whose **Access** is **Public**, click **Connect…** (or double-click it), then click **Connect** to visit as a guest, with no approval needed. The **Status** column changes to **Connecting…** and then **Connected**; double-click the peer again and click **Open in Chooser** to browse the folders it shares with everyone.

Both sides need matching versions of AfterTalk. A peer whose **Status** is **Incompatible** cannot be reached until one side updates; double-click it to see which one. If yours is the outdated side, update AfterTalk, or reload the page if you use it in a browser.

A request to a peer code shows **Not sent** in **Requests** until AfterTalk has received that peer’s public keys. It goes out by itself as soon as they arrive, which can take until your friend is online for the first time.

If the peer doesn’t answer within about a minute, AfterTalk tells you. The peer may have just gone offline or be behind a firewall.

### Automatic Safe Local LAN Bridging

When any trusted peer has **Bridge Local Macs** enabled, AfterTalk automatically starts a safe **soft-seed** local AppleTalk LAN bridge on your active local interface(s) (EtherTalk, LocalTalk over UDP, or TashTalk) — no manual AppleTalk Router setup required:

- **Never breaks an existing AppleTalk LAN:** Before seeding anything, the bridge probes in the AppleTalk startup range using ZIP `GetNetInfo` and RTMP Request. If an existing seed router (such as Apple Internet Router, Netatalk `atalkd`, or TashRouter) answers, AfterTalk joins non-seed without emitting conflicting seed ranges; it only softly seeds a clean fallback range and zone if your LAN has no router at all.
- **Directly connected local Macs only:** Even if another router on your LAN connects to GlobalTalk or remote AURP zones, P2P bridging strictly exports and forwards only directly connected local segments (`distance == 0`) and never leaks indirect remote routes.
- **Plays nicely with your own router:** If you already configured and started **Settings → Router**, AfterTalk attaches bridged peers directly to your running router without disturbing your ports or stopping your router when peers disconnect.
- **Easy opt-out & clean fallback:** Uncheck **Automatically bridge local AppleTalk LAN for bridged peers** in **Settings → Peers** (or pass `--no-auto-lan-bridge` to `aft p2p run`) to opt out. If a local interface cannot be opened (for example, missing BPF permissions), AfterTalk keeps direct P2P file sharing and printing online and notes the fallback status.

Packets from peers are also checked for broken formats and known attacks before they reach your Macs. See [Protection for old Macs](/AfterTalk/docs/routing/#protection-for-old-macs).

### Peering Classic Macs in the Web Demo

The interactive browser [Web Demo](/AfterTalk/demo/) runs the exact same AppleTalk Router, `NetworkNumberRemapper`, and low-latency P2P transport inside WebAssembly — bridging its virtual EtherTalk switch (`wasm0`) directly across WebRTC and same-browser tabs:

- **Two browsers, or browser to native Mac/Linux:** Open the Web Demo in two tabs (peered automatically over `BroadcastChannel`) or connect two browsers / a browser and native AfterTalk over WebRTC. Booted System 6.0.8 and System 7.5.5 virtual Macs learn each other’s zones in Chooser, mount remote AppleShare volumes, print, and play AppleTalk LAN games seamlessly.
- **Deterministic `AfterTalk-<4HEX>` names & unique zones:** Fresh Web Demo profiles automatically initialize their P2P display name to a deterministic `AfterTalk-<4HEX>` handle (derived from the peer fingerprint, for example `AfterTalk-A7F2`) and seed a matching unique per-browser AppleTalk zone so two demo tabs or browsers appear as distinct remote zones in Classic Mac Chooser immediately.
- **Zero network-number collisions:** Even when two browsers boot identical virtual LANs on the same default cable range, AfterTalk automatically remaps colliding ranges per peer so every virtual Mac remains uniquely reachable.
- **Strict isolation by default:** Public Internet Guests and non-bridged Trusted Peers can only reach AfterTalk’s own shared volumes and services — never your virtual Macs on `wasm0` unless you explicitly enable **Bridge Local Macs** for a Trusted Peer (or peer two local demo tabs).

![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/light/09-peers.png)
![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/dark/09-peers.png)

*Peers settings in AfterTalk*

## Share folders and play LAN games

1. To share a folder, set up [file sharing](/AfterTalk/docs/file-sharing/). In **Settings → AppleShare**, select the folder, click **Edit…** and choose a **Peer Access** level (read-only or read & write). New shared folders are for your local network only until you do. Friends can reach your folders with any **Share on** setting, including **TCP/IP Only**.
2. To share a printer, turn on [virtual printers](/AfterTalk/docs/printing/). In **Settings → Peers → Trusted**, double-click your friend and check **Printing**. Friends without it don't see your printers.
3. Ask your friend to open **Settings → Peers → Trusted**, double-click your name and click **Open in Chooser** once connected — or open the Chooser on their vintage Mac to see your zone, servers, printers, and games directly.
4. To change permissions later, double-click your friend in **Trusted**. Adjust what’s shared, or click **Remove** to revoke trust.

If a peer appears offline, click **Activity…** in Peers settings to check direct UDP connectivity and relay status.

To end the connection to a peer, select it in Peers Activity and click **Disconnect**. You stay trusted peers, but it cannot connect again until you click **Connect** or start Peer Sharing again.

### Use a TURN relay

Some firewalls block every direct connection. A TURN server passes the encrypted traffic on instead. In **Settings → Peers**, enter its address in **TURN Relay**, its port if it is not 3478, and the **User Name** and **Password** your provider gave you. You can also paste a whole address such as `turn:name:password@turn.example.com:3478`, and AfterTalk fills in the other fields. Check **Relay Only** to never connect directly, for example so that peers don't see your internet address.

### Automatic Low-Latency Game Traffic Prioritization

Classic AppleTalk lockstep games like **Marathon** and **Bolo** rely on unbatched real-time DDP datagrams that can stutter behind noisy NBP, RTMP, ZIP, or print-spooling traffic over the internet. AfterTalk’s P2P transport automatically prioritizes real-time game DDP datagrams and AEP latency probes ahead of interactive file sharing and background chatter — with built-in anti-starvation scheduling so RTMP, NBP, and ZIP keepalives always stay healthy even during saturated transfers, with no manual toggle required.

![Peers Activity window in AfterTalk showing connected direct and relayed peers, AppleTalk network aliases, and Open in Chooser](/AfterTalk/gui/light/peers-activity.png)
![Peers Activity window in AfterTalk showing connected direct and relayed peers, AppleTalk network aliases, and Open in Chooser](/AfterTalk/gui/dark/peers-activity.png)

*Peers Activity showing direct and relayed connections*

## How connections are protected

Every key exchange and every signature combines a well-tested elliptic-curve algorithm with a new post-quantum one: X25519 with ML-KEM-768, and Ed25519 with ML-DSA-65. An attacker would have to break both. Someone who records your traffic today can’t decrypt it later with a quantum computer.

Your peer code is a fingerprint of your public keys. Since a code only fits the keys it was made from, nobody on the relays can put other keys in their place. AfterTalk encrypts files, print jobs and game traffic itself, on top of the encryption that WebRTC adds.

This arrived with protocol version 4, which replaced all earlier keys. Peers from older versions have to update, exchange new peer codes and approve each other again. The [protocol specification](https://github.com/codebutler/AfterTalk/blob/main/docs/P2P_PROTOCOL.md) has every detail.

## Manage peers from Terminal

The first command prints your peer code and fingerprint. The second generates an invite link, and the third lists saved peers and pending requests.

```bash
aft p2p id
aft p2p invite --apple-share --printing
aft p2p status
```

See [`aft p2p`](/AfterTalk/docs/cli/#aft-p2p--internet-peering) in the [CLI reference](/AfterTalk/docs/cli/) for trust approvals, per-folder ACLs, backups, and running the headless peering daemon.
