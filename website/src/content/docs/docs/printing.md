---
title: Printing
description: Print from a vintage Mac to a PDF or a modern printer, and from a modern computer or phone to a vintage printer.
---

AfterTalk prints in both directions. Your vintage Mac sees AfterTalk as a printer, and what you print becomes a PDF or comes out of a modern printer. The other way around, AfterTalk can print on a vintage AppleTalk printer, and even make it available to your iPhone over AirPrint.

## Save a printout as a PDF

On the computer running AfterTalk:

1. Open **Settings → Printing → Virtual Printers** and turn on the printers to offer. Choose **LaserWriter** if the Mac has the [LaserWriter 8](https://macintoshgarden.org/apps/laserwriter-driverssofts) driver. Otherwise choose the ImageWriter, DeskWriter or StyleWriter that matches the driver it has.
2. In the **Settings** tab, set **Destination** to **Save as PDF**, and click **Choose…** to pick an **Output Folder**.
3. Click **Start**.

You can turn a printer on or off at any time, also while another one is printing. To change anything in the **Settings** tab, click **Stop** first.

![The list of virtual printers in AfterTalk’s Printing settings, each with a checkbox](/AfterTalk/gui/light/printing.png)
![The list of virtual printers in AfterTalk’s Printing settings, each with a checkbox](/AfterTalk/gui/dark/printing.png)

*Virtual printers in AfterTalk*

![The Settings tab of AfterTalk’s Printing settings with the folder for PDF files](/AfterTalk/gui/light/printing-settings.png)
![The Settings tab of AfterTalk’s Printing settings with the folder for PDF files](/AfterTalk/gui/dark/printing-settings.png)

*Where printouts go*

On the vintage Mac:

1. Open the **Chooser** and click the printer driver.
2. Select the AfterTalk printer and close the Chooser. Its name is your [Computer Name](/AfterTalk/docs/transports/#computer-name) and the type of printer, such as `Studio LaserWriter`.
3. Open a document and choose **File → Print**.

![The Mac OS 9.2.2 Chooser with AfterTalk ImageWriter II available as a printer](/AfterTalk/classic/chooser-printer.png)

*An AfterTalk printer in the Chooser on Mac OS 9.2.2*

To see how a job is doing, click **Activity…** in AfterTalk’s Printing settings.

![The Printing Activity window with the printers that are running and recent print jobs](/AfterTalk/gui/light/printing-activity.png)
![The Printing Activity window with the printers that are running and recent print jobs](/AfterTalk/gui/dark/printing-activity.png)

*Printing Activity*

If a LaserWriter job is saved as a `.ps` file instead of a PDF, install Ghostscript on the computer running AfterTalk and print again. The same happens if Ghostscript needs more than two minutes or 768 MB of memory for the job. A job that is plain text, as some programs send over LPR, is saved as a `.txt` file.

For ImageWriter printouts that look the part, select **Use classic green-bar paper for ImageWriters** in the **Settings** tab.

## Print on a modern printer

1. In **Settings → Printing**, click **Stop** if the printers are running, and open the **Settings** tab.
2. Set **Destination** to **Forward to CUPS Printer** and pick your printer under **CUPS Printer**. On a Mac, that list has every printer from System Settings.
3. Click **Start**.

Whatever you print from the vintage Mac now comes out of that printer.

## Print on a vintage printer

Open **Chooser → Printers** in AfterTalk, select the printer and click **Print File…**. Or drag a file onto the printer on the [Network Map](/AfterTalk/docs/network-map/). This works with LaserWriter, ImageWriter, DeskWriter, EPSON Stylus and Color StyleWriter 4100, 4500 and 6500 printers on your AppleTalk network.

### Shared StyleWriters and LaserWriters 300

Most StyleWriters aren’t network printers, and neither are the Personal LaserWriter LS, Personal LaserWriter 300 and LaserWriter Select 300. But the Mac that one is connected to can share it:

1. On that Mac, open the **Chooser**, click the printer’s driver and select its port.
2. Click **Setup…** and turn on **Share this Printer**. Don’t set a password.

The printer then appears in AfterTalk, which can send it text and pictures. The Mac does the printing, so leave it on, and look at its screen if something goes wrong. If it says there isn’t enough memory for a color picture, click **Adjust Memory Size** there, or print without color.

An EPSON Stylus COLOR 880 can be shared from Mac OS 9 in the same way, if the Mac uses version 6.40E of EPSON’s driver. Its pages are always US Letter.

So can a Canon BJC-4550, from a Mac with Canon’s driver. In the Chooser, click **BJC-4550**, select its port, click **Share…** and then **Setup**. The printer appears in AfterTalk as **BJC-4550 Server**, unless you gave it another name.

## Share vintage printers over AirPrint

AfterTalk can make AppleTalk printers available to iPhones, iPads, Macs, Linux and Windows computers on your network, with no drivers to install. It works with LaserWriter, ImageWriter, DeskWriter, EPSON Stylus and Color StyleWriter 4100, 4500 and 6500 printers.

1. Open **Settings → Printing → AirPrint**.
2. Click **Find Printers** to look for your printers. To add one yourself, click **Add…** and type its name and AppleTalk address.
3. Turn on each printer you want to offer. To say whether it prints in color, select it and click **Edit…**.
4. Click **Start**.

![The AirPrint tab of AfterTalk’s Printing settings, sharing a LaserWriter, a Color ImageWriter II and a DeskWriter](/AfterTalk/gui/light/printing-airprint.png)
![The AirPrint tab of AfterTalk’s Printing settings, sharing a LaserWriter, a Color ImageWriter II and a DeskWriter](/AfterTalk/gui/dark/printing-airprint.png)

*Sharing vintage printers over AirPrint*

Now choose **Print** in any app on your phone or computer, and pick the printer by name.

If the printer isn't listed, add it by address. Use the IP address or the `.local` name of the computer that runs AfterTalk, for example `ipp://192.168.1.20:8631/printers/laserwriter`. The page at `http://192.168.1.20:8631` lists the address of each printer.

## LaserWriter Utility (PAP)

Like Apple’s program of the same name, AfterTalk’s **LaserWriter Utility** lets you look after a PostScript printer. Open it from **Utilities** in the toolbar, or right-click a LaserWriter in **Chooser → Printers**.

- **Check the printer:** See its model, PostScript version, memory, page count and status.
- **Change its settings:** Rename it, or turn off the startup page it prints when you switch it on.
- **Manage fonts:** See which fonts are installed, and send it new ones with **Download Font…**.
- **Run PostScript:** Type commands in the **PostScript Console** and see what the printer answers.

![LaserWriter Utility with a printer’s details and the PostScript Console](/AfterTalk/gui/light/laserwriter-utility.png)
![LaserWriter Utility with a printer’s details and the PostScript Console](/AfterTalk/gui/dark/laserwriter-utility.png)

*LaserWriter Utility*

## Print from Terminal

Offer a virtual LaserWriter and save what’s printed as PDF files:

```bash
aft print serve --type laserwriter \
  --output-format pdf --output-dir ~/Downloads/Prints
```

Share your AppleTalk printers over AirPrint:

```bash
# See which printers AfterTalk finds
aft print airprint list

# Share them
aft print airprint
```

Check or set up a LaserWriter. Replace `en0` with the network interface the printer is connected to:

```bash
aft print utility info --interface en0 "LaserWriter 16/600 PS"
aft print utility fonts --interface en0 "LaserWriter 16/600 PS"
aft print utility startup-page --interface en0 "LaserWriter 16/600 PS" --disable
aft print utility exec --interface en0 -p "LaserWriter 16/600 PS" "statusdict begin pagecount == end"
```

See [`aft print`](/AfterTalk/docs/cli/#aft-print--appletalk-pap-lpr--airprint) in the [CLI reference](/AfterTalk/docs/cli/) for all options.
