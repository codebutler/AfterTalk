---
title: "Archives and resource forks"
description: "Open old archives and disk images without losing the parts that make Mac apps work."
---

If a favorite app turns into a blank icon after a copy, part of the file may be missing. Start with the original download and keep it until the app opens on your Mac.

Classic Mac apps can store their code in a second part of the file called the **resource fork**. MacBinary, BinHex and StuffIt can carry both parts together.

## Inspect a download

Use these commands with your own filenames. The first lists information about a StuffIt archive. The next two list an HFS disk and the resources of a MacBinary file.

```sh
aft mac inspect ClassicApp.sit
aft mac diskimage list System75.dsk
aft mac resources SimpleText.bin
```

Browse HFS images in `.dsk`, `.img` or `.smi` format. The Resource Browser can preview icons, QuickDraw PICT images, styled SimpleText documents and sound resources.

## Move the application

Upload MacBinary or BinHex files through AfterTalk to decode them on a [shared disk](/AfterTalk/docs/file-sharing/). For a return trip through a filesystem that drops FinderInfo and resource forks, export as MacBinary III.

```sh
aft mac encode SimpleText --output SimpleText.bin --format macbinary --macbinary-version 3
aft mac icon SimpleText.bin --size 32 --output icon.png
```

Check the type, creator and fork sizes with `aft mac inspect SimpleText.bin` before deleting your working copy.
