---
title: "File sharing"
description: "Share a folder with a Classic Mac or open an AppleShare volume in AfterTalk."
---

AfterTalk can serve a folder to a Classic Mac or connect to the Mac’s own File Sharing service. Start with a folder of files you can copy for testing.

![AfterTalk’s Chooser lists AppleShare servers in the Engineering zone.](/AfterTalk/gui/light/hero-chooser.png)
![AfterTalk’s Chooser lists AppleShare servers in the Engineering zone.](/AfterTalk/gui/dark/hero-chooser.png)

*AfterTalk’s Chooser lists AppleShare servers in the Engineering zone.*

## Share a folder from AfterTalk

On first launch, you can pick a folder directly in Setup Assistant. To change an existing share, stop the service before editing its settings.

![File Sharing in Setup Assistant](/AfterTalk/gui/light/04-wizard-file-sharing.png)
![File Sharing in Setup Assistant](/AfterTalk/gui/dark/04-wizard-file-sharing.png)

*Choosing the shared folder during setup*

1. Open **Settings → AppleShare**. Set a server name that you’ll recognize in Chooser, such as **Studio**.
2. Add a folder and give the volume a name, such as **Exchange**. The server name identifies the computer. The volume name appears under the disk icon.
3. Choose the interface facing the Mac. Use EtherTalk for a Mac on Ethernet. Enable TCP as well if you want to connect by IP address.
4. Review guest access and write permissions, then start the server. Open **AppleShare Activity** to check for connected users.

![AfterTalk’s AppleShare settings](/AfterTalk/gui/light/04-appleshare.png)
![AfterTalk’s AppleShare settings](/AfterTalk/gui/dark/04-appleshare.png)

*AfterTalk’s AppleShare settings*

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
