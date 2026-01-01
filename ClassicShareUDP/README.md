# ClassicShare UDP (Open Transport)

This is a 68k AppleTalk connection file (ADEV + ATLK) that carries AppleTalk
frames over UDP using Open Transport.

## How It Works

- The extension opens a UDP socket and treats it as a shared "bus."
- Every AppleTalk DDP frame is wrapped in the avpn framing (12-byte header
  + 5-byte RHA + DDP payload) and sent to the UDP bus address.
- The current transport is **broadcast-only**: `255.255.255.255:1029`.
  There is no tunnel "server" and no per-peer state. AppleTalk protocols
  (NBP, ATP, etc.) handle discovery and sessions on top of the bus.
- Incoming UDP frames are injected into the AppleTalk stack by calling the
  LAP Manager read dispatch. The extension filters unicast frames so only
  packets for the assigned node (or broadcast) are delivered, matching
  EtherTalk NIC behavior.

### AppleTalk Discovery Flow

- Chooser (or any client) sends an **NBP Lookup** broadcast.
- Servers respond with **NBP Lookup Reply** messages.
- The client connects to the server using the AppleTalk address carried in
  the DDP header (`net.node.socket`). No IP mapping is required.

### Broadcast vs Multicast

- Broadcast is the only supported transport today. It is simple, stateless,
  and works on a single L2 segment.
- **TODO (multicast):** use a multicast group as the UDP bus, join it via
  Open Transport options, and add TTL/config UI for routed networks.

## UI and Error Handling

- The AppleTalk control panel shows this as "ClassicShare UDP."
- The Options dialog has:
  - EtherTalk/LocalTalk bridge checkboxes (TODO stubs).
  - Full-bridge and node-map toggles (TODO stubs).
  - Multicast bus toggle (TODO stub).
  - Debug mode radio buttons (Disabled, MacsBug, Serial).
  - Trace packets checkbox (noisy; TODO until packet bridge is implemented).
  - A status line showing running/stopped and the last error.
- Fatal Open Transport initialization errors display an alert.

## Build

- Edit `ClassicShareUDP/build-classicshare-udp.bash` if your Retro68 build path differs.
- Run `./build-classicshare-udp.bash`.
- Output will be `ClassicShareUDP/build-m68k/ClassicShareUDP.bin` and
  `ClassicShareUDP/build-m68k/ClassicShareUDP.dsk`.

## File Guide

- `ClassicShareUDP/README.md`: This document.
- `ClassicShareUDP/CMakeLists.txt`: Retro68 build definitions for ADEV/ATLK and Rez.
- `ClassicShareUDP/build-classicshare-udp.bash`: Convenience build script.
- `ClassicShareUDP/classicshare_udp.c`: ADEV entry; options dialog, prefs,
  Open Transport init, and (future) UDP/AppleTalk bridging logic.
- `ClassicShareUDP/classicshare_udp_atlk.c`: ATLK implementation; wraps DDP
  into UDP frames and injects inbound frames into LAP.
- `ClassicShareUDP/classicshare_udp_adev_entry.s`: ADEV entry stubs (68k).
- `ClassicShareUDP/classicshare_udp_atlk_entry.s`: ATLK entry + LAP dispatch
  glue (68k).
- `ClassicShareUDP/classicshare_udp_stubs.c`: Minimal stubs for required libs.
- `ClassicShareUDP/classicshare_udp.r`: Resources (ADEV/ATLK code resources,
  dialog layouts, alerts, icon placeholders).
- `ClassicShareUDP/STATELESS_NOTES.md`: Notes on stateless design and
  future multicast/bridge concerns.
