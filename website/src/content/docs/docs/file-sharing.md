---
title: File sharing
description: Share a folder from your Mac or Linux computer with vintage Macs, or open a vintage Mac’s shared disks in AfterTalk.
---

AfterTalk shares a folder on your Mac or Linux computer as a disk that vintage Macs open from the Chooser, just like any other AppleShare server. Files you copy in either direction keep their classic Mac icons, file types and resource forks.

## Share a folder

1. Make a folder called `Shared Files` and put a small text file in it so you can test the connection.
2. In AfterTalk, open **Settings → AppleShare**. If AppleShare is running, click **Stop** before you change its settings.
3. Enter `AfterTalk` as the **Server Name**. Under **Share on**, choose the network connection the vintage Mac uses.
4. Under **Shared Folders**, click **Add…**, select your folder and click **Share Folder**. To change the name the Mac sees, select the folder, click **Edit…** and change **Volume Name**.
5. Under **Access**, clear **Allow guests** and enter a **Username** and **Password**. Select **Read-only access** if Macs should only copy files from the folder. Click **Start**.

To connect by IP address as well, select **Enable TCP/IP**. Mac OS 8.5 through 9 can also find the server in Network Browser if you select **Advertise via SLP**.

![AppleShare settings in AfterTalk sharing two folders over AppleTalk and TCP/IP with Bonjour and SLP enabled](/AfterTalk/gui/light/appleshare.png)
![AppleShare settings in AfterTalk sharing two folders over AppleTalk and TCP/IP with Bonjour and SLP enabled](/AfterTalk/gui/dark/appleshare.png)

*AppleShare file sharing settings in AfterTalk*

## Open the disk on the vintage Mac

1. Choose **Apple menu → Chooser**, make sure AppleTalk is **Active** and select **AppleShare**.
2. Select **AfterTalk** and click **OK**. Sign in as a registered user with the name and password you entered in AfterTalk.
3. Select **Shared Files** and click **OK**. The disk appears on the desktop. Open it and drag the text file to **Macintosh HD** to copy it.

![Mac OS 9.2.2 with AfterTalk selected in the Chooser and the Shared Files disk open in the Finder](/AfterTalk/classic/file-sharing.png)

*Mac OS 9.2.2 with the Shared Files disk from AfterTalk*

When you’re finished, drag the **Shared Files** icon to the Trash to disconnect. The files stay in the folder on your computer.

## Open a vintage Mac’s disk in AfterTalk

On the vintage Mac, turn on file sharing and give your account access to the disk or folder. Then follow [Browse a Mac’s files](/AfterTalk/docs/desktop/) to open it in AfterTalk. To use the disk in other applications, [mount it in Finder or on Linux](/AfterTalk/docs/mounts/).

## Share a folder from Terminal

This command shares `Shared Files` from your home folder as a read-only disk that guests can open. Replace `en0` with the network interface connected to the Mac.

```bash
aft afp serve --interface en0 --name AfterTalk --read-only \
  --volume "$HOME/Shared Files:Shared Files"
```
