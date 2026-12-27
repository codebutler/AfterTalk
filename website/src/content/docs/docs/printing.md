---
title: "Vintage printing"
description: "Save a page as a PDF, print it on a modern printer or send it to a vintage printer."
---

Print a page from SimpleText on your vintage Mac and open the result on your modern computer. If you have a working LaserWriter, ImageWriter or DeskWriter, you can also send it a document from AfterTalk.

## Print from the Mac

1. Open **Settings → Printing**. Enable a virtual LaserWriter, choose a folder for the resulting jobs and start the service.
2. On the Mac, check that the **LaserWriter 8** extension is enabled. Open **Chooser**, click **LaserWriter 8**, choose the correct zone and select the advertised printer.
3. Click **Create** or **Setup** if prompted. Choose a generic PostScript description if you don’t have a model-specific one. Close Chooser.
4. In SimpleText, type one line and choose **File → Print**. Check **Printing Activity**, then open the saved job. For the original printer data choose raw output.

![LaserWriter 8 in the Mac OS 9.2.2 Chooser](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/07-macos922-chooser-laserwriter8.png)

*LaserWriter 8 in the Mac OS 9.2.2 Chooser*

![Printing a document from Mac OS 9.2.2](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/09-macos922-lw8-pap-print-dialog.png)

*Printing a document from Mac OS 9.2.2*

## Capture an ImageWriter page

Enable ImageWriter II and select green-bar paper in Printing settings. On the Mac, select the AppleTalk ImageWriter driver in Chooser and print a test page. The command-line equivalent below saves a PNG. Substitute your interface for `en0`.

```sh
aft print serve --interface en0 --type imagewriter \
  --output-format png --green-bar --output-dir "$HOME/Prints"
```

![ImageWriter output rendered on green-bar paper](/AfterTalk/test-matrix/artifacts/20261226-wave5b/prt002-imagewriter-greenbar-clean.png)

*ImageWriter output rendered on green-bar paper*

For a DeskWriter, LQ or Color StyleWriter, match the virtual model to the installed driver. GrayShare captures the original spool file as `.swraw`. Full QuickDraw rendering is limited.

## Print to a physical printer

For an AppleTalk printer, check that it is online. Use **Chooser → Printers** to inspect its status and select a file, or use its exact advertised name below. The last command sends a real job.

```sh
aft print discover --interface en0
aft print status --interface en0 "LaserWriter IIg"
aft print send document.pdf --interface en0 --printer "LaserWriter IIg"
```

For a modern printer, first print a test page from the host. Run `lpstat -p` to find the CUPS queue. Replace `Office` below, start the virtual printer and select it on the Mac using LaserWriter 8.

```sh
aft print serve --interface en0 --type laserwriter --cups-printer Office
```

![AfterTalk printing services and output settings](/AfterTalk/gui/light/10-printing.png)
![AfterTalk printing services and output settings](/AfterTalk/gui/dark/10-printing.png)

*AfterTalk printing services and output settings*

## Print over IP

For an IP-only client, enable **LPR** in **Settings → Printing**. Enter the host address, port and queue in the client’s LPR setup. Print a one-page PostScript file and look for the job in **Printing Activity**. Like a virtual LaserWriter using AppleTalk PAP, the LPR server can save PDF output or forward a job to a host printer.
