---
title: "Trusted peers"
description: "Exchange Peer Codes and choose which services another AfterTalk installation can reach."
---

Pair two AfterTalk installations by exchanging Peer Codes. Decide whether the other computer needs access to files, printers or a whole AppleTalk network.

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
