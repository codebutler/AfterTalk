---
title: Printing
description: Print in both directions between vintage Macs and modern printers, or save printouts as PDF files.
---

AfterTalk supports printing in both directions. On a vintage Mac, AfterTalk appears as a printer in the Chooser so you can print from any classic application to a PDF file or a modern printer connected to your computer. From your modern Mac or Linux computer, AfterTalk can also send files directly to vintage AppleTalk printers on your network.

## Save a printout as a PDF

1. In AfterTalk, open **Settings → Printing**. If the printers are running, click **Stop** before you change their settings.
2. Enter a **Base Name** you’ll recognize, such as `AfterTalk`. Under **Share on**, choose the network connection the vintage Mac uses.
3. Select the printers to offer. Choose **LaserWriter (PostScript)** for Macs with the [LaserWriter 8](https://macintoshgarden.org/apps/laserwriter-driverssofts) driver, and the ImageWriter, DeskWriter or StyleWriter models that match the Mac’s other printer drivers.
4. Set **Destination** to **Save as PDF**. Click **Choose…** next to **Output Folder**, pick a folder and click **Start**.

![Printing settings in AfterTalk with LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, and LPR enabled](/AfterTalk/gui/light/printing.png)
![Printing settings in AfterTalk with LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, and LPR enabled](/AfterTalk/gui/dark/printing.png)

*Printing settings in AfterTalk*

5. On the vintage Mac, open **Apple menu → Chooser**. Select the printer driver, then the AfterTalk printer, and close the Chooser.
6. Open a document and choose **File → Print**. To follow the job, click **Activity…** in Printing settings.

![Printing Activity window in AfterTalk showing active virtual printers with distinct LaserWriter and ImageWriter icons and five recent PAP and LPR print jobs](/AfterTalk/gui/light/printing-activity.png)
![Printing Activity window in AfterTalk showing active virtual printers with distinct LaserWriter and ImageWriter icons and five recent PAP and LPR print jobs](/AfterTalk/gui/dark/printing-activity.png)

*Printing Activity showing virtual printers (with distinct LaserWriter and ImageWriter icons) and recent print jobs*

![The Mac OS 9.2.2 Chooser with AfterTalk ImageWriter II available as a printer](/AfterTalk/classic/chooser-printer.png)

*An AfterTalk printer in the Chooser on Mac OS 9.2.2*

Throughout AfterTalk — in the **Network Map**, **Chooser**, **Printing Activity**, and **Network Inspector** — **ImageWriter II** and **ImageWriter LQ** printers are shown with distinct Classic Mac Platinum dot-matrix icons so you can tell them apart from **LaserWriter** PostScript printers at a glance.

If a LaserWriter job arrives as a `.ps` file instead of a PDF, install Ghostscript on the computer running AfterTalk and print again.

To draw ImageWriter printouts on green-bar tractor-feed paper, select **Use classic green-bar tractor-feed paper for ImageWriter output**.

## Print on a modern printer

Stop the printers, set **Destination** to **Forward to CUPS Printer** and choose a printer under **CUPS Printer**. Click **Start**. Jobs from the vintage Mac now go to that printer. On a Mac, every printer set up in System Settings is available.

## Print on a vintage printer

To print a file from your computer on a LaserWriter, ImageWriter or other printer on your AppleTalk network, open **Chooser → Printers** in AfterTalk (or click the printer on the **Network Map**). Select the printer, click **Refresh Status**, then click **Print File…** and choose a document.

## LaserWriter Utility (PAP)

AfterTalk includes a built-in **LaserWriter Utility** for querying and administering AppleTalk PostScript printers directly over PAP — modeled on Apple’s classic LaserWriter Utility.

Open it from **Utilities → LaserWriter Utility…** (or **Print Server → LaserWriter Utility…** on the toolbar, **Network → LaserWriter Utility…** in the macOS menu bar, the **LaserWriter Utility…** button in **Printing Activity**, or by right-clicking any LaserWriter in **Chooser → Printers**):

- **Printer Diagnostics & Configuration:** Pick any discovered `LaserWriter` (or AfterTalk’s local virtual LaserWriter) and click **Refresh** to inspect **Product**, **PostScript** version, **Engine Pages**, **Memory (VM)**, and live **PAP Status**. Toggle **Startup Page: Print on power-up**, or click **Rename…** to rename the printer over AppleTalk (up to 31 MacRoman bytes, with optional `exitserver` password).
- **Installed Fonts:** Search and copy installed ROM, RAM, and disk PostScript font names, or click **Download Font…** to upload Type 1 (`.pfa`, `.pfb`) or Classic Mac `'LWFN'` fonts to **Printer RAM** or **Printer Disk**.
- **PostScript Console:** Run interactive PostScript snippets directly against the printer with real-time syntax highlighting, one-click presets (**Page Count**, **VM Status**, **Font Count**, **Printer Info**), and a `%stdout` / error output pane.

![LaserWriter Utility window in AfterTalk displaying Printer Diagnostics, Startup Page toggle, and the syntax-highlighted PostScript Console](/AfterTalk/gui/light/laserwriter-utility.png)
![LaserWriter Utility window in AfterTalk displaying Printer Diagnostics, Startup Page toggle, and the syntax-highlighted PostScript Console](/AfterTalk/gui/dark/laserwriter-utility.png)

*LaserWriter Utility with live Printer Diagnostics and syntax-highlighted PostScript Console*

## Run a printer from Terminal

Replace `en0` with the network interface connected to the Mac. This example saves LaserWriter printouts as PDF files in `~/Downloads/Prints`:

```bash
aft print serve --interface en0 --type laserwriter \
  --output-format pdf --output-dir ~/Downloads/Prints
```

Query, configure, download fonts, or open an interactive PostScript console on a LaserWriter over PAP with `aft print utility`:

```bash
aft print utility info --interface en0 "LaserWriter 16/600 PS"
aft print utility fonts --interface en0 "LaserWriter 16/600 PS"
aft print utility startup-page --interface en0 "LaserWriter 16/600 PS" --disable
aft print utility exec --interface en0 -p "LaserWriter 16/600 PS" "statusdict begin pagecount == end"
```

See [`aft print`](/AfterTalk/docs/cli/#aft-print--appletalk-pap--lpr-printing) in the [CLI reference](/AfterTalk/docs/cli/) for all discovery, status, send, LaserWriter Utility, CUPS, and LPR options.
