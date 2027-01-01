---
title: Printing
description: Print in both directions between vintage Macs and modern printers, save printouts as PDF files, or share vintage AppleTalk printers over AirPrint.
---

AfterTalk supports printing in both directions. On a vintage Mac, AfterTalk appears as a printer in the Chooser so you can print from any classic application to a PDF file or a modern printer connected to your computer. In the other direction, AfterTalk can send files directly to vintage AppleTalk printers — or bridge them onto your network via **AirPrint / IPP 2.0** so iPhones, iPads, Macs, Linux, and Windows computers can print to a LaserWriter, ImageWriter II/LQ, HP DeskWriter, EPSON Stylus, or a shared StyleWriter or LaserWriter 300 with zero CUPS configuration.

## Save a printout as a PDF

1. In AfterTalk, open **Settings → Printing** and select the **Virtual Printers** tab. If the printers are running, click **Stop** before you change their settings.
2. Select the printers to offer. Each appears in the Chooser under your [Computer Name](/AfterTalk/docs/transports/#computer-name) and its type, such as `Studio LaserWriter`, on every network that AfterTalk uses. Choose **LaserWriter (PostScript)** for Macs with the [LaserWriter 8](https://macintoshgarden.org/apps/laserwriter-driverssofts) driver, and the ImageWriter, DeskWriter or StyleWriter models that match the Mac’s other printer drivers.
3. Set **Destination** to **Save as PDF**. Click **Choose…** next to **Output Folder**, pick a folder and click **Start**.

![Printing settings in AfterTalk showing the Virtual Printers tab with LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, and LPR enabled](/AfterTalk/gui/light/printing.png)
![Printing settings in AfterTalk showing the Virtual Printers tab with LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, and LPR enabled](/AfterTalk/gui/dark/printing.png)

*Virtual Printers settings in AfterTalk*

4. On the vintage Mac, open **Apple menu → Chooser**. Select the printer driver, then the AfterTalk printer, and close the Chooser.
5. Open a document and choose **File → Print**. To follow the job, click **Activity…** in Printing settings.

![Printing Activity window in AfterTalk showing active virtual printers with distinct LaserWriter and ImageWriter icons, AirPrint Bridge status, and recent AirPrint, LPR, and PAP print jobs](/AfterTalk/gui/light/printing-activity.png)
![Printing Activity window in AfterTalk showing active virtual printers with distinct LaserWriter and ImageWriter icons, AirPrint Bridge status, and recent AirPrint, LPR, and PAP print jobs](/AfterTalk/gui/dark/printing-activity.png)

*Printing Activity showing virtual printers, AirPrint Bridge, and recent print jobs*

![The Mac OS 9.2.2 Chooser with AfterTalk ImageWriter II available as a printer](/AfterTalk/classic/chooser-printer.png)

*An AfterTalk printer in the Chooser on Mac OS 9.2.2*

Throughout AfterTalk — in the **Network Map**, **Chooser**, **Printing Activity**, and **Network Inspector** — **ImageWriter II** and **ImageWriter LQ** printers are shown with distinct Classic Mac Platinum dot-matrix icons so you can tell them apart from **LaserWriter** PostScript printers at a glance.

If a LaserWriter job arrives as a `.ps` file instead of a PDF, install Ghostscript on the computer running AfterTalk and print again.

To draw ImageWriter printouts on green-bar tractor-feed paper, select **Use classic green-bar tractor-feed paper for ImageWriter output**.

## Print on a modern printer

Stop the printers, set **Destination** to **Forward to CUPS Printer** and choose a printer under **CUPS Printer**. Click **Start**. Jobs from the vintage Mac now go to that printer. On a Mac, every printer set up in System Settings is available.

## Share vintage printers over AirPrint

AfterTalk’s built-in **AirPrint / IPP 2.0 Bridge** advertises physical AppleTalk printers over Bonjour (`_ipp._tcp` + `_universal._sub._ipp._tcp`) so iOS, iPadOS, macOS, Linux, and Windows devices discover them automatically with no drivers or CUPS setup required.

Incoming AirPrint jobs (`image/urf` Apple Raster, `image/pwg-raster`, `application/pdf`, `application/postscript`, `text/plain`, `image/png`, and, on macOS, `image/jpeg`) are decoded natively in AfterTalk and converted on the fly into the vintage printer’s wire format:

- **LaserWriter:** PostScript (DSC 2.0 Level 1/2)
- **ImageWriter II / ImageWriter LQ:** 8-pin / 24-pin bitmap or 4-color ribbon dithered commands
- **HP DeskWriter:** PCL 3 monochrome or color raster commands
- **EPSON Stylus** with a LocalTalk card or behind a print server: ESC/P 2 raster commands at 360 dpi, in black or four inks
- **Color StyleWriter 6500:** PCL 3 raster commands at 300 dpi

To share AppleTalk printers over AirPrint from the desktop app:

1. Open **Settings → Printing** and switch to the **AirPrint Bridge** tab.
2. Click **Discover** to find the printers on every network (or **Add…** to enter an AppleTalk printer manually).
3. Check **Share** next to each printer you want to publish over AirPrint, and check **Color** for color-capable printers (such as a Color ImageWriter II or DeskWriter 660C).
4. Keep **Advertise over Bonjour (`_ipp._tcp`)** checked (default port `8631`) and click **Start**.

![AirPrint Bridge settings in AfterTalk sharing a LaserWriter 16/600 PS, Color ImageWriter II, and HP DeskWriter 660C over IPP 2.0 and Bonjour](/AfterTalk/gui/light/printing-airprint.png)
![AirPrint Bridge settings in AfterTalk sharing a LaserWriter 16/600 PS, Color ImageWriter II, and HP DeskWriter 660C over IPP 2.0 and Bonjour](/AfterTalk/gui/dark/printing-airprint.png)

*AirPrint Bridge settings in AfterTalk*

On an iPhone, iPad, or Mac on the same Wi-Fi/LAN, open **Print** in any app and pick your vintage printer by name. Click **Activity…** in AfterTalk to monitor incoming AirPrint jobs and live printer status.

## Print on a vintage printer

To print a file directly from your computer on a LaserWriter, ImageWriter, DeskWriter, EPSON Stylus, Color StyleWriter 6500 or other printer on your AppleTalk network, open **Chooser → Printers** in AfterTalk (or click the printer on the **Network Map**). Select the printer, click **Refresh Status**, then click **Print File…** and choose a document.

A StyleWriter, Personal LaserWriter LS or 300, or LaserWriter Select 300 has no network connection, but a Mac can share one: in the Mac’s **Chooser**, select the printer’s driver and its port, click **Setup…** and turn on **Share this Printer** without a password. AfterTalk then lists the printer and can send it text and pictures. The Mac prints them, so it must stay on, and it shows any problem with the printer on its own screen. If it says that there is not enough memory to print a color picture, click **Adjust Memory Size** there, or send the picture without color.

## LaserWriter Utility (PAP)

AfterTalk includes a built-in **LaserWriter Utility** for querying and administering AppleTalk PostScript printers directly over PAP — modeled on Apple’s classic LaserWriter Utility.

Open it from **Utilities → LaserWriter Utility…** (or **Print Server → LaserWriter Utility…** on the toolbar, **Network → LaserWriter Utility…** in the macOS menu bar, the **LaserWriter Utility…** button in **Printing Activity**, or by right-clicking any LaserWriter in **Chooser → Printers**):

- **Printer Diagnostics & Configuration:** Pick any discovered `LaserWriter` (or AfterTalk’s local virtual LaserWriter) and click **Refresh** to inspect **Product**, **PostScript** version, **Engine Pages**, **Memory (VM)**, and live **PAP Status**. Toggle **Startup Page: Print on power-up**, or click **Rename…** to rename the printer over AppleTalk (up to 31 MacRoman bytes, with optional `exitserver` password).
- **Installed Fonts:** Search and copy installed ROM, RAM, and disk PostScript font names, or click **Download Font…** to upload Type 1 (`.pfa`, `.pfb`) or Classic Mac `'LWFN'` fonts to **Printer RAM** or **Printer Disk**.
- **PostScript Console:** Run interactive PostScript snippets directly against the printer with real-time syntax highlighting, one-click presets (**Page Count**, **VM Status**, **Font Count**, **Printer Info**), and a `%stdout` / error output pane.

![LaserWriter Utility window in AfterTalk displaying Printer Diagnostics, Startup Page toggle, and the syntax-highlighted PostScript Console](/AfterTalk/gui/light/laserwriter-utility.png)
![LaserWriter Utility window in AfterTalk displaying Printer Diagnostics, Startup Page toggle, and the syntax-highlighted PostScript Console](/AfterTalk/gui/dark/laserwriter-utility.png)

*LaserWriter Utility with live Printer Diagnostics and syntax-highlighted PostScript Console*

## Run a printer or AirPrint bridge from Terminal

Save LaserWriter printouts as PDF files in `~/Downloads/Prints`:

```bash
aft print serve --type laserwriter \
  --output-format pdf --output-dir ~/Downloads/Prints
```

Query, configure, download fonts, or open an interactive PostScript console on a LaserWriter over PAP with `aft print utility`. Replace `en0` with the network interface that the printer is connected to:

```bash
aft print utility info --interface en0 "LaserWriter 16/600 PS"
aft print utility fonts --interface en0 "LaserWriter 16/600 PS"
aft print utility startup-page --interface en0 "LaserWriter 16/600 PS" --disable
aft print utility exec --interface en0 -p "LaserWriter 16/600 PS" "statusdict begin pagecount == end"
```

Discover and share every AppleTalk printer on your networks over AirPrint / IPP 2.0 (port `8631`):

```bash
# Preview discoverable AppleTalk printers and their AirPrint URIs
aft print airprint list

# Start the AirPrint / IPP 2.0 bridge
aft print airprint
```

See [`aft print`](/AfterTalk/docs/cli/#aft-print--appletalk-pap-lpr--airprint) in the [CLI reference](/AfterTalk/docs/cli/) for all discovery, status, send, LaserWriter Utility, CUPS, LPR, and AirPrint options.
