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

## Unified toolbar & Customize Toolbar

The main AfterTalk window features a unified 48×42 icon-only Platinum top toolbar:

- **Tools (left):** **Connect to Server…** (**⌘K**), **Mounts** (mounted volumes and Finder/FUSE integration settings), and **Utilities** (**Network Inspector…**, **Packet Monitor…**, **Program Linking…**, **Script Editor…**, **LaserWriter Utility…**, **Helper Monitor…**, **Customize Toolbar…**, and **Settings…**).
- **Hosted services (middle):** 1:1 icon buttons for your services. Running services display in crisp full color with no status dot; a small top-right indicator dot appears only when a service is **stopped** (dimmed icon + gray dot), **starting** (amber dot), or has an **error** (red dot).
- **View switcher (right):** Icon-only **Map | Chooser** toggle (**⌘1** / **⌘2**). Press **⌘0** (or click the window’s titlebar zoom box) to collapse the window into compact mini toolbar mode using the same icon buttons.

Click **Customize Toolbar…** in **Settings → Application → Appearance**, choose **View → Customize Toolbar…**, or right-click the toolbar strip to pick which service buttons stay pinned:

- **Pinned by default:** `File Sharing`, `Print Server`, and `Peers`.
- **Automatic visibility:** Unchecked services (`Proxy`, `Router`, `MacIP`, `Time`, `NetBoot`, `Dial-In`, and `MCP`) still appear automatically on the toolbar whenever they are running, starting, errored, or have pending approvals.
- Click **Reset to Defaults** to restore the default pinned buttons.

![Customize Toolbar dialog in AfterTalk with checkboxes for pinning service buttons to the toolbar](/AfterTalk/gui/light/customize-toolbar.png)
![Customize Toolbar dialog in AfterTalk with checkboxes for pinning service buttons to the toolbar](/AfterTalk/gui/dark/customize-toolbar.png)

*Customize Toolbar dialog in AfterTalk*

## Startup, privacy & updates

Switch to **Settings → Application → General** to configure desktop startup and maintenance options:

- **Startup:** Enable **Launch AfterTalk automatically at login**, choose whether to **Open AfterTalk window on launch**, or **Start in compact toolbar mode**.
- **Privacy:** Opt in or out of anonymous usage telemetry and anonymized crash reports.
- **Software Update:** Toggle automatic update checks or click **Check Now…** to check immediately.
- **Setup Assistant:** Click **Open Setup Assistant…** anytime to revisit system integration, sharing services, virtual printers, Peers, or MCP setup.
