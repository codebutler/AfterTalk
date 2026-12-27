---
title: Finder and FUSE
description: Mount a vintage Mac’s shared disk in the macOS Finder or as a folder on Linux.
---

Mount a vintage Mac’s shared disk on your computer to use its files in any application. On macOS, the disk appears in the Finder next to your other disks. On Linux, it appears as a folder. Classic Mac file information, including resource forks, stays with each file.

Before you start, make sure you can [connect to the disk in AfterTalk](/AfterTalk/docs/file-sharing/#as-a-client), and note the server address, your account name and the exact name of the disk.

## Mount in the Finder

Finder mounting requires macOS 26 or later.

1. Move AfterTalk to your **Applications** folder and open it.
2. Open **Settings → Finder**. Click **Install Helper**, then **Enable Driver…**.
3. In **System Settings → General → Login Items & Extensions → File System Extensions**, turn on AfterTalk. If you replace the app later, turn it off and on again.
4. Connect to the server from the Chooser in AfterTalk. When you select the disk, choose **macOS Finder** under **Open with** and click **Mount**.
5. Click **Mounted Volumes…** in Finder settings to see the disk, then click **Open** to show it in the Finder.

![Finder settings in AfterTalk with the Install Helper and Enable Driver buttons](/AfterTalk/gui/light/02-finder.png)
![Finder settings in AfterTalk with the Install Helper and Enable Driver buttons](/AfterTalk/gui/dark/02-finder.png)

*Finder settings in AfterTalk*

![Mounted Volumes in AfterTalk with two vintage Mac disks mounted in the macOS Finder](/AfterTalk/gui/light/mounted-volumes.png)
![Mounted Volumes in AfterTalk with two vintage Mac disks mounted in the macOS Finder](/AfterTalk/gui/dark/mounted-volumes.png)

*Two vintage Mac disks mounted in the macOS Finder*

You can also mount a disk from Terminal. This works for a server you reach over TCP/IP, with its password saved in the keychain. Replace `alex` and the address with your own.

```bash
mkdir -p "$HOME/MacShare"
mount -F -t aft "aft://alex@192.168.1.50:548/" "$HOME/MacShare"
open "$HOME/MacShare"
```

Eject the disk in the Finder before you shut down the vintage Mac.

## Mount on Linux

1. Install `fuse3`, for example with `sudo apt install fuse3`. **Settings → FUSE Mounts** in AfterTalk shows whether it’s ready.
2. Connect to the server from the Chooser in AfterTalk. When you select the disk, choose **File Manager (FUSE)** under **Open with** and click **Mount**.
3. Open the disk in your file manager. Click **Mounted Volumes…** in FUSE Mounts settings to see or eject it.

On a computer without a desktop, mount the disk with `aft` instead. Enter the password when asked and leave the command running while you use the files. To disconnect, run `fusermount3 -u` with the folder name.

```bash
mkdir -p "$HOME/MacShare"
aft afp mount "$HOME/MacShare" --host 192.168.1.50 \
  --user alex --password-stdin --volume "Macintosh HD"
```

Each file’s resource fork and Finder information are stored as the extended attributes `user.com.apple.ResourceFork` and `user.com.apple.FinderInfo`. To see them, run `getfattr -d` on a file. Copying a file to another disk can drop these attributes, so [make a MacBinary copy](/AfterTalk/docs/archives/) of applications before you move them.
