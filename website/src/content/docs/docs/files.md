---
title: Browse a Mac’s files
description: Sign in to a shared disk from the Chooser and copy files in either direction.
---

Open a vintage Mac’s shared disk in AfterTalk to browse its folders and copy files in either direction.

## Connect from the Chooser

1. On the vintage Mac, enable file sharing and give your account access to the disk or folder you want.
2. In AfterTalk's **Chooser**, select **AppleShare**. If your network has zones, pick the one containing the Mac.
3. Select the server and click **OK**. If it doesn't appear, try [connecting by address](/AfterTalk/docs/troubleshooting/).
4. Choose **Registered User** and enter the account name and password for that Mac. Use **Guest** only if the server allows it. Click **Connect**.
5. Select a volume. Under **Open with**, choose **AfterTalk** and click **Open**.

![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

## Make a copy

Double-click a folder to look inside. Right-click a file and choose **Get Info** to check its size and type before copying.

- To bring a file here, right-click it, choose **Download…** and select a destination. For a folder, choose **Download Folder…**.
- To send files to the Mac, open a writable folder, right-click the background and choose **Upload Files…**.
- To carry a classic application on a drive that may discard its Mac-specific data, choose **Export as MacBinary (.bin)…**. [Decode the file](/AfterTalk/docs/archives/) before using it again.

![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/light/finder-window.png)
![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/dark/finder-window.png)

*Browsing a vintage Mac’s shared disk in AfterTalk*

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Inspecting a classic Mac application with Get Info*

To preview SimpleText documents, QuickDraw PICT graphics, playable `'snd '` sounds, and resource forks directly inside AfterTalk, see [File and resource viewers](/AfterTalk/docs/viewers/).

If you want other programs on your computer to work directly with the shared files, [mount the disk with Finder or FUSE](/AfterTalk/docs/mounts/).
