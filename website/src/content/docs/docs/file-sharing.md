---
title: File sharing (AppleShare)
description: Use AfterTalk as an AppleShare file server for vintage Macs or as an AFP client to browse and manage their shared disks.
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
4. Select a volume and choose **AfterTalk** under **Open with** to open it in AfterTalk’s built-in Platinum file browser — or choose **macOS Finder** / **File Manager (FUSE)** to [mount it natively in your OS](/AfterTalk/docs/mounts/).

![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/light/finder-window.png)
![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/dark/finder-window.png)

*Browsing a vintage Mac’s shared volume in AfterTalk*

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Inspecting and editing classic Mac metadata with Get Info*

- **Carrying classic apps across non-Mac filesystems:** Right-click any item and choose **Export as MacBinary (.bin)…** to bundle both forks and Finder metadata into a single portable file (see [Archives and disk images](/AfterTalk/docs/archives/)).
- **Previewing files & resources in place:** Double-click files or choose **View Resources** to inspect SimpleText documents, QuickDraw `PICT` graphics, playable `'snd '` sounds, and resource forks — see [File and resource viewers](/AfterTalk/docs/viewers/).
- **Native OS mounts & CLI:** To access shared volumes from any application on macOS or Linux, see [Finder and FUSE](/AfterTalk/docs/mounts/). For headless scripting, use [`aft afp connect`](/AfterTalk/docs/cli/#aft-afp-connect).
