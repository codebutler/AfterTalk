---
title: File sharing
description: Use AfterTalk as an AppleShare file server or AFP client, serve classic disk images or bridged remote AFP servers, mount vintage Mac disks in Finder or Linux FUSE, preview files with Spacebar Quick Look (including MacPaint and HyperCard), and recursively unpack StuffIt, MacBinary, BinHex, and lossless Mac .zip archives.
---

AfterTalk works in both directions over AFP 1.1 through 3.2 (AppleTalk and TCP/IP): share folders and classic disk images from your modern Mac or Linux computer so they appear in a vintage Mac’s Chooser, or connect to a vintage Mac’s shared disks from AfterTalk. Resource forks, Type/Creator codes, Finder flags, labels, and Desktop Database icons are preserved in both directions (via native macOS extended attributes or AppleDouble `._*` sidecars on Linux).

## As a server

Share local folders and classic Mac disk images as AppleShare volumes for System 6 through Mac OS X and Apple IIgs clients. AfterTalk also automatically advertises server-side catalog search (`FPCatSearch` / `FPCatSearchExt`) on AFP 2.1+ volumes so Classic Mac **Find File / Sherlock (⌘F)** and Mac OS X Finder searches run fast on the server.

1. Open **Settings → AppleShare** (click **Stop** first if the server is already running).
2. The server appears under your [Computer Name](/AfterTalk/docs/transports/#computer-name) on every network that AfterTalk uses, and on networks you connect later. Under **Shared Volumes**, click **Add…** to add a local **Folder…**, a read-only classic **Disk Image…** (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, Disk Copy 4.2, or Disk Copy 6.x NDIF — or drag and drop a disk image onto the window), or a bridged **Remote AFP Server…** (picking a compatible TCP saved server or choosing **Add New Server…** for Mac OS X 10.6+, Netatalk, or NAS — with zero host OS mounting, Keychain password storage, and lossless dual-fork and FinderInfo preservation).
3. Double-click any shared volume (or click **Edit…**) to customize its **Volume Name**, read-only flag, peer access rules, optional **Max Size (GB)** cap, or **Time Machine Target** (advertises `_adisk._tcp` via Bonjour for Mac OS X 10.5–10.7 Time Machine backups when TCP/IP and Bonjour are enabled on a read-write folder).
4. Under **Access**, configure a **Username** and **Password** (or enable **Allow guests**; guests can open and copy files, but change them only on volumes where you turn on **Guests can change files** in **Edit…**), then click **Start**. An account needs a password: sharing does not start while one is empty. Passwords are kept in the Keychain on macOS and in an encrypted file on Linux, and restored at launch. When a Mac user changes the password in the Chooser, the new one is saved there too.
5. For TCP/IP clients (Mac OS 7.5+ with [AppleShare Client 3.7](https://macintoshgarden.org/apps/appleshare-client-372)+ and Mac OS X), enable **Enable TCP/IP** (port `548`), **Advertise via SLP** (Mac OS 8.5–9 Network Browser), and **Advertise via Bonjour** (Mac OS X Finder & Time Machine `_adisk._tcp`).

![AppleShare settings in AfterTalk sharing folders and classic Mac disk images as live read-only AFP volumes over AppleTalk and TCP/IP](/AfterTalk/gui/light/appleshare.png)
![AppleShare settings in AfterTalk sharing folders and classic Mac disk images as live read-only AFP volumes over AppleTalk and TCP/IP](/AfterTalk/gui/dark/appleshare.png)

*AppleShare server settings with shared folders and live read-only disk image volumes*

On the vintage Mac, open **Apple menu → Chooser → AppleShare**, select your AfterTalk server (or click **Server IP Address…** for TCP/IP), sign in, and mount the shared volume.

![Mac OS 9.2.2 with AfterTalk selected in the Chooser and the Shared Files disk open in the Finder](/AfterTalk/classic/file-sharing.png)

*Mac OS 9.2.2 mounted to a folder shared by AfterTalk*

Files on your computer whose names start with a period, such as `.git`, stay hidden from Macs. A file that a Mac gives such a name is saved with `:2e` in place of the period, so `.Notes` becomes `:2eNotes` on your computer, and the Mac still sees `.Notes`. In a folder that you share from a browser, `%2e` takes the place of `:2e`, and other characters that browsers refuse in names get a code too: `Notes 1/2` becomes `Notes 1%2f2`.

### Monitor connected clients

Click **Activity…** in **Settings → AppleShare** (or choose **Activity…** from the toolbar’s **File Sharing** menu) to open **AppleShare Activity**. See every connected AppleTalk, TCP/IP, or P2P user and which volumes they have open, broadcast a server message to all connected Macs, and expand **Server Info** for bound addresses, discovery status, and uptime.

![AppleShare Activity window in AfterTalk showing three connected vintage Mac sessions, the broadcast message bar, and expanded Server Info](/AfterTalk/gui/light/appleshare-activity.png)
![AppleShare Activity window in AfterTalk showing three connected vintage Mac sessions, the broadcast message bar, and expanded Server Info](/AfterTalk/gui/dark/appleshare-activity.png)

*AppleShare Activity monitoring connected classic Mac clients*

### Run from Terminal

```bash
# Share a local folder and a classic disk image as live read-only AFP volumes
aft afp serve --tcp --name AfterTalk \
  --volume "$HOME/Shared Files:Shared Files" \
  --image "$HOME/Images/MacOS922.iso:Mac OS 9.2.2 Install"

# Bridge an AFP-over-TCP-only server (Mac OS X 10.6+, Netatalk, NAS) to Classic Macs over AppleTalk
AFTERTALK_PROXY_PASSWORD="secret" aft afp serve --name "Snow Leopard Bridge" \
  --proxy-volume "afp://alex@192.168.1.50/Macintosh%20HD?name=Snow+Leopard+HD"
```

- **AppleTalk-to-TCP AFP proxy volumes (`--proxy-volume` / Add… → Remote AFP Server…):** Bridge AFP-over-TCP-only servers (such as Mac OS X 10.6+ Snow Leopard or Netatalk TCP / NAS boxes) directly to System 6–Mac OS 9, Apple IIgs, and P2P friends with **zero host OS mounting**. Both data and resource forks, 32-byte FinderInfo, timestamps, and node IDs pass through losslessly over AFP with automatic upstream UAM negotiation (`DHX2`, `DHCAST128`, Randnum, Cleartext, or Guest) and transparent upstream TCP reconnect recovery.
- **Time Machine targets (`--time-machine` / `--quota-mb`):** Add `--time-machine` (with optional `--quota-mb <MB>`) on a writable `--volume` to advertise a native Time Machine AFP target via Bonjour (`_adisk._tcp`).

For real vintage hardware deployments, `aft afp serve` also includes built-in classic AFP compatibility guards:

- **Legacy free-space caps (`--legacy-volume-cap 2gb|4gb`):** Cap reported volume capacity for System 7 (`2gb`) or System 7.5–Mac OS 9 / AppleShare 3.7.4 (`4gb`), alongside automatic AppleShare 3.7.4 single-packet ASP `FPGetSrvrInfo` (`<= 578B`) and `ICN#` icon safety.
- **Per-transport UAM policies (`--uam-policy strict-tcp`, `--appletalk-uams`, `--tcp-uams`):** Allow Guest, Cleartext, or 2-Way Randnum on LocalTalk/EtherTalk while requiring `DHX2` on TCP/IP. By default, unencrypted passwords are not accepted over TCP/IP; `--uam-policy all` accepts them.
- **Aliases, comments and locked files:** AfterTalk remembers file IDs, Finder comments, locks, backup dates and application icons of a shared folder when it restarts, so aliases on your Macs keep working. When you share a folder that contains AfterTalk's own data, such as your whole home folder, your Macs do not see that data and cannot rename or move the folders around it.
- **Guest access:** Guests can open and copy files but not change them. To let them write, turn on **Guests can change files** for the volume (**Settings → AppleShare**, select it, **Edit…**), or add `--guest-write` to `aft afp serve`.
- **Long names, scripts & Fix-a-Fork (`--mac-encoding shift-jis`, `--unicode-normalization nfc|nfd|preserve`, `--fix-a-fork`):** Preserve host filenames longer than 31 characters across AFP 2.x Finder drag-moves via CNID mangling (names with characters that the Mac’s encoding lacks are shown the same way, for example `??#2A.txt`), support MacRoman and Shift-JIS encodings with NFC/NFD normalization, and optionally restore missing HFS Type/Creator codes automatically without overwriting existing Finder metadata.

See [`aft afp serve`](/AfterTalk/docs/cli/#aft-afp-serve) for every authentication, guest, disk image, Time Machine, quirk-guard, and transport flag.

## As a client

Connect to any classic Mac, AppleShare IP, Netatalk, or Mac OS X AFP server from AfterTalk’s **Network Map** (**⌘1**), **Chooser** (**⌘2**), or **Connect to Server…** (**⌘K**).

1. Enable File Sharing on the vintage Mac and grant access to the disk or folder.
2. Click the Mac on the **Network Map**, select it under **Chooser → AppleShare**, or press **⌘K** (**Connect to Server…**) to enter a TCP/IP hostname/IP or AppleTalk `net.node.socket` address directly.
3. Authenticate as a **Registered User** (supports Guest, Cleartext, Randnum, 2-Way Randnum, DHCAST128, and DHX2) or **Guest**. If the server accepts passwords only unencrypted, AfterTalk warns you and asks before sending yours. Saved passwords are kept separately for each account on a server.
4. Select a volume and choose **AfterTalk** under **Open with** to open it in AfterTalk’s built-in Platinum file browser — or choose **macOS Finder** / **File Manager (FUSE)** to [mount it natively in your OS](#mounting-shared-disks). In the [Web Demo](/AfterTalk/demo/), choose **Desktop** to put the volume on the demo’s desktop.

![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/light/finder-window.png)
![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/dark/finder-window.png)

*Browsing a vintage Mac’s shared volume in AfterTalk*

- **Drag-and-drop across windows & Network Map:** Drag files or folders from your OS directly onto a Mac or Hub node on the [Network Map](/AfterTalk/docs/network-map/#drag-and-drop-onto-map-nodes) to upload or share them, or drag selected items (Icon or List view) between open AFP File Browser windows, Disk Image Browser windows, and Network Map nodes for server-to-server copy or printing.
- **Carrying classic apps across non-Mac filesystems:** Right-click any item and choose **Export as MacBinary (.bin)…** or **Export as Mac .zip…** (lossless `__MACOSX` AppleDouble `.zip` for single files or entire folder trees) to preserve both forks and Finder metadata (see [Archives and disk images](#archives-and-disk-images)).
- **Previewing files & resources in place:** Press **Space** for Quick Look, double-click files, or choose **View Resources** — see [File and resource viewers](#file-and-resource-viewers).
- **Closing a window during a transfer:** AfterTalk asks first, because closing the window stops the transfer.
- **Headless CLI:** For interactive or scripted transfers, use [`aft afp connect`](/AfterTalk/docs/cli/#aft-afp-connect).

## Scheduled incremental backups

Aging vintage Mac SCSI drives fail regularly. AfterTalk can automatically pull incremental backups from your classic Macs over AFP (AppleTalk or TCP/IP) into timestamped local snapshot folders while preserving 100% of data forks, resource forks, 32-byte FinderInfo, Type/Creator codes, and creation/modification dates.

1. Open **Settings → Backups**, click **Add…** (to create a custom target or import a saved server with its Keychain credentials), and choose the volume, local snapshot folder, schedule (**Manual Only**, **Hourly**, **Daily**, or **Weekly**), and optional retention count.
2. Click **Start** to enable the background backup scheduler.
3. Click **Activity…** (or **Network → Backup Activity…**) to inspect overdue warnings, watch live incremental transfers, trigger **Back Up Now**, and click **Reveal Snapshot** on any historical snapshot.

Each snapshot compares AFP modification dates, data/resource fork lengths, and 32-byte FinderInfo against the previous snapshot’s `manifest.json`. Unchanged files are hard-linked from the previous snapshot (along with companion `._*` AppleDouble sidecars on Linux), so every timestamped snapshot folder is completely browseable while staying fast and space-efficient.

Several Macs can share one snapshot folder: the number of snapshots to keep counts for each target on its own. If the connection breaks during a backup, that run is marked as failed, keeps the earlier copies of the files it did not reach, and never replaces a complete snapshot. A run that you cancel waits for its next scheduled turn, and a target that you change to another server, volume or folder is due at once.

![Backups settings in AfterTalk showing three configured vintage Mac targets and target schedule configuration](/AfterTalk/gui/light/settings-backups.png)
![Backups settings in AfterTalk showing three configured vintage Mac targets and target schedule configuration](/AfterTalk/gui/dark/settings-backups.png)

*Scheduled Backups configuration in AfterTalk Settings*

![Backup Activity window in AfterTalk showing healthy, live-running, and overdue vintage Mac backup targets with inline transfer progress and snapshot history](/AfterTalk/gui/light/backup-activity.png)
![Backup Activity window in AfterTalk showing healthy, live-running, and overdue vintage Mac backup targets with inline transfer progress and snapshot history](/AfterTalk/gui/dark/backup-activity.png)

*Backup Activity monitoring vintage Mac backup health, live progress, and snapshot history*

### Run from Terminal or cron

```bash
# One-shot incremental backup (great for cron or a headless Raspberry Pi)
aft afp backup --host 192.168.1.54 --user alex --password-stdin \
  --volume "Macintosh HD" --dest "$HOME/Vintage Backups/PowerMacG4" --keep 14

# Inspect existing snapshots and overdue health
aft afp backup --dest "$HOME/Vintage Backups/PowerMacG4" --list-snapshots
```

See [`aft afp backup`](/AfterTalk/docs/cli/#aft-afp-backup) for `--schedule`, `--dry-run`, `--overdue-hours`, `--json`, and AppleTalk transport flags.

## Mounting shared disks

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

![macOS Finder window showing Quadra 800 HD mounted in the sidebar under Locations with authentic Mac OS 8.1 folders and files](/AfterTalk/gui/light/macos-finder-mounted.png)
![macOS Finder window showing Quadra 800 HD mounted in the sidebar under Locations with authentic Mac OS 8.1 folders and files](/AfterTalk/gui/dark/macos-finder-mounted.png)

*A vintage Mac’s disk mounted natively in the macOS Finder*

You can also mount TCP/IP AFP servers directly from Terminal (using Keychain credentials):

```bash
mkdir -p "$HOME/MacShare"
mount -F -t aft "aft://alex@192.168.1.50:548/" "$HOME/MacShare"
```

Eject the disk in Finder before shutting down the vintage Mac.

Copies made in Finder or with `cp -p` keep their resource forks, Type and Creator codes, and dates. A name that the vintage Mac can’t store (for example Japanese on a MacRoman server) is refused with an error.

### Linux (FUSE 3)

1. Install `fuse3` (for example `sudo apt install fuse3`) and verify readiness under **Settings → FUSE Mounts**.
2. Connect from AfterTalk’s Chooser, select a volume, choose **File Manager (FUSE)** under **Open with**, and click **Mount**.

![Ubuntu Files (Nautilus) window showing Quadra 800 HD mounted in the sidebar via FUSE 3 with authentic Mac OS 8.1 folders and files](/AfterTalk/gui/light/linux-nautilus-mounted.png)
![Ubuntu Files (Nautilus) window showing Quadra 800 HD mounted in the sidebar via FUSE 3 with authentic Mac OS 8.1 folders and files](/AfterTalk/gui/dark/linux-nautilus-mounted.png)

*A vintage Mac’s disk mounted natively in Ubuntu Files (Nautilus) via FUSE 3*

For headless Linux systems, mount with `aft afp mount` and unmount with `fusermount3 -u`:

```bash
mkdir -p "$HOME/MacShare"
aft afp mount "$HOME/MacShare" --host 192.168.1.50 \
  --user alex --password-stdin --volume "Macintosh HD"
```

Each file’s resource fork and Finder metadata are exposed as extended attributes (`user.com.apple.ResourceFork` and `user.com.apple.FinderInfo`). Copying files across filesystems that drop xattrs will strip forks — export classic applications as [MacBinary](#archives-and-disk-images) before moving them.

A name that the vintage Mac can’t store (for example Japanese on a MacRoman server) is refused with an error, and files over 2 GB need a server with AFP 3.0 or later.

## File and resource viewers

Inspect classic Mac documents, graphics, MacPaint art, HyperCard stacks, sounds, archives, application resources, and metadata directly inside AfterTalk — press **Space** for Quick Look, press **⌘O** (or double-click) to open a file, choose **View Resources** for the Resource Fork Viewer, press **⌘I** for **Get Info**, and press **Escape** to close any viewer dialog.

### Spacebar Quick Look

Select any item in the **File Browser** or **Disk Image Browser** and press **Space** (or choose **File → Quick Look** or right-click **Quick Look**) to open Finder-style Quick Look:

- **Minimal draggable Platinum header strip:** Features a close box, **`◀ | ▶`** file-cycling buttons (**← / ↑** and **→ / ↓** keys also cycle while keeping selection in sync), the filename and metadata (index, dimensions, format, duration, or card number), and contextual actions (**100% / Fit**, **Export PNG**, **Play / Stop**, **Export WAV**, **Open in Browser**, **Extract… / Unpack… / Decode…**, **Export .txt**, or **Resources**).
- **Supported previews:** QuickDraw `PICT` v1/v2, **MacPaint (`PNTG`)**, **HyperCard (`STAK`)**, standard raster images (PNG, JPEG, GIF, WebP, BMP, TIFF), SimpleText `'TEXT'` + `'styl'` rich text (right-click and turn off **Fonts and Colors** to see it as plain text), plain text (up to 256 KB with **Load All**), Classic Mac `'sfil'`/`'snd '` audio with live waveform, top-level listings for StuffIt / MacBinary / BinHex / Mac `.zip` / Classic HFS disk images, and a metadata info card for folders and binaries (with one-click access to the [3-pane Resource Fork Viewer](#3-pane-resource-fork-viewer--68k-disassembler) for icons and hex dumps).
- **Copy text:** Drag over text to select it, then press **⌘C** or right-click and choose **Copy**.
- Press **Space** again or **Escape** to close Quick Look and return focus to the browser.

### MacPaint (`'PNTG'`) previewer

MacPaint (`'PNTG'`, `.pntg`/`.mpnt`/`.mac`, raw or MacBinary-wrapped) 576×720 1-bit PackBits monochrome artwork renders directly inside Quick Look (supporting both Version 0 defaults and Version 2 custom QuickDraw patterns) with **100% / Fit** scaling and **Export PNG**.

![AfterTalk Quick Look rendering a 576x720 1-bit MacPaint illustration of a Classic Compact Macintosh with 100% and Export PNG controls](/AfterTalk/gui/light/quicklook-macpaint.png)
![AfterTalk Quick Look rendering a 576x720 1-bit MacPaint illustration of a Classic Compact Macintosh with 100% and Export PNG controls](/AfterTalk/gui/dark/quicklook-macpaint.png)

*MacPaint (`'PNTG'`) preview in Spacebar Quick Look*

### HyperCard (`'STAK'`) previewer

HyperCard 1.x and 2.x stacks (`'STAK'`, `.stak`/`.hc`/`.stack`, raw or MacBinary-wrapped) open in Quick Look with three tabs:

- **Card:** Displays each card’s composited 1-bit WOBA background and card artwork with **Prev / Next** card navigation, an **Overlays** toggle (rendering classic buttons, checkboxes, radio buttons, and fields with resolved text), and **1:1 / Fit** scaling.
- **Scripts:** Searchable 2-pane HyperTalk script inspector listing every scripted stack, background, card, button, and field, with text you can select and copy.
- **Stack Info:** Inspects format version, creator/modifier builds, card dimensions, block/object counts, user level, and protection flags.
- **Export:** Click **Export PNG** in the header strip to save the current card (honoring the **Overlays** toggle) or **Export .txt** to dump all HyperTalk scripts in the stack.

![AfterTalk Quick Look inspecting a HyperCard 2.x stack with composited 1-bit card artwork, field and button overlays, Card and Scripts tabs, and PNG and TXT export](/AfterTalk/gui/light/quicklook-hypercard.png)
![AfterTalk Quick Look inspecting a HyperCard 2.x stack with composited 1-bit card artwork, field and button overlays, Card and Scripts tabs, and PNG and TXT export](/AfterTalk/gui/dark/quicklook-hypercard.png)

*HyperCard (`'STAK'`) card, overlays, and script preview in Spacebar Quick Look*

### SimpleText & TeachText rich-text viewer

When a `TEXT` document includes a `'styl'` (`StScrpRec`) resource, AfterTalk renders its classic typography directly: classic Font Manager IDs (Chicago, Charcoal, Geneva, Monaco, New York, Times, Helvetica, Courier, Palatino, Symbol, and more), **bold**, *italic*, underline, outline, shadow, and 48-bit `RGBColor` text inks (contrast-lifted in Dark Platinum). Select text and copy it with **⌘C** or the right-click menu, where you can also turn off **Fonts and Colors**.

![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/light/viewer-simpletext.png)
![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/dark/viewer-simpletext.png)

*SimpleText `'styl'` rich-text preview in AfterTalk*

### QuickDraw `PICT` and image previews

Pure-Swift QuickDraw `PICT` v1 and v2 / Extended v2 decoding handles standalone `.pict`/`.pct` files (stripping the 512-byte header automatically) and `'PICT'` resources — covering `BitsRect`/`PackBitsRect`/`DirectBitsRect`, `CompressedQuickTime` JPEG/PNG payloads, and QuickDraw vector/text opcodes — alongside standard raster images (PNG, JPEG, GIF, BMP, TIFF on macOS; PNG + `PICT` on Linux), with **Fit to Window** and **Export PNG…**.

![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/light/viewer-pict.png)
![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/dark/viewer-pict.png)

*QuickDraw PICT v2 file viewer with PNG export*

### Playable `'snd '` sound resources

Sampled `'snd '` resources (Sound Manager Format 1 and HyperCard Format 2; `stdSH`, `extSH`, and `cmpSH` headers; uncompressed PCM, **MACE 3:1**, **MACE 6:1**, **IMA 4:1 ADPCM**, **G.711 μ-Law**, and **A-Law**) render with a waveform preview, live playhead, **Play / Stop** controls, and **Export WAV…**.

![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/light/viewer-sound.png)
![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/dark/viewer-sound.png)

*Playable `'snd '` sound resource with waveform and WAV export*

### 3-pane Resource Fork Viewer & 68K Disassembler

Modeled on [ResEdit](https://macintoshgarden.org/apps/resedit), the Resource Viewer works on both live AppleShare files and files inside Classic HFS disk images (`.dsk`/`.img`), transparently decompressing System `dcmp 0–3` resources across three panes (types, IDs/names, and a Platinum tabbed inspector with **Preview** / **68K Disassembly** and **Hex Dump** tabs plus 1-click **Copy** and **Export…** buttons):

| Resource types | Preview & Export |
| --- | --- |
| `DLOG`, `DITL`, `ALRT`, `WIND` | Interactive miniature Classic Mac dialog/alert/window wireframe (click DITL rows to highlight bounds), stage/procID/positioning metadata, **Copy Text**, **Export .txt…** |
| `MENU`, `MBAR` | Classic Mac menu bar strip preview and decoded item table (⌘-keys, marks, submenus, QuickDraw styles) |
| `CURS`, `crsr` | Pixel-crisp 8× and 1× cursor preview with toggleable hotspot crosshair, 1-bit mask preview, and **Export PNG…** |
| `PAT `, `ppat` | Zoomed single tile + live tiled pattern swatch preview and **Export PNG…** |
| `cicn`, `ICN#`, `icl8`, `icl4`, `ics#`, `ics8`, `ics4` | Zoomed and 1× pixel-art icons alongside their 1-bit transparency masks, plus **Export PNG…** |
| `NFNT`, `FONT` | Font metrics (`ascent`/`descent`/`leading`/`widMax`), live editable sample text renderer in the actual bitmap font, and **Export PNG…** |
| `clut`, `pltt` | Interactive color swatch grid displaying index, `#RRGGBB`, 8-bit & 16-bit QuickDraw RGB values, and Palette Manager usage/tolerance |
| `CODE`, `DRVR`, `WDEF`, `CDEF`, `MDEF`, `LDEF`, `INIT`, `cdev` | Pure-Swift Motorola 68000 disassembler (`CODE 0` Jump Tables, `CODE` Near/Far segment headers, `DRVR` entry points, MacsBug symbols, and 839 Classic Mac A-line OS/Toolbox trap annotations) with live filter, **Copy Text**, and **Export .s…** |
| `PICT` | Rendered QuickDraw picture with **Fit** toggle and **Export PNG…** |
| `snd ` | Sampled waveform, **Play / Stop**, and **Export WAV…** |
| `styl`, `TEXT` | Rendered [SimpleText](https://macintoshgarden.org/apps/simpletext) preview plus **Style Table** (offset, font, size, style bits, RGB swatch) |
| `vers`, `STR `, `STR#`, `BNDL`, `FREF`, `SIZE`, `cfrg` | Structured metadata tables (BCD versions, Script Manager regions, Finder bundle mappings, MultiFinder memory flags, PowerPC/CFM-68K code fragments) |
| All other resource types | Formatted hex and ASCII inspector with **Copy Hex**, **Export Hex…**, and **Export Raw…** |

![AfterTalk Resource Viewer showing an interactive miniature DLOG and DITL dialog wireframe with item bounds table and Copy and Export controls](/AfterTalk/gui/light/resource-viewer.png)
![AfterTalk Resource Viewer showing an interactive miniature DLOG and DITL dialog wireframe with item bounds table and Copy and Export controls](/AfterTalk/gui/dark/resource-viewer.png)

*ResEdit-style Resource Viewer rendering an interactive `'DLOG'`/`'DITL'` dialog wireframe*

![AfterTalk Resource Viewer disassembling a Classic Mac 68K CODE segment with Motorola 68000 instructions, A-line Mac Toolbox trap annotations, search filter, and Export .s button](/AfterTalk/gui/light/resource-viewer-68k.png)
![AfterTalk Resource Viewer disassembling a Classic Mac 68K CODE segment with Motorola 68000 instructions, A-line Mac Toolbox trap annotations, search filter, and Export .s button](/AfterTalk/gui/dark/resource-viewer-68k.png)

*Pure-Swift Motorola 68000 disassembler with Classic Mac A-line OS and Toolbox trap comments*

### Get Info metadata inspector

Press **⌘I** on any file or folder to view its 32×32 icon, rename it, inspect separate **Data Fork** and **Resource Fork** sizes and timestamps, change its 7-color Finder **Label**, edit 4-character **Type** and **Creator** codes (or click **Detect** to infer them from file contents), and toggle **Locked** and **Invisible** flags.

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Inspecting and editing classic Mac metadata in Get Info*

## Archives and disk images

### Browse Classic HFS disk images

AfterTalk opens read-only Classic HFS disk images in a Platinum Finder window (Icon and List views) — supporting raw HFS (`.dsk`, `.hfv`), [Disk Copy](https://macintoshgarden.org/apps/disk-copy) 4.2 (`.img`, `.dc42`), Disk Copy 6.x NDIF (`'bcem'` resource chunk map, `.img`/`.smi`), uncompressed Apple Partition Map `.img`/`.smi`/`.iso`/`.toast`, and MacBinary-wrapped variants.

- Choose **File → Open Disk Image…** for a local image, or right-click an image on a shared disk and choose **Browse Disk Image…**.
- Extract individual files or the entire volume locally (**Extract to Disk…**), export as MacBinary III or lossless Mac `.zip`, or copy items straight into an open writable AFP window.

![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/light/disk-image.png)
![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/dark/disk-image.png)

*Browsing a Disk Copy 4.2 HFS disk image in AfterTalk*

### Recursive multi-layer unpacking & local upload-and-unpack

Downloads from vintage software repositories often wrap apps and disk images inside several nested layers — for example a Disk Copy `.img` or `.smi` inside a StuffIt `.sit` inside a MacBinary `.bin` or BinHex `.hqx` (or `.zip`). AfterTalk’s pure-Swift recursive unpacker automatically peels every layer on your modern CPU (up to 4 nested layers by default, with zip-bomb, unpacked size, and entry-count guards) while preserving 100% of data forks, resource forks, 32-byte FinderInfo, Type/Creator codes, lock flags, and timestamps:

- **Local upload-and-unpack:** Right-click empty space in any writable File Browser window and choose **Unpack Local Archive Here…** (or choose **File → Unpack Local Archive Here…**), or simply drag a local `.hqx`, `.bin`, `.sit`, `.dsk`, `.img`, `.smi`, or Mac `.zip` archive onto the window when **Auto-unpack Classic Mac archives on upload** is enabled in **Settings → Finder** (**Settings → Volumes** in the Web Demo). AfterTalk unpacks all nested layers locally and uploads the ready-to-run Classic Mac files and folders straight onto the vintage Mac’s volume.
- **Remote multi-layer unpack:** Right-click any archive or disk image already on a shared volume and choose **Unpack All Layers Here** (or **Unpack All Layers to Folder…** on read-only volumes) to peel every nested layer in one step — alongside single-step **Decode MacBinary/BinHex…**, **Extract StuffIt Archive…**, **Unpack Mac .zip…**, and **Browse Disk Image…** actions.
- **Unpack completion alert:** After unpacking finishes, a Classic Mac Platinum **Unpack Complete** alert dialog reports the exact chain of peeled layers (for example `BinHex 4.0 -> StuffIt 5 -> Disk Copy 4.2`) plus file, folder, and byte counts.

![AfterTalk Unpack Complete alert dialog after peeling nested BinHex, StuffIt 5, and Disk Copy 4.2 layers](/AfterTalk/gui/light/recursive-unpack.png)
![AfterTalk Unpack Complete alert dialog after peeling nested BinHex, StuffIt 5, and Disk Copy 4.2 layers](/AfterTalk/gui/dark/recursive-unpack.png)

*Unpack Complete alert after unpacking a nested `.img.sit.hqx` archive onto a vintage Mac volume*

### Unpack StuffIt, MacBinary, BinHex & Mac .zip

Right-click any single archive on a shared volume for one-step decoding or extraction (extracts directly onto writable volumes, or prompts for a local folder on read-only volumes):

- **[StuffIt](https://macintoshgarden.org/apps/stuffit-expander-55) (`.sit` & classic Mac-fork `.sea`):** Choose **Extract StuffIt Archive…** (supports StuffIt Classic 1.5–4.x and StuffIt 5, compression Methods 0, 1, 2, 3, 13, and 15).
- **MacBinary I/II/III (`.bin`) & BinHex 4.0 (`.hqx`):** Choose **Decode MacBinary/BinHex…**, or export any file with **Export as MacBinary (.bin)…**.
- **Lossless Mac `.zip` (`__MACOSX` AppleDouble v2):** Choose **Unpack Mac .zip…** to restore data forks, resource forks, 32-byte FinderInfo, folder structure, and timestamps onto a classic volume, or right-click any file(s)/folder(s) and choose **Export as Mac .zip…**. In **Settings → Finder**, you can enable **Auto-unpack Classic Mac archives on upload**.

### Work with local archives & classic media from Terminal

```bash
# Inspect all nested layers of a local archive without writing or connecting
aft afp unpack Marathon.img.sit.hqx --dry-run

# Unpack all nested layers locally and upload straight onto a vintage Mac AFP volume
AFTERTALK_PASSWORD="secret" aft afp unpack Marathon.img.sit.hqx "/Games" \
  --host 192.168.1.50 --user alex --volume "Macintosh HD"

# Local single-step or recursive archive & disk-image tools
aft mac inspect Fonts.sit
aft mac decode Fonts.sit.hqx --recursive --output-dir ./Unpacked
aft mac encode ./SimpleText -o SimpleText.zip -f maczip
aft mac macpaint "Compact Mac.pntg" --output compact-mac.png
aft mac hypercard "Field Guide.stak" --card 1 --export-png card1.png --export-scripts scripts.txt
aft mac diskimage list Utilities.dsk
aft mac resources SimpleText.bin --type DLOG --id 128
aft mac disasm SimpleText.bin --type CODE --id 1 --output main.s
aft mac icon SimpleText.bin --size 32 --output simpletext.png
```

See [`aft afp unpack`](/AfterTalk/docs/cli/#aft-afp-unpack) and [`aft mac`](/AfterTalk/docs/cli/#aft-mac--classic-mac-archives-disk-images--resources) for every recursive unpack, encode, decode, MacPaint, HyperCard, disk image, resource, 68K disassembly, and icon flag.
