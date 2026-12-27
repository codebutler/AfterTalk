---
title: Viewers & archives
description: Preview SimpleText documents, QuickDraw PICT images, playable classic Mac sounds, resource forks, Get Info metadata, StuffIt/MacBinary/BinHex archives, and Classic HFS disk images.
---

AfterTalk includes built-in classic Mac viewers and archive tools so you can inspect documents, graphics, sounds, application resources, StuffIt/MacBinary/BinHex archives, and HFS disk images directly inside AfterTalk — without launching an emulator or copying files out first.

## Open a viewer

- **Content Viewer:** Double-click any file in an AfterTalk [Finder window](/AfterTalk/docs/file-sharing/#as-a-client) (or press **⌘O** / choose **File → Open**). AfterTalk detects QuickDraw `PICT` files, standard images, SimpleText `'styl'` documents, and plain text automatically.
- **Resource Viewer:** Right-click a file with a resource fork and choose **View Resources** (or **File → View Resources**).
- **Get Info:** Press **⌘I** (or right-click and choose **Get Info**) to inspect or edit classic Mac metadata.
- **Disk Image Browser:** Double-click a classic disk image on a shared volume, or choose **File → Open Disk Image…** for a local image.

Press **Escape** to close any viewer dialog.

## SimpleText & TeachText rich-text viewer

When you open a `TEXT` document that includes a `'styl'` (`StScrpRec`) resource in its resource fork, AfterTalk renders its classic Macintosh typography directly:

- **Fonts & sizes:** Maps classic Font Manager IDs (Chicago, Charcoal, Geneva, Monaco, New York, Times, Helvetica, Courier, Palatino, Symbol, and more) with shared baseline alignment and word wrapping.
- **Styles & colors:** Renders **bold**, *italic*, underline, outline, and shadow styles along with 48-bit `RGBColor` text inks (automatically contrast-lifted in Dark Platinum mode).
- **Controls:** Toggle **Styled View** to switch between formatted typography and raw plain text, switch character encoding (**Auto**, **MacRoman**, or **UTF-8**) for plain text files, load large files up to 16 MB, or click **Copy All** to copy the text to your clipboard.

![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/light/viewer-simpletext.png)
![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/dark/viewer-simpletext.png)

*SimpleText `'styl'` rich-text preview in AfterTalk*

## QuickDraw `PICT` and image previews

AfterTalk includes a pure-Swift QuickDraw `PICT` decoder covering both **PICT v1** and **PICT v2 / Extended v2**, whether stored as standalone `.pict`/`.pct` files (automatically stripping the 512-byte header) or as `'PICT'` resources inside a resource fork.

- **Raster & vector support:** Decodes `BitsRect`/`BitsRgn`, `PackBitsRect`/`PackBitsRgn` (1-bit and indexed `PixMap` with embedded color tables), `DirectBitsRect`/`DirectBitsRgn` (16-bit RGB555 and 32-bit ARGB), `CompressedQuickTime` embedded JPEG/PNG images, plus QuickDraw lines, rectangles, rounded rectangles, ovals, polygons, and MacRoman text.
- **Standard raster images:** Previews PNG, JPEG, GIF, BMP, and TIFF on macOS (and PNG plus QuickDraw `PICT` on Linux).
- **Controls:** Toggle **Fit to Window** versus 100% scrollable view, and click **Export PNG…** to save a decoded PNG copy.

![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/light/viewer-pict.png)
![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/dark/viewer-pict.png)

*QuickDraw PICT v2 file viewer with PNG export*

## Playable `'snd '` sound resources

Select any sampled `'snd '` resource inside the Resource Viewer to inspect its waveform, play it through your speakers, or export a standard WAV file:

- **Formats & headers:** Decodes Sound Manager Format 1 and HyperCard Format 2 resources with `stdSH`, `extSH`, and `cmpSH` headers (mono and stereo, 8-bit unsigned and 16-bit signed PCM).
- **Classic codecs:** Supports uncompressed PCM (`NONE`/`raw `, `twos`, `sowt`), **MACE 3:1** (`MAC3`), **MACE 6:1** (`MAC6`), **IMA 4:1 ADPCM** (`ima4`), **G.711 μ-Law** (`ulaw`), and **G.711 A-Law** (`alaw`).
- **Playback & export:** Displays a waveform preview with live playhead, **Play / Stop** controls, and **Export WAV…** (16-bit RIFF WAVE).

![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/light/viewer-sound.png)
![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/dark/viewer-sound.png)

*Playable `'snd '` sound resource with waveform and WAV export*

## 3-pane Resource Fork Viewer

Modeled on classic [ResEdit](https://macintoshgarden.org/apps/resedit), the Resource Viewer browses any file’s resource fork (including transparently decompressing System `dcmp 0–3` compressed resources) across three panes: resource types, resource IDs/names, and an inspector pane with a **Show Hex** toggle (16-byte-per-row hex and ASCII dump).

| Resource types | Preview |
| --- | --- |
| `ICN#`, `icl8`, `icl4`, `ics#`, `ics8`, `ics4` | 2× and 1× classic pixel-art icons with companion masks |
| `PICT` | Rendered QuickDraw picture with **Fit** toggle and **Export PNG…** |
| `snd ` | Sampled waveform, **Play / Stop**, and **Export WAV…** |
| `styl`, `TEXT` | Rendered [SimpleText](https://macintoshgarden.org/apps/simpletext) preview plus **Style Table** (offset, font, size, style bits, RGB swatch) |
| `STR `, `STR#` | Decoded MacRoman Pascal string and numbered string lists |
| `vers` | Parsed major/minor/bugfix version, release stage, short version, and Get Info string |
| All other types (`CODE`, `MENU`, `DLOG`, `BNDL`, etc.) | Formatted hex and ASCII inspector |

![AfterTalk Resource Viewer inspecting the resource fork of StuffIt Expander with decoded color icon preview and hex dump](/AfterTalk/gui/light/resource-viewer.png)
![AfterTalk Resource Viewer inspecting the resource fork of StuffIt Expander with decoded color icon preview and hex dump](/AfterTalk/gui/dark/resource-viewer.png)

*3-pane Resource Fork Viewer displaying a decoded `icl8` color icon and hex dump*

## Get Info metadata inspector

Select any file or folder in an AfterTalk Finder window and press **⌘I** to open **Get Info**:

- **32×32 icon & rename:** Displays the item’s custom, Desktop Database, or system icon alongside an editable filename field.
- **Fork sizes & timestamps:** Shows Kind, total Size with exact bytes, separate **Data Fork** and **Resource Fork** sizes (or folder item count), HFS **Where** path, and **Created** / **Modified** timestamps.
- **Finder Label:** Choose from the 7 classic Finder label colors with a live color swatch.
- **Type & Creator:** Edit 4-character HFS **Type** and **Creator** codes directly, or click **Detect** to infer them from file contents and apply them to the server.
- **Flags:** Toggle **Locked** (files) and **Invisible** (files and folders).

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Inspecting and editing classic Mac metadata in Get Info*

## Archives and disk images

### Browse Classic HFS disk images

AfterTalk opens read-only Classic HFS disk images directly in a Platinum Finder window (Icon and List views) — supporting raw HFS (`.dsk`, `.hfv`), [Disk Copy](https://macintoshgarden.org/apps/disk-copy) 4.2 (`.img`, `.dc42`), uncompressed Apple Partition Map `.img`/`.smi`, and MacBinary-wrapped variants.

- Choose **File → Open Disk Image…** for a local image, or right-click an image on a [shared disk](/AfterTalk/docs/file-sharing/#as-a-client) and choose **Browse Disk Image…**.
- Extract individual files or the entire volume locally (**Extract to Disk…**), export as MacBinary III, or copy items straight into an open writable AFP window.

![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/light/disk-image.png)
![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/dark/disk-image.png)

*Browsing a Disk Copy 4.2 HFS disk image in AfterTalk*

### Unpack StuffIt, MacBinary & BinHex

Right-click any archive on a shared volume to unpack it while preserving both forks, Type/Creator codes, and Finder metadata (extracts directly onto writable volumes, or prompts for a local folder on read-only volumes):

- **[StuffIt](https://macintoshgarden.org/apps/stuffit-expander-55) (`.sit` & classic Mac-fork `.sea`):** Choose **Extract StuffIt Archive…** (supports StuffIt Classic 1.5–4.x and StuffIt 5, compression Methods 0, 1, 2, 3, 13, and 15).
- **MacBinary I/II/III (`.bin`) & BinHex 4.0 (`.hqx`):** Choose **Decode MacBinary/BinHex…**, or enable automatic decoding on upload in Finder settings. Right-click any file and choose **Export as MacBinary (.bin)…** to create a portable MacBinary III copy.

### Work with local archives from Terminal

```bash
aft mac inspect Fonts.sit
aft mac decode Fonts.sit --output-dir ./Unpacked
aft mac diskimage list Utilities.dsk
aft mac resources SimpleText.bin
aft mac icon SimpleText.bin --size 32 --output simpletext.png
```

See [`aft mac`](/AfterTalk/docs/cli/#aft-mac--classic-mac-archives-disk-images--resources) for every encode, decode, disk image, resource, and icon flag.
