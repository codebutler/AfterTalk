---
title: Easy peering
description: Connect two copies of AfterTalk over the internet and choose which folders, printers and Macs the other person can use.
---

Easy peering connects two copies of AfterTalk over the internet. Each person chooses which shared folders, printers and Macs the other can use.

## Connect to another AfterTalk user

1. Both of you open **Settings → Peers**. Check the **Display Name**, **Zone** and **Visibility**. If Peer Sharing is off, click **Start**.
2. Click **Copy My Peer Code** and send it privately to the other person.
3. Ask the other person to click **Add Peer…**, paste your code and click **Send Request**.
4. In **Requests**, double-click the incoming request. Compare the public key fingerprint with the other person over the phone or another separate channel before you approve it.
5. Select **AppleShare** to offer files or **Printing** for printers. Leave **Bridge Local Macs** off unless you also want them to reach Macs on your local network. Click **Approve**.

![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/light/09-peers.png)
![Peers settings in AfterTalk with three trusted peers and their connection status](/AfterTalk/gui/dark/09-peers.png)

*Peers settings in AfterTalk*

## Share a folder

1. Set up [file sharing](/AfterTalk/docs/file-sharing/). In **Settings → AppleShare**, edit the folder and check **Peer Access**. Give read access if they only need to copy files out.
2. Ask the other person to open **Settings → Peers → Trusted**, double-click your name and click **Open in Chooser** once you’re connected.
3. To change what you share later, double-click the other person in **Trusted**. Adjust the permissions or click **Remove** to revoke trust.

If either of you appears offline, click **Activity…** in Peers settings to check the connection and relay status.

## Find your code from Terminal

The first command prints your peer code and identity. The second lists saved peers and requests.

```bash
aft p2p id
aft p2p status
```
