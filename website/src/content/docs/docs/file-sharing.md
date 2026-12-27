---
title: "File sharing"
description: "Open a folder from your modern computer on a vintage Mac, or browse the Mac’s disks in AfterTalk."
---

Share a folder on your modern computer and open it in Finder on your vintage Mac. Try copying a document first. If your files are on the vintage Mac, you can share its disk instead.

![AfterTalk with the unified Chooser and Macintosh HD open](/AfterTalk/gui/light/aftertalk-action.png)
![AfterTalk with the unified Chooser and Macintosh HD open](/AfterTalk/gui/dark/aftertalk-action.png)

*The expanded Chooser and a Finder window in AfterTalk*

## Share a folder from AfterTalk

On first launch, you can pick a folder directly in Setup Assistant. For a first test, use a read-only copy.

1. Open **Settings → AppleShare**. Set a server name that you’ll recognize in Chooser, such as **Studio**.
2. Add a folder and give the volume a name, such as **Exchange**. The server name identifies the computer. The volume name appears under the disk icon.
3. Choose the interface facing the Mac. Use EtherTalk for a Mac on Ethernet. Enable TCP as well if you want to connect by IP address.
4. Review guest access and write permissions, then start the server. Open **AppleShare Activity** to check for connected users.

## Change a live share

Use **Add**, **Remove** or **Edit** in the shared folders list while the server runs. Ask users to finish writes before removing a folder. Reconnect from the Mac to check its new volume list. A server-wide read-only setting also restricts folders marked writable.

For [Trusted Peers](/AfterTalk/docs/peers/), check the peer’s AppleShare permission and each folder’s access list. A cryptographically verified P2P connection can log in as Guest even when Guest is disabled for LAN and TCP clients. Folder permissions still apply.

## Serve from the command line

For a read-only guest volume on a private test network, you can also run the server from a terminal. Substitute your own interface for `en0`. Stop the GUI server first if it’s already using that interface.

```sh
mkdir -p "$HOME/Exchange"
aft afp serve --interface en0 --name Studio --read-only \
  --volume "$HOME/Exchange:Exchange"
```

## Mount it on the Classic Mac

1. Choose **Apple menu → Chooser → AppleShare**. If you see zones, select the one containing the server.
2. Select **Studio** and click **OK**. Sign in with the configured account or select **Guest** for the read-only example.
3. Select **Exchange** and click **OK**. Open the new disk on the desktop and copy a file to the local disk. Drag the network disk to the Trash to disconnect.

![Selecting a server in Mac OS 9.2.2](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/02-macos922-chooser-afpserver.png)

*Selecting a server in Mac OS 9.2.2*

![A mounted AppleShare volume in System 7.6.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys761.png)

*A mounted AppleShare volume in System 7.6.1*

## Open a disk from the Mac

1. On System 7, open **Sharing Setup**. On Mac OS 8 or 9, open **File Sharing**. Fill in the owner and computer names, set a password and start File Sharing.
2. Select a folder in Finder, open its sharing settings from the File menu and grant access to the intended user. Check **Users & Groups** if the account can sign in but the folder is missing.
3. In AfterTalk, choose **Chooser → AppleShare**, select the Mac and connect. Log in, choose the volume and open a folder. To work in your normal file manager, [mount the volume with FSKit or FUSE](/AfterTalk/docs/mounts/).

![Sharing Setup in System 7.6.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/05-sys761-sharing-setup.png)

*Sharing Setup in System 7.6.1*

![Macintosh HD open in AfterTalk’s icon view](/AfterTalk/gui/light/hero-finder.png)
![Macintosh HD open in AfterTalk’s icon view](/AfterTalk/gui/dark/hero-finder.png)

*Macintosh HD open in AfterTalk’s icon view*

## Keep icons and resource forks

A Classic Mac application can store its code in the resource fork. Copying only the data fork can leave a file that looks empty. Use AfterTalk’s AFP transfers to preserve both forks and Finder information.

For storage on a filesystem that drops Mac metadata, select the file in AfterTalk and choose **Export as MacBinary (.bin)**. Upload a MacBinary (`.bin`) or BinHex (`.hqx`) file through AfterTalk to decode it onto the Mac. Open the result in Finder and check the icon and application.

![Finder recognizes the transferred file on Mac OS 8.1](/AfterTalk/test-matrix/artifacts/20261226-phase1-fixes-live/08-macos81-afp-dualfork-authentic-icon.png)

*Finder recognizes the transferred file on Mac OS 8.1*

## Choose an AFP version

AfterTalk negotiates the Apple Filing Protocol (AFP) with each client. Choose a transport that the client supports.

| Client | Server support |
| --- | --- |
| System 6.0.x and Apple IIgs with GS/OS | AFP 1.1 over AppleTalk. AfterTalk also supports the six-byte ProDOS Info field for Apple IIgs files. |
| System 7 through Mac OS 9 | AFP 2.0, 2.1 and 2.2. Use AppleTalk or enable TCP for clients that support it. |
| Mac OS X 10.0–10.6 | AFP 3.0, 3.1 and 3.2 over TCP/DSI. In Finder, connect to `afp://` followed by the server address. |

AFP 3.x includes `FPLoginExt`, three-stage DHX2 authentication, UTF-8 long filenames and 64-bit file offsets and volume sizes for files and disks larger than 2 GB. For tested combinations of clients and transports, consult the [test matrix](/AfterTalk/test-matrix/).
