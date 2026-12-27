---
title: "Troubleshooting"
description: "Find a missing disk, fix a failed connection or recover an app’s icon."
---

If your Mac doesn’t appear in Chooser, start with just two computers on the same wired network. If you can see the Mac but can’t open a disk, skip ahead to the sharing settings.

Check the [compatibility tests](/AfterTalk/test-matrix/) for your operating system and connection type.

## Nothing appears in Chooser

1. On the Mac, set AppleTalk to Active in Chooser. Match the connection in the AppleTalk or Network control panel to the cable.
2. In AfterTalk, check the selected interface and zone. Open **Network Inspector** and check the zone list and Packet Monitor for discovery traffic.
3. Try Ethernet if Wi-Fi filters multicast. For an emulator, verify it can exchange Ethernet frames or configure LocalTalk over UDP on both ends.
4. For a TCP-capable AppleShare client, try **Server IP Address** with a server listening on TCP 548. If this works, investigate AppleTalk discovery separately.

## The server appears but a disk is missing

Sign in again and check the shared folder list. For a [peer](/AfterTalk/docs/peers/), check both AppleShare access and the per-folder permissions. Check the global read-only option if you can mount but cannot write.

## AfterTalk connects but the file manager cannot mount

On macOS 26 or later, check the helper and toggle the FSKit extension after replacing the app. On Linux, check access to `/dev/fuse` and the availability of `fusermount3`. Follow the [mount guide](/AfterTalk/docs/mounts/) with a fresh directory.

## An application lost its icon

Check its resource fork and FinderInfo. If either is missing, return to the [original archive](/AfterTalk/docs/archives/) and transfer it intact.
