---
title: "Finder and FUSE"
description: "Browse a vintage Mac’s disks in Finder or your Linux file manager."
---

Open a shared disk alongside the other disks on your computer. First check that you can open it in [AfterTalk’s Chooser](/AfterTalk/docs/file-sharing/) and note the server address, account name and exact disk name.

On macOS, FSKit makes the disk available in Finder. On Linux, FUSE makes it available in a directory. Both expose resource forks and FinderInfo on the mounted volume.

![Finder integration settings on macOS](/AfterTalk/gui/light/02-finder.png)
![Finder integration settings on macOS](/AfterTalk/gui/dark/02-finder.png)

*Finder integration settings on macOS*

## Mount in Finder

1. Install the signed AfterTalk app on macOS 26 or later. Open the app and approve the helper. It handles network connections for the FSKit extension.
2. In **System Settings → General → Login Items & Extensions → File System Extensions**, enable AfterTalk. After replacing the app, toggle the extension off and on again.
3. Connect to the server and save the credentials in Keychain. Select the volume and use the Finder mount option. Check **Mounted Volumes** and open the disk in Finder.

For a TCP server with credentials in Keychain, you can also use a fresh directory. Replace `alex` and the address.

```sh
mkdir -p "$HOME/MacShare"
mount -F -t aft "aft://alex@192.168.1.50:548/" "$HOME/MacShare"
open "$HOME/MacShare"
```

Eject in Finder before shutting down the Classic Mac. If the system can’t find the `aft` filesystem, check the extension toggle again. For a stale mount point, try a new directory.

## Mount on Linux

1. Install `fuse3`. Check **Settings → FUSE Mounts** for `/dev/fuse` and `fusermount3`.
2. Choose the mount option when opening the volume, or run the command below and supply the password on standard input. Leave the process running while you work.
3. In another terminal, list the files and inspect a file that has a resource fork. The `attr` package supplies `getfattr`.

```sh
mkdir -p "$HOME/MacShare"
aft afp mount "$HOME/MacShare" --host 192.168.1.50 \
  --user alex --password-stdin --volume "Macintosh HD"
```

```sh
ls "$HOME/MacShare"
getfattr -d "$HOME/MacShare/SimpleText"
fusermount3 -u "$HOME/MacShare"
```

Look for `user.com.apple.ResourceFork` and `user.com.apple.FinderInfo`. A normal copy to another filesystem can drop extended attributes. Keep a MacBinary copy of applications before moving them elsewhere.

![For the reverse direction, Mac OS 9.2.2 mounts AfterTalk’s share in Finder.](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/05-macos922-afp-mounted-finder.png)

*For the reverse direction, Mac OS 9.2.2 mounts AfterTalk’s share in Finder.*
