---
title: Peer Sharing
description: Link your vintage Mac network to a friend’s over the internet with an invite code.
---

Link your network of vintage Macs to a friend’s, wherever they are. Their Macs show up in your Chooser, so you can share files, print on each other’s printers, or play network games like [Marathon](https://macintoshgarden.org/games/marathon) and [Bolo](https://macintoshgarden.org/games/bolo). All it takes is an invite code. You don’t need to forward ports or set up a VPN.

Connections are end-to-end encrypted, and you decide what each friend can use. Friends can’t reach each other through your computer. They also don’t see networks that you’re connected to through other routers, such as GlobalTalk.

## Link with a friend

The quickest way is the **Peer Sharing** page of Setup Assistant. Click **Copy Invite Link** and send the link to your friend, or paste the one your friend sent you.

![Setup Assistant with a button for an invite link and a field for a friend’s link](/AfterTalk/gui/light/wizard-p2p.png)
![Setup Assistant with a button for an invite link and a field for a friend’s link](/AfterTalk/gui/dark/wizard-p2p.png)

*Adding a friend in Setup Assistant*

You can add friends at any other time too:

1. Both of you open **Settings → Peers**. Your friends will see your [Computer Name](/AfterTalk/docs/transports/#computer-name). Click **Start** if Peer Sharing is off.
2. Click **Create Invite Link…** and send the link to your friend privately. It works once. You can also send your permanent code, with **Copy My Peer Code**.
3. Have your friend click **Add Peer…**, paste the invite link or peer code, and click **Send Request**.
4. In **Requests**, double-click the incoming request. Compare the public key fingerprint with your friend over the phone or another separate channel before approving it.
5. Choose what to share: **AppleShare** for shared folders, **Printing** for virtual printers, or **Bridge Local Macs** so your friend’s Macs and your local Macs appear in each other’s Chooser. Click **Trust**.

### Visit a public peer

**Settings → Peers → Directory** lists people who are online now. Select one whose **Access** is **Public**, click **Connect…** (or double-click it), then click **Connect** to visit as a guest, with no approval needed. The **Status** column changes to **Connecting…** and then **Connected**; double-click the peer again and click **Open in Chooser** to browse the folders it shares with everyone.

Both sides need matching versions of AfterTalk. A peer whose **Status** is **Incompatible** cannot be reached until one side updates; double-click it to see which one. If yours is the outdated side, update AfterTalk, or reload the page if you use it in a browser.

A request to a peer code shows **Not sent** in **Requests** until AfterTalk has received that peer’s public keys. It goes out by itself as soon as they arrive, which can take until your friend is online for the first time.

If the peer doesn’t answer within about a minute, AfterTalk tells you. The peer may have just gone offline or be behind a firewall.

### Let your Macs see each other

With **Bridge Local Macs** on for a friend, your vintage Macs and theirs appear in each other’s Chooser. AfterTalk takes care of the routing. It doesn’t disturb an AppleTalk router you already have: it learns from that router instead of replacing it. If you use [AfterTalk’s own router](/AfterTalk/docs/routing/), friends are connected through that one.

In the Chooser, your friend’s Macs are listed in a zone of their own, named after the **Computer Name** of your friend’s computer. Your Macs are in a zone named after yours. To use another name, type it under **Zone** in **Settings → Peers**. If your network has an AppleTalk router, its zones are used instead.

Your friend sees only Macs on the networks your computer is attached to. Before packets from a friend reach your Macs, AfterTalk checks them for errors and known attacks. See [Protection for old Macs](/AfterTalk/docs/routing/#protection-for-old-macs).

If you’d rather set up the routing yourself, clear **Automatically bridge local AppleTalk LAN for bridged peers** in **Settings → Peers**. Sharing files and printers with friends works without it.

### Try it in the Web Demo

The [Web Demo](/AfterTalk/demo/) can link up too, with another browser or with AfterTalk on a computer. To try it alone, open the demo in one tab, then open it in a second tab with `?profile=second` added to the address. That makes the second tab a demo of its own, and the two connect by themselves. Each demo gets its own name, such as `AfterTalk-A7F2`, and its own zone, so you can tell them apart in the Chooser. Other people can’t reach the demo’s Macs unless you trust them and turn on **Bridge Local Macs**.

![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/light/09-peers.png)
![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/dark/09-peers.png)

*Peers settings in AfterTalk*

## Share folders and play LAN games

1. To share a folder, set up [file sharing](/AfterTalk/docs/file-sharing/). In **Settings → AppleShare**, select the folder, click **Edit…** and choose a **Peer Access** level (read-only or read & write). New shared folders are for your local network only until you do.
2. To share a printer, turn on [virtual printers](/AfterTalk/docs/printing/). In **Settings → Peers → Trusted**, double-click your friend and check **Printing**. Friends without it don't see your printers.
3. Ask your friend to open **Settings → Peers → Trusted**, double-click your name and click **Open in Chooser** once connected — or open the Chooser on their vintage Mac to see your zone, servers, printers, and games directly.
4. To change permissions later, double-click your friend in **Trusted**. Adjust what’s shared, or click **Remove** to revoke trust.

If a peer appears offline, click **Activity…** in Peers settings to see whether AfterTalk can connect directly or through a relay.

To end the connection to a peer, select it in Peers Activity and click **Disconnect**. You stay trusted peers, but it can’t connect again until you click **Connect** or restart Peer Sharing.

### Use your own relay

Some firewalls block every direct connection. A TURN server gets around that by passing the encrypted traffic on. If you have an account with one, enter its address in **Settings → Peers** under **TURN Relay**, along with the **User Name** and **Password** you got from the provider. Change the port only if yours isn’t 3478.

Check **Relay Only** if you don’t want peers to see your internet address. AfterTalk then never connects directly.

### Play games

Games like Marathon and Bolo stutter if their packets arrive late. AfterTalk sends game traffic ahead of everything else, so you can keep playing while files copy. There’s nothing to turn on. The [Network Map](/AfterTalk/docs/network-map/#find-network-games) shows who’s hosting a game.

![Peers Activity window in AfterTalk showing connected direct and relayed peers, AppleTalk network aliases, and Open in Chooser](/AfterTalk/gui/light/peers-activity.png)
![Peers Activity window in AfterTalk showing connected direct and relayed peers, AppleTalk network aliases, and Open in Chooser](/AfterTalk/gui/dark/peers-activity.png)

*Peers Activity*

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

See [`aft p2p`](/AfterTalk/docs/cli/#aft-p2p--peer-sharing) in the [CLI reference](/AfterTalk/docs/cli/) for everything else, such as approving requests and choosing who can open a folder.
