# Workstream 03 (`03-arap`): Apple Remote Access (ARAP 1.0/2.0 & MNP4/AR2) Reverse Engineering & Verification Report

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering Campaign — Priority 1  
**Target Codebase Audited (Read-Only):** `Libraries/ARAPServer/` (commit `20b484e` / `8c2b81c`, PR #123 on `origin/main`)  
**Verdict:** **NOT INTEROPERABLE WITH REAL CLASSIC MAC OS ARA CLIENTS.** Eleven (11) critical wire-level mismatches were proven directly from Apple's original Open Transport Remote Access binaries (`OTLib$AR2`, `OTLib$ARAP`, `OTLib$ARAPSecurity`, `OTLib$ServerFwd`) and stock Apple CCL modem scripts. Real Classic Mac OS ARA 2.0/3.0/3.1.3/4.0 clients cannot pass frame sync, MNP4 LT transfer, ARAP startup, internal framing, opcode dispatch, DES challenge-response, or DDP framing against the current implementation.

---

## 1. Authoritative Binaries, CCL Scripts, and Documentation Analyzed

All files were extracted read-only into `~/AfterTalkRE/extracted/03-arap/` (never modifying `/Volumes/mediaz/Retro Mac/`). Apple Installer KenCode (`kc\x00\x01`, `idcp`/`kakc` + `dcmp` #3) archives were unpacked bit-exact using `~/AfterTalkRE/extracted/03-arap/kc_unpack.py` (reverse-engineered from `dcmp` #3 of `Install Remote Access.bin`). All 6 PowerPC PEF ASLM modules were analyzed in Ghidra (`~/AfterTalkRE/ghidra_projects/03-arap/arap_pef`) with full C decompilation and PPC disassembly exported to `~/AfterTalkRE/disassembly/03-arap/`.

### 1.1 Source Archives & Official Documentation

| Source / Extracted File | Version / Origin | Size (B) | SHA-256 | Notes |
|---|---|---:|---|---|
| `/Volumes/mediaz/Retro Mac/ARA_Developers_Toolkit.sit` | Apple ARA Developer's Toolkit | 88,881 | `3fba233977c15ef50d5c9b0fec841e4a36bc0d6cfdc408dfaffe799065ab952b` | Contains `RemoteAccessInterface.h`, `ARA_Modem_Scripting_Guide`, sample C code |
| `/Volumes/mediaz/Retro Mac/ara_3.0_client.img_.sit` | ARA 3.0 Client CD Image | 68,780,875 | `ddcaf8107f65fbcfbf17b36ebef7811c02ef846ba9634813bcad5b46e16d73e5` | Contains ARA 3.0 PPC & 68K installers, `ARA_Modem_Scripting_Guide.txt`, `ARA_3.0_Users_Manual.txt` |
| `/Volumes/mediaz/Retro Mac/ARA_3.0.2_Client_Updater.smi_.bin` | ARA 3.0.2 Client Updater | 697,600 | `e39dec68d855ff85d24e3a7a5132b2d04ab8fd6e3e123b9cb29c543c751b7c3d` | Updater VISE 1.4 binary patch targeting `OpenTpt Remote Access` & `68K` |
| `/Volumes/mediaz/Retro Mac/ARA_3.0.2_Server_Updater.smi_.bin` | ARA 3.0.2 Server Updater | 271,616 | `a32f354d3c5f1be64934c1db3184fef4aedc72756e1b040e9c7f782c351912c3` | Updater VISE 1.4 binary patch + ReadMe confirming `OpenTpt Remote Access` hosts both Client & Server modules |
| `/Volumes/mediaz/Retro Mac/ARA_Client_Only_3.1.3.smi_.bin` | ARA 3.1.3 Installer | 1,671,680 | `95378041e103c050a213f5b9fa801bb3fd523be02f70d60a1c55f5143c2c16f2` | Contains complete `OpenTpt Remote Access` (`OTLib$AR2`, `OTLib$ARAP`, `OTLib$ServerFwd`, etc.) |
| `extracted/03-arap/toolkit/src/RemoteAccessInterface.h.utf8.txt` | ARA SDK Header | 12,243 | `a591ac320fbf89c9c41b0a3546a82f332365eb62b4ff8d229c37d2e5931819b7` | Canonical `-5800..-5836` `kOTARA*Err` error codes & API structures |
| `extracted/03-arap/ara30_cd/ARA_Modem_Scripting_Guide.txt` | ARA 3.0 Modem Scripting Guide | 50,161 | `1ca3cfe9333190b20561ce16fc0b7f6b66ba7bd001f34ccef610a28b333645bf` | Official CCL language spec, `varString` slots, timing, `matchread`, `@ORIGINATE`/`@ANSWER`/`@HANGUP` |

### 1.2 Unpacked Apple Binaries & Extracted PowerPC PEF ASLM Modules

`OpenTpt Remote Access` (both ARA 3.0 and ARA 3.1.3, as well as Mac OS 9.2.2 ARA Personal Server 4.0.2) bundles **both the client and server** Open Transport STREAMS protocol modules inside its resource fork as `cdXX` PowerPC PEF (`Joy!peff`) fragments:

| Extracted File | ARA Version / Resource ID | Arch / Format | Size (B) | SHA-256 | Role & Key Functions |
|---|---|---|---:|---|---|
| `ara313_unpacked/OpenTpt Remote Access.bin` | ARA 3.1.3 (MacBinary II) | PPC ASLM Bundle (163 rsrcs) | 1,083,392 | `65125ed3775b6c31484a768cb89b6c494a93e122ac2db629f4a532106ab81446` | Primary unpacked container |
| `ara30_unpacked/OpenTpt Remote Access.bin` | ARA 3.0 (MacBinary II) | PPC ASLM Bundle (161 rsrcs) | 1,063,552 | `9a781207ad046ead88a979049f870b91f62f15f9941351f5a86e1481d9161c7b` | Cross-verified against 3.1.3 |
| `ara30_unpacked_1/OpenTpt Remote Access 68K.bin` | ARA 3.0 68K (MacBinary II) | 68K ASLM Bundle | 699,392 | `655c04efa787b9b48ed6a39489c9cd868d8879e93786f276e0dcbddcaf698afc` | 68K build |
| `ghidra_targets/OTLib_AR2.pef` | ARA 3.1.3 `cd10` #10 (`OTLib$AR2`) | PowerPC PEF | 39,760 | `990e8cf5a7aaa802e34378249207b23ebfe25bd23fd7789f8e66f5d5a424ab3d` | **AR2/MNP4 framing, CRC-16, LR/LT/LA/LD, V.42bis** (`FUN_100004f4`, `FUN_100018cc`, `FUN_100020ec`, `FUN_10002290`, `FUN_10002838`) |
| `ghidra_targets/OTLib_ARAP.pef` | ARA 3.1.3 `cd11` #11 (`OTLib$ARAP`) | PowerPC PEF | 74,192 | `45f46fc66ba71b67deaab14e48d338809636234d96b4a08da8ccc2b7302971fd` | **Full ARAP 1.0/2.0 Client + Server FSM, 22B startup, SRP/internal commands, DES crypto, Smart Buffering** (`FUN_100051f4`, `FUN_10005c4c`, `FUN_10006c80`, `FUN_10007554`, `FUN_1000abd8`, `FUN_1000d4dc`, `FUN_1000df1c`, `FUN_1000e0ac`, `FUN_100101c0`, `FUN_100103a8`) |
| `ghidra_targets/OTLib_ARAPSecurity.pef` | ARA 3.1.3 `cd47` #47 (`OTLib$ARAPSecurity`) | PowerPC PEF | 17,040 | `96ec8c5bac0dc0c0eb56bd5a3b4886aad72d220941cc71f05c33c50fbd7650a5` | 3rd-party security module negotiation (opcodes `0x0013..0x0019`) |
| `ghidra_targets/OTLib_ServerFwd.pef` | ARA 3.1.3 `cd21` #21 (`OTLib$ServerFwd`) | PowerPC PEF | 34,752 | `f24030e7b7c65da7d37b82d1002805c181707ff06b352343eead0deb10b05896` | **Server DDP/NBP/RTMP/ZIP packet forwarder & zone filter** (`FUN_10003bf4`, `FUN_10003e28`, `FUN_10003fe4`, `FUN_10004604`, `FUN_100049b8`) |
| `ghidra_targets/OTLib_ClientFwd.pef` | ARA 3.1.3 `cd20` #20 (`OTLib$ClientFwd`) | PowerPC PEF | 41,040 | `3136542881fbd45e6ddd19ae920c6e0ab58a928e05c3802774cf65b7385c1596` | Client DDP/NBP/ZIP forwarder |
| `ghidra_targets/OTLib_ACSP.pef` | ARA 3.1.3 `cd28` #28 (`OTLib$ACSP`) | PowerPC PEF | 12,144 | `f47778e5a13d0120f8da9031d1c72987b5154c012ddd7216fa7d82035e509b47` | Auto-protocol detection (ARAP vs PPP) |

### 1.3 Stock Apple CCL Modem Scripts Audited

All **60 stock Apple CCL scripts** extracted from Mac OS 9.2.2 (`extracted/03-arap/macos922_ara_unpacked/Modem Scripts/` and UTF-8 dumps in `extracted/03-arap/ccls_utf8/`) were audited alongside `ARA_Modem_Scripting_Guide.txt`, including:
- `Apple Personal Modem`, `Apple Internal 56K Modem (v.90)`, `Apple GeoPort Telecom Adapter`, `Apple Modem 2400`
- `Hayes Optima 288`, `Hayes Accura 288`, `Hayes Compatible`
- `US Robotics Universal`, `US Robotics High Speed`, `Global Village TelePort/PowerPort`
- `Null Modem 9600`, `Null Modem 19200`, `Null Modem 57600`, `Null Modem 115200`

---

## 2. CCL Modem Scripts & AT Modem Emulator Requirements

Audited from `ARA_Modem_Scripting_Guide.txt` and all 60 stock Apple CCL scripts:

### 2.1 CCL Entry Points, `varString` Parameters, and Serial Flow Control

- **Entry points**: `@ORIGINATE` (dial out), `@ANSWER` (wait for `RING` and answer), `@HANGUP` (escape & hang up).
- **Standard ARA `varString` bindings** (`ARA_Modem_Scripting_Guide.txt`):
  - `varString1`: Dial mode (`T` tone / `P` pulse)
  - `varString2`: Speaker volume (`M0` / `M1` / `M2`)
  - `varString3`: Dial string prefix / phone number segment
  - `varString4`: **Error correction flag** — **`0` for ARAP** (explicitly disables modem hardware MNP4/V.42 via `AT\N0`, `AT&Q6`, `AT&M0`, or `AT&K0` so ARA's software `OTLib$AR2` runs end-to-end!), `1` for PPP/normal.
  - `varString5`: Dial tone detection (`X4` / `X3`)
  - `varString6`: Speaker setting
  - `varString7` / `varString8` / `varString9`: Additional dial string segments (for long numbers / calling cards).
- **Hardware flow control & baud setup**:
  - Standard dial-up CCLs initialize serial with `serreset <baud>, 0, 8, 1` and enable CTS output flow control via `HSReset 0 1 0 0 0 0` (output CTS on, input DTR off).
  - **`Null Modem 9600` / `19200` / `57600` / `115200`**: Execute **zero AT commands** — they only call `serreset <baud>, 0, 8, 1`, `hsreset 0 1 0 0 0 0` (or `0 0 0 0 0 0`), and `exit 0`, immediately starting `OTLib$AR2` (`0x01 0x1B 0x02 ...`)!

### 2.2 Exact AT Sequences & Compatibility Traps in Stock Apple CCLs

1. **Multi-Part Dialing with Trailing Semicolon (`ATD...;\r`)** — appears **61 times** across stock CCLs (`Apple Personal Modem`, `Hayes Optima 288`, `US Robotics Universal`, etc.):
   - When a phone number spans multiple segments, CCLs send `ATD^3^7;\13` (trailing `;` returns modem to command state after dialing prefix) and **expect `OK\r\n`** (via `matchstr 1 101 "OK\13\10"`), followed by `ATD^8^9\13` which expects `CONNECT`.
   - Returning `CONNECT` on a semicolon-terminated `ATD...;` breaks multi-segment dialing immediately.
2. **Extended Command Syntax (`=`, `@`, `>`, and bare `%C0`)**:
   - Stock CCLs emit commands such as `AT%A2=95`, `AT%A4=0`, `AT@B0=2`, `at>vdl\r`, `AT&Q6`, `AT\N0`, `AT+MS=...`, `AT*NC10`.
   - `Apple Personal Modem` (line 91) literally sends `%C0\13` **without an `AT` prefix** and expects `OK\r\n`.
   - Any AT responder that returns `ERROR` on unknown extended modifiers (`=`, `@`, `>`, `*`, `+`) causes the CCL to abort with `-6019` (`kOTARAModemNotRespondingErr` / "Modem is not responding").
3. **`CONNECT <speed>` Result Codes & Post-CONNECT Timing**:
   - V.34 / 28.8k / 33.6k CCLs match specific speed tokens (`CONNECT 2400` .. `CONNECT 33600`, sometimes `38400`) via `matchstr`; if the server sends `CONNECT 57600` to a 28.8k/33.6k CCL, `matchread 10` stalls for 1.0 second and falls through to `"unknown rate"`. Using a configurable connect speed (e.g. `CONNECT 28800` / `CONNECT 57600` matching the CCL, or plain `CONNECT 33600` for V.34 scripts) avoids the stall.
   - **Post-CONNECT Pause**: Originating Apple CCLs execute **`pause 30` (3.0 seconds)** after matching `CONNECT` before handing the port to `OTLib$AR2`. The server MUST tolerate >=3 seconds of silence after emitting `CONNECT` before the client's first `LR` frame arrives (`OTLib$AR2` uses a **40,000 ms** initial wait-for-LR timeout on the answerer side!).
4. **`@HANGUP` Escape Sequence (`+++`)**:
   - 56 of 60 stock CCLs hang up by pausing 1s (`pause 10`), sending `+++`, pausing 1s, matching `OK`, then sending `ATH\13` and `AT&F\13`.

---

## 3. MNP4 / Apple `AR2` Link Layer (`OTLib_AR2.pef`)

Decompiled in full from ARA 3.1.3 `OpenTpt Remote Access` resource `cd10` #10 (`OTLib$AR2`, `OTLib_AR2.pef`, SHA-256 `990e8cf5...`, 39,760 B).

### 3.1 Wire Frame Delimiters & Byte Stuffing — **APPLE PROPRIETARY `SOH ESC STX`!**

Apple intentionally **did NOT use standard MNP4 `SYN DLE STX` (`0x16 0x10 0x02`)** so software `AR2` framing would not collide with hardware MNP4 modems or serial software flow control (`XON`/`XOFF`). Proven directly from TX framer `FUN_100004f4` (`0x100004f4..0x10000738`) and RX framer (`0x1000098c..0x10000fd0`):

| Field | Real Apple `OTLib$AR2` Wire Bytes | Standard ITU-T V.42 / AfterTalk `MNP4Framing.swift` |
|---|---|---|
| **Start Delimiter** | **`0x01 0x1B 0x02`** (`SOH` `ESC` `STX`) | `0x16 0x10 0x02` (`SYN` `DLE` `STX`) — **INCOMPATIBLE!** |
| **Escape / Stuffing Byte** | **`0x1B`** (`ESC`) — literal `0x1B` in LPDU stuffed as **`0x1B 0x1B`** | `0x10` (`DLE`) — `0x10 0x10` — **INCOMPATIBLE!** |
| **End Delimiter** | **`0x1B 0x03`** (`ESC` `ETX`) | `0x10 0x03` (`DLE` `ETX`) — **INCOMPATIBLE!** |
| **FCS (CRC-16)** | 2 raw bytes immediately after `0x1B 0x03` (**NOT** ESC-stuffed), **LSB-first** (`crc & 0xFF`, `crc >> 8`) | Same (2 raw bytes, LSB-first) — **MATCH** |

### 3.2 CRC-16 FCS Algorithm (`FUN_100004f4`, `FUN_10001060`, `PackedData` @ `0x338`/`0x358`)

- **Algorithm:** Reflected CRC-16-IBM / ARC (`0xA001`), initial value `0x0000`, final XOR `0x0000`.
- **Coverage:** Computed over all **unstuffed LPDU header + payload bytes** PLUS the trailing **`0x03` (`ETX`)** byte (start bytes `0x01 0x1B 0x02` and escape `0x1B` bytes are NOT included in the CRC).
- **Nibble Lookup Tables Verified in `OTLib_AR2.pef` `PackedData`:**
  - Low nibble table (`PackedData + 0x338`): `0x0000, 0xCC01, 0xD801, 0x1400, 0xF001, 0x3C00, 0x2800, 0xE401, ...`
  - High nibble table (`PackedData + 0x358`): `0x0000, 0xC0C1, 0xC181, 0x0140, 0xC301, 0x03C0, 0x0280, 0xC241, ...`
  - Wire order: LSB first (`crc & 0xFF`), then MSB (`(crc >> 8) & 0xFF`). **Matches `MNP4Framing.swift` bit-for-bit.**

### 3.3 LPDU Types & Asymmetric `LT` Direction Bit (`FUN_100000c0`, `FUN_100020ec`, `FUN_10002838`)

Every LPDU begins with `[LI: 1B] [LPDU_Type: 1B] ...` where `LI` is the header length excluding the `LI` byte itself.

| LPDU | Wire Type Byte | Notes (`OTLib_AR2.pef`) |
|---|---|---|
| **`LR`** (Link Request) | `0x01` | Sent by Originator (Client) first; Answerer (Server) replies with negotiated `LR` |
| **`LD`** (Link Disconnect) | `0x02` | TLV `0x01` (len 1): reason code (`1`=protocol lvl, `2`=incompatible params, `3`=protocol error, `4`=retry limit, `5`=inactivity, `255`=user-initiated); optional TLV `0x02` user code |
| **`LT`** (Link Transfer) — **Server → Client (Answerer)** | **`0x04`** | Answerer (`isOriginator == 0` at `+0xa1`) transmits `0x04` and **ONLY accepts `0x84`** (`FUN_100020ec`)! |
| **`LT`** (Link Transfer) — **Client → Server (Originator)** | **`0x84`** (bit 7 = 1!) | Originator (`isOriginator == 1` at `+0xa1`) transmits **`0x84`** and **ONLY accepts `0x04`** (`FUN_100020ec`)! |
| **`LA`** (Link Acknowledgement) | `0x05` | Carries `N(R)` (last in-order received `LT` seq) and `N(k)` (credit window) |
| **`LN`** / **`LNA`** (Link Attention) | `0x06` / `0x07` | Attention / Attention Ack |

**CRITICAL:** In `FUN_100020ec` and `FUN_100000c0`, Apple sets bit 7 (`0x80`) on `LT` frames originated by the dial-in client (`isOriginator == 1`). Any server that only checks `type == 0x04` drops 100% of client `LT` frames!

### 3.4 `LR` Parameter Negotiation (`FUN_100018cc`, `FUN_100033bc`, `FUN_10003684`)

`LR` format: `[LI] [0x01] [0x02 (Constant Param 1)] [TLV ...]`. Jump table in `PackedData + 0x398` (types `1..14`):

| TLV Type | Name | Encoding | Apple `OTLib_AR2.pef` Behavior |
|---:|---|---|---|
| `0x01` | Constant Parameter 2 (Protocol Level) | 6 bytes: `01 00 00 00 00 FF` | Skipped / validated (`0x100019c0`) |
| `0x02` | Framing Mode | 1 byte (`0x02` octet-oriented, `0x03` bit-oriented) | Negotiated (`0x100019d0`) |
| `0x03` | Window Size `k` | 1 byte (Apple default: **`8`**) | `min(local_k, peer_k)` (`0x10001a24`) |
| `0x04` | Max Info Field Length `N401` | **2 bytes LITTLE-ENDIAN** (default `0x40 0x00` = 64, or `0x00 0x01` = 256) | `min(local_N401, peer_N401)` (`0x10001a94`) |
| `0x08` | Data Phase Optimization | 1 byte bitmask: bit 0 (`0x01`) = 256B info field, bit 1 (`0x02`) = **fixed 3-byte LT/LA headers** | Apple proposes `0x03` (`0x10001b30`). When bit 1 (`0x02`) is negotiated (`+0x36 != 0`), **`LT` uses 3-byte fixed header `[0x02, 0x84/0x04, N(S)]`** (seq at byte 2) and **`LA` uses 4-byte fixed header `[0x03, 0x05, N(R), N(k)]`**! When bit 1 is 0, TLV headers are used (`LT`: `[0x04, 0x84/0x04, 0x01, 0x01, N(S)]`; `LA`: `[0x07, 0x05, 0x01, 0x01, N(R), 0x02, 0x01, N(k)]`). |
| `0x09` | MNP5 / V.42bis Compression (legacy) | 1 byte bitmask (`0x10`=2048, `0x08`=1024, `0x04`=512 V.42bis; `0x02`=MNP5) | `0x10001b5c..0x10001c54`; disabled if server omits TLV 9 & TLV 14 in `LR` reply! |
| `0x0E` | V.42bis Compression Parameters | 4 bytes: `03 00 08 FA` (dir=3, 2048 codewords, maxStr=250) | `0x10001c58`; optional — omitting TLV `0x0E` in server `LR` reply cleanly disables V.42bis compression (`FUN_10006870`/`FUN_1000741c`). |
| Other | Unknown TLVs (`5..7, 10..13, >14`) | `[type][len][val...]` | Gracefully skipped (`0x10001d84`). |

### 3.5 3-Way Handshake, Timers, & AR2 Stream Packetization (`FUN_10001210..14f8`, `FUN_10002290`, `FUN_10002838`, `FUN_10003bf8`)

- **3-Way Handshake**:
  1. Client (Originator) → Server: `LR` (retries every **3,000 ms**, max **15** retries).
  2. Server (Answerer, waiting up to **40,000 ms** for initial `LR`) → Client: negotiated `LR`, transitions to state `1` (waiting for `LA`).
  3. Client → Server: `LA(N(R)=0, N(k)=k)` → BOTH sides transition to state `2` (`established`).
- **Retransmit & Keepalive Timers** (`FUN_10001210`, `FUN_10001408`, `FUN_100014f8`):
  - `LT` retransmit (`T401`): **2,000 ms** (≥38,400 bps), **3,000 ms** (19,200–38,399 bps), **4,000 ms** (<19,200 bps); max **32** retries before `LD(reason=4)`.
  - Delayed `LA` ACK (`T402`): **1,000 ms** (≥38.4k) / **1,500 ms** (19.2k–38.4k) / **2,000 ms** (<19.2k).
  - Link inactivity timeout (`T403`): **180,000 ms** (3 minutes) → `LD(reason=5)`.
- **Upper-Layer Framing inside `OTLib$AR2`** (`FUN_10002838`, `FUN_10003bf8`):
  - `OTLib$AR2` itself prepends the **2-byte big-endian packet length** (`UInt16`, max `5000` bytes) to every upper-layer ARAP packet before splitting across `LT` payloads (and reassembles 2-byte length-prefixed ARAP packets on receive).

---

## 4. ARAP 1.0 & 2.0 Wire Protocol (`OTLib_ARAP.pef`, `OTLib_ARAPSecurity.pef`, `OTLib_ServerFwd.pef`)

Decompiled in full from ARA 3.1.3 `OpenTpt Remote Access` `cd11` #11 (`OTLib$ARAP`, 74,192 B, all 463 functions), `cd47` #47 (`OTLib$ARAPSecurity`), and `cd21` #21 (`OTLib$ServerFwd`).

### 4.1 Phase 1: Pre-Handshake 22-Byte Startup Greeting Packet (`FUN_100051f4` & `FUN_10005c4c`)

Immediately after `OTLib$AR2` reaches state `2` (`established`), **BEFORE any ARAP internal commands (`0x0001` `SRVRVERSION`, etc.) are sent**, BOTH sides exchange a **22-byte (`0x16`) Startup Packet** (wrapped in the 2-byte AR2 packet length `0x00 0x16`, with **NO ARAP flags byte**):

| Offset | Size | Field | Client → Server (`FUN_100051f4`) | Server → Client (`FUN_10005c4c`) |
|---:|---:|---|---|---|
| `0` | 2 | `packetType` (`UInt16` BE) | **`0x0001`** (Request) | **`0x0002`** (Reply, patched via `FUN_100052bc(buf, 2)`) |
| `2` | 2 | `result` (`Int16` BE) | `0x0000` | `0x0000` |
| `4` | 4 | `protocolVersion` (`UInt32` BE) | **`0x02002008`** (ARAP 2.0) or **`0x01008000`** (ARAP 1.0) | Echoes accepted version (`0x02002008` or `0x01008000`) |
| `8` | 14 | `protocolString` (Pascal string) | **`0x0D "Remote Access"`** (`0d 52 65 6d 6f 74 65 20 41 63 63 65 73 73`) | **`0x0D "Remote Access"`** |

- `FUN_10005c4c` validates `result == 0`, `version == 0x01008000 || version == 0x02002008`, and exact Pascal string equality (`FUN_100106e4`) against `"\x0dRemote Access"` (`PackedData + 0x68d`).
- Upon sending/receiving the `0x0002` reply, the stream transitions to ARAP handshake mode (`FUN_10002790(this, 0x0e)`), and the **Server** enters FSM state `0x0e` (`FUN_1000befc`) and transmits **`SRVRVERSION` (`0x0001`)**.

### 4.2 Outer ARAP Packet Flags Byte (`FUN_1000533c`, `FUN_10005820`, `FUN_100101c0`, `FUN_100103a8`) — **BIT 6 IS INVERTED IN AFTERTALK!**

Every packet AFTER the 22-byte startup greeting begins with a **1-byte Flags field**:

| Bit | Mask | Real Apple `OTLib_ARAP.pef` Meaning | AfterTalk `ARAPWire.swift` |
|---:|---:|---|---|
| Bit 6 | `0x40` | **`1` = AppleTalk Data Packet**, **`0` = ARAP Internal Control Packet** (`FUN_100103a8`: `if (isData) flags = 0x40; *p = flags \| 0x10`) | **COMPLETELY INVERTED!** (`ARAPWire.swift:56` defines `flagInternal = 0x40`!) |
| Bit 5 | `0x20` | Smart Buffering token reference (compressed chunk) | Not modeled |
| Bit 4 | `0x10` | Last / Complete packet (`1` = last segment; always set on uncompressed packets) | `0x10` (`MATCH`) |
| Bit 3 | `0x08` | Smart Buffering offset/length sub-range present (when bit 5 = 1) | Incorrectly labeled `flagSmartBuffered` |
| Bit 2 | `0x04` | Smart Buffering: insert current chunk into history dictionary | Not modeled |
| Bit 1 | `0x02` | Smart Buffering: insert entire reconstructed packet into history dictionary | Not modeled |

Therefore, on the wire:
- **ARAP Internal Control Packet flags byte = `0x10`** (NOT `0x50`!)
- **Uncompressed AppleTalk Data Packet flags byte = `0x50`** (`0x40 | 0x10`, NOT `0x10`!)
- Note: Setting `sendBufSz = 0` and `recvBufSz = 0` in `STARTINFOFROMSERVER` (`0x0006`) cleanly disables Smart Buffering (`FUN_100103a8` checks `*param_1 != 0`), so the Mac sends only uncompressed `0x50` data packets!

### 4.3 Reliable Stop-and-Wait ARAP Internal Control Header (`FUN_10006c80`, `FUN_10006f4c`, `FUN_10007120`)

Every ARAP internal control packet (`flags == 0x10`) has a **4-byte header** with a **per-direction sequence number** and **mandatory explicit ACK**:

```
Byte 0:   0x10        (Flags: Internal=0, Last=1)
Byte 1:   seqNum      (UInt8, starts at 0, increments by 1 mod 256 per command sent)
Bytes 2-3: opcode     (UInt16 BE: 0x0000 = ACK for seqNum, 0x0001..0x0019 = Command)
Bytes 4+: payload     (Command-specific body)
```

- **Mandatory ACK (`0x0000`)**: On receiving any command (`opcode != 0x0000`) with `seqNum == expectedSeq`, the receiver MUST immediately send a 4-byte ACK packet: **`[0x10, seqNum, 0x00, 0x00]`** (`FUN_10007120`).
- **Retransmission**: The sender starts a **2,000 ms** timer on each unACKed internal command and retransmits up to **120** times until `[0x10, seqNum, 0x00, 0x00]` arrives (`FUN_10006f4c` / `FUN_10007318`).
- **Sequence reset**: `CALLBACK_START` (`0x0011`) resets both send and receive sequence numbers to `0` (`FUN_10006c4c`).

### 4.4 Complete ARAP 2.0 Internal Command Table (`FUN_10007554` Jump Table @ `PackedData + 0x6a0`)

All 25 opcodes (`0x0001..0x0019`) were recovered verbatim from `FUN_10007554`, `FUN_1000abd8` (states `0x00..0x18`), and `OTLib_ARAPSecurity.pef`:

| Opcode | Dir | Name & Function | Total Size | Exact Wire Payload Layout (Offsets from Byte 0 = `0x10`) |
|---:|---|---|---:|---|
| `0x0000` | Bidir | `INTERNAL_ACK` (`FUN_10007120`) | 4 B | `[10][seq][00 00]` |
| `0x0001` | S→C | `SRVRVERSION` (`FUN_10009d9c`) | 12 B | `[hdr 4B] [lowVersion: u32 = 0x02002008 (+4)] [highVersion: u32 = 0x02002008 (+8)]` |
| `0x0002` | C→S | `REMOTEVERS` (`FUN_10009608`, `FUN_10008b64`) | 10 B | `[hdr 4B] [chosenVersion: u32 = 0x02002008 (+4)] [result: i16 (+8: 0 or -5820 = 0xE944)]` |
| `0x0003` | S→C | `AUTH_CHALLENGE` (`FUN_10009e7c`) | 20 B | `[hdr 4B] [authType: u32 = 1 (+4)] [serverRand: 8B (+8..+15)] [serverAccessFlags: u32 (+16)]` |
| `0x0004` | C→S | `AUTH_REQUEST` (`FUN_100096f4`, `FUN_10008c10`) | 58 B | `[hdr 4B] [result: i16 (+4)] [clientRand: 8B (+6..+13)] [DES_enc(serverRand): 8B (+14..+21)] [isGuest: u16 (+22: 1=guest, 0=user)] [userName: 34B Pascal str (+24..+57; "<Guest>" if guest)]` |
| `0x0005` | S→C | `AUTH_RESULT` (`FUN_1000a014`, `FUN_10008228`) | 16 B | `[hdr 4B] [result: i16 (+4: 0=OK, -5822=0xE942 bad auth, -5826=0xE93E)] [DES_enc(clientRand): 8B (+6..+13)] [retryAction: u16 (+14: 0=OK, 1=fail/disconnect, 2=retry)]` |
| `0x0006` | S→C | `STARTINFOFROMSERVER` (`FUN_1000a3c8`) | 100 B | `[hdr 4B] [sendBufSz: u32 (+4)] [recvBufSz: u32 (+8)] [serverNet: u16 (+12)] [serverNode: u16 (+14)] [maxConnectSec: u32 (+16, 0xFFFFFFFF=unlimited)] [appearNet: u16 (+20)] [appearNode: u16 (+22)] [serverZone: 34B PStr (+24)] [serverName: 34B PStr (+58)] [opt1: u32 = 1 (+92)] [opt2: u32 = 1 (+96)]` |
| `0x0007` | C→S | `STARTINFOFROMREMOTE` (`FUN_10009a30`, `FUN_10009114`) | 24 B | `[hdr 4B] [sendBufSz: u32 (+4)] [recvBufSz: u32 (+8)] [clientNet: u16 (+12)] [clientNode: u16 (+14)] [opt1: u32 = 1 (+16)] [opt2: u32 = 1 (+20)]` |
| `0x0008` | S→C | `ZONELISTINFO` (`FUN_1000a738`, `FUN_10008880`) | Var | `[hdr 4B] [isLast: u8 (+4: 1=last, 0=more)] [concatenated Pascal zone strings...]` |
| `0x0009` | Bidir | `TICKLE` (`FUN_1000a968`, `FUN_10009480`) | 10 B | `[hdr 4B] [net: u16 (+4)] [timeLeftSeconds: u32 (+6, 0xFFFFFFFF=unlimited)]` (sent every **20,000 ms**!) |
| `0x000A` | S→C | `TIMELEFT` (`FUN_10007b44`) | 8 B | `[hdr 4B] [secondsLeft: u32 (+4)]` (sent as warning when `< 141`s = `0x8d` remain) |
| `0x000B` | S→C | `TIMERESET` (`FUN_10007c18`) | 8 B | `[hdr 4B] [secondsLeft: u32 (+4)]` |
| `0x000C` | Bidir | `AUTH_CANCEL` / Error (`FUN_1000996c`) | 6 B | `[hdr 4B] [errorCode: i16 (+4)]` |
| `0x000D` | S→C | `SERVER_FEATURE_INFO` (`FUN_1000a18c`) | 24 B | `[hdr 4B] [featureFlags: u32 (+4)] [minPWLen: u8 (+8)] [pad: u8 (+9)] [pwExpireDays: u16 (+10)] [reserved: 12B]` — **sent right after `AUTH_RESULT` (`0x0005`) before `STARTINFOFROMSERVER` (`0x0006`)!** |
| `0x000E` | S→C | `CHANGE_PW_STATUS` | 6 B | `[hdr 4B] [status: i16 (+4)]` |
| `0x000F` | C→S | `CHANGE_PASSWORD` (`FUN_10009bd4`) | 70 B | `[hdr 4B] [0: u16 (+4)] [DES_enc(oldPW, 32B) (+6)] [DES_enc(newPW, 32B) (+38)]` |
| `0x0010` | S→C | `CHANGE_PW_RESULT` | 6 B | `[hdr 4B] [result: i16 (+4)]` |
| `0x0011` | S→C | `CALLBACK_START` (`FUN_1000a7a0`) | 4 B | `[hdr 4B]` — server hangs up, calls client back, resets seq to 0, then resumes at `STARTINFOFROMSERVER` (`0x0006`) |
| `0x0012` | S→C | `SERVER_MESSAGE` (`FUN_10007adc`) | Var | `[hdr 4B] [message text]` |
| `0x0013..0x0019` | Bidir | 3rd-Party Security Module (`OTLib_ARAPSecurity.pef`) | Var | Security module list, selection, opaque auth challenge/response, completion |

**Note on Disconnect & Idle Timeout:** There is **NO** `0x000A` Disconnect command in ARAP (`0x000A` is `TIMELEFT`!). Clean disconnect is signaled at the `AR2`/MNP4 layer via **`LD`** (`FUN_10004b14`), and idle timeout is enforced by the server sending `TIMELEFT` (`0x000A`) warnings and tearing down the AR2 link via `LD(reason=255)` / `LD(reason=5)` when expired.

### 4.5 Exact DES Challenge-Response Key Transform (`FUN_1000d1ec`, `FUN_1000d4dc`, `FUN_1000df1c`, `FUN_1000e0ac`)

**PROVEN BIT-EXACT BY EMULATING `OTLib_ARAP.pef` AGAINST STANDARD FIPS 46-3 DES:**

1. **Password Extraction & Padding (`FUN_1000de68` called from `FUN_1000df1c` / `FUN_1000e0ac`)**:
   - The user's password (MacRoman Pascal string) is **truncated to 8 bytes** and **null-padded (`0x00`) on the right** to exactly 8 bytes.
2. **Key Transform (`FUN_1000d4dc(local_84 + 1, keySchedule, 2)`) — 1-BIT LEFT SHIFT REQUIRED!**:
   - Both `FUN_1000df1c` (encrypt) and `FUN_1000e0ac` (decrypt) pass **`param_3 = 2`** to `FUN_1000d4dc`.
   - At `0x1000d510..0x1000d54c`, because `param_3 > 1`, Apple shifts each 32-bit half of the 8-byte key **left by 1 bit** (`rlwinm r10, r10, 1, 0, 30` and `rlwinm r3, r3, 1, 0, 30` — direct port of 68k `LSL.L #1`), then applies standard DES PC-1 (`PackedData + 0x7f0`, which omits LSB bit 0 of every byte as parity).
   - Because PC-1 discards bit 0 of every byte, this produces the **EXACT SAME 56-bit DES key as per-byte `key[i] = byte << 1`** (identical to AFP **2-Way Randnum** `PasswordKeyPreparer.prepareTwoWayKey`!), even for 8-bit MacRoman characters with bit 7 set!
3. **Cipher Mode & Mutual Verification (`FUN_10008228`, `FUN_10008ec8`, `FUN_100096f4`, `FUN_1000a014`)**:
   - Standard **FIPS 46-3 DES ECB** (no IV, 8-byte blocks, zero-padded to multiple of 8 bytes).
   - **2-Way Mutual Authentication**:
     - Client encrypts `serverRand` (from `0x0003`) with `DES_ECB_Enc(pw << 1, serverRand)` and sends it + fresh `clientRand` in `0x0004` (`AUTH_REQUEST`).
     - Server verifies by decrypting (`FUN_1000e0ac`) and comparing against `serverRand` (`FUN_10008ec8`), then encrypts `clientRand` with `DES_ECB_Enc(pw << 1, clientRand)` and returns it in `0x0005` (`AUTH_RESULT`).
     - Client verifies server's response by decrypting (`FUN_1000e0ac`) and comparing against `clientRand` (`FUN_10008228`).
   - **Guest Login**: When `isGuest == 1` (`userName == "<Guest>"`), DES verification is skipped; server returns `result = 0`, `retryAction = 0`.
4. **Verified Bit-Exact Test Vectors** (plaintext `0123456789abcdef`, verified directly from `OTLib_ARAP.pef` tables `PC1`/`PC2`/`FP`/`PBOX`/`SBOX` vs `openssl enc -des-ecb -nopad`):

| Password | 8-Byte Key (`byte << 1`) | Apple `OTLib_ARAP.pef` (`mode=2`) Ciphertext | Wrong No-Shift (`prepareRegularKey`) Ciphertext |
|---|---|---|---|
| `"password"` | `e0 c2 e6 e6 ee de e4 c8` | **`555f1c40adfb14f9`** | `51d28d0abee7e863` (FAILS!) |
| `"secret"` | `e6 ca c6 e4 ca e8 00 00` | **`53765f7e8e61fb5d`** | `446cab55e5a1d622` (FAILS!) |
| `"12345678"` | `62 64 66 68 6a 6c 6e 70` | **`0876bc113a6dfd31`** | `46a7ce2d647f39f5` (FAILS!) |
| `""` (empty) | `00 00 00 00 00 00 00 00` | **`617b3a0ce8f07100`** | `617b3a0ce8f07100` |
| `"\x81\x82\x83\x84\x85\x86\x87\x88"` | `02 04 06 08 0a 0c 0e 10` | **`5523c7be986a4202`** | `56cb979ee4f822d2` (FAILS!) |

### 4.6 DDP Packet Encapsulation & Server-Side NBP/RTMP/ZIP Forwarding (`OTLib_ARAP.pef` & `OTLib_ServerFwd.pef`)

1. **ARAP Data Packet Wire Format (`FUN_1000533c`, `FUN_10005820`)**:
   - **Always Long DDP (`lapType = 0x02`)** preceded by a 4-byte prefix: **`[0x50] [0x00] [0x00] [0x02] [Long DDP Header 13B + Payload]`** (the two LLAP node bytes are fixed `0x00 0x00`, NOT `destNode, srcNode` — though on receive `FUN_10005820` simply skips the 4 bytes `+4`, so `0x00 0x00` is canonical).
   - Max DDP length is 599 bytes (`586` data + `13` header).
2. **Server-Side Filtering (`OTLib_ServerFwd.pef` `FUN_10003bf4`, `FUN_10003e28`, `FUN_10003fe4`, `FUN_10004604`)**:
   - **Outbound (Network → Dial-in Client, `FUN_10003e28`)**:
     - **MUST drop RTMP broadcasts** (`destNode == 0xFF && ddpType == 1`) so the slow serial link is never flooded by 10-second RTMP routing tables!
     - Drops packets whose source net/node matches the client's own assigned address (echo suppression, `FUN_10004f90`).
     - For NBP (`ddpType == 2`, `FUN_10003fe4`): converts `BrRq` (`1`) → `LkUp` (`2`), filters by client's allowed zone table, and rewrites the zone field to `"*"` before forwarding to the dial-in Mac.
   - **Inbound (Dial-in Client → Network, `FUN_10003bf4`, `FUN_10004604`)**:
     - For NBP `BrRq`/`LkUp`: in "entire network" mode with a router, rewrites to `BrRq` (`1`) addressed to the router and replaces empty/`"*"` zone with the server's local zone (`FUN_100049b8`); in "this Mac only" mode, rewrites to `LkUp` (`2`) addressed strictly to the server's own net/node and drops all non-server packets.
   - **Zone Discovery**: The server delivers the full zone list via `ZONELISTINFO` (`0x0008`) during handshake (chunked with `isLast = 0/1`), AND also services live ZIP/GetZoneList ATP queries over DDP.

---

## 5. Comprehensive Diff Table vs AfterTalk `Libraries/ARAPServer/`

Audited against `Libraries/ARAPServer/` at commit `20b484e` (PR #123 on `origin/main`).

| # | Layer / Feature | Real Classic Mac OS (`OTLib$AR2`/`ARAP`/`ServerFwd` & Apple CCLs) | AfterTalk `Libraries/ARAPServer/` (File & Line) | Status |
|---:|---|---|---|---|
| 1 | **AT Multi-Part Dial (`ATD...;`)** | Trailing `;` returns **`OK\r\n`** (command state, 61× in stock CCLs) | `ATModemResponder.swift:302-315` sets `shouldConnect = true` unconditionally on `ATD` | **MISMATCH — FIX REQUIRED** |
| 2 | **AT Extended Modifiers & Bare `%C0`** | Stock CCLs send `%A2=95`, `@B0=2`, `at>vdl`, and bare `%C0\r` (`Apple Personal Modem` L91) | `ATModemResponder.swift:347-388` rejects `=`, `@`, `>`, `*`, `+`, and non-`AT` lines with `ERROR` | **MISMATCH — FIX REQUIRED** |
| 3 | **AT Null-Modem Auto-Detect Bytes** | Null-modem ARA clients immediately transmit `0x01 0x1B 0x02` (`SOH ESC STX`) | `ATModemResponder.swift:186-218` sniffs for `0x16 0x10 0x02` (`SYN DLE STX`) | **MISMATCH — FIX REQUIRED** |
| 4 | **AT `+++` Online Escape (`@HANGUP`)** | 56/60 stock CCLs send `+++` then `ATH\r` + `AT&F\r` | `ATModemResponder.swift:167-178` forwards all `.onlineData` bytes without `+++` guard detection | **MISSING** (Low priority if `LD` drops link) |
| 5 | **AR2/MNP4 Frame Delimiters & Escape** | Start **`0x01 0x1B 0x02`** (`SOH ESC STX`), Escape **`0x1B`** (`1B 1B`), End **`0x1B 0x03`** (`ESC ETX`) (`OTLib_AR2.pef` `FUN_100004f4`) | `MNP4Framing.swift:28-42` uses `0x16 0x10 0x02` (`SYN DLE STX`), `0x10` (`DLE`), `0x10 0x03` (`DLE ETX`) | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 6 | **AR2/MNP4 CRC-16 FCS** | Reflected CRC-16-IBM (`0xA001`), init `0x0000`, covers unstuffed LPDU + `0x03`, wire LSB-first | `MNP4Framing.swift:47, 94-112, 165-172` | **MATCH** |
| 7 | **AR2/MNP4 `LT` Type Direction Bit** | Client→Server sends **`0x84`** (bit 7 set); Server→Client sends **`0x04`** (`FUN_100000c0`, `FUN_100020ec`) | `MNP4Framing.swift:357, 622-667` only accepts `0x04` → drops 100% of client `LT` frames | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 8 | **AR2/MNP4 `LR` TLV 4 (`N401`) & TLV 8** | TLV 4 is 2-byte LE; TLV 8 bit 1 (`0x02`) enables 3-byte fixed `LT` / 4-byte fixed `LA` headers (`FUN_100018cc`, `FUN_10002838`) | `MNP4Framing.swift:599-667` decodes TLV 4 LE & TLV 8 fixed headers correctly | **MATCH** (verify TLV `0x0E` V.42bis is safely skipped — yes, falls into default skip) |
| 9 | **AR2/MNP4 3-Way Handshake & Timers** | Server stays in Wait-`LA` after replying `LR`; `LT` retransmit 2–4s (32 retries), inactivity 180s | `MNP4Framing.swift:770-937` implements 3-way `LR`→`LR`→`LA` handshake | **MATCH** (adjust `retransmitInterval` default to 2–3s and max retries to 32) |
| 10 | **ARAP 22-Byte Startup Greeting Packet** | Mandatory `[00 01 / 00 02][00 00][02002008 / 01008000][\x0dRemote Access]` before any internal commands (`FUN_100051f4`, `FUN_10005c4c`) | Completely absent from `ARAPWire.swift` & `ARAPSession.swift` | **MISSING — FIX REQUIRED (CATASTROPHIC)** |
| 11 | **ARAP Version Constants** | ARAP 1.0 = **`0x01008000`**, ARAP 2.0 = **`0x02002008`** (`FUN_10005c4c`, `FUN_10009d9c`) | `ARAPWire.swift:33-37` uses invented `0x00010001` and `0x00010002` | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 12 | **ARAP Outer Flags Byte (Bit 6 `0x40`)** | Internal = **`0x10`** (bit 6 = 0); Uncompressed Data = **`0x50`** (bit 6 = 1) (`FUN_100103a8`) | `ARAPWire.swift:56-65` has Internal = `0x50`, Data = `0x10` (**100% INVERTED!**) | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 13 | **ARAP Internal Control 4-Byte Header & ACK (`0x0000`)** | `[0x10][seqNum: 1B][opcode: 2B BE]` + mandatory `[0x10, seq, 0x00, 0x00]` ACK for every command (`FUN_10006c80`, `FUN_10007120`) | `ARAPWire.swift:456-565` uses `[0x50][opcode: 2B BE]` with NO `seqNum` byte and NO `0x0000` ACK | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 14 | **ARAP Internal Opcodes `0x0006`/`0x0007`/`0x000A`/`0x000D`** | `0x0006` = `STARTINFOFROMSERVER` (S→C, 100B), `0x0007` = `STARTINFOFROMREMOTE` (C→S, 24B), `0x000A` = `TIMELEFT`, `0x000B` = `TIMERESET`, `0x000D` = `SERVER_FEATURE_INFO` (24B, required after `0x0005`!) | `ARAPWire.swift:92-113, 475-710` swaps `0x0006`/`0x0007`, uses `0x000A` for `disconnect`, omits `0x000D`, and uses completely different payload layouts for `0x0001..0x0009` | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 15 | **DES Challenge-Response Key Transform** | 8B null-padded MacRoman password **LEFT-SHIFTED BY 1 BIT** (`byte << 1`, `FUN_1000d4dc(..., 2)` — identical to AFP 2-Way Randnum!) + DES ECB | `ARAPWire.swift:720-723` calls `PasswordKeyPreparer.prepareRegularKey(password)` (**NO left shift!**) | **MISMATCH — FIX REQUIRED (CATASTROPHIC)** |
| 16 | **ARAP Data Packet 3-Byte LLAP Prefix** | `[0x50][0x00][0x00][0x02][Long DDP 13B + Data]` (`FUN_1000533c`, `FUN_10005820`) | `ARAPWire.swift:773-790` writes `[0x10][destNode][srcNode][0x02][Long DDP]` (wrong flags `0x10`; LLAP nodes should be `0x00, 0x00`) | **MISMATCH — FIX REQUIRED** |
| 17 | **Server-Side RTMP Broadcast Drop & NBP Zone Rewrite** | `OTLib_ServerFwd.pef` (`FUN_10003e28`, `FUN_10003fe4`, `FUN_10004604`) drops RTMP broadcasts (`destNode==0xFF && ddpType==1`) and rewrites NBP `BrRq`↔`LkUp` & `"*"` zone | `ARAPRouterPort.swift:117-140` forwards all broadcasts including RTMP to dial-in clients without NBP rewrite/filtering | **MISSING — FIX REQUIRED** |
| 18 | **Smart Buffering & V.42bis Compression** | Optional: negotiated via `STARTINFOFROMSERVER` `sendBufSz`/`recvBufSz` and `LR` TLV `0x09`/`0x0E` | Not implemented; cleanly disabled by sending `sendBufSz = recvBufSz = 0` in `0x0006` and omitting TLV `0x09`/`0x0E` in `LR` reply | **MATCH (Safe to Disable)** |
| 19 | **Callback (`0x0011`) & Password Change (`0x000F`)** | Supported in `OTLib_ARAP.pef` (`FUN_1000a7a0`, `FUN_10009bd4`) | Not implemented | **MISSING (Optional Server Features)** |

---

## 6. Recommended Fix Order for `Libraries/ARAPServer/`

1. **`MNP4Framing.swift` & `ATModemResponder.swift`**: Switch frame delimiters from `0x16 0x10 0x02` / `0x10` / `0x10 0x03` to Apple `AR2` **`0x01 0x1B 0x02` / `0x1B` / `0x1B 0x03`**; accept client **`LT = 0x84`** while sending server **`LT = 0x04`**; fix `ATD...;` trailing semicolon to return `OK\r\n` and accept extended AT modifiers (`=`, `@`, `>`, `*`, `+`, bare `%C0`).
2. **`ARAPWire.swift` & `ARAPSession.swift`**:
   - Add the **22-byte Startup Greeting** exchange (`0x0001`/`0x0002`, `0x0000`, `0x02002008`/`0x01008000`, `"\x0dRemote Access"`).
   - Flip bit 6 (`0x40`): **Internal = `0x10`**, **Data = `0x50`**.
   - Implement the **4-byte reliable internal header** `[0x10][seqNum][opcode: u16 BE]` with mandatory `[0x10, seqNum, 0x00, 0x00]` ACK & 2s retransmit.
   - Update all internal command payloads (`0x0001..0x000D`, fixing `0x0006`/`0x0007` swap, adding `0x000D` `SERVER_FEATURE_INFO`, changing `0x000A` to `TIMELEFT`, and using MNP4 `LD` for disconnect).
   - Switch `ARAPAuthCrypto.deriveDESKey(from:)` from `PasswordKeyPreparer.prepareRegularKey` to **`PasswordKeyPreparer.prepareTwoWayKey`** (1-bit left shift per byte) and add unit tests using the bit-exact test vectors in §4.5!
   - Emit `[0x50, 0x00, 0x00, 0x02]` prefix on outbound ARAP data packets.
3. **`ARAPRouterPort.swift`**: Drop outbound RTMP broadcasts (`destNode == 0xFF && ddpType == 1`) and add NBP `BrRq`↔`LkUp` & `"*"` zone translation per `OTLib_ServerFwd.pef`.
4. **Live Interop Test**: Verify against a real Mac OS 8.6 / 9.2.2 VM in QEMU using stock `Null Modem 57600` and `Apple Personal Modem` / `Hayes Optima 288` CCLs over serial-over-TCP.
