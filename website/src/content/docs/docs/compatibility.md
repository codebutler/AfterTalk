---
title: Supported systems & compatibility
description: Vintage Macs, Apple IIgs, and modern macOS, Linux, Raspberry Pi, and WebAssembly platforms supported by AfterTalk.
---

AfterTalk is verified against real vintage Mac operating systems in automated QEMU virtual machines and on real hardware. View live pass rates, per-OS results, and screenshots in the interactive [Compatibility Test Matrix](/AfterTalk/test-matrix/).

## Vintage Macs and Apple IIgs

| Classic OS | Architecture | Supported capabilities |
| --- | --- | --- |
| **System 6.0.8** | 68k (LocalTalk / LToUDP / EtherTalk) | AFP 1.1 file sharing, ImageWriter & LaserWriter printing, TimeLord clock sync, MacIP (MacTCP), AppleTalk routing |
| **Apple IIgs (GS/OS 6.0.1)** | 65C816 (LocalTalk / LToUDP) | AFP 1.1 & 2.0 file sharing (including 6-byte ProDOS Info), ImageWriter & LaserWriter printing, TimeLord clock sync |
| **System 7.5 – 7.6.1** | 68k & PowerPC | AFP 2.1 file sharing, LaserWriter / ImageWriter / DeskWriter / Color StyleWriter printing, Timbuktu Pro 3–5, Program Linking, MacIP, Retro Proxy & TLS Bridge, ARAP & PPP Dial-In, TimeLord |
| **Mac OS 8.0 – 8.6** | 68k & PowerPC | AFP 2.1/2.2 over AppleTalk & TCP/IP, all virtual printers & LPR, Apple Network Assistant 3.6–4.0 & Timbuktu Pro, Program Linking, MacIP, Retro Proxy & TLS Bridge, Dial-In, TimeLord & SNTP (8.5+), NetBoot 1.0 (8.6) |
| **Mac OS 9.0 – 9.2.2** | PowerPC | Full feature set: AFP 2.2 (DHCAST128, AppleTalk & TCP/IP, SLP), virtual printers & LPR, ANA 4.0 / ARD 1.x & Timbuktu Pro, Program Linking (ADSP & `eppc://` TCP 3031) & AppleScript, Retro Proxy & TLS Bridge, MacIP, Easy Peering, Dial-In, SNTP, NetBoot 2.0 (BSDP) |
| **Mac OS X 10.0 – 10.6** | PowerPC & Intel | AFP 3.0–3.2 over TCP/IP (DHX2 authentication, UTF-8 long filenames, 64-bit `>2 GB` files, Bonjour discovery), Apple Remote Desktop 1.x, LPR printing |

## Modern host platforms

| Host platform | Desktop app | CLI (`aft`) | Native OS mounts | Notes |
| --- | --- | --- | --- | --- |
| **macOS 26+** | Yes | Yes | **Finder (FSKit)** | Prebuilt signed & notarized `.dmg` (Apple Silicon & Intel, Universal), bundled `aft` CLI, background EtherTalk Helper, and native Finder mounts. On **macOS 15+**, `aft` and the SwiftPM desktop app can be built from source with Swift 6.2+ (without Finder FSKit). |
| **Linux (`x86_64` & `aarch64`)** | Yes | Yes | **FUSE 3** | Native Wayland & X11, Debian 12+ / Ubuntu 22.04+ / Arch & Omarchy / AppImage, `glibc 2.36` baseline |
| **Raspberry Pi (64-bit `arm64`)** | Yes (Pi 4 / 5) | Yes (Pi 3, 4, 5, Zero 2 W) | **FUSE 3** | Zero-GUI-dependency `aftertalk-cli` `.deb` for headless appliances; automatic OpenGL ES 3.0 fallback on Broadcom V3D |
| **WebAssembly** | Browser module | Node.js 22+ | Host-supplied | Pure-Swift AppleTalk + AFP WASI reactor (`AfterTalkEmbed.wasm`) for web apps and browser emulators |

## Protocol highlights

- **AFP versions:** AFP 1.1, 2.0 (with ProDOS Info), 2.1, 2.2, 3.0, 3.1, and 3.2 (client and server), preserving data forks, resource forks, FinderInfo, comments, and desktop icons.
- **Authentication:** Guest, Cleartext, Randnum Exchange, 2-Way Randnum Exchange, DHCAST128, and DHX2 (including password changes). Kerberos (`Client Krb v2`) is not supported.
- **Transports:** EtherTalk Phase 2, TashTalk USB LocalTalk, LocalTalk over UDP, ARAP 1.0/2.0 & PPP Dial-In, AURP (RFC 1504), TCP/IP (DSI, Bonjour, SLP), and Serverless P2P Trusted Peers.

## Live test matrix

The [Compatibility Test Matrix](/AfterTalk/test-matrix/) tracks 17 subsystems across 10 targets (macOS, Linux, System 6.0.8, System 7.5.5, System 7.6.1, Mac OS 8.1, Mac OS 9.2.2, Mac OS X 10.4 Tiger, Apple IIgs GS/OS, and WebAssembly) with historical runs and captured screenshots. To run the QEMU test lab locally, see [VM Lab Setup](https://github.com/codebutler/AfterTalk/blob/main/docs/testing/VM_LAB_SETUP.md).
