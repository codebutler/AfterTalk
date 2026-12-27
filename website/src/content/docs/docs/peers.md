---
title: "Trusted Peers"
description: "Invite a friend to share folders or printers over the Internet."
---

You and a friend can connect your vintage Macs even if you live miles apart. Exchange Peer Codes or send a one-time invite link. Each of you decides which folders, printers and local Macs to share.

![Trusted computers and pending requests in Peers settings](/AfterTalk/gui/light/09-peers.png)
![Trusted computers and pending requests in Peers settings](/AfterTalk/gui/dark/09-peers.png)

*Trusted computers and pending requests in Peers settings*

## Pair two hosts

1. On each computer, open **Settings → Peers** and start peer sharing. Choose a recognizable display name. Leave public discovery off for a private pairing.
2. Click **Copy My Peer Code** on the first host. Send the code directly to the other administrator.
3. On the second host, choose **Add Peer**, paste the code and send a trust request.
4. In **Pending** on the first host, compare the fingerprint with the other administrator over a separate channel. Approve only the permissions needed for the test.

## Verify access

Check **Peers Activity** while both computers are online. With AppleShare permission, start a [share](/AfterTalk/docs/file-sharing/) and open it from the other computer. A Classic Mac on the LAN needs bridging permission and a [router port](/AfterTalk/docs/routing/) to reach a remote zone.

![System 7.6.1 with a volume mounted across zones](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/rtr-crosszone-mount-sys761.png)

*System 7.6.1 with a volume mounted across zones*

Use **Remove Peer** to withdraw access and check that the host disappears from the trusted list. A one-time invite can grant permissions on acceptance. Treat the link as private.

## Share one folder

Choose **Create Invite Link** to send a single-use invitation with preset permissions. Grant AppleShare, leave Printing and LAN bridging off, and review the per-peer access controls for each shared folder. Try mounting the allowed folder and check that a private folder stays hidden. Verified P2P Guest login is independent of the LAN Guest switch.

## How connections work

Trusted Peers carries AppleTalk over the Internet without a central AfterTalk server. Each installation keeps an Ed25519 identity and uses X25519 for key agreement. Native peers use encrypted UDP with hole punching. The [browser client](/AfterTalk/docs/embed/) uses WebRTC data channels secured by DTLS. Trystero and Nostr provide signaling. AfterTalk remaps overlapping AppleTalk network ranges.

Connections are strictly pairwise. If Alice and Bob both connect to your host, neither can reach the other through it. The router also blocks P2P to AURP and AURP to AURP transit. LAN bridging only extends access to your local network.
