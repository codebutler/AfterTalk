# Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2) `NetCommander` Wire Protocol Reference

> **Status:** Byte-accurate wire protocol specification implemented in `Sources/AppleNetworkAssistant/` (`ANACrypto.swift`, `ANAWire*.swift`, `ANAFramebuffer.swift`, `ANAClient.swift`), with a test agent in `Tests/TestSupport/ANAMockClientAgent.swift`, derived directly from reverse engineering authentic Apple ANA 3.6.1, ANA 4.0.1/4.0.3, ARD 1.0, and ARD 1.2 (Classic Mac OS 8.1–9.2 & Mac OS X) binaries.

---

## 1. Historical & Architectural Context

**Apple Network Assistant** (ANA 3.6–4.0) and **Apple Remote Desktop 1.0–1.2** share the exact same codebase and wire protocol — internally named **`NetCommander`** (ARD 1.0/1.2 `version.plist` retains `ProjectName = NetworkAssistant`, and Classic client extensions share creator `'mcp '` and Gestalt selectors `'mcp2'`/`'trns'`).

Supported transports and dialects:
- **AppleTalk DDP** (Classic Mac OS 7.6–9.2): raw DDP (`OTOpenEndpoint("ddp")`) on **static socket `0x27` (39)**, **DDP protocol type `0xAF` (175)**, discovered via NBP entity type **`"MLS 2.0"`** (`<ComputerName>:MLS 2.0@*`).
- **IPv4 UDP** (ANA 3.6–4.0 & ARD 1.0–1.2 Classic & Mac OS X): **UDP port `3283` (`0x0CD3`)** ONLY (max `1450` B payload; TCP 3283 and RFB/VNC 5900 were introduced later in ARD 2.0).

---

## 2. Transports, Discovery & Framing

### 2.1 AppleTalk NBP & DDP
- **NBP Entity Type:** `"MLS 2.0"` (`STR# 160` #1 in `Network Assistant Startup` & `Remote Desktop Startup`; `STR# 1020` #1 in `Network Assistant 4.0.1` Admin; *"MLS"* = *Macintosh Lab Services*).
- **DDP Socket:** Static socket **`0x27` (39)** (`PROC 600` `FUN_100027a0`).
- **DDP Protocol Type:** **`0xAF` (175)** (`PROC 600` `FUN_100012dc` → `FUN_100032dc`).
- **DDP Max NetCommander Payload:** `582` bytes (`586 - 4`; default screen/file chunk `512` B).

### 2.2 IPv4 UDP Port 3283 (`0x0CD3`)
- **UDP Port:** `3283` (`'UDP '` resource ID `128` on Classic; hardcoded `0x0C, 0xD3` in `ARD Agent` `FUN_00006374`).
- **UDP Max NetCommander Payload:** `1450` bytes (`0x5AA`; default screen/file chunk `1400` B).

### 2.3 4-Byte Datagram Envelope & `0x0000` RPC Reply Channel
Identical across DDP (`0xAF`) and UDP (`3283`):

| Offset | Size | Type | Field | Description |
|-------:|-----:|------|-------|-------------|
| `+0..+1` | 2 | `UInt16` BE | `handlerID` | Opcode / Handler ID (`0x0000..0x0045`, `0x1388`, `0x7D00..0x7D02`) |
| `+2..+3` | 2 | `UInt16` BE | `payloadLength` | Exact byte length of `payload` following this 4-byte header |
| `+4..` | `N` | bytes | `payload` | Opcode-specific big-endian body |

Synchronous replies are returned on **`handlerID = 0x0000`** with payload `[echoedReqOpcode: UInt16 BE][replyBody...]`, where `replyBody` commonly begins with a 2-byte `Int16` BE status code (`0`=OK, `0x13`=no privs, `0x14`=busy, `0x18`=sharing, `0x1D`=disallowed, `0x1E`=screen locked, `0x20`=in use, `0x21`/`0x22`=no sleep/wake, `-6409`=unauthenticated, `-6410`=no password/locked out, `-6411`=unsupported auth tier).

---

## 3. Unauthenticated Discovery & Status Beacons

- **`0x15` → `0x06` (IP Subnet Discovery, 42 B):** Admin sends `0x15` (`[0x01]` backoff broadcast or `[0x02]` immediate unicast); agent replies with `42` B (`[0x0001][ipv4: BE32][netmask: BE32][Str31 computerName]`) on `0x06` (broadcast) or `0x0000` echoing `0x15` (direct).
- **`0x14` → `0x01` (Workstation Status Beacon, 226 B):** Admin sends `0x14` (`[priority: 1..3]`); agent replies on `0x01` with `226` B (`0xE2`) carrying version tag `0x002E`, activity code (`+36`), frontmost app (`+40`) + creator (`+72`), attention/busy flags (`+76..+77`), lastError (`+78`, `0x0012` if unauthenticated), active peer `NetAddress` (`+80`), user (`+90`), computer (`+122`), zone (`+154`), `naprivs` (`+186`), status flags (`+191`), admin `NetAddress` (`+196`), idle ticks (`+206`), client `vers 1` (`+210`), 6-byte Ethernet MAC (`+216`), and `Gestalt('sysv')` OS version (`+222`).

---

## 4. Four-Tier Authentication (`0x7D01` → `0x7D00` / `0x7D02`)

1. **Tier 1 — ARD 1.2 OS X (`0x012D` / `"DHEX"`):**
   - `0x7D01` (`24` B): `[0x012D]["DHEX"][18×0]` → replies `88` B (`[0x0000][g=23: BE32][Mb: 64 B][18×0]`).
   - 512-bit Diffie-Hellman using hardcoded 64-byte prime `P` (`ARD Agent @ 0x0004e67c`, `Remote Desktop @ 0x000865f0`).
   - Session key: `AES_key[0..15] = MD5(BN_bn2bin(S) zero-padded right to 64 B)`.
   - `0x7D00` (`226` B): `[Ma: 64 B][0x0000][AES-128-ECB(user[64] || pass[64]): 128 B][Str31 adminName]`.
   - Retains the AES-128-ECB key schedule to encrypt opcode `0x20` keyboard/mouse events (`48` B = 3 × 16 B blocks).
2. **Tier 2 — ARD 1.0 OS X (`0x006E`):**
   - `0x7D01` (`34` B: `0x006E` + 32 B C-string username) → `12` B (`0x006E` + 2-char UNIX `crypt()` salt + 8 B challenge).
   - `0x7D00` (`100` B: `Str31` user + 20 B `SHA-1(challenge8 || crypt(pass, salt)[0..<10])` + `Str31` admin + AT/IP addrs).
3. **Tier 3 — Classic ANA 4.0 & Classic ARD 1.0–1.2 (`0x0001` → `100`):**
   - `0x7D01` (`2` B: `0x0001`) → `6` B (`[0x0064][challenge: BE32]`).
   - `0x7D00` (`68` B): 4 × `UInt32` BE candidate `Hash32(be32(challenge ^ Hash32(MacRoman(pw))))` + `Str31` admin + AT/IP addrs + 8 B zero + **`"Mike"`** (`0x4D 0x69 0x6B 0x65`).
   - `Hash32` (`PROC 600` `FUN_10006554 @ 0x10006554`) uses seed `0x797531E5` and 32-bit PowerPC `slw` 6-bit shift semantics (`shift & 0x3F >= 32` yields `0`).
4. **Tier 4 — Classic ANA 3.x (`0x0001` → `1`):**
   - Identical to Tier 3, `64` B without the `"Mike"` trailer.
5. **Login Reply (`0x7D00` on `0x0000`, `56` B body across all tiers):** Status, matched `authHash`, AppleTalk address, IPv4, Ethernet MAC, `Str31` zone, and capability flags.
6. **Logout (`0x7D02`):** `0`-byte one-way datagram. Idle session timeout is `120` seconds (`0x2C` keepalive refreshes it).

---

## 5. Screen Sharing (`0x23`, `0x03`, `0x05`) & Input (`0x20`)

- **`0x23` Session Control (`542` B):** `sub=9` display query (returns QuickDraw `Rect`, color depth, busy flag, active viewers), `sub=1` start Observe/Control, `sub=3`/`6`/`7` stop, `sub=4` share screen, `sub=0x0C` dirty rect refresh.
- **`0x03` Framebuffer & Cursor Stream:**
  - `sub=0x0D`/`0x0E`: 28-byte header + **32×32 adaptive-palette RGB555 tiles** (`Remote Desktop` `FUN_00003244`) with **4,001-slot tile cache** (`0...4000`), fast solid (`word0 | 0x8000`), cache hit (`word1 | 0x8000` + `expectedTileIdx`), explicit solid (`word1 == 1`), 1-bpp (`word1 == 2`), 2-bpp (`word1 == 3..4`), 4-bpp (`word1 == 5..16`), 7-bit index + bit-7 repeat-2x RLE (`word1 == 17..256`), raw bit-15 2-pixel RLE RGB555 (`word1 == 0`), and mandatory **`0xFFFF` trailer**.
  - `sub=2`/`3`: Classic 1/2/4/8-bit scanline rect updates (`34`-byte header) paired with `sub=5` dynamic CLUT updates (8-bit splits across 512 B + 256 B chunks).
  - `sub=0x0B`/`0x0C`: Monochrome & color cursor updates; `sub=0x0F`: ARQ sync probe.
- **`0x05` 32-Packet Selective-Repeat ARQ (`22` B):** `status = 0x10` cumulative ACK or `0x12` selective NACK with 32-bit `missingBitmask` where bit `d` (`1 << d`) marks packet `seq - d` missing.
- **`0x20` Unified Mouse & Keyboard Input (`40` B cleartext Classic / `48` B AES-128-ECB ARD 1.2):** Carries Mac `EventRecord.what`, `message` (`0x00020000 | (adbKeyCode << 8) | macRomanChar`), QuickDraw `Point (v, h)` order, `keyboardType`, `btnState` (`0x0080` up / `0x0000` down), 16-byte live `GetKeys()` `KeyMap`, monotonic `UInt32` sequence, and `controlState`.

---

## 6. Core Administration Opcodes

| Opcode | Privilege (`naprivs`) | Action |
|-------:|-----------------------|--------|
| `0x0C` | `0x80000040` | Rename Workstation (`32` B Pascal `Str31`) |
| `0x12` | — | Get Admin Privileges (`4` B `UInt32` BE `naprivs`) |
| `0x16` → `0x17` | `0x80000010` | System Information report (4 B option mask → `380` B, repeated until acknowledged) |
| `0x39` → `0x3A` | `0x80000010` | Hard Disk report (4 B `0xFFFFFFFF` → `[1: BE32][count: BE16]` + `80` B per volume) |
| `0x1E` | `0x80000001` | Send Administrator Text Message (`320` B: `Str31` admin user, `Str31` admin computer, `Str255` text) |
| `0x1F` | `0x80000002` | Lock / Unlock Screen Curtain (`byte[0] != 0` locks) |
| `0x26` | `0x80000040` | Empty Trash |
| `0x29`/`0x28`/`0x0F`/`0x2A`/`0x02`/`0x2B` | `0x80000004` | File Copy & Package Install (`'TRAN'` dual-fork) |
| `0x2C` | — | Keepalive Touch (`1` B) |
| `0x2D` / `0x2E` | Unauth | Ping / Pong Echo (`20` B `"ANA "` + timestamp) |
| `0x3D` | `0x80000080` | Power Control (`+2` `Int16` BE: `1`=Restart, `2`=ShutDown, `3`=ForceRestart, `4`=ForceShutDown, `5`=Wake, `6`=Sleep) |
| `0x41` | `0x80000020` | Log Out Current User (`'aevt'/'rlgo'`) |
| `0x42` | `0x80000020` | Open Application / Open Item (`602` B) |
| `0x1388` | Unauth | Wake-on-LAN Magic Packet (`106` B over UDP 3283) |
