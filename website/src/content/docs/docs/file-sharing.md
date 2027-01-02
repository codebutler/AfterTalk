---
title: File sharing
description: Share folders and disk images with vintage Macs, open their disks on your computer, back them up, and look inside classic Mac files.
---

AfterTalk shares files in both directions. You can share folders from your computer, which then shows up as a file server in your vintage Mac’s Chooser, or open a vintage Mac’s disks from your computer. Either way, files keep the things only a classic Mac knows about: resource forks, type and creator codes, labels and icons.

## As a server

This works with System 6 through Mac OS X, and with the Apple IIgs.

1. Open **Settings → AppleShare**. If the server is running, click **Stop** first.
2. Under **Shared Volumes**, click **Add…** and choose what to share. Each one appears as a disk on the vintage Mac:
   - **Folder…** shares a folder on your computer.
   - **Disk Image…** shares the contents of a classic Mac disk image, such as `.dsk`, `.img`, `.iso` or `.toast`, without changing it.
   - **Remote AFP Server…** passes on a disk from another server, such as a NAS or a newer Mac, that your vintage Mac couldn’t reach by itself.
3. Under **Access**, enter a **User Name** and **Password**, or select **Allow guests**. Guests can open and copy files but not change them.
4. Click **Start**.

![AppleShare settings in AfterTalk with shared folders and disk images](/AfterTalk/gui/light/appleshare.png)
![AppleShare settings in AfterTalk with shared folders and disk images](/AfterTalk/gui/dark/appleshare.png)

*AppleShare settings in AfterTalk*

On the vintage Mac, open the **Chooser**, click **AppleShare**, select your computer and sign in. It appears under its [Computer Name](/AfterTalk/docs/transports/#computer-name) on every network that AfterTalk uses.

![Mac OS 9.2.2 with AfterTalk selected in the Chooser and the Shared Files disk open in the Finder](/AfterTalk/classic/file-sharing.png)

*A folder shared by AfterTalk, open on Mac OS 9.2.2*

### Options for a shared disk

Select a disk under **Shared Volumes** and click **Edit…** to change its name, make it read-only, or decide which [linked friends](/AfterTalk/docs/peers/) can open it. You can also:

- Let guests change files, with **Guests can change files**.
- Limit its size, with **Max Size (GB)**.
- Use it for Time Machine backups from Mac OS X 10.5 through 10.7, with **Time Machine Target**. The folder can’t be read-only, and **Enable TCP/IP** and **Advertise via Bonjour** have to be on.

### Connect over TCP/IP

Mac OS X and Mac OS 7.5 or later (with [AppleShare Client 3.7](https://macintoshgarden.org/apps/appleshare-client-372) or later) can also connect over TCP/IP. Select **Enable TCP/IP**, and then the ways Macs can find your server:

- **Advertise via SLP** for the Network Browser in Mac OS 8.5 through 9.
- **Advertise via Bonjour** for the Finder in Mac OS X.

On a classic Mac you can also click **Server IP Address…** in the Chooser and enter your computer’s address.

### Good to know

- AfterTalk remembers Finder comments, locks and file IDs when it restarts, so aliases on your Macs keep working.
- If you share a folder that contains AfterTalk’s own data, such as your whole home folder, your Macs don’t see that data. They also can’t rename or move the folders around it.
- Files with names longer than a classic Mac allows, or with characters it doesn’t have, get a shortened name such as `??#2A.txt` on the Mac. The name on your computer stays the same.
- Passwords are kept in the Keychain on macOS and in an encrypted file on Linux. If someone changes their password in the Chooser on their Mac, AfterTalk saves the new one.
- Files whose names start with a period, such as `.git`, stay hidden from Macs. If a Mac saves a file called `.Notes`, it’s named `:2eNotes` on your computer, and the Mac still sees `.Notes`. In a folder that you share from a browser, it’s named `%2eNotes`, and `Notes 1/2` is named `Notes 1%2f2`.

### Monitor connected clients

Click **Activity…** in **Settings → AppleShare** to see who’s connected and which disks they have open. You can also send a message that appears on every connected Mac, for example before you shut down the server.

![The AppleShare Activity window with three connected Macs and the field for a message to all of them](/AfterTalk/gui/light/appleshare-activity.png)
![The AppleShare Activity window with three connected Macs and the field for a message to all of them](/AfterTalk/gui/dark/appleshare-activity.png)

*AppleShare Activity*

### Run from Terminal

```bash
# Share a folder and a disk image
aft afp serve --tcp --name AfterTalk \
  --volume "$HOME/Shared Files:Shared Files" \
  --image "$HOME/Images/MacOS922.iso:Mac OS 9.2.2 Install"

# Pass on a disk from a newer Mac or a NAS to your vintage Macs
AFTERTALK_PROXY_PASSWORD="secret" aft afp serve --name "Snow Leopard Bridge" \
  --proxy-volume "afp://alex@192.168.1.50/Macintosh%20HD?name=Snow+Leopard+HD"
```

To share a folder for Time Machine, add `--time-machine`, and `--quota-mb <MB>` if you want to limit its size.

A few options help with particular Macs:

- **`--legacy-volume-cap 2gb`** or **`4gb`** makes a disk look smaller. Old systems can misread a disk with more free space than they can count. Use `2gb` for System 7 and `4gb` for System 7.5 through Mac OS 9.
- **`--uam-policy strict-tcp`** keeps simpler passwords for AppleTalk but requires a well-encrypted one over TCP/IP. Unencrypted passwords are never accepted over TCP/IP unless you allow them with `--uam-policy all`.
- **`--guest-write`** lets guests change files.
- **`--mac-encoding shift-jis`** is for Macs that run a Japanese system.
- **`--fix-a-fork`** gives files without a type and creator the right ones, so that they open with a double-click.

See [`aft afp serve`](/AfterTalk/docs/cli/#aft-afp-serve) for all options.

## As a client

AfterTalk can open the disks of any classic Mac with File Sharing on, and of AppleShare IP, Netatalk and Mac OS X servers.

1. On the vintage Mac, turn on File Sharing and allow access to a disk or folder.
2. In AfterTalk, double-click the Mac in **Chooser → AppleShare**. If it isn’t there, press **⌘K** and enter its address.
3. Sign in with an account from that Mac, or as a guest. If the server accepts passwords only unencrypted, AfterTalk asks before sending yours.
4. Select a disk. Under **Open with**, choose **AfterTalk** to browse it in an AfterTalk window, or choose **macOS Finder** or **File Manager (FUSE)** to [use it like any other disk](#mounting-shared-disks).

In the [Web Demo](/AfterTalk/demo/), choose **Desktop** to put the disk on the demo’s desktop.

![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/light/chooser.png)
![AfterTalk Chooser showing AppleShare servers discovered on the network and saved servers](/AfterTalk/gui/dark/chooser.png)

*The Chooser in AfterTalk*

![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/light/finder-window.png)
![AfterTalk Finder window showing Macintosh HD in Icon View with classic Mac folders, Finder labels, and applications](/AfterTalk/gui/dark/finder-window.png)

*Browsing a vintage Mac’s shared volume in AfterTalk*

Drag files between your desktop and the window to copy them. To pick files instead, right-click an empty area of the window and choose **Upload Files…**, or on Linux **Upload Folder…** for whole folders. You can also drag between two AfterTalk windows to copy from one Mac to another, or [onto the Network Map](/AfterTalk/docs/network-map/#drag-and-drop-onto-map-nodes). If you close a window while it’s copying, AfterTalk asks first, because that stops the copy.

**To keep a classic application working** when you store it on a modern disk or send it to someone, right-click it and choose **Export as MacBinary (.bin)…** or **Export as Mac .zip…**. A plain copy can lose the resource fork, and the application won’t open without it.

Press **Space** to preview a file. See [File and resource viewers](#file-and-resource-viewers) for what AfterTalk can show.

To copy files from a script, use [`aft afp connect`](/AfterTalk/docs/cli/#aft-afp-connect).

## Scheduled incremental backups

Old hard disks fail. AfterTalk can back up your vintage Macs over the network on a schedule, complete with resource forks, Finder information and dates.

1. Open **Settings → Backups** and click **Add…**. Enter the Mac’s details or pick a saved server.
2. Choose the disk, the folder for the backups, how often to run, and how many backups to keep.
3. Click **Start**.

Click **Activity…** to see what’s running or overdue. **Back Up Now** starts a backup right away, and **Reveal Snapshot** opens an earlier one.

Every backup is an ordinary folder that holds the whole disk as it was at that time. Files that haven’t changed since the last backup don’t take up space again.

If the connection breaks, that backup is marked as failed. It never replaces a complete one. If you cancel a backup, it runs again at its next scheduled time. If you quit AfterTalk while a backup is running, it asks first. If you change a backup’s server, disk or folder, it’s due right away. If the backup disk isn’t connected, the backup stops with a message and runs again once the disk is back. Several Macs can use the same backup folder, and the number of backups to keep applies to each one separately.

A backup can hold up to 500,000 files and folders. If a server has more, set up a separate backup for each of its main folders.

![Backups settings in AfterTalk showing three configured vintage Mac targets and target schedule configuration](/AfterTalk/gui/light/settings-backups.png)
![Backups settings in AfterTalk showing three configured vintage Mac targets and target schedule configuration](/AfterTalk/gui/dark/settings-backups.png)

*Backup settings in AfterTalk*

![Backup Activity window in AfterTalk showing healthy, live-running, and overdue vintage Mac backup targets with inline transfer progress and snapshot history](/AfterTalk/gui/light/backup-activity.png)
![Backup Activity window in AfterTalk showing healthy, live-running, and overdue vintage Mac backup targets with inline transfer progress and snapshot history](/AfterTalk/gui/dark/backup-activity.png)

*Backup Activity*

### Run from Terminal or cron

```bash
# Back up once, for example from cron
aft afp backup --host 192.168.1.54 --user alex --password-stdin \
  --volume "Macintosh HD" --dest "$HOME/Vintage Backups/PowerMacG4" --keep 14

# List the backups and see if one is overdue
aft afp backup --dest "$HOME/Vintage Backups/PowerMacG4" --list-snapshots
```

See [`aft afp backup`](/AfterTalk/docs/cli/#aft-afp-backup) for all options.

## Mounting shared disks

You can open a vintage Mac’s disk in Finder or your Linux file manager, and use its files in any application.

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

1. Install `fuse3` (for example `sudo apt install fuse3`) and check **Settings → Mounted Volumes** to see if everything is ready.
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

Resource forks and Finder information are available as extended attributes (`user.com.apple.ResourceFork` and `user.com.apple.FinderInfo`). Not every disk or program keeps those, so export classic applications as [MacBinary](#archives-and-disk-images) before you copy them elsewhere.

A name that the vintage Mac can’t store (for example Japanese on a MacRoman server) is refused with an error, and files over 2 GB need a server with AFP 3.0 or later.

## File and resource viewers

AfterTalk can show many classic Mac files that modern programs can’t open.

### Spacebar Quick Look

Select a file and press **Space**, as in Finder. The arrow keys move to the next file, and **Space** or **Escape** closes the preview. Quick Look shows:

- Pictures: PICT, MacPaint and modern formats such as PNG and JPEG
- Text, including SimpleText documents with fonts and colors
- HyperCard stacks
- Sounds, with a **Play** button
- The contents of archives and disk images

Buttons at the top offer what fits the file, such as **Export PNG**, **Export WAV** or **Resources**. To copy text, drag over it and press **⌘C**.

### MacPaint (`'PNTG'`) previewer

MacPaint pictures open in Quick Look at their original size or scaled to fit. **Export PNG** saves one in a modern format.

![AfterTalk Quick Look rendering a 576x720 1-bit MacPaint illustration of a Classic Compact Macintosh with 100% and Export PNG controls](/AfterTalk/gui/light/quicklook-macpaint.png)
![AfterTalk Quick Look rendering a 576x720 1-bit MacPaint illustration of a Classic Compact Macintosh with 100% and Export PNG controls](/AfterTalk/gui/dark/quicklook-macpaint.png)

*A MacPaint picture in Quick Look*

### HyperCard (`'STAK'`) previewer

You can read HyperCard stacks without HyperCard:

- **Card** shows the cards one at a time. Turn off **Overlays** to hide the buttons and fields.
- **Scripts** lists every HyperTalk script in the stack.
- **Stack Info** shows the version, card size and protection.

**Export PNG** saves the current card, and **Export .txt** saves all scripts.

![AfterTalk Quick Look inspecting a HyperCard 2.x stack with composited 1-bit card artwork, field and button overlays, Card and Scripts tabs, and PNG and TXT export](/AfterTalk/gui/light/quicklook-hypercard.png)
![AfterTalk Quick Look inspecting a HyperCard 2.x stack with composited 1-bit card artwork, field and button overlays, Card and Scripts tabs, and PNG and TXT export](/AfterTalk/gui/dark/quicklook-hypercard.png)

*A HyperCard stack in Quick Look*

### SimpleText & TeachText rich-text viewer

SimpleText documents appear with their original fonts, styles and colors. Right-click the text and turn off **Fonts and Colors** to see it plain.

![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/light/viewer-simpletext.png)
![AfterTalk Content Viewer rendering a SimpleText styled document with Chicago, Helvetica, Geneva, and Monaco fonts, colors, underline, outline, and shadow](/AfterTalk/gui/dark/viewer-simpletext.png)

*A SimpleText document in AfterTalk*

### QuickDraw `PICT` and image previews

Open a PICT file to see it, and click **Export PNG…** to save it in a modern format. AfterTalk also opens PNG, JPEG, GIF, BMP and TIFF pictures on a Mac, and PNG on Linux.

![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/light/viewer-pict.png)
![AfterTalk Content Viewer rendering a QuickDraw PICT v2 graphic with rainbow stripes and Export PNG button](/AfterTalk/gui/dark/viewer-pict.png)

*A PICT file in AfterTalk*

### Playable `'snd '` sound resources

Classic Mac sounds, including compressed ones, open with their waveform. Click **Play** to listen or **Export WAV…** to save one.

![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/light/viewer-sound.png)
![AfterTalk Resource Viewer inspecting a classic Mac snd sound resource with waveform visualization and Play and Export WAV buttons](/AfterTalk/gui/dark/viewer-sound.png)

*A sound resource in AfterTalk*

### Resource viewer

Much of a classic Mac application, from its icons to its dialog boxes, is stored in its resource fork. Select a file and choose **View Resources** to look inside, much as you would with [ResEdit](https://macintoshgarden.org/apps/resedit). It works for files on shared disks and in disk images.

| Resource types | What you see |
| --- | --- |
| `DLOG`, `DITL`, `ALRT`, `WIND` | The dialog box or window as a drawing, with a list of its items |
| `MENU`, `MBAR` | The menus and their items, with keyboard shortcuts |
| `CURS`, `crsr` | The pointer, enlarged and at its real size, with its hot spot |
| `PAT `, `ppat` | The pattern, enlarged and as a filled area |
| `cicn`, `ICN#`, `icl8`, `icl4`, `ics#`, `ics8`, `ics4` | The icon and its mask |
| `NFNT`, `FONT` | Sample text in the font, which you can change |
| `clut`, `pltt` | The colors and their values |
| `CODE`, `DRVR`, `WDEF`, `CDEF`, `MDEF`, `LDEF`, `INIT`, `cdev` | The program code, disassembled for the 68000, with the names of Mac system calls |
| `PICT` | The picture |
| `snd ` | The waveform, with a **Play** button |
| `styl`, `TEXT` | The text with its fonts and styles |
| `vers`, `STR `, `STR#`, `BNDL`, `FREF`, `SIZE`, `cfrg` | The contents as a table |
| All others | The bytes in hexadecimal and as text |

You can copy or export most of them: pictures and icons as PNG, sounds as WAV, code and lists as text, and anything as raw data.

![AfterTalk Resource Viewer showing an interactive miniature DLOG and DITL dialog wireframe with item bounds table and Copy and Export controls](/AfterTalk/gui/light/resource-viewer.png)
![AfterTalk Resource Viewer showing an interactive miniature DLOG and DITL dialog wireframe with item bounds table and Copy and Export controls](/AfterTalk/gui/dark/resource-viewer.png)

*A dialog box in the resource viewer*

![AfterTalk Resource Viewer disassembling a Classic Mac 68K CODE segment with Motorola 68000 instructions, A-line Mac Toolbox trap annotations, search filter, and Export .s button](/AfterTalk/gui/light/resource-viewer-68k.png)
![AfterTalk Resource Viewer disassembling a Classic Mac 68K CODE segment with Motorola 68000 instructions, A-line Mac Toolbox trap annotations, search filter, and Export .s button](/AfterTalk/gui/dark/resource-viewer-68k.png)

*Disassembled 68000 code in the resource viewer*

### Get Info metadata inspector

Press **⌘I** on a file or folder to see the size of its data and resource forks, and to change its name, label, **Locked** or **Invisible** setting, or its **Type** and **Creator** codes. If a file has lost its codes, click **Detect** to have AfterTalk suggest them from its contents.

![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/light/get-info.png)
![AfterTalk Get Info window for SimpleText showing data and resource fork sizes, Finder label, and Type and Creator codes](/AfterTalk/gui/dark/get-info.png)

*Get Info for a file on a vintage Mac*

## Archives and disk images

### Browse Classic HFS disk images

Choose **File → Open Disk Image…** to look inside a classic Mac disk image, or right-click one on a shared disk and choose **Browse Disk Image…**. AfterTalk opens [Disk Copy](https://macintoshgarden.org/apps/disk-copy) 4.2 and 6 images, `.dsk`, `.hfv`, `.iso` and `.toast` files, and self-mounting `.smi` images. It never changes them.

Use **Extract to Disk…** to copy files, or the whole disk, to your computer. Or drag them into the window of a shared disk.

![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/light/disk-image.png)
![AfterTalk HFS Disk Image Browser showing a Disk Copy 4.2 image with an expanded folder, Type and Creator codes, and Finder labels](/AfterTalk/gui/dark/disk-image.png)

*A Disk Copy 4.2 image in AfterTalk*

### Unpack archives

Old Mac downloads are often wrapped several times, such as a disk image inside a StuffIt archive inside a BinHex file. AfterTalk unpacks all the layers at once, much faster than a vintage Mac could, and puts the finished files on the Mac.

- **From your computer:** Right-click an empty area in the window of a shared disk and choose **Unpack Local Archive Here…**. To have AfterTalk unpack everything you drag onto a disk, turn on **Auto-unpack Classic Mac archives on upload** in **Settings → Finder** (**Settings → Volumes** in the Web Demo).
- **Already on the Mac:** Right-click the archive and choose **Unpack All Layers Here**. If you can’t write to that disk, choose **Unpack All Layers to Folder…** to save the files on your computer.

It unpacks up to four layers, and stops at files that would expand to a suspicious size.

![AfterTalk Unpack Complete alert dialog after peeling nested BinHex, StuffIt 5, and Disk Copy 4.2 layers](/AfterTalk/gui/light/recursive-unpack.png)
![AfterTalk Unpack Complete alert dialog after peeling nested BinHex, StuffIt 5, and Disk Copy 4.2 layers](/AfterTalk/gui/dark/recursive-unpack.png)

*AfterTalk tells you which layers it unpacked*

To remove only the outermost layer, right-click the file and choose the command for its format:

| Format | Command |
| --- | --- |
| [StuffIt](https://macintoshgarden.org/apps/stuffit-expander-55) 1.5 through 5 (`.sit`, `.sea`) | **Unpack StuffIt Archive…** |
| MacBinary (`.bin`) and BinHex 4.0 (`.hqx`) | **Unpack MacBinary/BinHex…** |
| `.zip` made on a Mac | **Unpack Mac .zip…** |

### Work with local archives & classic media from Terminal

```bash
# See what’s inside, without unpacking
aft afp unpack Marathon.img.sit.hqx --dry-run

# Unpack everything and copy it to a vintage Mac
AFTERTALK_PASSWORD="secret" aft afp unpack Marathon.img.sit.hqx "/Games" \
  --host 192.168.1.50 --user alex --volume "Macintosh HD"

# Work with files on your computer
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

See [`aft afp unpack`](/AfterTalk/docs/cli/#aft-afp-unpack) and [`aft mac`](/AfterTalk/docs/cli/#aft-mac--classic-mac-archives-disk-images--resources) for all options.
