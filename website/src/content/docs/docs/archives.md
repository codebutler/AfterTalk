---
title: Archives and disk images
description: Recover files from a floppy image, unpack a StuffIt archive or inspect a Mac application’s resources.
---

AfterTalk can open a copy of a Mac disk and extract just the files you need. You can also unpack software you find on a shared drive.

## Look inside a disk image

1. On macOS, choose **File → Open Disk Image…** for a local image. For an image on a [shared disk](/AfterTalk/docs/desktop/), right-click it in AfterTalk and choose **Browse Disk Image…**.
2. Open the folders on the image until you find the item you want.
3. Right-click the item, choose **Extract to Disk…** and pick a destination.

## Unpack a file on a shared disk

Right-click one archive at a time. For a StuffIt file (`.sit`), choose **Extract StuffIt Archive…**. For MacBinary (`.bin`) or BinHex (`.hqx`), choose **Decode MacBinary/BinHex…**.

On a writable volume, AfterTalk unpacks the file on the server. On a read-only volume, it asks for a local folder instead.

A classic Mac file can have a second part called a *resource fork*. It can contain icons, sounds or even application code. Right-click a file with a resource fork and choose **View Resources** to explore it.

## Work with local files in Terminal

Run these commands from the folder containing your files. Substitute your own archive and disk image names.

```bash
aft mac inspect Fonts.sit
aft mac decode Fonts.sit --output-dir ./Unpacked
aft mac diskimage list Utilities.dsk
```

To check an application's resources before unpacking a MacBinary file, run `aft mac resources SimpleText.bin`.
