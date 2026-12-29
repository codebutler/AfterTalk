---
title: Customization
description: Adjust Platinum Light/Dark themes, classic color schemes, toolbar buttons, and startup options.
---

AfterTalk’s desktop interface follows classic Mac OS 9 Appearance Manager conventions and lets you tailor its theme, highlight color, pinned toolbar services, and startup behavior under **Settings → Application**.

## Theme & Platinum Variation

Open **Settings → Application → Appearance** to configure how AfterTalk looks:

- **Theme:** Pick **System** (follows your macOS or Linux desktop appearance automatically), **Light** (classic Mac OS 9 Platinum chrome and white document surfaces), or **Dark** (Dark Platinum chrome and dark document surfaces).
- **Platinum Variation:** Match your **System** accent color (macOS accent or Linux Omarchy/GNOME accent) or choose any of the 21 classic Mac OS 9 highlight schemes (`Silver`, `Azul`, `Black & White`, `Bondi`, `Copper`, `Crimson`, `Emerald`, `French Blue`, `Gold`, `Ivy`, `Lavender`, `Magenta`, `Nutmeg`, `Pistachio`, `Plum`, `Poppy`, `Rose`, `Sapphire`, `Sunny`, `Teal`, and `Turquoise`).

![Application appearance settings in AfterTalk showing Theme radio buttons, Customize Toolbar, and classic Platinum Variation color schemes](/AfterTalk/gui/light/settings-application.png)
![Application appearance settings in AfterTalk showing Theme radio buttons, Customize Toolbar, and classic Platinum Variation color schemes](/AfterTalk/gui/dark/settings-application.png)

*Settings → Application → Appearance in AfterTalk*

## Customize toolbar

Click **Customize Toolbar…** in **Settings → Application → Appearance** (or choose **View → Customize Toolbar…**) to pick which service buttons stay pinned on the AfterTalk toolbar.

- **Pinned by default:** `File Sharing`, `Print Server`, and `Peers`.
- **Automatic visibility:** Unchecked services (`Proxy`, `Router`, `MacIP`, `Time`, `NetBoot`, `Dial-In`, and `MCP`) still appear automatically on the toolbar whenever they are running.
- Click **Reset to Defaults** to restore the default pinned buttons.

![Customize Toolbar dialog in AfterTalk with checkboxes for pinning service buttons to the toolbar](/AfterTalk/gui/light/customize-toolbar.png)
![Customize Toolbar dialog in AfterTalk with checkboxes for pinning service buttons to the toolbar](/AfterTalk/gui/dark/customize-toolbar.png)

*Customize Toolbar dialog in AfterTalk*

## Custom host & printer icons

AfterTalk automatically assigns hardware-specific 32×32 Classic Mac Platinum icons in both the **Network Map** and **Chooser** using Bonjour `_device-info._tcp`, Apple `Gestalt('mach')`, NBP/PAP printer queries, and classic model heuristics (falling back to OS-era icons for generic hosts).

To override any machine or printer’s icon manually:

1. Select the host on the **Network Map** and press `Cmd+I` (or right-click → **Get Info**).
2. Click the 32×32 host icon in the top-left of the **Get Info** header to open **Choose Icon**.
3. Pick any vintage Mac, Apple IIgs, or printer silhouette — your choice is persisted per host (keyed by MAC address, AppleTalk address, TCP host, or hostname) across both the Network Map and Chooser. Click **Reset to Automatic** anytime to revert to automatic detection.

![Choose Icon dialog in AfterTalk displaying vintage Macintosh, Apple IIgs, and classic printer silhouettes](/AfterTalk/gui/light/choose-icon.png)
![Choose Icon dialog in AfterTalk displaying vintage Macintosh, Apple IIgs, and classic printer silhouettes](/AfterTalk/gui/dark/choose-icon.png)

*Choose Icon picker opened from a host’s Get Info window*

## Startup, privacy & updates

Switch to **Settings → Application → General** to configure desktop startup and maintenance options:

- **Startup:** Enable **Launch AfterTalk automatically at login**, choose whether to **Open AfterTalk window on launch**, or **Start in compact toolbar mode**.
- **Privacy:** Opt in or out of anonymous usage telemetry and anonymized crash reports.
- **Software Update:** Toggle automatic update checks or click **Check Now…** to check immediately.
- **Setup Assistant:** Click **Open Setup Assistant…** anytime to revisit system integration, sharing services, virtual printers, Peers, or MCP setup.
