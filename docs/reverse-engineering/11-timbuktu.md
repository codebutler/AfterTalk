# Workstream 11 (`11-timbuktu`): Farallon / Netopia Timbuktu Pro Authentic Wire Protocol Specification

**Status:** COMPLETE — Byte-accurate clean-room reverse engineering verified directly from authentic Classic Mac OS Timbuktu Pro binaries (`Timbuktu Pro 5.0` modular PowerPC PEF Drop-Ins + `Timbuktu Pro 2.0` / `3.0` 68k+PPC Fat + `Timbuktu Pro 8.8` OS X cross-check) and cross-verified live against System 7.5.5 (68k Quadra 800) in QEMU over rootless L2 EtherTalk.
**Target:** Unblocks AfterTalk Issue #162 (`Sources/TimbuktuProtocol/`, `aft timbuktu`, Chooser → Remote Control, and `AfterTalkMCP`) for pre-Open-Transport / pre-ANA Classic Macs (`System 6.0.5`–`Mac OS 9.2.2`, including 68k Macs too old for Apple Network Assistant `Gestalt('sysv') < 0x0810`).

---

## Executive Summary

Farallon / Netopia **Timbuktu Pro** uses a clean, layered, transport-independent wire protocol shared verbatim across **AppleTalk** (NBP + ATP + ADSP + DDP) and **TCP/IP** (UDP 407/1419 + TCP + UDP):

- **NBP Entity Types (AppleTalk):**
  - Classic Mac Host: **`<ComputerName>:Timbuktu Host@*`** (13 B, `AppleTalk_Transport_DropIn.pef @ 0x1000f159`).
  - Windows Host on AppleTalk: **`<ComputerName>:Timbuktu Host Windows@*`** (21 B, `0x1000f167`).
  - Wildcard lookup: **`=:Timbuktu Host≈@*`** (`0x1000e898`, MacRoman `0xC5` `≈`).
  - Classic Timbuktu 4.x/5.x also registered `<ComputerName>:Timbuktu@*` and encoded 31-byte capability NBP strings (`pef_2_TimbuktuHost.ppc.pef @ 0x10009ef4`).
- **Two-Layer Transport Architecture:**
  1. **Transaction Layer (Discovery Info Query & Auth / Session Setup):**
     - **AppleTalk:** Single-packet **ATP** (`"atp"`, max request `508 B`, max reply `512 B`; Open Transport `"atp"` prepends/strips 4 zero bytes on `OTSndUReply`/`OTRcvUReply` in `AppleTalk_Transport_DropIn.pef @ 0x1000ac24`, `0x1000b15c`).
     - **TCP/IP:** Raw unframed **UDP** on **port `407` (`0x0197`)** and **port `1419` (`0x058b`)** (`pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x100020b0`, max `508 B`).
  2. **Stream Layer (Screen Sharing, FlashNotes / Send File, Exchange, Clipboard):**
     - **AppleTalk:** Raw unframed **ADSP** (`"adsp"` / `"tilisten,adsp"`, `OTSnd` flags `0`, no attention messages; `AppleTalk_Transport_DropIn.pef @ 0x100080f0..0x10008930`).
     - **TCP/IP:** Raw unframed **TCP** (`"tcp"` / `"tilisten,tcp"`, `pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x10007bc0..0x10008a80`) on dynamically assigned or configured service ports (`1417`–`1420` / ephemeral) returned in the Transaction Setup Reply.
  3. **Optional Mouse Datagram Channel (Protocol Version `< 9` only):**
     - Raw 4-byte Mac `Point` (`[v:Int16 BE][h:Int16 BE]`) over **DDP** (AppleTalk) or **UDP** (IP) on ephemeral ports. Protocol version `>= 9` moves mouse motion in-band on the stream (`0x08` Client→Host, `0x83` Host→Client).
- **Two Handshake Models (Both Supported by Timbuktu Host):**
  1. **Modern Two-Step (`0x0023` / `0x0024`, Timbuktu Pro 3.x–8.x):**
     - Transaction `0x0023 / 0x00` (Info Query) → returns 8-byte challenge (`+0x6A`), `authMethod = 3` (DES), host name, and allowed auth kinds.
     - Transaction `0x0023 / 0x07` (Session Setup) → authenticates Guest (`0`), Ask (`1`), Registered User (`2`), or TB2 Old Guest (`4`) via **Double-Pass FIPS 46-3 DES Challenge-Response** (`FUN_1000bf8c`) over Timbuktu's 16-byte polynomial-bit-extraction password hash (`FUN_1000aaa4`), spawns an `HS_TListener`, and returns listening **port/socket (`+0x0A`)**, **32-bit host session token (`+0x0E`)**, and service-specific reply (`+0x18..`, e.g., screen dimensions & color flag).
     - Stream Bind: Client connects via ADSP/TCP to that socket/port and immediately sends a **16-byte binding token**: `[clientCookie:UInt32 BE][hostSessionToken:UInt32 BE][challenge[0..7]]`.
  2. **Legacy One-Step (`0x0020` Info + `0x22` Stream, Timbuktu Pro 1.x–2.x / Classic):**
     - Transaction `0x0020 / 0x00` (Legacy Info Query) → returns 212-byte (`0xD4`) reply with 8-byte challenge, `authMethod = 1`, and listening sockets/ports for services `0..4`.
     - Stream Connect: Client opens ADSP/TCP to the service socket/port, sends a **162-byte (`0xA2`)** connect request starting with magic byte `0x22`, and receives a **26-byte (`0x1A`)** connect reply.
- **Screen Sharing (`QDC` / `QDP` QuickDraw Compression Engine):**
  - Unframed preamble (`0x07` 1-bit B&W or `0x3B <depth>` 2/4/8/16/32 bpp + `0x78` version & `PUP_Cache` geometry) followed by 3-byte framed chunks (`[op:u8][len:u16 BE]`: `0x77` drawing batch, `0x71`/`0x72` split PixMap, `0x73`/`0x74` split Region, `0x75`/`0x76` split Polygon).
  - 4-layer bitmap compression: `PUP_SmallCache`/`PUP_BigCache` LRU slot cache → 64-entry scanline repeat ring buffer → RLE (`0x05`/`0x15`/`0x16`) or 64-unit differential skip/literal/repeat (`0x33`) → adaptive palette reduction & 3-byte wire RGB for 32-bit mode.
  - Multiplexed with high-bit control opcodes `0x80` (Control/Observe mode), `0x81` (Font table), `0x82` (Host capabilities), `0x83` (Host mouse pos), `0xFE` (Windows disconnect).
  - Client → Host Control input opcodes: `0x00` (`EventRecord` + `KeyMap`, 34 B), `0x01` (`EventRecord` mouse click, 18 B), `0x02` (`KeyMap` sync, 18 B), `0x03` (Font intersect), `0x05` (Display capabilities, 10 B), `0x06` (Compact keyboard event, 10 B), `0x07` (Remote Drag), `0x08` (In-band mouse move, 6 B).
- **FlashNotes & Send File (Service ID `2`, `SH_TSendServiceHandler`):**
  - Both FlashNotes and Send File use the same streaming protocol (`0xFF` `StartTransfer`, `0xFE` `EndTransfer`, `0xFD`/`0xFC` Folder, `0xFB`/`0xFA` File with 46 B Mac FileInfo + 8 trailing bytes, `0xF9`/`0xF7` Fork, `0xF8 <len:i16 BE> <data>` Chunk, `0xF6` Abort).
  - Under `protocolVersion >= 4`, the first file at `dirDepth == 0` is the CR-delimited MacRoman FlashNote text file beginning with `"Timbuktu Pro Note\rVersion:2.0 Macintosh\rText:\r..."`.

---

## 1. Exact Binaries Analyzed

All binaries were extracted read-only from archival media into `~/AfterTalkRE/extracted/11-timbuktu/` (never committed to git) and analyzed in sandboxed Ghidra 11.3.2 (`aftertalk-ghidra:11.3.2`) with `SeedPEFTVectors.py` to recover 100% of C++ vtable-only virtual methods.

| Product / Version | Role | Filename / Fragment | Arch / Format | Size | SHA-256 | Key Citations |
|---|---|---|---|---|---|---|
| **Timbuktu Pro 5.0** (1999) | AppleTalk Transport | `AppleTalk_Transport_DropIn.pef` | PPC PEF (`Joy!peff`) | 63,807 B | `580fa8f45514a753b7ec5b63f4db9a4c41a0370adcfa151958f23ab28e318f9b` | NBP types `0x1000f159`/`0x1000f167`, NBP reg `0x10004e28`, ADSP `0x100080f0`, ATP 4B strip `0x1000ac24`/`0x1000b15c`, DDP `0x100043a4` |
| **Timbuktu Pro 5.0** (1999) | TCP/IP Transport | `pef_0_Host.TCPIPOTTransport.ppc.pef` | PPC PEF (`Joy!peff`) | 82,694 B | `7b80bda009c336785b49bf2ed4456020643ea13eae977770eb1f5162bf653204` | UDP 407 (`0x197`) & 1419 (`0x58b`) responder `0x100020b0`, raw unframed UDP tx `0x1000eb7c`/`0x1000f4e4`, raw TCP `0x10007bc0`/`0x10008a20` |
| **Timbuktu Pro 5.0** (1999) | Host Core & Auth | `pef_2_TimbuktuHost.ppc.pef` | PPC PEF (`Joy!peff`) | 154,396 B | `ef4bf652731678b92bc6e1711e19f151a63989b8ef9dc28fe7476ae6fbb3f58d` | Tx dispatch `0x10009a70`, `0x23`/`0x00` `0x1000f45c`, `0x23`/`0x07` `0x1000f840`, `0x20`/`0x00` `0x1000fe94`, `0x22` stream `0x100101c4`, stream bind `0x1000ed5c`, scramble `0x1000a8d8`, hash `0x1000aaa4` + `DAT_10024c54`, 2-pass DES `0x1000bf8c` |
| **Timbuktu Pro 5.0** (1999) | ScreenShare Host | `pef_2_Host.ScreenSharingHost.ppc.pef` | PPC PEF (`Joy!peff`) | 70,439 B | `30c682dc0da7cdbb0018db7bf489e3754758a9491f978c0d4c8280497d521134` | Handshake reply `0x10004b38`, `0x81`/`0x82`/`0x83` `0x10003920`/`0x10003a4c`/`0x10004eb4`, input handlers `0x10002ed8..0x100033a4`, Clipboard svc 4 `0x1000a5d8..0x1000add4` |
| **Timbuktu Pro 5.0** (1999) | QDC Encoder | `pef_0_QDC.ppc.pef` | PPC PEF (`Joy!peff`) | 108,079 B | `bed3e39e03192e18e3dda59bee4d6ff4a44db48dde242a5fffaa10a40a31f9c8` | Preamble `0x100128d8`, chunk framing `0x10001c04`/`0x1000720c`, `CoordCoder` `0x10014b18..0x100150c0`, `PUP_Cache` `0x100151c8..0x100165f0`, RLE `0x1001416c`, opcodes `0x10007988..0x100119b8` |
| **Timbuktu Pro 5.0** (1999) | ScreenShare Client & QDP Decoder | `ScreenShare_Client_DropIn.pef` | PPC PEF (`Joy!peff`) | 366,271 B | `a12fa3571a93850f34192762a3f47e3402050acb48ee2f3654fb9a47325830d2` | `0x05` caps `0x1001cd08`, `0x80..0x83` `0x1001c428`, QDP state machine `0x1002e0a4`, 128-entry `0x77` table `0x1005972c`, RLE/diff `0x10024844..0x10024c18`, `PUP_Small/BigCache` `0x1002f180..0x10030668`, input encoders `0x1001f048..0x1001fd94` |
| **Timbuktu Pro 5.0** (1999) | FlashNotes / Send Host | `pef_0_Host.SendHost.ppc.pef` | PPC PEF (`Joy!peff`) | 47,466 B | `efb558aab57fdb2cd8aee3f590238b967096e52e25e9ce473fbf187af1cadebc` | Service ID `2` `0x10000114`, opcode switch `0x100022b4` + `r2+0x64c`, 46 B FileInfo + 8 B pad `0x100046cc`, `0xF8` chunk `0x10004ce4`, FlashNote header `0x1000afd0..0x1000b045` |
| **Timbuktu Pro 5.0** (1999) | Client App UI Shell | `Timbuktu_Pro.pef` | PPC PEF (`Joy!peff`) | 721,637 B | `e646d8bb52ca84e1524f84d1737fddf6b261129a5968d1a2cad5bf81afd198a9` | Confirmed UI/Drop-In shell (`".Timbuktu Host"` driver IPC, `Plugh_*` user models, zero direct networking imports) |
| **Timbuktu Pro 3.0** (1996) | 68k+PPC Classic Release | `Timbuktu Pro 3.0 Installation Folder.sea` | 68k+PPC Fat | 4,521,129 B | Live-tested on System 7.5.5 QEMU q800 (m68k) | Native 68k host verified live over rootless L2 EtherTalk |

---

## 2. Transports, NBP Discovery, Sockets & Ports

### 2.1 AppleTalk Transport (`AppleTalk_Transport_DropIn.pef`)
- **NBP Entity Registration (`FUN_10004e28 @ 0x10004e28`):**
  - Registers `<ComputerName>:Timbuktu Host@*` (`0x1000f159`, 13 B) bound to the host's dynamically allocated ATP transaction listener socket (`AT_TTransport + 0x7e`).
  - Windows hosts on AppleTalk register `<ComputerName>:Timbuktu Host Windows@*` (`0x1000f167`, 21 B).
  - Lookup uses wildcard `<obj>:Timbuktu Host≈@<zone>` (`0x1000e898`, MacRoman `0xC5`), or explicit `"Timbuktu Host"` / `"Timbuktu"` for Timbuktu 4.x/5.x classic hosts.
  - NBP special characters `':'`, `'@'`, `'\\'` are escaped with `'\\'` (`FUN_1000459c`).
- **ATP Transactions (`FUN_1000a800..0x1000b4c0`):**
  - Single-packet ATP request (`max 508 B`) and single-packet ATP reply (`max 512 B`).
  - `OTSndURequest` sends raw request payload (`flags = 0`, `opt = NULL`).
  - **OT ATP 4-byte Reply Quirk (`FUN_1000ac24`, `FUN_1000b15c`):** Open Transport `"atp"` carries the 4-byte ATP `userBytes` at the beginning of `udata` when `opt == NULL`; `OT_TTransactionResponder::SendReply` prepends 4 zero bytes (`0x00000000`) to `udata`, and `OT_TTransactionRequester::HandleReply` strips the first 4 bytes (`udata.buf + 4`, `len - 4`). On the wire in standard ATP packets (`Inside AppleTalk` Ch. 9), the 4 bytes are the standard 4-byte ATP `userBytes` header field (`0x00000000`), and the Timbuktu payload begins immediately at ATP TReq/TResp data byte 0!
- **ADSP Streams (`FUN_10007688..0x10008af8`):**
  - Pure unframed byte stream over `"adsp"` (`"tilisten,adsp"` for listeners).
  - `OTSnd` always passes `flags = 0` (no `T_MORE`, no EOM). ADSP Attention messages (`T_EXDATA`) are **never** used.
- **DDP Datagrams (`FUN_10004344..0x10004c6c`):**
  - Raw unframed DDP datagrams for legacy protocol `< 9` mouse moves (4-byte `Point`).

### 2.2 TCP/IP Transport (`pef_0_Host.TCPIPOTTransport.ppc.pef`)
- **UDP Transaction Responder (`FUN_100020b0 @ 0x100020b0`):**
  - Listens simultaneously on **UDP port `407` (`0x0197`)** and **UDP port `1419` (`0x058b`)**.
  - **Zero extra transaction header** (`FUN_1000eb7c`, `FUN_1000f4e4`): raw `0x0023` / `0x0020` payload bytes are sent and received directly in the UDP datagram (max `508 B`, 4 retries).
- **TCP Stream (`FUN_10007bc0..0x10008a80`):**
  - Pure unframed TCP byte stream carrying the exact same upper-layer bytes as AppleTalk ADSP.
  - Default configured service ports (`pef_2_TimbuktuHost.ppc.pef @ 0x1000eaa8`): TCP `1417` (Control/Observe), `1418` (Send), `1419` (Exchange), `1420` (Chat/Notify), or ephemeral port returned in the UDP 407 `0x0023 / 0x07` reply (`reply+0x0A`).
- **UDP Datagrams (`FUN_10009cb8..0x1000a624`):**
  - Raw unframed UDP datagrams (max 2048 B receive) for legacy `< 9` mouse moves.

---

## 3. Session Handshake, Transactions & Service IDs (`pef_2_TimbuktuHost.ppc.pef`)

All multi-byte fields are **big-endian**. Strings are MacRoman Pascal strings (`uint8 len` + `len` bytes, zero-padded to fixed slot width).

### 3.1 Service IDs (`FUN_10009ef4`)
| Service ID | NBP Char | Name | Notes |
|---:|:---:|---|---|
| `0` | `'C'` | **Control** | Screen sharing with keyboard & mouse control (shares listener with `1`) |
| `1` | `'O'` | **Observe / Look** | View-only screen sharing |
| `2` | `'S'` | **Send / FlashNotes** | FlashNote messages & one-way Send File |
| `3` | `'X'` | **Exchange** | Bidirectional file transfer |
| `4` | — | **Clipboard** | `CH_TClipboardServiceHandler` (`0xF8..0xFE` scrap push/pull) |
| `5` | `'T'` | **Chat / Text** | Text chat |
| `6` | `'D'` | **Notify / Drag** | Notification |
| `7` | `'I'` | **Intercom / Invite** | Voice / Invite |
| `8` | `'A'` | **Ask / Admin** | Ask permission / admin |

### 3.2 Modern Info Query: `0x0023 / 0x00` (`FUN_1000f45c @ 0x1000f45c`)
- **Request (`8` bytes minimum):**
  - `+0x00` (`u16` BE): `0x0023` (or `0x0024`)
  - `+0x02` (`u8`): `0x00` (opcode = Info Query)
  - `+0x03` (`u8`): `0x00`
  - `+0x04` (`u8`): `serviceID` (`0..15`, or `0xFF` for host-only info)
  - `+0x05` (`u8`): `0x00`
  - `+0x06` (`u16` BE): `0x0001`
- **Reply (`0x8E` = 142 bytes minimum):**
  - `+0x00` (`u16` BE): `0x0023`
  - `+0x02` (`i16` BE): `error` (`0` = OK, `-12103` `0xD0B9` = service unavailable)
  - `+0x04` (`34 B`): Host name Pascal string (`len <= 33`)
  - `+0x26` (`66 B`): Machine / owner / system Pascal string (`len <= 65`)
  - `+0x68` (`u8`): `0x00` (Host platform: `0` = Mac OS, `1` = Windows)
  - `+0x69` (`u8`): `authMethod` = **`0x03`** (DES challenge-response)
  - `+0x6A` (`8 B`): **`challenge[8]`** (used for DES response AND bytes `8..15` of stream bind token!)
  - `+0x72` (`4 B`): Echoed client AppleTalk address (AppleTalk only)
  - `+0x76` (`u8`): Echoed `serviceID`
  - `+0x77` (`u8`): `0x00`
  - `+0x78` (`u16` BE): Host max `serviceVersion` (e.g., `11` for TB 5.0 ScreenShare, `5` for Send)
  - `+0x7A` (`u8`): Host flag (`(hostFlags & 0x80) != 0`)
  - `+0x7B` (`u8`): `guestAllowed` (bool)
  - `+0x7C` (`u8`): `authRequired` (bool)
  - `+0x7D` (`u8`): `oldGuestAllowed` (`authKind == 4`)
  - `+0x7E` (`u8`): `registeredUserAllowed` (`authKind == 2`)
  - `+0x7F` (`u8`): `authKind3Allowed`
  - `+0x80` (`u8`): `authKind7Allowed`
  - `+0x82` (`u16` BE): `0x0002` if stream feature supported

### 3.3 Modern Session Setup: `0x0023 / 0x07` (`FUN_1000f840 @ 0x1000f840`)
- **Request (`0xA8` = 168 bytes):**
  | Offset | Size | Type | Field |
  |---|---|---|---|
  | `0x00` | 2 | `u16` BE | `0x0023` |
  | `0x02` | 1 | `u8` | `0x07` (Session Setup) |
  | `0x03` | 1 | `u8` | `0x00` |
  | `0x04` | 1 | `u8` | `authMethod` (`1` = scrambled/legacy, `3` = DES challenge-response) |
  | `0x05` | 1 | `u8` | `0x00` |
  | `0x06` | 8 | `u8[8]` | `challenge` echoed from `0x0023 / 0x00` |
  | `0x0E` | 8 | `u8[8]` | `response` (double-pass DES encrypted challenge when `authMethod == 3`; zero for Guest) |
  | `0x16` | 1 | `u8` | `authKind`: `0` = Guest, `1` = Ask, `2` = Registered User, `4` = TB2 Old Guest, `6` = Auto Guest |
  | `0x17` | 1 | `u8` | `flags`: bit 0 (`0x01`) = client understands Ask-pending; bit 1 (`0x02`) = one-shot |
  | `0x18` | 32 | `Str31` | Pascal username (`len <= 31`) |
  | `0x38` | 16 | `Str15` | Pascal password (`len <= 15`, used only when `authMethod == 1`) |
  | `0x48` | 8 | `u8[8]` | Reserved / zero |
  | `0x50` | 2 | `u16` BE | Reserved / zero |
  | `0x52` | 66 | `Str65` | Pascal client machine/visitor display name (`len <= 65`) |
  | `0x94` | 1 | `u8` | `clientPlatform`: `0` = Mac OS (enables `0x81` font table & `0x82` caps), `1` = non-Mac/Windows (skips font table, forces bitmap text, defaults color 32bpp) |
  | `0x95` | 1 | `u8` | `serviceID` (`0` = Control, `1` = Observe, `2` = Send/FlashNote, `3` = Exchange, `4` = Clipboard) |
  | `0x96` | 2 | `u16` BE | Client max `serviceVersion` (e.g., `11` for ScreenShare, `5` for Send) |
  | `0x98` | 4 | `u32` BE | `clientCookie` (client-chosen nonce; also bytes `0..3` of 16 B stream bind token) |
  | `0x9C` | 4 | `u32` BE | Existing session token (`0` for new session) |
  | `0xA0` | 1 | `u8` | Stream feature byte (`0`) |
  | `0xA1` | 1 | `u8` | `0x00` |
  | `0xA2` | 2 | `i16` BE | Client stream buffer hint (`0x2800` or `0`) |
  | `0xA4` | 4 | `u32` BE | Extra field (low 16 bits = client mouse datagram port for ScreenShare version `< 9`) |

- **Reply (`0x24` = 36 bytes base; `0x2C` = 44 bytes for ScreenShare; `0x40` = 64 bytes for Send):**
  | Offset | Size | Type | Field |
  |---|---|---|---|
  | `0x00` | 2 | `u16` BE | Echoed `0x0023` |
  | `0x02` | 2 | `i16` BE | `error` (`0` = OK) |
  | `0x04` | 1 | `u8` | `flags` (bit 0 = Ask pending) |
  | `0x05` | 1 | `u8` | `0` |
  | `0x06` | 1 | `u8` | Host platform (`0` = Mac OS, `1` = Windows) |
  | `0x07` | 1 | `u8` | Echoed `serviceID` |
  | `0x08` | 2 | `u16` BE | Negotiated `serviceVersion` |
  | `0x0A` | 2 | `u16` BE | **Listening Stream Socket (ADSP) or Port (TCP)** |
  | `0x0C` | 2 | `u16` BE | Reserved |
  | `0x0E` | 4 | `u32` BE | **`hostSessionToken`** (bytes `4..7` of 16 B stream bind token!) |
  | `0x12` | 2 | `u16` BE | Granted `privilegeMask` |
  | `0x14` | 1 | `u8` | Negotiated stream mode |
  | `0x16` | 2 | `i16` BE | Server stream buffer size |
  | `0x24` | 2 | `i16` BE | *(ScreenShare only)* `screenWidth` (`pef_2_Host.ScreenSharingHost @ 0x10004b38`) |
  | `0x26` | 2 | `i16` BE | *(ScreenShare only)* `screenHeight` |
  | `0x28` | 1 | `u8` | *(ScreenShare only)* `screenSubVersion` / initial depth (`0x01`) |
  | `0x29` | 1 | `u8` | *(ScreenShare only)* `monitorCount` |
  | `0x2A` | 1 | `u8` | *(ScreenShare only)* `hostColorEnabled` (`0`/`1`) |

- **16-Byte Stream Bind Token (`HS_TListener::Poll`, `FUN_1000ed5c @ 0x1000ed5c`):**
  Immediately after opening the ADSP or TCP stream to the socket/port from `reply+0x0A`, the client sends exactly **16 bytes**:
  ```
  [0..3]   clientCookie      (UInt32 BE, from 0x07 request +0x98)
  [4..7]   hostSessionToken  (UInt32 BE, from 0x07 reply +0x0E)
  [8..15]  challenge[0..7]   (8 bytes, from 0x00 Info Query reply +0x6A)
  ```
  The host matches all 16 bytes against its pending session table and hands the stream immediately to the service handler (no extra stream reply is sent in 2-step mode!).

### 3.4 Legacy One-Step Handshake (`0x0020 / 0x00` + `0x22` Stream, Timbuktu Pro 1.x–2.x)
- **Legacy Info Query (`0x0020 / 0x00`, `FUN_1000fe94`):**
  - Request: `[0x00, 0x20, 0x00, 0x00]` (4 bytes).
  - Reply (`0xD4` = 212 bytes): `+0x00 = 0x0020`, `+0x02 = err`, `+0x04 = hostName (34 B)`, `+0x36 = machineStr (66 B)`, `+0x79 = authMethod (1)`, `+0x7A = challenge[8]`, `+0x84..+0xBF = 5 × 12 B` service entries (`svc 0..4`, with listening socket/port at entry `+0x08` `u16 BE`, service version at `+0x06`).
- **Legacy 162-Byte (`0xA2`) Stream Connect Request (`FUN_100101c4 @ 0x100101c4`):**
  - `+0x00`: `0x22` (`'"'`), `+0x01`: `authMethod`, `+0x02`: `challenge[8]`, `+0x0A`: `response[8]`, `+0x12`: `authKind`, `+0x13`: `flags`, `+0x14`: `Str31 user`, `+0x34`: `Str15 pass`, `+0x44`: `u8[8]`, `+0x4C`: `u8[8]` pad, `+0x54`: `u16`, `+0x56`: `Str65 clientName`, `+0x98`: `clientPlatform`, `+0x99`: `serviceID`, `+0x9A`: `u16 version`, `+0x9C`: `i16 extra`, `+0x9E`: `u8[4]` pad.
- **Legacy 26-Byte (`0x1A`) Stream Connect Reply (`FUN_100103a0 @ 0x100103a0`):**
  - `+0x00`: `i16 err`, `+0x02`: `0x22`, `+0x03`: `askPending`, `+0x04`: `0`, `+0x05`: `serviceID`, `+0x06`: `u16 version`, `+0x08..+0x19`: 18 bytes service-specific reply.

---

## 4. Authentic Cryptography & Authentication (`pef_2_TimbuktuHost.ppc.pef`)

### 4.1 Legacy XOR/LCG Scrambler (`FUN_1000a8d8 @ 0x1000a8d8`)
Used for `authMethod == 1` and Change Password (`0x0020 / 0x06`):
```c
uint8_t k = 0x43;
for (int i = 1; i <= pstr[0]; i++) {
    pstr[i] ^= k;
    k = (uint8_t)(k * 0x25 + 3); // 0x25 = 37
}
```

### 4.2 Timbuktu 16-Byte Password Hash (`FUN_1000aaa4 @ 0x1000aaa4`)
Converts a Pascal password (`len 1..15`; empty password `len == 0` stays `[0x00]`) into a 16-byte Pascal string `p[0..15]` (`p[0] = 0x0F`, followed by 15 hash bytes):
1. Pad `p[len + 1 .. 15]` with ASCII space (`0x20`).
2. Multipliers `M[16] = { 0x03F3, 0x00C9, 0x05B1, 0x009D, 0x0309, 0x00D5, 0x0083, 0x0881, 0x012D, 0x0035, 0x069D, 0x0535, 0x07B5, 0x029B, 0x0937, 0x0115 }`.
3. 128-byte bit-position table `DAT_10024c54` (extracted verbatim from `pef_2_TimbuktuHost.ppc.pef` `PackedData + 0x17B4`):
   ```
   02 0f 04 03 06 05 08 07  0a 0e 0b 02 0c 03 0d 04
   05 0a 06 0b 07 0c 08 0d  0e 09 0a 01 06 0e 0c 05
   02 01 0a 03 0c 0b 0f 09  0c 0f 06 0d 02 08 06 0a
   0f 04 0e 05 06 0c 0b 08  0a 07 08 0f 02 06 0d 05
   0e 0d 0b 0a 05 08 03 01  05 06 06 04 04 05 0e 0a
   0b 0d 08 0f 07 03 0a 0a  02 01 09 03 07 08 0a 0f
   0c 0c 05 0a 0b 09 0d 08  0b 06 09 0e 0a 08 02 0f
   0f 0e 04 08 0f 07 0a 08  02 03 0c 01 0a 0b 09 0f
   ```
4. For `i = 0..15`:
   - `acc = 0`
   - For `j = 0..15`:
     - `v = (M[i] ^ p[j]) mod 65536 + 0x0457` (wrapping `uint16_t`)
     - Extract 8 bits `b`: for `bit = 0..7`, `pos = (bit_table[j*8 + bit] - 1) ^ 8`; if `(v >> pos) & 1`, `b |= (1 << bit)`
     - `acc = (acc + b) & 0xFF`
   - `out[i] = acc`
5. Set `out[0] = 0x0F` (Pascal length 15).

### 4.3 Double-Pass DES Challenge-Response (`FUN_1000bf8c @ 0x1000bf8c`)
Uses **standard FIPS 46-3 DES ECB** (verified against `PackedData` tables `PC1 @ 0x10025448`, `Shifts @ 0x10025480`, `PC2 @ 0x10025490`, `S-boxes @ 0x100254c0`, `P @ 0x100256c0`, `IP @ r2+0x1f28`, `FP @ r2+0x1f68`):
- **Critical Binary Quirk (`0x1000bfb0..0x1000bfe4`):**
  Let `keyPstr[0..15]` be the 16-byte Pascal password hash (or `Str15` for `authKind == 4`), and `totalLen = keyPstr[0] + 1` (includes leading length byte!):
  - If `totalLen > 8`:
    - **Pass 1:** `k1 = keyPstr[7 ..< 7 + (totalLen - 8)]` zero-padded to 8 bytes (`block = DES_ECB_Encrypt(block, k1)`). Note: for `totalLen == 16`, Pass 1 uses **`keyPstr[7..14]`** (`keyPstr[15]` is never used; `keyPstr[7]` is used in BOTH passes!).
    - `totalLen = 8`
  - **Pass 2 (or sole pass if `totalLen <= 8`):**
    - `k2 = keyPstr[0 ..< totalLen]` zero-padded to 8 bytes (starts with Pascal length byte `keyPstr[0]`!), `block = DES_ECB_Encrypt(block, k2)`.

---

## 5. Screen Sharing Protocol (`ScreenSharingHost`, `QDC`, `ScreenShare_Client`)

### 5.1 Stream Control Messages & Capability Negotiation
- **Client → Host (`0x05`, 10 B, `FUN_1001cd08`):** `[0x05][0x00][qdpVer:i16 BE (11)][caps:u32 BE (0x02000000 = color)][maxDepth:i16 BE (32)]`.
- **Host → Mac Client (`0x81`):** Font entries `[0x81][fontID:i16 BE][sizeMask:u16[3] BE][nameLen:u8][name]`, terminated by all-zero `sizeMask`. Client replies with `0x03` missing font intersect (skipped when `clientPlatform == 1`!).
- **Host → Mac Client (`0x82`, 5 B):** `[0x82][caps:u32 BE]` (`0x01000000` compact keys `0x06`, `0x04000000` clipboard, `0x08000000` remote drag `0x07`, `0x10000000`).
- **Host → Client (`0x80`, 11 B):** `[0x80][clientId:4][isControl:u8][pad:u8][mousePt:v,h]`.
- **Host → Client (`0x83`, 5 B):** `[0x83][v:i16 BE][h:i16 BE]` (in-band cursor position, `ver >= 9`).
- **Host → Non-Mac Client (`0xFE`, 1 B):** Graceful disconnect.

### 5.2 QDC / QDP Framebuffer Stream (`pef_0_QDC.ppc.pef` & `ScreenShare_Client_DropIn.pef`)
1. **Unframed Preamble (`State 0`):**
   - `0x07`: 1-bit B&W mode.
   - `0x3B <depth:u8>`: Color mode (`depth ∈ {1, 2, 4, 8, 16, 32}`).
   - `0x78 <qdpVer:i16 BE>` (3 B if `qdpVer <= 9`) or `0x78 <qdpVer:i16 BE> <cacheBytes:u32 BE> <maxSlots:u16 BE>` (9 B if `qdpVer >= 10`) → initializes `CoordCoder` & `PUP_Cache` (`PUP_BigCache` if `cacheBytes > 0 && maxSlots > 0`, else `PUP_SmallCache` `48 KiB / 256 slots`) and enters `State 2` (Framed Mode).
2. **Framed Chunks (`State 2`, `[op:u8][len:u16 BE][payload:len]`):**
   - `0x07` / `0x3B`: Reset back to `State 0` (depth change).
   - `0x71` / `0x72`: Multi-chunk staged PixMap (`rowsInChunk:i16`, `0x71` adds `bpp:u8, pad:u8, bytesPerRow:i16, totalRows:i16`, then `PUP_Cache` bitmap).
   - `0x73` / `0x74`: Multi-chunk staged Region.
   - `0x75` / `0x76`: Multi-chunk staged Polygon.
   - `0x77`: Drawing Command Batch (loops over inner opcodes `0x00..0x7F` via 128-entry table `ScreenShare_Client @ 0x1005972c`).
3. **4-Layer Bitmap Compression:**
   - **Layer 1 (`PUP_Cache`):** Byte `0x00` = cache miss (decode inline, then insert `src[0..<len]` if `1 <= len <= 32767` into synchronized LRU heap: `PUP_SmallCache` `OVERHEAD=12, SPLIT_MIN=16`, evict until `compactable >= len`; `PUP_BigCache` `OVERHEAD=24, SPLIT_MIN=28`, evict until `compactable >= totalBytes/4`!). Byte `!= 0x00` = cache hit (`u8` for `<=256` slots, `CompactU16` for `>256` slots; updates LRU timestamp!).
   - **Layer 2 (64-Row Scanline Ring):** For `bytesPerRow >= 2` (and `bytesPerRow == 1` uses leading `0x00` + raw bytes with no ring): tag `0x00` = decode new row & advance `ringIdx = (ringIdx + 1) & 0x3F`; tag `1..63` = repeat `ring[(ringIdx - (tag - 1)) & 0x3F]` without advancing `ringIdx`.
   - **Layer 3 (Intra-Scanline RLE & `0x33` Diff):**
     - **RLE (`0x15`, `0x05`, `0x16`, `0x3E`, `0x70`, `0x71/0x72`):** signed `Int8 c`: `c < 0` → `-c` literal units; `c >= 0` → `(c == 0 ? 128 : c)` repeat units. Units: 1 B (`1..8 bpp`), 2 B BE (`16 bpp`), **3 wire bytes `[R, G, B]`** expanded to `[0x00, R, G, B]` (`32 bpp`, verified `addi r3, r3, 3` at `0x100249a8`!).
     - **`0x33` Diff (`FUN_10024a18`/`4ab4`/`4b58`):** `c >= 0` → skip `(c == 0 ? 128 : c)` unchanged units; `-64 <= c <= -1` → `-c` literal units; `-128 <= c <= -65` → `(-c - 64)` repeat units. When `qdpVer >= 11`, wrapped in `PUP_Cache` with an explicit leading `0x00` miss byte before row 0's `0x00` ring tag (`FUN_10025544`).
   - **Layer 4 (Direct Rect Opcodes in `0x77`):**
     - `0x05`: 2-color indexed (`DeltaRect` + 2 colors + 1bpp `PUP_Cache`)
     - `0x15`: Native-depth RLE (`DeltaRect` + native-depth `PUP_Cache`)
     - `0x16`: Solid fill (`countMinus1 == 0`: 1 color, 0 bitmap bytes) or `2..256`-color paletted rect
     - `0x33`: Differential rect (`DeltaRect` + diff scanlines)
     - `0x39`: Screen dimensions (`DeltaPoint(height, width)`)
     - `0x3A`: CLUT update (`(idx:i16 BE, R:u16 BE, G:u16 BE, B:u16 BE)*` + negative 2-byte sentinel `0xFFFF`)
     - `0x3E`: Offscreen `CopyBits`; `0x41`: Screen-to-screen `CopyBits`; `0x42`: `ScrollRect`; `0x45..0x62`: QD Rect/Rgn/RRect/Oval/Arc/Poly verbs; `0x65..0x67`: SaveBits stack (depth 7); `0x70`: `CopyMask`; `0x79..0x7F`: 7 GrafPort context slots.

### 5.3 Client → Host Control Input (`ScreenSharingHost` & `ScreenShare_Client`)
| Opcode | Size | Wire Layout (Big-Endian) | Purpose |
|---|---:|---|---|
| `0x00` | 34 B | `[0x00][pad][EventRecord 16B][KeyMap 16B]` | Full Mac `EventRecord` + 128-bit `KeyMap` |
| `0x01` | 18 B | `[0x01][pad][what:u16][msg:u32][when:u32][v:i16][h:i16][mods:u16]` | Mouse click (`what=1` down, `2` up) |
| `0x02` | 18 B | `[0x02][pad][KeyMap 16B]` | Sync 128-bit `KeyMap` |
| `0x06` | 10 B | `[0x06][pad][what:u16 (3=down,4=up,5=auto)][msg:u32 ((adbKey<<8)\|char)][mods:u16]` | Compact key event (requires host `0x82` bit `0x01000000`) |
| `0x08` | 6 B | `[0x08][0x00][v:i16 BE][h:i16 BE]` | In-band mouse move (`ver >= 9`; else 4-byte datagram `[v:i16][h:i16]`) |

---

## 6. FlashNotes & Send File Protocol (`pef_0_Host.SendHost.ppc.pef`)

Runs on **Service ID `2` (`SH_TSendServiceHandler`)** after normal `0x0023 / 0x07` + 16-byte bind (or legacy `0x22` stream connect):

| Opcode | Signed | State | Wire Payload | Reply (`i16 BE OSErr`) |
|---:|---:|---|---|---|
| `0xFF` | `-1` | Top (`1`) | `ver < 5`: 0 B; `ver >= 5`: `[totalBytes:u32 BE][itemCount:u32 BE]` | Always 2 B |
| `0xFE` | `-2` | Top (`1`) | 0 B | `ver >= 5`: 2 B |
| `0xFD` | `-3` | Top (`1`) | `46 B` DirInfo + Pascal `folderName` | `ver < 5` or `err != 0` |
| `0xFC` | `-4` | Top (`1`) | 0 B | `ver < 5` or `err != 0` |
| `0xFB` | `-5` | Top (`1`) | `46 B` FileInfo + **8 trailing bytes** (`54 B` total) + Pascal `fileName` | `ver < 5` or `err != 0` |
| `0xFA` | `-6` | InFile (`2`) | 0 B | `ver < 5` or `err != 0` |
| `0xF9` | `-7` | InFile (`2`) | `1 B` `forkType` (`0` = data fork, `1` = resource fork) | `ver < 5` or `err != 0` |
| `0xF8` | `-8` | InFork (`3`) | `[chunkLen:i16 BE (<= 0x7FFF)][data:chunkLen]` | None on success |
| `0xF7` | `-9` | InFork (`6`) | 0 B (`EndFork`) | `ver < 5` or `err != 0` |
| `0xF6` | `-10` | `2` / `6` | 0 B (`AbortFile` / `AbortFork`) | 2 B if `err == 0` |

**FlashNote Text Payload (`protocolVersion >= 4`, sent as first file at `dirDepth == 0`):**
```
Timbuktu Pro Note\r
Version:2.0 Macintosh\r
Text:\r
<MacRoman message body>
```
The host validates line 1 (`"Timbuktu Pro Note"`), injects the `{ Name/ComputerName/Address/Transport/Platform }` sender block after line 2, sets HFS Type `'TEXT'` / Creator `'T$2a'`, attaches `'T$2h'` ID `1200` metadata, and pops up the FlashNote notification on the Classic Mac desktop.

---

## 6.5 Clipboard Exchange Protocol — Service ID 4 (`pef_2_Host.ScreenSharingHost.ppc.pef` & `ScreenShare_Client_DropIn.pef`)

Runs on **Service ID `4` (`CH_TClipboardServiceHandler`, service version `2`)** after normal `0x0023 / 0x07` + 16-byte bind (or legacy `0x22` stream connect). Advertised in ScreenShare control opcode `0x82` via `hostCapClipboard = 0x04000000`.

- **Version negotiation:** `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10000214` sets `*(short *)(self + 0x1d2) = 2`; `ScreenShare_Client_DropIn.pef @ 0x100235ec` validates `version == 2`.
- **Scrap Manager payload format** (`FUN_10009f70`, `FUN_1000a138`, `FUN_1000a2f8` / client `FUN_10022f88`, `FUN_10023150`, `FUN_10023310`): raw concatenated `InfoScrap()->scrapHandle` entries with **no file header**:
  - `[OSType: 4 B BE]` (e.g. `'TEXT'`, `'PICT'`, `'styl'`) + `[byteLength: 4 B BE]` + `[payload: byteLength B]` + `[0 or 1 zero pad byte if (byteLength & 1) == 1]`.
- **Service 4 Stream Opcodes (`FUN_1000aba0`, `FUN_1000add4`, `FUN_1000a75c`, `FUN_1000a8c8`, `FUN_10023f30..0x1002410c`):**

| Opcode | Signed | Direction | Wire Layout | Notes |
|---:|---:|---|---|---|
| `0xFF` | `-1` | Client → Host | `[0xFF]` | Keepalive / no-op (idle state) |
| `0xFE` | `-2` | Client → Host | `[0xFE][allocSize:u32 BE]` | Begin Push; host allocates temp file (`FUN_10009d84`) & replies `[status:i16 BE]` |
| `0xFD` | `-3` | Client → Host | `[0xFD][len:u16 BE][data:len]` | Push data chunk (`len <= 0x400`, host checks `< 0x404`, no per-chunk ACK) |
| `0xFC` | `-4` | Client → Host | `[0xFC][abortFlag:u8]` | End Push (`0` = `ZeroScrap`+`PutScrap` & host replies `[status:i16 BE]`; non-zero = cancel, no reply) |
| `0xFB` | `-5` | Client → Host | `[0xFB]` | Begin Pull; host dumps Scrap Manager & replies `[prepStatus:i16 BE]` |
| `0xFA` | `-6` | Host → Client | `[0xFA][maxFlavorSize:u32 BE][totalScrapSize:u32 BE]` | Pull header (sent if `prepStatus == 0`); client replies `[acceptStatus:i16 BE]` (`0` = ready) |
| `0xF9` | `-7` | Host → Client | `[0xF9][len:u16 BE][data:len]` | Pull data chunk (`len <= 0x400`, client checks `< 0x404`) |
| `0xF8` | `-8` | Host → Client | `[0xF8][finalStatus:i16 BE]` | End Pull (`0` = EOF/success; client loads Scrap Manager via `FUN_10023244`) |

---

## 7. Live Verification Against Real Classic Mac OS (System 7.5.5, Quadra 800 m68k)

Verified end-to-end against authentic **Timbuktu Pro 3.0 (68k+PPC Fat)** running on **System 7.5.5** (`Gestalt('sysv') == 0x0755`, too old for Apple Network Assistant) in QEMU `q800` over rootless L2 EtherTalk (`udp://127.0.0.1:15620`, `AfterTalk-755:Timbuktu Host@*` at `65280.1.251`):

1. **Open Transport ATP `TReq` vs `TResp` `userBytes` Asymmetry (Verified in live pcap + `AppleTalk_Transport_DropIn.pef` `FUN_1000b3f4` / `FUN_1000ac24`):**
   - On `TReq` (Client → Host), Open Transport `"atp"` maps `udata[0..3]` directly into the 4-byte ATP header **`userBytes`** field (`ddp[17..20]`) and `udata[4...]` into ATP **`data`** (`ddp[21...]`). Sending `userBytes = 00 00 00 00` causes `TimbuktuHost` (`FUN_10009a70`) to read `version = 0x0000` and reply `0x0023 0xD11F` (`-12001`).
   - On `TResp` (Host → Client), `OT_TTransactionResponder::SendReply` (`FUN_1000ac24`) explicitly prepends 4 zero bytes, placing `00 00 00 00` in ATP `TResp.userBytes` and the full Timbuktu reply (`00 23 00 00 ...`, 142 B Info / 44 B ScreenShare setup / 64 B Send setup) in ATP `TResp.data`.
2. **QDP v9 Live Framebuffer Quirks (Verified on live 800×600 32-bit stream + `ScreenShare_Client_DropIn.pef`):**
   - Stream preamble: `3b 20 78 00 09` (`0x3B 0x20` = 32 bpp, `0x78 0x00 0x09` = QDP v9) followed by `0x77` chunks.
   - Opcode `0x05` (2-color 1bpp bitmap, `FUN_1002b74c @ 0x1002b8fc`): carries **no inline palette header at any pixel depth** (`05 80 09` is 3 bytes total on a 32-bit desktop!); bit 0 uses current GrafPort `bgColor`, bit 1 uses `fgColor`.
   - Exact jump table entries (`ScreenShare_Client_DropIn.pef` PackedData `0x78e0`): `0x30` = `MoveTo(DeltaPoint)` (`0x1002d7d0`), `0x32` = `pnLocHFrac(CompactU16)` (`0x1002cad0`), `0x34` = `MoveTo+DrawChar` (`0x1002d904`), `0x35` = `MoveTo+DrawText` (`0x1002d95c`), `0x36` = `MoveTo+LineTo(p0, p1)` (`0x1002d864`).
   - GrafPort `origin` (`0x0A`, `FUN_10028358 @ 0x10028358`): `portPixMap->bounds.topLeft = port.origin`, so local QuickDraw coordinates map to global screen coordinates `(x - origin.h, y - origin.v)` with QuickDraw `PixPat` (`0x68`–`0x6A`) tiling and non-rectangular Region (`0x4A`–`0x4E`) scanline XOR clipping.
3. **Live Verified Operations on System 7.5.5 (`AfterTalk-755`):**
   - NBP discovery (`AfterTalk-755:Timbuktu Host@*` at `65280.1.251`) and `0x0023/0x00` Info Query (`142 B` reply, Double-Pass DES method `3`, Service v9).
   - Both Guest and Registered User (`testuser`) Double-Pass FIPS 46-3 DES authentication (byte-7 overlap quirk verified live; wrong password rejected with `-12105`).
   - Observe 800×600 32-bit color capture visually verified pixel-identical to QEMU's native framebuffer.
   - Control mouse move, single-click, double-click (opened/closed `MacHD` & `FlashNotes Received`), and keyboard typing (`Finder` type-select) verified visually.
   - Service ID 2 (`ver = 4`) FlashNote + file attachment delivery returned `OSErr = 0`, created `FlashNotes Received:testuser`, stored `Note <timestamp>` + attachment folder, and popped up `FlashNotes Received` on System 7.5.5.
