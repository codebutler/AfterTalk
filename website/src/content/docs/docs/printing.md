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

![Printing Activity window in AfterTalk showing active virtual printers and five recent PAP and LPR print jobs](/AfterTalk/gui/light/printing-activity.png)
![Printing Activity window in AfterTalk showing active virtual printers and five recent PAP and LPR print jobs](/AfterTalk/gui/dark/printing-activity.png)

*Printing Activity showing recent print jobs*

![The Mac OS 9.2.2 Chooser with AfterTalk ImageWriter II available as a printer](/AfterTalk/classic/chooser-printer.png)

*An AfterTalk printer in the Chooser on Mac OS 9.2.2*

If a LaserWriter job arrives as a `.ps` file instead of a PDF, install Ghostscript on the computer running AfterTalk and print again.

To draw ImageWriter printouts on green-bar tractor-feed paper, select **Use classic green-bar tractor-feed paper for ImageWriter output**.

## Print on a modern printer

Stop the printers, set **Destination** to **Forward to CUPS Printer** and choose a printer under **CUPS Printer**. Click **Start**. Jobs from the vintage Mac now go to that printer. On a Mac, every printer set up in System Settings is available.

## Print on a vintage printer

To print a file from your computer on a LaserWriter, ImageWriter or other printer on your AppleTalk network, open **Chooser → Printers** in AfterTalk. Select the printer, click **Refresh Status**, then click **Print File…** and choose a document.

## Run a printer from Terminal

Replace `en0` with the network interface connected to the Mac. This example saves LaserWriter printouts as PDF files in `~/Downloads/Prints`.

```bash
aft print serve --interface en0 --type laserwriter \
  --output-format pdf --output-dir ~/Downloads/Prints
```

See [`aft print`](/AfterTalk/docs/cli/#aft-print--appletalk-pap--lpr-printing) in the [CLI reference](/AfterTalk/docs/cli/) for all discovery, status, send, CUPS, and LPR options.
