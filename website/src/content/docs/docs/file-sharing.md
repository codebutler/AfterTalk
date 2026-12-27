---
title: File sharing (AppleShare)
description: Use AfterTalk as an AppleShare file server, browse vintage Mac disks as an AFP client, or mount them natively in macOS Finder or Linux FUSE.
---

AfterTalk works in both directions over AFP 1.1 through 3.2 (AppleTalk and TCP/IP): share folders from your modern Mac or Linux computer so they appear in a vintage Mac’s Chooser, or connect to a vintage Mac’s shared disks from AfterTalk. Resource forks, Type/Creator codes, Finder flags, labels, and Desktop Database icons are preserved in both directions (via native macOS extended attributes or AppleDouble `._*` sidecars on Linux).

## As a server

Share one or more local folders as AppleShare volumes for System 6 through Mac OS X and Apple IIgs clients.

1. Open **Settings → AppleShare** (click **Stop** first if the server is already running).
2. Set **Server Name** (for example `AfterTalk`) and choose the transport(s) under **Share on**.
3. Under **Shared Folders**, add each local folder and set its **Volume Name** and optional per-folder read-only or peer access rules.
4. Under **Access**, configure a **Username** and **Password** (or enable **Allow guests** for open read/write or read-only shares), then click **Start**.
5. For TCP/IP clients (Mac OS 7.5+ with [AppleShare Client 3.7](https://macintoshgarden.org/apps/appleshare-client-372)+ and Mac OS X), enable **Enable TCP/IP** (port `548`), **Advertise via SLP** (Mac OS 8.5–9 Network Browser), and **Advertise via Bonjour** (Mac OS X).

![AppleShare settings in AfterTalk sharing two folders over AppleTalk and TCP/IP with Bonjour and SLP enabled](/AfterTalk/gui/light/appleshare.png)
![AppleShare settings in AfterTalk sharing two folders over AppleTalk and TCP/IP with Bonjour and SLP enabled](/AfterTalk/gui/dark/appleshare.png)

*AppleShare server settings in AfterTalk*

On the vintage Mac, open **Apple menu → Chooser → AppleShare**, select your AfterTalk server (or click **Server IP Address…** for TCP/IP), sign in, and mount the shared volume.

![Mac OS 9.2.2 with AfterTalk selected in the Chooser and the Shared Files disk open in the Finder](/AfterTalk/classic/file-sharing.png)

*Mac OS 9.2.2 mounted to a folder shared by AfterTalk*

### Run from Terminal

```bash
aft afp serve --interface en0 --tcp --name AfterTalk --read-only \
  --volume "$HOME/Shared Files:Shared Files"
```

See [`aft afp serve`](/AfterTalk/docs/cli/#aft-afp-serve) for authentication, guest policies, and transport flags.

## As a client

Connect to any classic Mac, AppleShare IP, Netatalk, or Mac OS X AFP server from AfterTalk’s Chooser.

1. Enable File Sharing on the vintage Mac and grant access to the disk or folder.
2. In AfterTalk’s **Chooser**, select **AppleShare** and pick the server from the list (or click **Server Address…** to connect directly by TCP/IP hostname/IP or AppleTalk `net.node.socket`).
3. Authenticate as a **Registered User** (supports Guest, Cleartext, Randnum, 2-Way Randnum, DHCAST128, and DHX2) or **Guest**.
4. Select a volume and choose **AfterTalk** under **Open with** to open it in AfterTalk’s built-in Platinum file browser — or choose **macOS Finder** / **File Manager (FUSE)** to [mount it natively in your OS](#mount-in-finder-or-on-linux).

![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/light/finder-window.png)
![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/dark/finder-window.png)

*Browsing a vintage Mac’s shared volume in AfterTalk*

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Inspecting and editing classic Mac metadata with Get Info*

- **Carrying classic apps across non-Mac filesystems:** Right-click any item and choose **Export as MacBinary (.bin)…** to bundle both forks and Finder metadata into a single portable file (see [Viewers & archives](/AfterTalk/docs/viewers/#archives-and-disk-images)).
- **Previewing files & resources in place:** Double-click files or choose **View Resources** to inspect SimpleText documents, QuickDraw `PICT` graphics, playable `'snd '` sounds, and resource forks — see [Viewers & archives](/AfterTalk/docs/viewers/).
- **Headless CLI:** For interactive or scripted transfers, use [`aft afp connect`](/AfterTalk/docs/cli/#aft-afp-connect).

## Mount in Finder or on Linux

Mount a vintage Mac’s shared volume directly in the host OS so any application can read and write its files while preserving resource forks and Finder metadata.

### macOS Finder (FSKit)

Requires **macOS 26 or later** and AfterTalk installed in `/Applications`.

1. Open **Settings → Finder**, click **Install Helper**, then **Enable Driver…**.
2. In **System Settings → General → Login Items & Extensions → File System Extensions**, enable AfterTalk (toggle off and back on after replacing the app).
3. Connect in AfterTalk’s Chooser, select a volume, choose **macOS Finder** under **Open with**, and click **Mount**. Click **Mounted Volumes…** to view or eject mounted disks.

![Finder settings in AfterTalk with the Install Helper and Enable Driver buttons](/AfterTalk/gui/light/02-finder.png)
![Finder settings in AfterTalk with the Install Helper and Enable Driver buttons](/AfterTalk/gui/dark/02-finder.png)

*Finder settings in AfterTalk*

![Mounted Volumes in AfterTalk with two vintage Mac disks mounted in the macOS Finder](/AfterTalk/gui/light/mounted-volumes.png)
![Mounted Volumes in AfterTalk with two vintage Mac disks mounted in the macOS Finder](/AfterTalk/gui/dark/mounted-volumes.png)

*Two vintage Mac disks mounted in the macOS Finder*

You can also mount TCP/IP AFP servers directly from Terminal (using Keychain credentials):

```bash
mkdir -p "$HOME/MacShare"
mount -F -t aft "aft://alex@192.168.1.50:548/" "$HOME/MacShare"
```

Eject the disk in Finder before shutting down the vintage Mac.

### Linux (FUSE 3)

1. Install `fuse3` (for example `sudo apt install fuse3`) and verify readiness under **Settings → FUSE Mounts**.
2. Connect from AfterTalk’s Chooser, select a volume, choose **File Manager (FUSE)** under **Open with**, and click **Mount**.

For headless Linux systems, mount with `aft afp mount` and unmount with `fusermount3 -u`:

```bash
mkdir -p "$HOME/MacShare"
aft afp mount "$HOME/MacShare" --host 192.168.1.50 \
  --user alex --password-stdin --volume "Macintosh HD"
```

Each file’s resource fork and Finder metadata are exposed as extended attributes (`user.com.apple.ResourceFork` and `user.com.apple.FinderInfo`). Copying files across filesystems that drop xattrs will strip forks — export classic applications as [MacBinary](/AfterTalk/docs/viewers/#archives-and-disk-images) before moving them.
