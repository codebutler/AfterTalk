# Workstream 01 (`01-ana-ard`): Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2) Authentic Wire Protocol Specification & Draft PR #127 Diff

**Status:** COMPLETE — Byte-accurate reverse engineering verified directly from authentic Apple binaries (ANA 3.6.1, ANA 4.0.1/4.0.3, ARD 1.0, ARD 1.2 OS X + Classic Mac OS 8.1–9.2).
**Priority:** PRIORITY 1 (Unblocks AfterTalk Draft PR #127 `Sources/AppleNetworkAssistant/`).

---

## Executive Summary

Apple Network Assistant (ANA 3.x–4.x) and Apple Remote Desktop 1.0–1.2 are **the exact same codebase and wire protocol** (internally named **`NetCommander`**; even ARD 1.0 and 1.2 `version.plist` retain `<key>ProjectName</key><string>NetworkAssistant</string>`, and Classic client binaries share creator `'mcp '` and Gestalt `'mcp2'`/`'trns'`).

**Critical Verdict vs Draft PR #127:**
AfterTalk Draft PR #127 (`Sources/AppleNetworkAssistant/`) implements an **invented clean-room protocol** (`"ANA1"` 16-byte header over ADSP with NBP type `"Network Assistant"`, HMAC-SHA256 auth, and PackBits screen strips). **Zero wire-level elements match real ANA 3.6–4.0 or ARD 1.0–1.2.** It cannot interoperate with any authentic Classic Mac OS or Mac OS X ANA/ARD client or admin.

**Authentic Protocol at a Glance:**
- **NBP Entity Type:** `<ComputerName>:MLS 2.0@*` (NOT `"Network Assistant"`).
- **AppleTalk Transport:** Raw **DDP** (`OTOpenEndpoint("ddp")`), **static socket `0x27` (39)**, **DDP protocol type `0xAF` (175)** (NOT ADSP, NOT ATP).
- **TCP/IP Transport:** **UDP port `3283` (`0x0CD3`)** ONLY (NOT TCP; TCP 3283 and RFB/VNC 5900 were introduced later in ARD 2.0).
- **Wire Packet Header:** **4 bytes big-endian**: `[0..1] uint16 handlerID`, `[2..3] uint16 payloadLength` (NO magic bytes, NO version field, NO requestID, NO per-packet checksum).
- **Authentication (4 backwards-compatible tiers on `0x7D01` → `0x7D00` / `0x7D02`):**
  1. **ARD 1.2 OS X (`0x012D` / `"DHEX"`):** 512-bit Diffie-Hellman (`g = 23`, hardcoded 512-bit prime `P`), `AES_key = MD5(BN_bn2bin(S) zero-padded to 64 B)`, **AES-128-ECB** (Rijndael reference implementation) encrypting 128 B username+password and encrypting opcode `0x20` keyboard/mouse events.
  2. **ARD 1.0 OS X (`0x006E`):** UNIX `crypt()` (2-char salt) + 4-byte nonce + **SHA-1** (20 B).
  3. **ANA 4.0 / Classic Mac OS 8.1–9.2 ARD 1.0–1.2 (`0x0001` → `0x0064` = 100):** 32-bit challenge (`Hash32(GetDateTime ^ TickCount)`), 4 candidate 32-bit `Hash32(challenge ^ pwHash)` slots (custom `Hash32` with seed `0x797531E5`), plus 4-byte `"Mike"` trailer (`0x44` = 68 B).
  4. **ANA 3.x (`0x0001` → `0x0001`):** Same `Hash32` challenge/response without `"Mike"` trailer (`0x40` = 64 B).
- **Screen Sharing (`0x23` control, `0x03`/`0x05` framebuffer + 32-packet selective-repeat ARQ, `0x20` input):**
  - 32×32 tiles with adaptive per-tile RGB555 palette (1-color solid, 1-bpp/2-color, 2-bpp/4-color, 4-bpp/16-color, 7-bit+repeat-2x/up-to-128-color, raw bit-15 repeat-2x RGB555), a **4,000-slot tile cache**, `0xFFFF` tile trailer, and legacy rect/scanline + CLUT modes.
  - Mouse & keyboard events on opcode `0x20` (40 B cleartext on Classic; 48 B AES-128-ECB on ARD 1.2 OS X) carrying a Mac `EventRecord` + 16-byte live `KeyMap` + sequence number.

---

## 1. Exact Binaries Analyzed

All binaries were extracted read-only from the archival media into `~/AfterTalkRE/extracted/01-ana-ard/` and analyzed in Ghidra 11.3.2 (project vault: `~/AfterTalkRE/ghidra_projects/01-ana-ard/`, disassembly & pseudocode vault: `~/AfterTalkRE/disassembly/01-ana-ard/`).

| Product / Version | Role | Filename / Fragment | Arch / Format | Size | SHA-256 | Key Citations |
|---|---|---|---|---|---|---|
| **ARD 1.2** (GM, `SourceVersion 4250000`) | OS X Agent | `ARD Agent.app/Contents/MacOS/ARD Agent` | PPC Mach-O (`0xFEEDFACE`) | 358,668 B | `003eae29a774724c591790ad553b60cc3c60488fbbb8b3236fb6f83f2e1631a9` | Dispatcher `0x0000584c`, UDP send `0x00006374`, `AddHandler` `0x0000b200`, 31 handlers `0x0004fed8..0x0004ff4c`, DH prime `0x0004e67c`, AES decrypt `0x000449d4`, Status `0x000072fc` |
| **ARD 1.2** (GM, `SourceVersion 4250000`) | OS X Admin | `Remote Desktop.app/Contents/MacOS/Remote Desktop` | PPC Mach-O (`0xFEEDFACE`) | 594,428 B | `d8e0fc2b5c705360635781f521a86bcc62250e9898788f7f1590e8afca4dc969` | 4-tier auth `0x0000b08c`, DH prime `0x000865f0`, MD5 key derive `0x00016f6c`, AES key/enc `0x0000ff0c`/`0x0001716c`, `Hash32` `0x0001729c`, Tile decoder `0x00003244`, RLE `0x0000b8c8`, Input `0x00062de8`, NBP `0x00046c7c` |
| **ARD 1.0** (Beta/1.0, `SourceVersion 210`) | OS X Agent | `ARD Agent.app/Contents/MacOS/ARD Agent` | PPC Mach-O | 366,464 B | `d2a82e75549fd23e823c33af7fa7958ab53cb8789116198b6b2a22b3fcc73c56` | Pre-`"DHEX"` OS X agent (uses `0x006E` `crypt()`+SHA-1, UDP 3283, identical NetCommander framing) |
| **ARD 1.0** (Beta/1.0, `SourceVersion 210`) | OS X Admin | `Remote Desktop.app/Contents/MacOS/Remote Desktop` | PPC Mach-O | 630,900 B | `6c10ed12db2c00b5da3753d147ceff23dbd3ac847222a9e06f9364229e315745` | Pre-`"DHEX"` OS X admin (`ARD Read Me.pdf` explicitly specifies **UDP port 3283** forwarding) |
| **ARD 1.2 Classic** (Mac OS 8.1–9.2, `vers 1` = `1.2`) | Classic Client | `Remote Desktop Startup` → `PROC` ID `600` | PPC PEF (`Joy!peff`) | 30,753 B | `6b4e0abf260bee6286bd20a00f19466473250c8fe7b46caafdff24421960cd44` | `entry` `0x10000000`, dispatcher `0x10001888`, OT DDP/NBP init `0x100027a0`, raw DDP send `0x100032dc`, DDP recv `0x10004450`, UDP send `0x10004a6c`, Ping `0x10005608`, `Hash32` `0x10006554` |
| **ARD 1.2 Classic** (Mac OS 8.1–9.2, `vers 1` = `1.2`) | Classic Screen | `Remote Desktop Startup` → `PROC` ID `501` | PPC PEF (`Joy!peff`) | 38,755 B | `7e42abd339bec5da34eff86d53f99929adc7ea979f79acaeaa5b05f3e8350363` | Screen grab/2×2 RGB555 half-res encoder `0x1000034c`/`0x100007ec`, packet sender `0x10002004`, ARQ `0x10002448` |
| **ANA 4.0.3 Client** (`vers 1` = `4.0.3`) | Classic Client | `Network Assistant Startup.bin` (`INIT`/`mcp `) → `PROC` `600`, `PROC` `501`, `STR# 160`, `UDP 128` | MacBinary + PPC PEF/68k | 601,344 B (file); `PROC 600`: 30,625 B | File: `fe3995c469fd0dfde16aef3b596386c4d7ba6b4db9db648dfc42f9c6388c33d7`; `PROC 600`: `8e57b90345c1a3763368aa0ecb25883766f5071fc16ba3eb767dbf52be7697b3` | `STR# 160` = `["MLS 2.0", "*", ...]`; `UDP 128` = `0x0CD3` (3283); identical `PROC 600` NetCommander engine |
| **ANA 4.0.1 Admin** (`vers 1` = `4.0.1`) | Classic Admin | `Network Assistant.bin` (`APPL`/`mcp `) → `Network_Assistant.pef` | PPC PEF (`Joy!peff`) | 600,013 B (PEF) | File: `b92fa060e64439a5037d8bbbcde66192b98ddb7ca44ecb4a7b59306d9eb2cf92`; PEF: `a34f32bc46250c44ccf40fe1eb20e7e1a104a6784f7f4f10255632be7556a3bd` | `STR# 1020` = `["MLS 2.0", "=", "*", ...]`; OT NBP + DDP + UDP NetCommander client |
| **ANA 3.6.1 Client** (`vers 1` = `3.6.1`) | Classic Client | `Network Assistant Startup.bin` (`INIT`/`mcp `) | MacBinary (68k/PEF rsrcs) | 601,075 B (rsrc) | `ac70737675eb626b9be23595bec75a2b1cb54cf778cbbe52ecfe0283b0636f34` | `STR# 160` = `["MLS 2.0", "*", ...]`; `UDP 128` = `0x0CD3` (3283) |

*Note on Classic Client resource architecture (`Network Assistant Startup` & `Remote Desktop Startup`):*
- `INIT 26` (`StartInit`, 68k): Bootstrap & `'mcp2'` Gestalt setup (`NetCommander`).
- `PROC 600` (PPC PEF) & `PROC 601` (`LOADRECEIVER`, 68k): Open Transport `"ddp"`, `"udp"`, `"rawip"` transport layer.
- `PROC 501` (PPC PEF) & `PROC 500` (68k): Screen-sharing capture & encoder.
- `PROC 510` (PPC PEF): Screen-bit-saving helper (`IsScreenBitSavingEnabled`).
- `PROC 700` (PPC PEF): USB NameRegistry inventory helper.
- `DPRC -20886` (68k, 138 KB): Embedded Disk First Aid engine for remote "Verify Hard Disk".
- `UDP 128` (2 B): Big-endian UDP port number `0x0CD3` = **3283**.

---

## 2. Authentic NBP Entity Types, Transports, Sockets & Ports

### 2.1 NBP Entity Registration & Discovery (AppleTalk)
Verified in `PROC_600.bin` (`entry @ 0x10000000`, `FUN_100005ac @ 0x100005ac`, `FUN_100027a0 @ 0x100027a0`, `FUN_1000567c @ 0x1000567c`, `FUN_10005bf0 @ 0x10005bf0`) and `ANA 4.0 Admin` (`STR# 1020`):

- **Object Name:** Classic Mac OS Sharing/Computer Name read from System resource `STR -16413` (`0xBFE3`, clamped to 32 bytes; `FUN_100005ac`).
- **Entity Type:** **`"MLS 2.0"`** (Pascal string from `STR# 160` index 1 on ANA 3.6.1, ANA 4.0.3, and ARD 1.0–1.2 Classic clients; `STR# 1020` index 1 on ANA 4.0.1 Admin). *"MLS"* stands for *Macintosh Lab Services*, the internal predecessor name of Apple Network Assistant.
- **Zone:** **`"*"`** (`STR# 160` index 2 on clients; Admin queries `"=:MLS 2.0@<zone>"` via Open Transport `OTOpenMapper("nbp")` / `OTLookupName`).
- **Bound Address:** Registered at the client's local AppleTalk network/node on **static DDP socket `0x27` (39)**.

### 2.2 AppleTalk Transport: Raw DDP (NOT ADSP, NOT ATP)
Verified in `PROC_600.bin` (`FUN_100027a0 @ 0x100027a0`, `FUN_100032dc @ 0x100032dc`, `FUN_10004450 @ 0x10004450`):
- **Endpoint:** Open Transport `"ddp"` (`OTOpenEndpoint`) — raw datagrams, **no ADSP, no ATP, no ASP**.
- **DDP Socket:** **Static socket `0x27` (39)** (`OTInitDDPAddress(addr, 0, 0, 0x27, 0)` in `FUN_100027a0`). Both client and admin bind and send/receive on socket `0x27` (39).
- **DDP Protocol Type:** **`0xAF` (175)** (`FUN_100012dc @ 0x100012dc` passes `param_5 = 0xaf` to `FUN_100032dc`, which writes `0xAF` into byte 12 of the 13-byte DDP long header at `param_3 + 0x634`).
- **DDP Payload MTU:** Classic DDP max payload is 586 bytes; screen/file chunks default to **`0x200` (512 B)** payload over AppleTalk (`PROC_501.bin @ 0x1000034c`: `local_5e = 0x200` when `param_5 + 0xd64 == 0`).
- **AppleTalk Multicast / Broadcast Optimization:** `FUN_10005cd0 @ 0x10005cd0` collapses multi-client transmissions on the same AppleTalk network into DDP broadcast node **`0xFF`**, socket **`0x27`**.

### 2.3 TCP/IP Transport: UDP Port 3283 ONLY (NOT TCP)
Verified in `PROC_600.bin` (`entry @ 0x10000000`, `FUN_10004a6c @ 0x10004a6c`), `ARD Agent` (`FUN_00006374 @ 0x00006374`), and `ARD Read Me.pdf`:
- **Protocol & Port:** **UDP port `3283` (`0x0CD3`)** — read from `'UDP '` resource ID 128 (`0x0CD3`) on Classic, and hardcoded as `sa_data[0] = 0x0C, sa_data[1] = 0xD3` in OS X `ARD Agent` `FUN_00006374`.
- **UDP Payload MTU:** Max NetCommander payload accepted by `ARD Agent` `FUN_00006374` is **`0x5AA` (1450 bytes)** (`if (param_4 < 0x5ab)` → max UDP datagram `1450 + 4 = 1454` bytes). Screen/file chunks default to **`0x578` (1400 B)** payload over UDP (`PROC_501.bin @ 0x1000034c`: `local_5e = 0x578` when `param_5 + 0xd64 != 0`).
- **IP Broadcast Optimization:** `FUN_10006128 @ 0x10006128` collapses multi-client transmissions on the same IPv4 subnet to `255.255.255.255:3283`.
- **Raw ICMP Ping (`rawip`):** `PROC_600.bin` (`FUN_10004ccc`, `FUN_10005608`) opens a `"rawip"` endpoint to send 20-byte ICMP Echo Requests (type `8`, code `0`, id `0x029A` (666), seq, payload `"ANA "` (`0x414E4120`) + 8-byte `Microseconds` timestamp).
- **Version Compatibility Matrix:**

| Version | AppleTalk DDP (`0x27` / `0xAF` / `MLS 2.0`) | UDP `3283` | Auth Protocol Tiers Supported |
|---|---|---|---|
| **ANA 3.5 / 3.6.1** | Yes | Yes (`UDP 128 = 3283`) | `0x0001`→`1` (`Hash32`, 64 B) |
| **ANA 4.0.x** | Yes | Yes | `0x0001`→`100` (`Hash32`+`"Mike"`, 68 B), `0x0001`→`1` |
| **ARD 1.0–1.2 Classic (OS 8.1–9.2)** | Yes | Yes | `0x0001`→`100` (`Hash32`+`"Mike"`, 68 B) |
| **ARD 1.0 OS X (Admin / Agent)** | Admin NBP/Classic bridge | Yes (Agent IP-only) | `0x006E` (`crypt()`+SHA-1), `0x0001`→`100`, `0x0001`→`1` |
| **ARD 1.2 OS X (Admin / Agent)** | Admin NBP/Classic bridge | Yes (Agent IP-only) | `0x012D` (`"DHEX"` DH+AES-128), `0x006E`, `0x0001`→`100`, `0x0001`→`1` |

*Note:* **RMCP** (ASF/IPMI UDP 623) is NOT used; UDP 3283 carries Apple's proprietary NetCommander framing directly.

---

## 3. Complete Wire Packet Framing

### 3.1 NetCommander Datagram Envelope (Identical over DDP `0xAF` and UDP `3283`)
Verified in `PROC_600.bin` (`FUN_100032dc @ 0x100032dc`, `FUN_10004a6c @ 0x10004a6c`, `FUN_10001888 @ 0x10001888`) and `ARD Agent` (`FUN_00006374 @ 0x00006374`, `FUN_0000584c @ 0x0000584c`).

Every datagram payload (immediately following the 13-byte DDP header on AppleTalk, or the 8-byte UDP header on IPv4) begins with a **4-byte big-endian header**:

| Offset | Size | Type | Field | Description |
|---|---|---|---|---|
| `+0..+1` | 2 | `UInt16` BE | `handlerID` / `packetType` | Command / Handler ID (`0x0000..0x0063`, `0x03E8`, `0x1388`, `0x7D00..0x7D02`) |
| `+2..+3` | 2 | `UInt16` BE | `payloadLength` | Exact byte length of `payload` following this 4-byte header (max `582` over DDP, `1450` over UDP) |
| `+4..+(4+N-1)` | `N` | bytes | `payload` | Opcode-specific big-endian body |

### 3.2 Synchronous RPC Reply Envelope (`handlerID == 0x0000`)
When a handler (or auth step `0x7D01`/`0x7D00`) produces a synchronous reply (`*param_6 > 0`), the dispatcher (`PROC_600.bin @ 0x10001888`, `ARD Agent @ 0x0000584c`) sends it back on **`handlerID = 0x0000`**:

| Offset | Size | Type | Field | Description |
|---|---|---|---|---|
| `+0..+1` | 2 | `UInt16` BE | `handlerID` | `0x0000` (Reply channel) |
| `+2..+3` | 2 | `UInt16` BE | `payloadLength` | `replyBodyLength + 2` |
| `+4..+5` | 2 | `UInt16` BE | `echoedOpcode` | Original request `handlerID` (`0x7D01`, `0x7D00`, `0x23`, `0x3D`, etc.) |
| `+6..` | `M` | bytes | `replyBody` | Often a 2-byte `Int16` BE status code (`0x0000` = OK, `0x0013` = no privs, `-6409` = unauthenticated) or command reply struct |

### 3.3 Internal 10-Byte `NetAddress` Wire Struct
Used inside several packet payloads (status `0x01`, auth `0x7D00`, screen-share `0x23`, copy `0x29`):

| Offset | Size | Field |
|---|---|---|
| `+0` | 1 | `type`: `0` = empty, `1` = AppleTalk DDP, `2` = IPv4 UDP, `3` = Ethernet MAC |
| `+1` | 1 | `flags` (0) |
| `+2..+7` | 6 | Type 1: `[2..3]` `UInt16` BE net, `[4]` `UInt8` node, `[5]` `UInt8` socket (`0x27`), `[6..7]` 0<br>Type 2: `[2..5]` `UInt32` BE IPv4, `[6..7]` `UInt16` BE port (`3283`)<br>Type 3: `[2..7]` 6-byte MAC |
| `+8..+9` | 2 | Reserved / padding (`0x0000`) |

### 3.4 Complete NetCommander Opcode / Handler Table
Verified across `ARD Agent` (`FUN_0000b200` registrations at `0x0000c61c` lines 2116–2150, `Handler_0x03..Handler_0x45`), `ARD Admin` (`ard12_admin_send_summary.txt`), and `PROC_600.bin`.

| Opcode (Hex) | Dec | Dir | Unauth? | `naprivs` Mask | Function / Purpose |
|---|---|---|---|---|---|
| `0x0000` | 0 | Both | Yes | — | **RPC Reply Envelope** (first 2 bytes of payload echo request opcode) |
| `0x0001` | 1 | A→M | — | — | **Workstation Status Reply** (`0xE2` = 226 B; response to `0x14`) |
| `0x0002` | 2 | A→M | — | — | **File Transfer ACK / NACK** (`0x1C`/`0x22` B) |
| `0x0003` | 3 | Both | Yes (f=2) | — | **Screen Sharing Data / Tile / Cursor / CLUT Stream** |
| `0x0004` | 4 | A→M | — | — | **Screen Sharing Error / Busy Reply** (`0x16` = 22 B) |
| `0x0005` | 5 | Both | — | — | **Screen Sharing Sliding-Window ARQ ACK (`0x10`) / NACK (`0x12`)** (`0x16` = 22 B) |
| `0x0006` | 6 | A→M | — | — | **IP Discovery Poll Reply** (`0x2A` = 42 B; response to `0x15`) |
| `0x000C` | 12 | M→A | No | `0x80000040` | **Rename Workstation** (32 B Pascal name) |
| `0x000F` | 15 | M→A | Yes (f=2) | — | **File Transfer Data Block** (`'TRAN'` subsystem: sub `100` init, `2/3/4/5/7` file/dir/fork/data) |
| `0x0012` | 18 | M→A | No | — | **Get Admin Privileges** (replies 4-byte `UInt32` BE `naprivs` bitmask) |
| `0x0014` | 20 | M→A | Yes (f=2) | — | **Status Poll Request** (1 B poll level `1..3` + optional 4 B flags → replies `0x01`) |
| `0x0015` | 21 | M→A | Yes (f=2) | — | **Subnet / IP-Range Discovery Probe** (1 B mode `1`=backoff, `2`=immediate → replies `0x06`/`0x00`) |
| `0x0016` | 22 | M→A | No | `0x80000010` | **Report: System Information** (hardware/OS/RAM/volumes inventory) |
| `0x0018` | 24 | M→A | No | `0x80000010` | **Report: Software Version / Inventory** |
| `0x001A` | 26 | M→A | No | `0x80000010` | **Report: File Search** |
| `0x001C` | 28 | M→A | No | `0x80000010` | **Report: Extended / Custom Query** |
| `0x001E` | 30 | M→A | No | `0x80000001` | **Send Text Message** (displays modal message dialog on workstation) |
| `0x001F` | 31 | M→A | No | `0x80000002` | **Lock / Unlock Curtain Screen** (byte `[0] != 0`: lock with curtain message; `0`: unlock) |
| `0x0020` | 32 | M→A | No | (active ctrl) | **Mouse & Keyboard Input Event** (40 B cleartext on Classic; 48 B AES-128-ECB on ARD 1.2 OS X) |
| `0x0023` | 35 | Both | Yes (f=3) | `0x80000002` | **Screen Sharing Session Control** (`0x21E` = 542 B: query `9`, start observe/control `1`, stop `3`/`6`/`7`, share `4`, dirty rect `0x0C`, viewers `0x0D`) |
| `0x0024` | 36 | M→A | No | `0x80000008` | **Delete Items / File Operations** (multi-chunk `sub=1..8, 0x11..0x14` → progress `0x25`) |
| `0x0025` | 37 | A→M | — | — | **Delete Items Progress / Completion** (`0x0C` = 12 B) |
| `0x0026` | 38 | M→A | No | `0x80000040` | **Empty Trash** |
| `0x0027` | 39 | M→A | No | — | **Set Workstation Control / Lock Flag** (2 B) |
| `0x0028` | 40 | M→A | Yes (f=2) | — | **File Transfer Session Start** (`0x44A` = 1098 B) |
| `0x0029` | 41 | M→A | No | `0x80000004` | **Copy Items / Package Install Control** (`0x1FA` = 506 B: `sub=1..5, 7..11`) |
| `0x002A` | 42 | Both | Yes (f=2) | — | **File Transfer Status / Cancel / Peer Relay** (`0x14` or `0x44A` B) |
| `0x002B` | 43 | A→M | — | — | **File Copy / Install Progress Update** (`0x7C` or `0x23C` = 572 B) |
| `0x002C` | 44 | M→A | No | — | **Admin Keepalive / Session Touch** (1 B) |
| `0x002D` | 45 | M→A | Yes (f=3) | — | **AppleTalk Ping / Echo Request** (20 B `"ANA "`+timestamp or 512 B perf test → replies `0x2E`) |
| `0x002E` | 46 | A→M | — | — | **AppleTalk Ping / Echo Reply** |
| `0x002F` | 47 | M→A | No | `0x80000040` | **Scheduled Tasks / Automated Copy Config** (`0x396` = 918 B, OS X 10.2+) |
| `0x0030` | 48 | M→A | No | `0x80000040` | **Enumerate / Cancel NetBoot BSDP Images** (`0x31` streams `0x204` B entries) |
| `0x0032` | 50 | Both | No (f=1) | `0x80000001` | **Audio Announce / Talk Control** (`0x204` = 516 B: `1`=startReceive/Announce, `2`=startTalk, `3`=startSend, `4`=stop, `8`=queryStatus; Classic `PROc 1001`) |
| `0x0033` | 51 | Both | Yes (f=2) | — | **Audio Data Stream** (raw audio bytes, max `0x200` = 512 B/pkt: 8-bit unsigned PCM `'NONE'`, MACE 3:1 `'MAC3'`, or MACE 6:1 `'MAC6'`; Classic `PROc 1001`) |
| `0x0034` | 52 | M→A | No | `0x80000040` | **Verify Disk / Disk Repair** |
| `0x0035` | 53 | M→A | No | `0x80000001` | **Text Chat (Admin → Client)** (`sub=2` close, `3` text line, `4` keepalive) |
| `0x0036` | 54 | A→M | — | — | **Text Chat (Client → Admin)** |
| `0x0037` | 55 | M→A | No | `0x80000010` | **Report: Software Differences / Network Performance** |
| `0x0039` | 57 | M→A | No | `0x80000010` | **Report: Hard Disk / Storage Usage** |
| `0x003B` | 59 | M→A | No | `0x80000040` | **Set Startup Disk / Select NetBoot Image** (`0x206` = 518 B) |
| `0x003C` | 60 | M→A | No | — | **Clear Attention Request** |
| `0x003D` | 61 | M→A | No | `0x80000080` | **Power Control** (offset `+2` `Int16` BE: `1`=Restart, `2`=ShutDown, `3`=ForceRestart, `4`=ForceShutDown, `5`=Wake, `6`=Sleep) |
| `0x003E` | 62 | M→A | No | — | **Clear / Set Last Error Code** (2 B) |
| `0x003F` | 63 | A→M | — | — | **Attention / Event Notification** (2 B) |
| `0x0041` | 65 | M→A | No | `0x80000020` | **Log Out Current User** (AppleEvent `'aevt'/'rlgo'`) |
| `0x0042` | 66 | M→A | No | `0x80000020` | **Open Application / Open Item** (`0x25A` = 602 B) |
| `0x0044` | 68 | M→A | No | — | **Set Admin Text Fields / Info** |
| `0x0045` | 69 | M→A | No | `0x80000040` | **Change System Settings** (Volume, Date/Time, Monitor Depth, Keyboard Script, Startup Item, Delete Prefs) |
| `0x03E8` | 1000 | Self | — | — | **Local DDP Loopback Self-Test** (`PROC_600.bin @ 0x100027a0`) |
| `0x1388` | 5000 | M→A | Yes | — | **Wake-on-LAN Magic Packet** (`0x6A` = 106 B over UDP 3283; `Remote Desktop @ 0x000145f4`) |
| `0x7D00` | 32000 | M→A | Yes | — | **Authentication Login Request** (replies on `0x0000` with echoed `0x7D00` + `0x38` B session info) |
| `0x7D01` | 32001 | M→A | Yes | — | **Authentication Challenge / Negotiation Request** (replies on `0x0000` with echoed `0x7D01`) |
| `0x7D02` | 32002 | M→A | Yes | — | **Logout / Close Admin Session** (0 B payload, one-way) |

**Session Idle Timeout:** `0x78` = **120 seconds** (`FUN_1000398c @ 0x1000398c`, `FUN_0000871c @ 0x0000871c`). Up to **8 concurrent admin sessions** per workstation; up to **5 administrator password slots** on Classic clients (`PROC_600.bin`).

---

## 4. Authentication & Encryption Schemes

Verified in `Remote Desktop` (`FUN_0000b08c @ 0x0000b08c`, `FUN_00016f6c @ 0x00016f6c`, `FUN_0000ff0c @ 0x0000ff0c`, `FUN_0001716c @ 0x0001716c`, `FUN_0001729c @ 0x0001729c`), `ARD Agent` (`FUN_0000584c @ 0x0000584c`, `FUN_00011124 @ 0x00011124`, `FUN_000449d4 @ 0x000449d4`), and `PROC_600.bin` (`FUN_10001888 @ 0x10001888`, `FUN_10006554 @ 0x10006554`).

ARD 1.2 Admin negotiates authentication in strict fallback order: **`0x012D` (`DHEX`) → `0x006E` (`crypt`+SHA-1) → `0x0001` (Classic ANA 4.0 / 3.x)**.

### 4.1 Tier 1 — ARD 1.2 OS X Diffie-Hellman + AES-128-ECB (`0x012D` / `"DHEX"`)
1. **Admin → Agent (`0x7D01`, payload `0x18` = 24 bytes):**
   - `[0..1]`: `UInt16` BE `0x012D` (301)
   - `[2..5]`: `0x44484558` (`"DHEX"`)
   - `[6..23]`: zero-filled
2. **Agent → Admin (`0x0000` reply, `0x5A` = 90 B total → echoed `0x7D01` + `0x58` = 88 B body):**
   - `[0..1]`: `Int16` BE status (`0x0000` = OK, `-6411` (`0xE6F5`) = unsupported)
   - `[2..5]`: `UInt32` BE generator `g = 0x00000017` (**23**)
   - `[6..69]`: 64-byte big-endian server DH public key `Mb = g^Rb mod P` (where `Rb` is 128 bytes from `/dev/urandom`, `FUN_00011008`)
   - `[70..87]`: zero padding (18 B)
   - **Hardcoded 512-bit DH Prime `P`** (`ARD Agent @ 0x0004e67c` and `Remote Desktop @ 0x000865f0`, identical 64 bytes big-endian):
     ```
     f8283befd6e0c7b39a79e8031f0b6cdc5c5c412db8b8c10cd554dff0e161daf4
     f57734ea0cabf2c50b77c1946d2b387e41d6737a5d4956ea3d370fbb36a828d7
     ```
3. **Shared Key Derivation (`FUN_00016f6c @ 0x00016f6c` / `FUN_0001137c`):**
   - Admin generates 128-byte random `Ra`, computes `Ma = g^Ra mod P` (64 B) and shared secret `S = Mb^Ra mod P`.
   - Allocates a **zero-filled 64-byte buffer `buf[64]`**, writes `BN_bn2bin(S, buf)` starting at index 0 (note: OpenSSL `BN_bn2bin` does NOT left-pad leading zeros; if `S` is shorter than 64 bytes, trailing bytes remain `0x00`).
   - Computes **`AES_key[0..15] = MD5(buf[0..63])`**.
   - Initializes **AES-128-ECB** (Paulo Barreto & Vincent Rijndael reference implementation `rijndaelKeySched` / `rijndaelEncrypt` / `rijndaelDecrypt`, `keyBits = 128`, `blockBits = 128`, 492-byte key schedule `0x1EC`).
4. **Admin → Agent (`0x7D00` = 32000, payload `0xE2` = 226 bytes):**
   - `[0..63]`: 64-byte `Ma = g^Ra mod P`
   - `[64..65]`: `0x0000`
   - `[66..193]`: 128 bytes encrypted as **8 independent 16-byte AES-128-ECB blocks**:
     - Plaintext `[0..63]`: Null-padded C-string username (up to 64 B)
     - Plaintext `[64..127]`: Null-padded C-string password (up to 64 B)
   - `[194..225]`: 32-byte Pascal admin computer name (`FUN_00017048`)
   - Agent decrypts, authenticates via OS X `_checkpw(user, pass)`, reads user's `naprivs` attribute (NetInfo on 10.1 / OpenDirectory `DSGetARDAttribute` on 10.2+), and retains the 492-byte AES key schedule for decrypting opcode `0x20` keyboard/mouse events!
5. **Agent → Admin (`0x0000` reply, `0x3A` = 58 B total → echoed `0x7D00` + `0x38` = 56 B body):**
   - Exact layout documented in Section 4.4 below.

### 4.2 Tier 2 — ARD 1.0 OS X Legacy Auth (`0x006E` = 110)
1. **Admin → Agent (`0x7D01`, payload `0x22` = 34 bytes):** `[0..1] = 0x006E`, `[2..33]` = null-terminated username.
2. **Agent → Admin (`0x0000` reply, `0x0C` = 12 B body):** `[0..1] = 0x006E`, `[2..3]` = 2-char UNIX `crypt()` salt (plus 4 B pad?), `[8..11]` = 4-byte nonce (`local_748`).
3. **Admin → Agent (`0x7D00`, payload `100` bytes):**
   - `[0..31]`: 32-byte Pascal username
   - `[32..51]`: 20-byte **SHA-1** (`FUN_0007e698`) over 18-byte buffer (`[0..3]`? `[4..7]` = nonce, `[8..17]` = first 10 chars of `_crypt(password, salt)`)
   - `[52..83]`: 32-byte Pascal admin computer name
   - `[84..99]`: Admin AppleTalk addr (4 B), IPv4 addr (4 B), 8 B zero.

### 4.3 Tiers 3 & 4 — Classic ANA 4.0 / ARD 1.0–1.2 Classic (`0x0001` → `100`) & ANA 3.x (`0x0001` → `1`)
Verified in `PROC_600.bin` (`FUN_10001888 @ 0x10001888`, `FUN_10006554 @ 0x10006554`) and `Remote Desktop` (`FUN_0000b08c` lines 294–340, `FUN_0001729c @ 0x0001729c`).

1. **Admin → Client (`0x7D01`, payload `2` bytes):** `[0..1] = 0x0001`.
2. **Client → Admin (`0x0000` reply, `8` B total → echoed `0x7D01` + `6` B body):**
   - `[0..1]`: `UInt16` BE `0x0064` (**100** = ANA 4.0 / Classic ARD 1.0–1.2) OR `0x0001` (**1** = ANA 3.x). (If all 5 admin password slots are disabled, returns 2-byte error `-6410` = `0xE6F6`.)
   - `[2..5]`: `UInt32` BE `challenge = Hash32(GetDateTime() ^ TickCount())` (4-byte big-endian input to `Hash32`).
3. **Exact `Hash32(bytes, len)` Algorithm (`PROC_600.bin @ 0x10006554`, `Remote Desktop @ 0x0001729c`):**
   - Stored password hash: `pwHash = Hash32(password_macroman_bytes, len)` (for default password `"xyzzy"`).
   - Challenge response: `resp = Hash32(bigEndianBytes(challenge ^ pwHash), 4)`.
   - Exact C/Swift reference (all unsigned 32-bit wrapping arithmetic):
     ```c
     uint32_t ana_hash32(const uint8_t *data, int len) {
         if (len == 0) return 0;
         uint32_t h = 0x797531E5u;
         for (int i = 0; i < len; i++) {
             uint32_t b = data[i];
             uint32_t sh = (((uint32_t)(i + (b & 0x0F)) & 0x1F)
                            + ~((b & 0x1F) << (i & 0x3F)) + b) & 0x3F;
             uint32_t term = (sh < 32) ? (b << sh) : 0; // PPC 32-bit slw!
             uint32_t r1 = (h + term) >> 1;
             uint32_t r2 = ((b & 1u) * 0x80000000u) + (b << ((i + 4) & 0x1F));
             h = r1 | r2;
         }
         for (int i = len - 1; i > 0; i--) {
             uint32_t b = data[i];
             uint32_t mask = (i < 32) ? (0xF8u << i) : 0;
             h = ((h >> 3) + ((b & 0x0Fu) * 0x08000000u) - (mask & b))
                 + ((b ^ 0x29u) << ((27 - i) & 0x1F));
         }
         return (h < 2u) ? 0x797531E5u : h;
     }
     ```
     *(Note: PPC `slw` shifts yield 0 when bit 5 of shift count (`sh >= 32`) is set; verify against `PROC_600.bin` disassembly at `0x10006554` when implementing!)*
4. **Admin → Client (`0x7D00` = 32000, payload `0x44` = 68 B if reply was `100`, or `0x40` = 64 B if reply was `1`):**
   - `[0..15]`: 4× `UInt32` BE candidate response hashes `Hash32(challenge ^ pwHash[0..3])` (Client checks all 5 stored admin password slots against all 4 candidate hashes!).
   - `[16..47]`: 32-byte Pascal admin name (clamped to 31 chars).
   - `[48..51]`: Admin AppleTalk address (`net` 2 B, `node` 1 B, `socket` 1 B).
   - `[52..55]`: Admin IPv4 address.
   - `[56..63]`: 8 bytes zero.
   - `[64..67]` *(only when `0x7D01` returned `100`)*: **`"Mike"`** (`0x4D 0x69 0x6B 0x65`).
   - **Rate limiting / Lockout (`FUN_10003c4c`):** >50 failed attempts adds 1-second delay; >250 failed attempts locks out all 5 password slots (`= 1`) until reboot!

### 4.4 Login Reply Payload (`0x7D00` Reply on `0x0000`, `0x38` = 56 B Body)
Identical across all 4 auth tiers (`PROC_600.bin @ 0x10001888`, `ARD Agent @ 0x0000584c`):

| Offset (in body) | Size | Type | Field |
|---|---|---|---|
| `+0..+1` | 2 | `Int16` BE | `status` (`0x0000` = OK) |
| `+2..+5` | 4 | `UInt32` BE | Matched `authHash` (echoes winning candidate hash from `0x7D00` so Admin knows which password matched) |
| `+6..+7` | 2 | `UInt16` BE | Client AppleTalk Network (0 on OS X IP-only) |
| `+8` | 1 | `UInt8` | Client AppleTalk Node (0 on OS X IP-only) |
| `+9` | 1 | `UInt8` | Client DDP Socket (`0x27` = 39) |
| `+10..+13` | 4 | `UInt32` BE | Client IPv4 Address |
| `+14..+19` | 6 | bytes | Client Ethernet MAC Address |
| `+20..+21` | 2 | `UInt16` BE | Reserved / pad |
| `+22..+53` | 32 | Pascal str | Client AppleTalk Zone Name (empty on OS X / single-zone) |
| `+54..+55` | 2 | `UInt16` BE | **Capability Flags**: bit 0 = AppleTalk/prefs flag, bit 1 = IP capable, bit 2 = Wake-on-LAN/prefs, bit 3 = Power Manager (`PMFeatures & 0x2000`), bit 4 = OS X 10.2+, bits 11..15 = IPv4 subnet mask prefix shift (`FUN_10006464() << 11`) |

---

## 5. Screen Sharing / Observe / Control Protocol

Verified in `Remote Desktop` (`FUN_0001a230`, `FUN_00006b14`, `FUN_0001ae30`, `FUN_00003244`, `FUN_00003bb0`, `FUN_0000b8c8`, `FUN_00004cfc`, `FUN_00062de8`), `ARD Agent` (`Handler_0x23 @ 0x00012550`, `Handler_0x03 @ 0x00020b20`, `FUN_0003d89c @ 0x0003d89c`), and `PROC_501.bin` (`0x1000034c`, `0x10002004`).

### 5.1 Session Negotiation (Opcode `0x23`, `0x21E` = 542 Bytes)
All session control uses fixed 542-byte packets on opcode `0x23` with `subCommand` (`Int16` BE) at payload offset `+0x0E`:
- **`sub = 9` (Query Display & Screen-Share Status):** Admin sends `0x23` (`sub = 9`); Agent replies 542 bytes containing:
  - `+0x0A..+0x0B`: session ID
  - `+0x0E..+0x0F`: current state (`0`=idle, `1`=being observed/controlled, `4`=receiving shared screen)
  - `+0x11`: `isBusy` / screen locked flag
  - `+0x1C..+0x23`: QuickDraw `Rect` (`top, left, bottom, right` `Int16` BE) of main display!
  - `+0x24..+0x25`: color depth (normalized to `16` (`0x10`) for 8/16/32-bit OS X displays)
  - `+0x26..+0x27`: color flag (`gdFlags & 1`)
  - `+0x28..+0x29`: active viewer count (followed at `+0x2A` by up to 50× 10-byte `NetAddress` entries)
- **`sub = 1` (Start Observe / Control):** (`FUN_0001ae30 @ 0x0001ae30`)
  - `+0x0A..+0x0B`: `sessionID` (`0x0032` = 50)
  - `+0x0E..+0x0F`: `0x0001`
  - `+0x10`: mode (`0` = Observe, `1` = Control, `2` = Control + curtain/lock-local)
  - `+0x12..+0x15`: initial cursor global `Point`
  - `+0x16..+0x1A`: flags (`+0x17` = `1` use tile protocol, `+0x18` = fast/Ethernet flag, `+0x19` = show/hide cursor, `+0x1A` = scale/half-res)
  - `+0x1C..+0x23`: requested QuickDraw `Rect` (`top, left, bottom, right`, rounded up to 32-pixel multiples)
  - **Refusal `0x001D`:** The classic client answers `0x1D` while its state byte (`0xD99` in its globals) has bit `0x08`, or bit `0x10` and no admin address at `0x2004` (`Network Assistant Startup` v4.0.3, `PROc 1002 @ 0x1124..0x114e`; the same test guards other subcommands at `0xf2c` and `0x10b4`). Bit `0x10` is set while the client works on a request at application level (`PROc 1001 @ 0x2140..0x2160`, `PROC 1004 @ 0x94..0x3be`), and it restores the pointer (`InitCursor`) next to clearing the bit. Reports are such requests: the client repeats one until the admin acknowledges it (§6.2), with the watch pointer on screen. An admin that logs out without acknowledging the last report is refused for a while afterwards.
- **`sub = 4` (Start Share Admin Screen to Client):** Verified directly in `Remote Desktop` `FUN_00066ec4 @ 0x00066ec4`, `ARD Agent` `Handler_0x23 @ 0x00012550 case 4`, and Classic `Network Assistant Startup` v4.0.3 (`PROC_1002.bin @ 0x00000ff4..0x0000107e`, 68k, 77,417 B):
  - `+0x00..+0x09` (`peerAddress`): **MUST be populated with the Sharer's concrete 10-byte `NetAddress` (not `.empty`) for Classic Mac OS 8/9 compatibility!** While OS X `ARD Agent` (`Handler_0x23 case 4`) falls back to the packet sender `param_2` when `peerAddress.type == 0`, Classic `Network Assistant Startup` v4.0.3 (`PROC_1002.bin @ 0x0000103c`) **unconditionally** copies `+0x00..+0x09` into `sharerAddress` (`0x66(a0)`). Leaving `peerAddress` empty causes Classic `Handler_0x03` (`FUN_00002484 @ 0x000024aa`) to reject all `0x03` frames and drops all `0x05` ARQ replies (`FUN_00002ff2 @ 0x000031c2`). Populating `peerAddress = localNetAddress` satisfies both Classic `PROC_1002.bin` and OS X `ARD Agent`.
  - `+0x0A..+0x0B`: non-zero `sessionID` (random `Int16` in `FUN_00066ec4`), echoed on all subsequent `0x03` & `0x05` packets.
  - `+0x0C..+0x0D`: `clientIndex` (`0` for first/single viewer).
  - `+0x17`: `1` (init bounds flag); `+0x18`: `fastNetwork`; `+0x19`: `compressionFlag` (`iVar6 + 0x8e8`); `+0x1A`: `scaleToFit` (`iVar6 + 0x8e9`).
  - `+0x1C..+0x23`: shared screen QuickDraw `Rect(top, left, bottom, right)`.
  - `+0x24..+0x25`: `colorDepth` (`16` for 32×32 RGB555 tiles / Classic 16-bit RGB555 rects, `8` for Classic CLUT, `32` for OS X direct color); `+0x26..+0x27`: `isColor` (`1`). Note: Classic `PROC_1002.bin` `FUN_0000ccba @ 0x0000ccba` supports `1..8`-bit indexed and `16`-bit RGB555 (`pixelType = 16, cmpCount = 3, cmpSize = 5`).
  - `+0x28..+0x29`: `observerCount` (e.g., `1`).
  - Receiver initializes its offscreen `PixMap`, registers `Handler_0x03`, sets `frameSeq` (`*(iVar6 + 0xB6) = 1` on OS X; `0x9E(a0) = 1` on Classic `PROC_1002.bin @ 0x00001060`) and tile `lastInOrderSeq = 0` (OS X), replies `0x0000` (2 B status `0` = OK) on `0x23`, and then sends a 22-byte **opcode `0x04`** status packet (`ANAARQPacket` layout; `ARD Agent` `FUN_00033ec0(0x10)` / Classic `PROC_1002.bin` `FUN_00002e08 @ 0x00002e08` / `Remote Desktop` `FUN_0007350c`, live-verified on Mac OS 9.2.2 `Network Assistant Startup` v4.0.3): **`status = 0x0010`** = Receiver Ready to accept `0x03` frames (Admin replies `0x0000` echoing `0x0004`), or **`status = 0x0020`** = Receiver setup failed/busy!
  - **Classic `Network Assistant Startup` v4.0.3 `Handler_0x03` constraints (`PROC_1002.bin` `FUN_00002484 @ 0x00002484` & `FUN_000031e0`, live-verified on Mac OS 9.2.2 QEMU):**
    1. `0x0000254a`: `cmpi.l #0xb, D0; bhi 0x2db2` — Classic ANA 4.0 **rejects `0x03` subtypes `> 0x0B`** (so 32×32 tiles `sub=0x0D/0x0E` are OS X ARD 1.x+ only; Classic Share Screen uses `sub=5` + `sub=2/3` scanline rects).
    2. `FUN_000031e0` & `FUN_00009f20`: Classic `sub=2` blitting (`_CopyBits`) is gated on `bVar18` (and `bVar9` in OS X `ARD Agent`), which is ONLY set after processing a **`0x03 sub=5`** depth/CLUT packet (`2` planar chunks for 8-bit; `1` empty-palette chunk for 16-bit/32-bit).
    3. `0x00002848`: Each completed `sub=2` band sets the blit flag only when `endOfFrame != 0` (`+0x1A`), enabling progressive band-by-band painting on Classic displays.
- **`sub = 5` (Abort / Rollback Share Screen):** Used by `Remote Desktop` `FUN_00066ec4` if multi-client setup fails (`Handler_0x23 case 5`: if not busy, falls through to `case 3` stop).
- **`sub = 6` (Remote Stop Share Screen / Observe):** Sent by Sharer → Receiver: OS X `ARD Agent` `Handler_0x23 case 6` compares sender `param_2` against `sharerAddress` and sets `*(iVar6 + 0x6F) = 1`; Classic `PROC_1002.bin @ 0x000012be` compares payload `peerAddress` (`+0x00..+0x09`) against `sharerAddress` (`0x66(a0)`) and sets `0x67(a0) = 1`! Populating `peerAddress = localNetAddress` satisfies both. Also sent by observed Agent → Observers on exit (`INIT_26.bin @ 0x5c28`).
- **`sub = 7` (Observer / Receiver Leave):** Sent by Receiver → Sharer when exiting Share Screen (`INIT_26.bin @ 0x5ca0` when state is `4` or `10`), or by Observer → Agent when leaving (`Handler_0x23 case 7`: marks viewer left and stops when 0 remain).
- **`sub = 3` (Stop Observe / Control):** Admin stops Observe/Control session.
- **`sub = 0x0C` (Request Dirty Rect Refresh)** (`+0x1C..+0x23` = QuickDraw `Rect`)

### 5.2 Framebuffer Stream (Opcode `0x03`) & Selective-Repeat ARQ (Opcode `0x05`)
Every opcode `0x03` datagram begins with a common header (`Handler_0x03 @ 0x00020b20`, `PROC_501.bin @ 0x10002004`):
- `+0x00..+0x01`: `Int16` BE `subType`:
  - `2` / `3`: **Classic Rect/Scanline Update** (34-byte header + raw/2-pixel-RLE scanlines; used by ANA 3.x/4.0 Classic and half-res multi-observe `PROC_501.bin`).
    - `+0x02..+0x03` sessionID, `+0x04..+0x05` chunkIndex, `+0x06..+0x07` MTU flag (`0` = 512 B DDP, `0xFFFF` = 1400 B UDP), `+0x08..+0x0B` `UInt32` frameSeq, `+0x0C..+0x0D` packetIndex, `+0x0E..+0x0F` lastPacketIndex, `+0x10..+0x17` QuickDraw `Rect` (top, left, bottom, right), `+0x18..+0x19` rowBytes, `+0x1A` endOfFrame flag, `+0x1B` depthShift, `+0x1C..+0x1F` cursor `Point` (`0xD8F0` = hidden), `+0x20..+0x21` byteCount, `+0x22..` pixel bytes.
  - `4`: **End-of-Update / Flush** (`0x10` = 16 B).
  - `5`: **CLUT Palette & Bit-Depth Change** (`+0x10..+0x11` depth, `+0x12..+0x13` colorFlag, `+0x14..+0x17` ctSeed, `+0x18..` RGB CLUT entries; 8-bit splits across 2 packets: 512 B + 256 B).
  - `9` / `10`: **Streaming Compressed Update**.
  - `0x0B`: **1-Bit Monochrome Cursor** (`+0x10..+0x13` cursor `Point`, `+0x14` visibility, `+0x15` `1`=new cursor / `2`=hidden, `+0x16..+0x59` 68-byte Classic Mac `Cursor` struct: 32 B data + 32 B mask + 4 B hotSpot).
  - `0x0C`: **Color Cursor (`crsr`)** (`+0x16` height, `+0x17` width, `+0x1A..` RGB555 pixels + mask).
  - **`0x0D` / `0x0E`: Modern 32×32 Adaptive-Palette Tile Stream (ARD 1.0/1.2 & ANA 4.0!)** (`0x1C` = 28 B packet header + sequence of tiles up to 1400 B):
    - `+0x00..+0x01`: `0x000D` / `0x000E`
    - `+0x02..+0x03`: `sessionID`
    - `+0x08..+0x0B`: `UInt32` BE `packetSeq` (strictly monotonic; 32-packet sliding window!)
    - `+0x12..+0x15`: remote cursor `Point` (`v, h`; `h == -10000` (`0xD8F0`) if unchanged/hidden)
    - `+0x1C..`: Concatenated **32×32 tile records** (decoded by `Remote Desktop` `FUN_00003244 @ 0x00003244`).
  - `0x0F`: **ARQ Sync Probe** (forces immediate ACK/NACK on `0x05`).

**Sliding-Window Selective-Repeat ARQ (Opcode `0x05`, `0x16` = 22 bytes; `FUN_0003d89c @ 0x0003d89c`):**
- Receiver buffers up to 32 out-of-order packets (`seq % 32`) and replies on opcode `0x05`:
  - `subType = 0x0010`: **Cumulative ACK** (`+0x0C..+0x0F` = highest contiguous `packetSeq`).
  - `subType = 0x0012`: **Selective NACK** (`+0x04..+0x07` = **32-bit retransmit bitmask** covering `[seq - 31 .. seq]`, MSB = oldest; `+0x0C..+0x0F` = `seq`).

### 5.3 32×32 Adaptive-Palette + 4,000-Slot Tile Cache Format (`FUN_00003244 @ 0x00003244`)
All tiles render into a **16-bit big-endian RGB555** (`0RRRRRGGGGGBBBBB`) framebuffer. Tile coordinates are computed from `tileIndex` (`FUN_00003bb0 @ 0x00003bb0`): `tilesPerRow = width >> 5`, `row = tileIndex / tilesPerRow`, `col = tileIndex % tilesPerRow`, rect = `[row*32 .. min(row*32+32, H)) × [col*32 .. min(col*32+32, W))`.

Each tile record in the packet is structured as:
1. **`word0` (`UInt16` BE):**
   - `tileIndex = word0 & 0x7FFF` (0..2000).
   - **If `word0 & 0x8000 != 0` (Solid Color Shorthand):** Followed immediately by 1× `UInt16` BE RGB555 color (fills entire tile; **not cached**), then `0xFFFF` trailer.
2. **If `word0 & 0x8000 == 0`, read `word1` (`UInt16` BE):**
   - **If `word1 & 0x8000 != 0` (Cache Hit):** `cacheSlot = word1 & 0x7FFF` (0..4000), followed by `UInt16` BE expected `tileIndex` verification word, then `0xFFFF` trailer. Copies 32×32×2 = 2,048 B directly from `tileCache[cacheSlot]`.
   - **If `word1 == 0` (2-Pixel Bit-15 RLE RGB555, Cached):**
     - `UInt16` BE `cacheSlot` (0..4000)
     - Stream of `UInt16` BE words (`FUN_0000b8c8 @ 0x0000b8c8`): if `(w & 0x8000) == 0` emit 1 pixel `w`; if `(w & 0x8000) != 0` emit **2 identical pixels** `(w & 0x7FFF)`!
     - Stores decoded tile into `tileCache[cacheSlot]`.
   - **If `word1 == 1` (Solid Color, Not Cached):** 1× `UInt16` BE RGB555 color.
   - **If `word1 == 2` (1-bpp Palettized, Cached):** `UInt16 cacheSlot` + 2× `UInt16` RGB555 palette + `H` rows × 4 bytes (MSB-first 1-bit indices).
   - **If `word1` in `3..4` (2-bpp Palettized, Cached):** `UInt16 cacheSlot` + `word1`× `UInt16` RGB555 palette + `H` rows × 8 bytes (MSB-first 2-bit indices).
   - **If `word1` in `5..16` (4-bpp Palettized, Cached):** `UInt16 cacheSlot` + `word1`× `UInt16` RGB555 palette + `H` rows × 16 bytes (MSB-first 4-bit indices).
   - **If `word1` in `17..256` (7-bit Index + Repeat-2x RLE Palettized, Cached):** `UInt16 cacheSlot` + `word1`× `UInt16` RGB555 palette + byte stream where each byte `b` emits `palette[b & 0x7F]` **once** if `(b & 0x80) == 0`, or **twice** if `(b & 0x80) != 0`!
3. **Mandatory Trailer:** Every tile record MUST end with **`0xFFFF`** (`Int16 = -1`; otherwise Admin logs `"missing trailer"`).

### 5.4 Mouse & Keyboard Input Events (Opcode `0x20`)
Verified in `Remote Desktop` (`FUN_00062de8 @ 0x00062de8`, `FUN_00004cfc @ 0x00004cfc`) and `ARD Agent` (`FUN_0000584c @ 0x0000584c`, `FUN_0001b568 @ 0x0001b568`).

- **Classic ANA 4.0 / Mac OS 9 Clients:** Sent **cleartext**, **`0x28` (40 bytes)**.
- **ARD 1.2 OS X Clients (when `DHEX` negotiated):** Zero-padded to **`0x30` (48 bytes)** and encrypted in **3× 16-byte AES-128-ECB blocks** using the session key schedule from `0x7D00`!

| Offset | Size | Type | Field | Description |
|---|---|---|---|---|
| `+0..+1` | 2 | bytes | `reserved` | Unused / 0 |
| `+2..+3` | 2 | `UInt16` BE | `what` | Classic Mac `EventRecord.what`: `0`=null/mouseMove, `1`=mouseDown, `2`=mouseUp, `3`=keyDown, `4`=keyUp, `5`=autoKey |
| `+4..+7` | 4 | `UInt32` BE | `message` | For `what` in `3..5`: `(0x02 << 16) \| (adbVirtualKeyCode << 8) \| macRomanChar` |
| `+8..+11` | 4 | `Point` | `where` | `Int16` BE `v` (Y) at `+8..+9`, `Int16` BE `h` (X) at `+10..+11` (note QuickDraw `v, h` order!) |
| `+12..+15` | 4 | `UInt32` BE | `keyboardType` | Carbon `kEventParamKeyboardType` (`'kbdt'`) |
| `+16..+17` | 2 | `UInt16` BE | `modifiers` | `0x0080` (`btnState`) when mouse button is UP; `0x0000` when mouse button is DOWN |
| `+18..+33` | 16 | `KeyMap` | `keyMap` | Live 128-bit Classic Mac `GetKeys()` bitmap (carries Shift, Command, Option, Control, Caps Lock, and all held keys) |
| `+34..+37` | 4 | `UInt32` BE | `sequence` | Strictly increasing per-session event sequence counter (starts at 1) |
| `+38..+39` | 2 | `UInt16` BE | `cursorMode` | Control window cursor state (`1`=controlling, `2`=outside) |
| `+40..+47` | 8 | bytes | `aesPad` | Zero padding — **present ONLY in 48-byte AES-128-ECB encrypted mode** |

---

## 6. Administration Commands & Status / Discovery Beacons

### 6.1 Workstation Discovery & Status Beacons
1. **IP-Range / Subnet Discovery Poll (`0x15` → `0x06`, Unauthenticated):**
   - Admin sends `0x15` with 1-byte payload (`1` = backoff poll, `2` = immediate poll) to unicast/broadcast UDP 3283.
   - Agent (`Handler_0x15 @ 0x0003a0f4` + `FUN_0000e7a8 @ 0x0000e7a8`) replies on opcode **`0x06`** (`0x2A` = 42 bytes): `[0..1] = 0x0001`, `[2..5]` IPv4 addr, `[6..9]` IPv4 subnet mask, `[10..41]` 32-byte Pascal computer name.
2. **Workstation Status Poll (`0x14` → `0x01`, Unauthenticated):**
   - Admin sends `0x14` with 1-byte poll level (`1..3`).
   - Agent (`Handler_0x14 @ 0x00009f88` + `FUN_000072fc @ 0x000072fc`) replies on opcode **`0x01`** (**`0xE2` = 226 bytes**):
     - `+0x00..+0x01`: `0x002E` (46, struct version)
     - `+0x22..+0x23`: `0x0001`
     - `+0x24..+0x25`: Activity code (`1`=Idle, `2`=App active, `6`=Observed/Controlled, `8`=Receiving shared screen, `10`=Finder, `0x0D`=Screen locked, `0x0E`=Empty Trash, `0x0F`=Report, `0x10`=Delete, `0x11`=Copy, `0x12`=Chat, `0x15`=Scheduled, `0x16`/`0x17`=Installing, `0x19`=Verify disk)
     - `+0x28..+0x47`: 32 B Pascal frontmost app display name; `+0x48..+0x4B`: Creator 4CC
     - `+0x4C`: `attentionRequested` (0/1); `+0x4D`: `isBusy` (0/1); `+0x4E..+0x4F`: `lastError` (`0x0012` if unauthenticated)
     - `+0x50..+0x59`: 10 B active peer `NetAddress`
     - `+0x5A..+0x79`: 32 B Pascal current username
     - `+0x7A..+0x99`: 32 B Pascal computer name
     - `+0x9A..+0xB9`: 32 B Pascal AppleTalk zone name
     - `+0xBA..+0xBD`: `UInt32` BE `naprivs` bitmask
     - `+0xBF`: Status flags (bit 1 = other admin active, bit 3 = screen sharing active, bit 5 = `0x20`)
     - `+0xC4..+0xCD`: 10 B admin `NetAddress`
     - `+0xCE..+0xD1`: `UInt32` BE idle time (ticks since last user input)
     - `+0xD2..+0xD5`: `UInt32` BE client `vers 1` version
     - `+0xD6..+0xDB`: 6-byte Ethernet MAC address
     - `+0xDC..+0xDF`: `UInt32` BE OS version (`Gestalt('sysv')`)

### 6.2 Core Administration Commands
- **Inventory / Reports (`0x16` System Info, `0x18` SW Version, `0x1A` File Search, `0x37` SW Diff, `0x39` Disk Usage, `0x1C` Custom):** Requires `naprivs & 0x80000010` (`Handler_0x16 @ 0x0002d584`).
  - **Live capture:** the real `Network Assistant` 4.0 admin on Mac OS 9.0.4 against client 3.6.1 on Mac OS 8.1 (Quadra 650, SheepShaver and Basilisk II on one Ethernet bridge). Multi-byte fields are big-endian.
  - **`0x16` System Information:** the request body is a `UInt32` option mask (`0`, or `0x0F` with every option chosen). The client answers status `0` on `0x0000`, then sends the report as its own **`0x17`** datagram of `380` B, and repeats it until the admin acknowledges it on `0x0000` with the 3 bytes `[0x0017][0x00]`.

    | Offset | Type | Field |
    |-------:|------|-------|
    | `+0x04` | `UInt32` | System version (`Gestalt('sysv')`) |
    | `+0x08` | `UInt32` | Installed memory in bytes |
    | `+0x10` | `UInt32` | Memory used by the system in bytes |
    | `+0x14` / `+0x18` | `UInt32` | Startup disk free / total, in KB |
    | `+0x1C` | `UInt16` | Processor (`Gestalt('proc')`; `5` = 68040) |
    | `+0x1E` / `+0x20` / `+0x22` | `UInt16` | Main screen height / width / depth |
    | `+0x2E` | `NumVersion` | AppleTalk version (`0x3C308000` = 60.3) |
    | `+0xA6` / `+0xAA` | `NumVersion` | Open Transport / TCP/IP versions |
    | `+0xAF` | 6 B | Ethernet address |

    There is no model name and no uptime in it; the admin's own report says `Not Supported` for the hardware vendor.
  - **`0x39` Hard Disk:** the request body is `0xFFFFFFFF`. The reply is a **`0x3A`** datagram, acknowledged the same way: `UInt32` `1`, `UInt16` count, then `80` B per volume with a `Str27` name at `+0x00`, total KB at `+0x20` and free KB at `+0x24`. Clients 3.6.1 and 4.0.3 answer it on Mac OS 8.1, although the 4.0 admin only offers it for Mac OS 9.0 and later.
- **Send Message (`0x1E`):** Requires `naprivs & 0x80000001` (`Handler_0x1e @ 0x0003b8e8`); fails with `0x18` if screen sharing or `0x1E` if screen locked. Messages sent while one is on screen are accepted and shown one after another. The body is always `320` B: `Str31` admin user name at `+0x00` (empty unless Macintosh Manager set one), `Str31` admin computer name at `+0x20`, `Str255` text at `+0x40`. There is no title field: the client's window is always "Important message for you…" with "From: Administrator (workstation “*computer*”)" above the text (live capture as above).
- **Open Application (`0x42`):** Byte `+53` chooses how classic clients look for the application (3.6.1 and 4.0.3 on Mac OS 8.1, live). Set: by the creator at `+0x00`, and the name at `+0x14` is ignored, so creator `0` with any name opens an arbitrary application. Clear: by name, with creator `0` for any; status `4` means that nothing has the name. The file type at `+0x04` must be `'APPL'`; with `0` the client does not answer. A request with the same transaction ID (`+0x56`) as the one before it, even from an earlier login, gets the earlier status again and opens nothing.
- **Real-Time Two-Way Text Chat (`0x0035` Admin→Client / `0x0036` Client→Admin):** Requires `naprivs & 0x80000001` (`ARD Agent` `Handler_0x35 @ 0x0003b56c`, `FUN_0000ec88 @ 0x0000ec88`; `Remote Desktop` `FUN_000639e0 @ 0x000639e0`; Classic Mac OS 9 `Network Assistant Startup` v4.0.3 `DLOG`/`DITL 15160` (`0x3B38` `"Text Chat With Administrator"`), `PROC_1003.bin @ 0x35c4`; live-verified via DDP socket `0x27` against Mac OS 9.2.2):
  - **`sub = 1` (Open Chat, `0x0035` Admin→Client, `258` B = `0x102`, RPC reply):** `+0x00`: `0x01`, `+0x01`: `0x00` pad, `+0x02..+0x21`: MacRoman Pascal `Str31` admin owner/user name (normally empty `0x00` when Macintosh Manager is inactive; Classic Mac OS 9 displays non-empty `+0x02` in `DITL 15160` Item 5 on open), `+0x22..+0x41`: MacRoman Pascal `Str31` admin computer name (rendered as `Responses from “^0”:` in `DITL 15160` Item 7), `+0x42..+0x101`: zero padding. `Handler_0x35` replies on `0x0000` with 2-byte `Int16` BE `ANAStatusCode` (`0x0000` OK, `0x13` no privileges, `0x18` screen sharing mode 4 active, `0x1E` screen locked, `0x20` another admin already chatting). `Handler_0x35` uses a 1-slot mailbox (`*(int *)(...1f38 + 2)`): it replies `0x0000` from the network interrupt handler immediately, then takes ~60–150 ms for the foreground UI thread to open `DLOG 15160`, emit an unsolicited `0x01` beacon with `activity = 0x12`, and clear the mailbox — sending `sub=3` before the mailbox clears is silently dropped.
  - **`sub = 2` (Close Chat, `0x0035` / `0x0036`, `2` B `[0x02, 0x00]`, RPC reply on `0x0035`):** `Handler_0x35` replies `0x0000` OK and wakes the UI thread to dispose `DLOG 15160` and restore the previous frontmost process. Must be transmitted and acknowledged **before** `0x7D02` logout (otherwise the agent rejects `0x0035 sub=2` with `-6409` unauthenticated and leaves the dialog open until its 30 s watchdog fires).
  - **`sub = 3` (Live Text Line / Next Line Commit / Backspace Clear, `0x0035` / `0x0036`, one-way):** `+0x00`: `0x03`, `+0x01`: pad byte (`0x00` from Admin; uninitialized stack byte e.g. `0x50` from Classic Mac), `+0x02`: `UInt8 len` (`0...255`), `+0x03..+(3+len-1)`: MacRoman text bytes. Admin (`FUN_000639e0`) sends `len + 4` bytes (trailing `0x00`); Classic Mac / `ARD Agent` (`FUN_0000ec88`) sends `len + 3` bytes during live typing polling and `3` or `4` bytes when empty: `len == 0` with `byte[3] != 0xFF` (or 3-byte `[0x03, pad, 0x00]` from Classic Mac OS 9) signals **Next Line / Return** (commit current live line to transcript and clear live field), whereas `len == 0` with `byte[3] == 0xFF` (`[0x03, 0x00, 0x00, 0xFF]`) signals **Backspace-to-empty** (clear live field without committing).
  - **`sub = 4` (Keepalive, `0x0035` / `0x0036`, `2` B `[0x04, pad]`, one-way):** Sent every `300` ticks (`5` s at `60` Hz) of inactivity. Both peers enforce a `0x708` = `1800`-tick (`30` s) peer-inactivity watchdog (displaying Alert `15165` / `0x3B3D` on timeout).
- **Lock / Curtain Screen (`0x1F`):** Requires `naprivs & 0x80000002` (`ARD Agent` `Handler_0x1f @ 0x00014fd4`; Classic `Network Assistant Startup` v4.0.3 `INIT 26` `Handler_0x1f @ 0x23ac` & display loop `@ 0x14c0..0x1518`). Fixed **578-byte (`0x242`)** payload (fits in 1 DDP packet `<= 582` B): `+0x000` `UInt8` `locked` (`0x00` unlock / `0x01` lock), `+0x001` `UInt8` alignment pad (`0x00`), `+0x002..+0x101` Pascal `Str255` main/suffix curtain text (appended after `+0x102`), `+0x102..+0x201` Pascal `Str255` prefix curtain text (copied first), `+0x202..+0x241` Pascal `Str63` optional `PICT` filename in `Preferences`. Omitting the `+0x001` alignment pad shifts the string left by 1 byte so the first ASCII character is parsed as the `Str255` length byte at `+0x002`, dropping the leading character and reading stale buffer bytes past the end.
- **Power Control (`0x3D`):** Requires `naprivs & 0x80000080` (`Handler_0x3d @ 0x0002e2cc`, `FUN_0000e904 @ 0x0000e904`); `Int16` BE action at payload offset `+2`: `1`=Restart, `2`=Shut Down, `3`=Force Restart, `4`=Force Shut Down, `5`=Wake Up, `6`=Sleep. Replies `0x0000` twice via `0x0000` before executing AppleEvent `'rest'`/`'shut'` or `/sbin/shutdown`.
- **File Copy / Push / Package Install (`0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`, `0x29`):** Requires `naprivs & 0x80000004` (`Handler_0x29 @ 0x000347a4`, `Handler_0x28 @ 0x0003821c`, `Handler_0x0f @ 0x0002ca24`, `FUN_0002be58 @ 0x0002be58`, `FUN_0001a518 @ 0x0001a518`, `FUN_000150e0 @ 0x000150e0`, Classic `PROC_1002.bin`).
  - **Dual-Fork Polarity (verified in `ARD Agent` `FUN_0001a518` `_PBHOpenDFAsync`/`_PBHOpenRFAsync`, `FUN_000150e0`, `FUN_0002be58`):** **`forkType == 1` (`0x0001`) = DATA FORK** (length in `0x0F sub=4` at `+0x4A..+0x4D` = `ioFlLgLen`), **`forkType == 2` (`0x0002`) = RESOURCE FORK** (length in `0x0F sub=4` at `+0x46..+0x49` = `ioFlRLgLen`). (Earlier draft note had these swapped.)
  - **`0x28` Start Transfer:** Classic ANA 4.0 size **`0x23E` = 574 B** (fits inside DDP 582 B MTU; `PROC_1002.bin` line 2098); ARD 1.2 OS X extended size `0x44A` = 1098 B (`Handler_0x28` auto-converts `< 0x44A`). Key offsets: `+0x00`=`0x003C`, `+0x02`=`sessionID`, `+0x04`=`clientIndex`, `+0x0C`=`windowID(0)`, `+0x10/+0x12`=`windowMaxPktIdx(23)`, `+0x14`=`targetCount(>=1)`, `+0x16`=`Double BE logicalBytes`, `+0x1E`=`Double BE physicalBytes`, `+0x26`=`itemCount`, `+0x2A`=`forkCount`, `+0x32`=`allocBlockSize`, `+0x36`=`destFolderType` (13 official `MENU 2900` values in `Network_Assistant.pef @ 0x91B32`: `0`=sameRelative, `'amnu'`, `'ctrl'`, `'desk'`, `'docs'`, `'extn'`, `'font'`, `'pref'`, `'shdf'`, `'strt'`, `'macs'`, `2`=topOfDisk, or `0`+packed Pascal path), `+0x3A`=`copyAndOpen`, `+0x3B`=`replaceMode`, `+0x3C`=`10B admin NetAddress`, `+0x46`=`relPathLen`, `+0x48..+0x209`=`packed Pascal [volLen,vol,comp1Len,comp1,...]`, `+0x20A..+0x229`=`Str31 topLevelItemName`, `+0x22A`=`sysa(2=PPC)`, `+0x23C`=`transferMode(2=Copy Items)`.
  - **`0x0F sub=4` Item Metadata:** Classic size **`0x70` = 112 B** (`ARD Agent` auto-converts `< 0x286` = 646 B extended); sent in its own single-packet window (`pktIdx=0, maxPktIdx=0`), ACKed via `0x02 sub=0x3D` before fork data windows. Offsets: `+0x00`=`4`, `+0x02`=`sessionID`, `+0x04`=`checksum`, `+0x0C`=`windowID`, `+0x10/+0x12`=`0/0`, `+0x14..+0x33`=`Str31 name`, `+0x34`=`isFile(0=dir,1=file)`, `+0x36..+0x45`=`16B FInfo`, `+0x46..+0x49`=`rsrcForkLen`, `+0x4A..+0x4D`=`dataForkLen`, `+0x4E/+0x52/+0x56`=`crDat/mdDat/bkDat (Mac epoch)`, `+0x5A..+0x69`=`16B FXInfo`, `+0x6A`=`ioFlAttrib`, `+0x6C`=`directoryDepth`.
  - **`0x0F sub=5` Fork Data Block:** 22-byte header (`sub=5`, `sessionID`, `checksum`, `flags=0x0087`/`0x00FF` last block, `blockSeq` 0-based per fork, `windowID`, `pktIdx`, `maxPktIdx`, `forkType=1|2`) + fork payload (`512` B on DDP, `1400` B on UDP). Block checksum (`FUN_00019afc`): big-endian 32-bit word sum with 1-bit rotate-left + trailing bytes, folded `(acc + (Int32(acc) >> 16)) & 0xFFFF` with `+4..+5` zeroed (`0` disables check).
  - **Conflict (`-5`) & Completion (`0x0F sub=2`/`sub=3`, `0x2A`, `0x02`, `0x2B`):** If destination item exists, receiver returns `0x02 sub=0x3E` (`status=0x20`, `errorCode=-5` = `0xFFFB`, or `-10` without `deleteItems` priv) while arming `windowID=1`; sender cancels via `0x0F sub=3` (`20` B) or proceeds with `0x0F sub=4` to move the old item to Trash (`FUN_00038e30`). Window probe uses `0x2A` (`18` B) -> `0x02` selective-repeat ACK/NACK bitmask (`0x10` ACK / `0x12` NACK). Transfer commit sends `0x0F sub=2` (`478` B = `0x1DE`) returning a **1-byte** RPC reply body (`*param_6 = 1`), moving items out of the temp folder and launching the top-level item if `copyAndOpen != 0` (`FUN_00039250`). Progress reports arrive asynchronously on `0x2B`. OS X ARD also supports `/usr/sbin/installer -pkg ... -target /` via `0x29`.
- **Quit Applications / Log Out (`0x41`):** Requires `naprivs & 0x80000020` (`Network_Assistant.pef` `FUN_1003a7d8 @ 0x1003a7d8`, `DLOG 4900`, `STR# 1130 [5]`; Classic `Network Assistant Startup` `PROC_1003.bin @ 0x2800..0x2970`; OS X `ARD Agent` `Handler_0x41 @ 0x0002c758`). Sent with a **0-byte payload** (no per-app name or save-mode field exists in the wire protocol). On Classic Mac OS 8/9, brings `'FNDR'` to front and sends `'aevt'/'quit'` to every running `'APPL'`/`'mfdr'`/`'cdev'`/`'APPC'`/`'APPD'` (skipping `'aIPG'`). On Mac OS X ARD 1.x, sends `'aevt'/'rlgo'` to `loginwindow` (Log Out). Status replies (`Int16` BE): `0x0000` OK, `0x0001` error, `0x000E` modal dialog open, `0x0013` no privileges, `0x0014` busy/ANA open, `0x0018` screen sharing active, `0x001E` screen locked.
- **Wake-on-LAN (`0x1388` = 5000):** 106-byte UDP 3283 packet (`Remote Desktop @ 0x000145f4`).
- **Other Admin Commands:** Rename (`0x0C`), Delete (`0x24`/`0x25`), Empty Trash (`0x26`), Audio Announce / Talk (`0x32`/`0x33`), Text Chat (`0x35`/`0x36`), Log Out (`0x41`), Open App/Item (`0x42`), Change Settings (`0x45`), Schedule (`0x2F`), NetBoot BSDP (`0x30`/`0x31`/`0x3B`), Verify Disk (`0x34`).

### 6.3 Audio Announce & Two-Way Voice Talk (`0x32` / `0x33`)
Verified directly from authentic Classic Mac OS **ANA 4.0.3 Client** (`Network Assistant Startup.bin`, resource **`PROc 1001`**, 68k code resource, 28,686 B, SHA-256 `dd6781b2598d4f84c5f4fab92a56bdba2b83cac803eebf8a984d383f4f9e3216`) and **ANA 4.0.1 Admin** (`Network_Assistant.pef`, SHA-256 `a34f32bc46250c44ccf40fe1eb20e7e1a104a6784f7f4f10255632be7556a3bd`):
- **`PROc 1001` key functions:**
  - `FUN_00006d96 @ 0x6d96` (`'SOUN'` state struct `0x15E6` B): registers handler `0x0032` (`flags = 1`, authenticated) and handler `0x0033` (`flags = 2`, fast-path).
  - `FUN_00004936 @ 0x4936`: Opcode `0x32` Audio Control handler (enforces exact `0x0204` = 516 B payload length at `0x4956` and `naprivs & 0x80000001` at `0x4a66`).
  - `FUN_000045dc @ 0x45dc`: Audio state machine (`case 1` receive-only Announce, `case 2` full-duplex Talk + plays `'snd ' 1000` `"phone sound"`, `case 3` send-only Announce, `case 4` stop, `case 6` error/timeout abort; `0x708` = 1,800 ticks = **30-second** receive inactivity timeout at `0x48e0`).
  - `FUN_00004f42 @ 0x4f42`: Opens Classic Sound Manager channel (`SndNewChannel` `0xA807`, `initMono | initNoInterp = 0x84` plus `initMACE3 = 0x300` or `initMACE6 = 0x400`), unmutes `'sdev'`/`'smut'` if muted, configures `SoundHeader` (`stdSH = 0x00`) or `CmpSoundHeader` (`cmpSH = 0xFE`).
  - `FUN_00004bf2 @ 0x4bf2`: Opcode `0x33` Audio Data receive handler (filters sender `NetAddress` against primary `+0x10` or secondary `+0x1A` via `FUN_0000614e`, queues `bufferCmd = 0x0051` + `callBackCmd = 0x000D` across an 8-slot SoundHeader ring).
  - `FUN_0000543c @ 0x543c`, `FUN_0000587c @ 0x587c`, `FUN_00005cee @ 0x5cee`: Sound Input Manager (`SPBRecord` `0x03200014`) double-buffered capture, 16→8-bit unsigned conversion (`hiByte ^ 0x80`), Fixed-point resampling to `22050 Hz` (`0x56220000`) when not already `22050` / `22254.545 Hz`, optional `Comp3to1` (`0x00040010`) or `Comp6to1` (`0x000C0010`), and chunked transmission on opcode `0x0033` in packets of **`<= 512` bytes (`0x0200`)**.
- **ANA 4.0.1 Admin (`Network_Assistant.pef`):**
  - `FUN_1000850c @ 0x1000850c`: populates `+0x02` sample rate (`0x56EE8BA3` = `22,254.545 Hz` `rate22khz`), `+0x06` sample size (`8`), `+0x08` compressionID (`0`/`3`/`4`), and `+0x0A` 4CC (`'NONE'`/`'MAC3'`/`'MAC6'`) based on link speed tier (Fast Ethernet Talk uses `0`/`'NONE'`; Fast/Medium Announce uses `3`/`'MAC3'`; Slow links use `4`/`'MAC6'`).
  - `FUN_100082bc @ 0x100082bc`: sends `0x32` with `command = 4` (Stop), payload length `0x204` (516 B).

#### Opcode `0x0032` Audio Control Payload (`0x0204` = 516 Bytes, Mandatory Exact Length)

| Offset | Size | Type | Field | Description |
|---|---|---|---|---|
| `+0x00..+0x01` | 2 | `UInt16` BE | `command` | `1` = Start Receive (Announce to Client), `2` = Start Two-Way Talk, `3` = Start Send (Announce sender), `4` = Stop Audio, `8` = Query Status |
| `+0x02..+0x05` | 4 | `UInt32` BE | `sampleRate` | Unsigned Fixed 16.16 Hz (`0x56220000` = 22,050 Hz, `0x56EE8BA3` = 22,254.545 Hz, `0x2B110000` = 11,025 Hz) |
| `+0x06..+0x07` | 2 | `UInt16` BE | `sampleSize` | Bits per uncompressed sample (`8`) |
| `+0x08..+0x09` | 2 | `UInt16` BE | `compressionID` | `0` = Uncompressed 8-bit unsigned mono PCM, `3` = MACE 3:1, `4` = MACE 6:1 |
| `+0x0A..+0x0D` | 4 | 4CC | `compressionType` | `'NONE'` (`0x4E4F4E45`), `'MAC3'` (`0x4D414333`), or `'MAC6'` (`0x4D414336`) |
| `+0x0E..+0x0F` | 2 | `UInt16` BE | `addressCount` | Count of valid 10-byte `NetAddress` entries (`0..50`) |
| `+0x10..+0x203` | 500 | `50 × 10 B` | `addresses` | Up to 50 × 10-byte `NetAddress` entries. For `cmd=1` (Announce) and `cmd=2` (Talk), `addresses[0]` (and optional `addresses[1]` for `cmd=1`) **MUST** carry the Admin's actual source `NetAddress` (AppleTalk `net.node.socket` or routed IPv4 address), because `FUN_00004bf2` drops any `0x33` datagram whose source address fails `FUN_0000614e` equality! |

- **Synchronous `0x0000` Replies to `0x0032`:**
  - `command == 8` (Query): echoes `0x0032` + full 516-byte struct with active mode at `+0x00..+0x01`, peer count at `+0x0E..+0x0F`, and active peer `NetAddress`es at `+0x10..`.
  - `command == 1..4`: echoes `0x0032` + 2-byte `Int16` BE status (`0` = OK, `1` = Command failed, `2` = Out of memory, `7` = Sound hardware in use, `0x13` = Not authorized, `0x15` = Talk not supported / no full-duplex mic or PowerBook Duo).
- **Talk Capability Check (`cmd = 2`, `FUN_00004936 @ 0x4ae0..0x4b5c`):**
  - Requires `Gestalt('snd ') & 0x40` (`gestaltPlayAndRecord`), `Gestalt('mach') != 0x7C` (PowerBook Duo), and initialized Sound Input device (`A2 + 0x38 != 0`); otherwise returns `0x0015` (`Talk not supported`).

#### Opcode `0x0033` Audio Data Datagram (`<= 0x0200` = 512 Bytes Raw Payload)
- **No sub-header or sequence prefix:** Immediately after the 4-byte NetCommander header (`[0x00, 0x33, lenHi, lenLo]`), bytes `+4..` contain raw audio samples/frames directly:
  - **`compressionID == 0` (`'NONE'`):** Uncompressed 8-bit unsigned mono PCM (`0x80` = silence); 512 B ≈ 23.2 ms @ 22,050 Hz.
  - **`compressionID == 3` (`'MAC3'`):** MACE 3:1 mono frames (`2` bytes per 6 samples; `numFrames = payloadLength / 2`; the first 3-bit code of each byte is in its lowest bits, the opposite of MACE 6:1); 512 B = 256 frames = 1,536 samples ≈ 69.7 ms @ 22,050 Hz.
  - **`compressionID == 4` (`'MAC6'`):** MACE 6:1 mono frames (`1` byte per 6 samples; `numFrames = payloadLength`); 512 B = 512 frames = 3,072 samples ≈ 139.3 ms @ 22,050 Hz.

---

## 7. Byte-Accurate Diff Table vs AfterTalk Draft PR #127

Compared against `Sources/AppleNetworkAssistant/` (`ANAWire.swift`, `ANAClient.swift`, `ANAFramebuffer.swift`) and the test agent in `Tests/TestSupport/ANAMockClientAgent.swift`.

| Protocol Area | Authentic ANA 3.6–4.0 / ARD 1.0–1.2 | Draft PR #127 Implementation (File & Lines) | Verdict |
|---|---|---|---|
| **NBP Entity Type** | **`"MLS 2.0"`** (`STR# 160` #1 / `STR# 1020` #1; zone `"*"`) | `"Network Assistant"` + aliases `["NetAssistant", "Apple Network Assistant", "Network Assistant Client", "ANA"]` (`ANAWire.swift:41-51`) | **MISMATCH — FIX REQUIRED** |
| **AppleTalk Transport** | **Raw DDP** (`OTOpenEndpoint("ddp")`), **static socket `0x27` (39)**, **DDP protocol type `0xAF` (175)** | **ADSP** (DDP type 7) stream on dynamic socket `212` (`ANAWire.swift:59`; `ANAClient.swift:157-205`; `ANAMockClientAgent.swift:593-602`) | **MISMATCH — FIX REQUIRED** |
| **TCP/IP Transport** | **UDP port `3283` (`0x0CD3`)** (`UDP 128`, max 1450 B payload); NO TCP | Declares `ianaNetAssistantPort = 3283` constant only (`ANAWire.swift:55`); **no UDP/IP transport implemented** | **MISSING** |
| **Wire Frame Header** | **4-byte BE header**: `[0..1] UInt16 handlerID`, `[2..3] UInt16 payloadLength`; replies use `handlerID = 0x0000` + echoed opcode | **16-byte BE header**: magic `"ANA1"` (`0x414E4131`), version `0x0100`, command `UInt16`, `requestID UInt32`, `payloadLength UInt32` (`ANAWire.swift:63-70, 283-305, 1141-1180`) | **MISMATCH — FIX REQUIRED** |
| **Auth Handshake Opcodes** | Client-driven `0x7D01` (challenge req) → `0x7D00` (login) / `0x7D02` (logout), replying on `0x0000` | Server-push `serverHello` (`0x0001`) → `authRequest` (`0x0002`) → `authResult` (`0x0003`) (`ANAWire.swift:201-208, 347-417`; `ANAClient.swift:209-269`) | **MISMATCH — FIX REQUIRED** |
| **Auth Crypto (Classic ANA 3.x/4.0 & Classic ARD)** | 32-bit `challenge = Hash32(GetDateTime ^ TickCount)`; 4× `Hash32(challenge ^ pwHash)` (custom `Hash32`, seed `0x797531E5`) + `"Mike"` trailer (68 B for v100, 64 B for v1) | **HMAC-SHA256**(`key: UTF8(password)`, `msg: "ANA1-AUTH" \|\| 16B_nonce`) (`ANAWire.swift:82-88, 933-1061`) | **MISMATCH — FIX REQUIRED** |
| **Auth Crypto (ARD 1.0/1.2 OS X)** | ARD 1.2: `0x012D` `"DHEX"` 512-bit DH (`g=23`, hardcoded `P`) + `MD5(64B S)` + **AES-128-ECB**; ARD 1.0: `0x006E` `crypt()` + SHA-1 | None (no DH, no AES-128, no `crypt()`+SHA-1, no session encryption) (`ANAWire.swift:933-1061`) | **MISSING** |
| **Status / Discovery Beacons** | Unauthenticated `0x14` → `0x01` (226 B workstation status: activity, frontmost app, user, computer, zone, idle, MAC, OS vers) & `0x15` → `0x06` (42 B subnet discovery) | None (discovery is NBP-only; no status beacon) (`ANAClient.swift:71-152`) | **MISSING** |
| **Screen Share Negotiation** | Opcode `0x23` (542 B): `sub=9` display query, `sub=1` start observe/control, `sub=3/6/7` stop, `sub=4` share, `sub=0x0C` dirty rect | `startObserve` (`0x0201`, 4 B), `stopObserve` (`0x0202`), `requestFullFrame` (`0x0203`) (`ANAWire.swift:225-231, 646-672`; `ANAClient.swift:525-563`) | **MISMATCH — FIX REQUIRED** |
| **Framebuffer Framing & ARQ** | Opcode `0x03` (`sub=2/3` Classic rect, `sub=5` dynamic CLUT, `sub=0x0B/0x0C` cursor, `sub=0x0D/0x0E` 32×32 tiles) + **Opcode `0x05` 32-pkt selective-repeat ARQ (`0x10` ACK / `0x12` NACK bitmask)** | `frameUpdate` (`0x0204`) 12 B frame header + 14 B per-tile header over ADSP (no ARQ, no CLUT transfer, no cursor packets) (`ANAWire.swift:676-739, 1423-1508`) | **MISMATCH — FIX REQUIRED** |
| **Tile Compression & Pixel Formats** | **32×32 RGB555 tiles**: solid (`0x8000`), **4,000-slot tile cache**, 1/2/4-bpp & 7-bit+repeat-2x adaptive per-tile RGB555 palettes, bit-15 2-pixel RLE RGB555, `0xFFFF` trailer; plus Classic 1/2/4/8-bit + dynamic CLUT | Full-width 64px strips with **PackBits** across entire tile; 1/8/16/32-bit with hardcoded 8-bit Mac CLUT (`ANAWire.swift:583-624, 1066-1166`; `ANAFramebuffer.swift:37-143, 229-334`) | **MISMATCH — FIX REQUIRED** |
| **Mouse & Keyboard Input** | Single opcode **`0x20`**: **40 B cleartext** (Classic) or **48 B AES-128-ECB** (ARD 1.2 OS X) with Mac `EventRecord.what`, `message`, QuickDraw `Point (v,h)`, `keyboardType`, `btnState`, **16 B `KeyMap`**, `UInt32` seq | Split `mouseEvent` (`0x0301`, 8 B, `x,y` order) and `keyEvent` (`0x0302`, 6 B) cleartext (`ANAWire.swift:745-928, 1591-1640`) | **MISMATCH — FIX REQUIRED** |
| **Admin: Inventory / Reports** | Opcodes `0x16` (SysInfo), `0x18` (SW Vers), `0x1A` (Search), `0x37` (SW Diff), `0x39` (Disk), `0x1C` | `getInventory` (`0x0101`) → `inventoryReply` (`0x0102`) (`ANAWire.swift:423-501, 1256-1325`) | **MISMATCH — FIX REQUIRED** |
| **Admin: Send Message** | Opcode **`0x1E`** (`naprivs` bit 0) | `sendMessage` (`0x0103`: `title` + `body`) (`ANAWire.swift:504-514, 1328-1340`) | **MISMATCH — FIX REQUIRED** |
| **Admin: Lock / Curtain Screen** | Opcode **`0x1F`** (`naprivs` bit 1; byte `0 != 0` lock, `0` unlock) | `setScreenLock` (`0x0104`: `locked`, `reserved`, `curtainMessage`) (`ANAWire.swift:517-527, 1343-1357`) | **MISMATCH — FIX REQUIRED** |
| **Admin: Power Actions** | Opcode **`0x3D`** (`naprivs` bit 7; offset `+2` `Int16` BE: `1`=Restart, `2`=ShutDown, `3`=ForceRestart, `4`=ForceShutDown, `5`=Wake, `6`=Sleep) + **`0x1388`** Wake-on-LAN | `powerAction` (`0x0107`: `[action UInt8, 0]`, `1`=restart, `2`=shutDown, `3`=sleep) (`ANAWire.swift:542-558, 1374-1384`) | **MISMATCH — FIX REQUIRED** |
| **Admin: App Control** | Opcode **`0x42`** (Open App/Item), **`0x41`** (Log Out / Quit) | `launchApplication` (`0x0105`), `quitApplication` (`0x0106`) (`ANAWire.swift:531-539`) | **MISMATCH — FIX REQUIRED** |
| **Admin: File Copy / Push / Install** | Opcodes **`0x28` / `0x0F` / `0x2A` / `0x02` / `0x2B` / `0x29`** (`'TRAN'` dual-fork + `.pkg` installer) | Not implemented | **MISSING** |
| **Admin: Text Chat, Empty Trash, Rename, Settings, Ping, NetBoot** | Opcodes `0x35`/`0x36`, `0x26`, `0x0C`, `0x45`, `0x2D`/`0x2E` (+ ICMP `"ANA "`), `0x30`/`0x31`/`0x3B`, `0x3C`, `0x12` | Not implemented | **MISSING** |
| **Status / Error Codes** | `Int16` BE: `0`=OK, `0x13`=no privs, `0x14`=busy, `0x18`=sharing, `0x1D`=disallowed, `0x1E`=locked, `0x20`=in use, `0x21`/`0x22`=no sleep/wake, `-6409`=unauth, `-6410`=locked out, `-6411`=bad version | `ANAStatusCode` `0x0000..0x0007, 0x00FF` (`ANAWire.swift:241-277`) | **MISMATCH — FIX REQUIRED** |
| **ADSP Attention Code `0x0A01`** | Not used (no ADSP transport at all) | Declared unused (`ANAWire.swift:92`) | **MISMATCH — FIX REQUIRED** |

---

## 8. Implementation Recommendations to Unblock Draft PR #127

1. **Replace the Transport Layer (`ANAClient.swift`):**
   - Implement **AppleTalk DDP** on **static socket `0x27` (39)** with **DDP protocol type `0xAF` (175)** and **NBP lookup for type `"MLS 2.0"`** (removing ADSP completely).
   - Implement **UDP port `3283`** (`0x0CD3`) transport sharing the exact same 4-byte NetCommander header (`[handlerID: UInt16 BE, payloadLength: UInt16 BE]`) and RPC reply demuxing on `handlerID == 0x0000`.
2. **Replace Framing & Auth (`ANAWire.swift`):**
   - Implement the 4-byte NetCommander header + `0x7D01` / `0x7D00` / `0x7D02` handshake.
   - Implement **Tier 3/4 (`0x0001`→`100`/`1`, `Hash32` + `"Mike"`)** for Classic Mac OS 7.6–9.2 (ANA 3.6–4.0 and ARD 1.0–1.2 Classic clients) and **Tier 1 (`0x012D` `"DHEX"` 512-bit DH + MD5 + AES-128-ECB)** for Mac OS X ARD 1.2 clients.
3. **Replace Screen Sharing & Input (`ANAFramebuffer.swift`):**
   - Implement `0x23` (`sub=9`, `1`, `3`) negotiation, `0x03` (`sub=0x0D`/`0x0E` 32×32 adaptive-palette + 4,000-slot cache + bit-15 2-pixel RLE + `0xFFFF` trailer, plus `sub=2/3` Classic rect & `sub=5` CLUT), `0x05` 32-packet selective-repeat ARQ (`0x10`/`0x12`), and `0x20` 40 B/48 B input events.
4. **Add Real Status Polling & Admin Opcodes:**
   - Implement `0x14` → `0x01` (226 B status) and `0x15` → `0x06` (42 B subnet discovery), plus authentic opcodes `0x1E` (Message), `0x1F` (Lock Screen), `0x3D` (Power), `0x16` (System Info), `0x26` (Empty Trash), `0x41`/`0x42` (Logout/Open), and `0x28`/`0x0F`/`0x29` (File Copy).
5. **Cross-Verify Live on QEMU Mac OS 9.2:** Install `Network Assistant Startup` (4.0.3) or `Remote Desktop Startup` (1.2) on the local Mac9 QEMU VM (default password `"xyzzy"`), capture live DDP socket `0x27` / UDP `3283` traffic, and verify end-to-end Observe, Control, Lock, Message, Status, and Power commands.
