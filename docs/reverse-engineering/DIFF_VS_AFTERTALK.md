# AfterTalk Protocol Verification — Master Diff vs Authentic Classic Mac OS Binaries

This document aggregates every verified **MATCH**, **MISMATCH — FIX REQUIRED**, and **MISSING** finding across all AfterTalk Swift protocol libraries compared against authentic Classic Mac OS 68k, PowerPC PEF/CFM, and early Mac OS X Mach-O binaries.

**This is a record of the first comparison, not a list of open problems.** Much of what it marks as
MISMATCH or MISSING has been fixed since, for example the MacIP opcodes, the Network Assistant
protocol and the ARAP version numbers. Line numbers are from that time.

## Summary Matrix

| Workstream | AfterTalk Library | Matches | Mismatches | Missing | Report |
| :--- | :--- | :-: | :-: | :-: | :--- |
| 01 ANA / ARD | `Sources/AppleNetworkAssistant/` (Draft PR #127) | 0 | **TOTAL WIRE REWRITE** (all layers mismatch) | Full `NetCommander` stack | [01-ana-ard.md](./01-ana-ard.md) |
| 02 TimeLord / InterPoll / MacIP / Router | `Sources/TimeServer/`, `AppleTalkCore/`, `MacIPGateway/`, `AppleTalkRouter/` | Core wire formats match | **6** (2 CRITICAL, 2 HIGH, 2 LOW) | 0 | [02-timelord-interpoll-macip.md](./02-timelord-interpoll-macip.md) |
| 03 ARAP | `Sources/ARAPServer/` (PR #123) | CRC-16-IBM matches | **11 CRITICAL** | Startup greeting, seqNum/ACK, `0x000D` | [03-arap.md](./03-arap.md) |
| 04 PPC / EPPC | `Sources/PPCToolbox/` (PR #124) | 7 MATCH (NBP, structs, `'LPRT'`, `'SREQ'`, DES, `'dle2'`/`'aete'`) | **10 MISMATCH** (9 CRITICAL, 1 minor) | 2 MISSING (Classic `'aevt'` codec / `HighLevelEventMsg` wiring, TCP 3031 responder) | [04-ppc-eppc.md](./04-ppc-eppc.md) |
| 05 Printers (PAP/GrayShare/LPR) | `Sources/PAPProtocol/` (PR #120, LPR) | 8 MATCH (LPR 100%, LW8 core, IW/DW NBP & core raster) | **7 MISMATCH** (IW binary status, DW `\r` status, GrayShare ADSP+`strm`, LW8 `*?` & empty query) | **4 MISSING** (LQ `ESC ?`, LQ `ESC U`, PCL3 `*b<n>X`, LW8 extra PPD queries) | [05-printers.md](./05-printers.md) |
| 06 AFP / AppleShare | `Sources/AFPProtocol/`, `Sources/AFPServer/` | Core UAMs, 2-Way shift, DHX crypto, ASP Attention & `FPGetSrvrMsg` MATCH | **9 MISMATCH** (DSI Attn reply, DHX zero-check, shutdown cadence/cancel, `0x3001`, `FPGetSrvrInfo`, MacRoman `FastRelString`, Desktop DB, DSI login throttle) | **2 MISSING** (`FPChangePassword` `#91` all UAMs, Server `DHCAST128` UAM) | [06-afp-appleshare.md](./06-afp-appleshare.md) |
| 07 NetBoot / SLP | `Sources/NetBootServer/`, `AppleTalkCore/SLP/` | SLPv2 6/6 MATCH; BSDP Option 43 & TFTP OACK MATCH | **9 MISMATCH** (8 NetBoot CRITICAL/HIGH + 1 SLPv1 scope) | 2 MISSING (SLP DA / v1 service-mcast) | [07-netboot-slp.md](./07-netboot-slp.md) |
| 08 Archives / Media | `Sources/ClassicMacArchives/` | MacBinary, BinHex 4, CRCs, DC42 data csum, HFS/APM, StuffIt Classic core MATCH | **11 MISMATCH** (StuffIt 5 sec-hdr size/folder offset/passInfo, Classic `0x10`/48/49, Method 13 complete rewrite, Method 15 Arsenic last-sym, DC6 file types) | **4 MISSING** (SIT5 header CRCs, Method 5 LZHUF, DC42 tag csum, NDIF `bcem`) | [08-archives-media.md](./08-archives-media.md) |
| 09 AppleTalk Core & AURP (Wave 2) | `Sources/AppleTalkCore/` (ADSP/AARP/DDP/AURP/LToUDP), `AFPProtocol/AppleTalk/` (ATP/ASP) | ADSP core, AURP core framing, ELAP/SNAP/node-bounds, DDP hops, ASP timers MATCH | **18 MISMATCH** (ASP Tickle `TResp`/bitmap/`ASPWrite` prefix & retries; AARP 10ms vs 200ms, `0xFF00..0xFFFE`, unresolved broadcast; DDP csum/`lapType`; ATP partial-TResp reset; ADSP Attn recvWdw & RTT/cwnd; 7 AURP state/edge bugs) | 2 MISSING (ATP `TRel` bits `2..0`, AURP MTU pagination) | [09-appletalk-core-aurp.md](./09-appletalk-core-aurp.md) |
| 10 Utilities: `dcmp` & Classic Media (Wave 2) | `Sources/Utilities/` (`dcmp 0-3`, PICT, `snd `, `styl`, Icons, ResourceFork) | 9 core areas MATCH (254 `dcmp 0`, 108 `dcmp 3`, 155 `PICT`, 39 `snd `, `clut 8` 256/256, `styl`, `ResourceFork`, `AppleDouble`, `MacRoman`) | **8 MISMATCH** (1 CRITICAL `dcmp 2` Type 9 header, `clut 4` 6 colors, `DirectBits` `packType==0`, PICT reserved lengths, Charcoal `1792`/Chicago `16383`, 3 minor) | 1 MISSING (`icns`/32-bit `il32`/`l8mk`) | [10-utilities-dcmp-media.md](./10-utilities-dcmp-media.md) |


---

## Workstream 02 — TimeLord, InterPoll, MacIP & Apple Internet Router ([02-timelord-interpoll-macip.md](./02-timelord-interpoll-macip.md))

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `Sources/MacIPGateway/MacIPWire.swift#L25-L33`, `MacIPGateway.swift#L690-L709` | Opcode `3` vs `5` swapped: MacTCP 2.0.6 (`iplp 128` `kipGetDNSAddr` @ `0x0776`) & Apple IP Gateway 1.0 (`DRVR 69` @ `0x3a98` -> `FUN_00001982`) send opcode `3` = `IPGP_SERVER` immediately after `IPGP_ASSIGN`, causing AfterTalk to revoke every dynamic lease. |
| **CRITICAL** | MISMATCH | `Sources/MacIPGateway/MacIPGateway.swift#L254-L275,L493-L502` | Wildcard `=:IPGATEWAY@*` NBP reply must use dotted-decimal `<gatewayIP>:IPGATEWAY@*` (not `"AfterTalk MacIP"`): MacTCP 2.0.6 (`findKIP` @ `0x09c8` -> `FUN_00000bc4`) unconditionally parses the NBP object string as IPv4. |
| **HIGH** | MISMATCH | `Sources/MacIPGateway/MacIPGateway.swift#L547-L556` | NBP Proxy ARP answers unassigned on-subnet IPs, breaking MacTCP 2.0.6 Manual-IP `Atlk_probe` (`0x0834`); restrict Proxy ARP to `gatewayIP` and `!configuration.subnet.contains(requestedIP)`. |
| **HIGH** | MISMATCH | `Sources/TimeServer/TimeLordServer.swift#L41` | Defaults to `.gmt` instead of `.local`: `Timelord 1.4` (`DRVR 45` @ `0x04b0`) serves local `Time` (`0x020C`) and `tardis 1.6` (`NETW 128` @ `0x02aa`) calls `_SetDateTime` raw without PRAM GMT offset. |
| **LOW** | MISMATCH | `Sources/TimeServer/TimeLordWire.swift#L355-L360,L394` | Missing `tardis 1.6` periodic context byte `0x02` (`.periodic`, `"Prdc"`). |
| **LOW** | MISMATCH | `Sources/AppleTalkRouter/AppleTalkRouter.swift#L459-L468` | AIR 3.0.1 (`actChkNet` @ `0x1086`) initial non-seed/soft-seed probe sends RDR `0x02` rather than RTMP Request `0x01`. |
| — | MATCH | TimeLord ATP, InterPoll NBP/AEP/ZIP, MacIP DDP-22/sock-72/MTU-576, AIR RTMP/ZIP/AURP UDP-387 | Verified matching authentic Classic Mac binaries. |


---

## Workstream 01 — Apple Network Assistant 3.6–4.0 & ARD 1.0/1.2 ([01-ana-ard.md](./01-ana-ard.md))

> **Verdict on Draft PR #127 (`Sources/AppleNetworkAssistant/`):** 100% invented clean-room `"ANA1"` / ADSP / HMAC-SHA256 protocol with **zero wire compatibility** against authentic ANA 3.6–4.0 or ARD 1.0–1.2. Complete wire-layer replacement required using the verified **`NetCommander`** specification documented in [01-ana-ard.md](./01-ana-ard.md).

| Severity | Status | Component / File | Authentic Verified Wire Spec (`NetCommander`, ANA 3.6.1–4.0 / ARD 1.0–1.2) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/ANAWire.swift`, `ANAClient.swift` | **NBP type** is `"MLS 2.0"` (`STR# 160` / `STR# 1020`, zone `"*"`), NOT `"Network Assistant"`. |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/ANAClient.swift` | **AppleTalk transport** is raw **DDP** (NOT ADSP/ATP!), static socket `0x27` (39), DDP type `0xAF` (175). **IP transport** is **UDP port `3283` (`0x0CD3`)** only (max 1450 B payload; no TCP). |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/ANAWire.swift` | **Packet header** is 4 bytes BE (`UInt16 handlerID`, `UInt16 payloadLength`), replies return on `handlerID = 0x0000` with echoed request opcode — NOT `"ANA1"` magic. |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/ANAWire.swift`, `ANAClient.swift` | **Auth (`0x7D01` -> `0x7D00`/`0x7D02`)**: ANA 4.0 & Classic ARD 1.0–1.2 (`0x0001`→`100`) use 32-bit challenge + custom `Hash32` (seed `0x797531E5`) + `"Mike"` trailer (68 B; ANA 3.x omits `"Mike"`, 64 B); ARD 1.0 OS X (`0x006E`) uses UNIX `crypt()` + 4 B nonce + SHA-1; ARD 1.2 OS X (`0x012D` `"DHEX"`) uses 512-bit DH (`g=23`, hardcoded `P`) + `AES_key = MD5(S padded to 64 B)` + AES-128-ECB. |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/ANAFramebuffer.swift` | **Screen sharing & input**: `0x23` negotiation (542 B), `0x03` 32×32 adaptive-palette RGB555 tiles + 4,000-slot cache + bit-15 2-pixel RLE + `0xFFFF` trailer (plus Classic rect & dynamic CLUT), `0x05` 32-packet selective-repeat ARQ (`0x10`/`0x12`), `0x20` input events (40 B cleartext Classic / 48 B AES-128-ECB ARD 1.2 OS X). |
| **CRITICAL** | MISMATCH | `Sources/AppleNetworkAssistant/` | **Discovery & Admin opcodes**: `0x14`→`0x01` (226 B status), `0x15`→`0x06` (42 B subnet poll), `0x1E` Message, `0x1F` Lock Screen, `0x3D` Power (`1..6`), `0x16/0x18/0x1A/0x37/0x39` Reports, `0x28/0x0F/0x2A/0x02/0x2B/0x29` File Copy/Install, `0x35/0x36` Chat, `0x26` Empty Trash, `0x41/0x42` Logout/Open, `0x45` Settings, `0x2D/0x2E` Ping, `0x1388` Wake-on-LAN. |


---

## Workstream 03 — Apple Remote Access 3.0–3.1.3 Client/Server & CCLs ([03-arap.md](./03-arap.md))

> **Verdict on `Sources/ARAPServer/` (PR #123, commit `20b484e`):** **Not interoperable** with real ARA 2.0/3.0/3.1.3/4.0 clients — **11 critical mismatches** verified directly from Apple's `OpenTpt Remote Access` PEFs (`OTLib_AR2.pef`, `OTLib_ARAP.pef`, `OTLib_ARAPSecurity.pef`, `OTLib_ServerFwd.pef`, `OTLib_ClientFwd.pef`, `OTLib_ACSP.pef`) and 60 stock Apple CCL scripts.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `MNP4Framing.swift#L28-L42`, `ATModemResponder.swift#L186-L218` | AR2/MNP4 frame delimiters (`OTLib_AR2.pef` `FUN_100004f4`): uses **`0x01 0x1B 0x02`** (`SOH ESC STX`), escape `0x1B`, end `0x1B 0x03` (`ESC ETX`) — NOT `0x16 0x10 0x02` / `0x10`. *(CRC-16-IBM `0xA001` LSB-first matches.)* |
| **CRITICAL** | MISMATCH | `MNP4Framing.swift#L357` | Asymmetric `LT` type (`FUN_100000c0`, `FUN_100020ec`): Client sends **`0x84`** (bit 7 set); Server sends `0x04` and only accepts `0x84`. |
| **CRITICAL** | MISSING | `ARAPWire.swift`, `ARAPSession.swift` | Mandatory 22-byte Startup Greeting (`OTLib_ARAP.pef` `FUN_100051f4`, `FUN_10005c4c`): `[0x0001/0x0002][0x0000][0x02002008 or 0x01008000][\x0dRemote Access]` before any internal commands. |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L33-L37` | Version constants (`FUN_10005c4c`, `FUN_10009d9c`): **`0x01008000`** (ARAP 1.0) and **`0x02002008`** (ARAP 2.0), NOT `0x00010001`/`0x00010002`. |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L56-L65` | Inverted outer flags bit 6 (`FUN_100103a8`): Internal = **`0x10`**, uncompressed AppleTalk Data = **`0x50`**. |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L456-L565` | 4-byte reliable internal header (`FUN_10006c80`, `FUN_10007120`): `[0x10][seqNum: 1B][opcode: 2B BE]` + mandatory `[0x10, seqNum, 0x00, 0x00]` ACK. |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L92-L113,L475-L710` | Swapped/misaligned internal opcodes (`FUN_10007554`): `0x0006`=`STARTINFOFROMSERVER` (100 B), `0x0007`=`STARTINFOFROMREMOTE` (24 B), `0x000A`=`TIMELEFT` (disconnect uses AR2 `LD`), `0x000D`=`SERVER_FEATURE_INFO` (24 B, sent after `AUTH_RESULT`). |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L720-L723` | DES key transform (`FUN_1000d4dc(..., 2)`, `FUN_1000df1c`): ARAP uses **`byte << 1` (`PasswordKeyPreparer.prepareTwoWayKey`)** + DES ECB, NOT unshifted `prepareRegularKey`. |
| **CRITICAL** | MISMATCH | `ARAPWire.swift#L773-L790` | Data packet LLAP prefix (`FUN_1000533c`): `[0x50, 0x00, 0x00, 0x02]` + Long DDP. |
| **CRITICAL** | MISMATCH | `ATModemResponder.swift#L302-L388` | Must return `OK\r\n` on multi-part `ATD...;` (61× in stock Apple CCLs) and accept extended modifiers (`=`, `@`, `>`, `*`, `+`, bare `%C0`). |
| **CRITICAL** | MISMATCH | `ARAPRouterPort.swift#L117-L140` | Server Forwarder (`OTLib_ServerFwd.pef` `FUN_10003e28`, `FUN_10003fe4`, `FUN_10004604`) must drop outbound RTMP broadcasts (`destNode == 0xFF && ddpType == 1`) and rewrite NBP `BrRq`↔`LkUp` & `"*"` zones. |


---

## Workstream 04 — Classic PPC Toolbox (7.6.1/8.1) & Mac OS 9.2.2 `eppc://` TCP 3031 ([04-ppc-eppc.md](./04-ppc-eppc.md))

> **Verdict on `Sources/PPCToolbox/` (PR #124):** Structs (`PPCPortRec`, `PortInfoRec`, `LocationNameRec`, `'LPRT'`, `'SREQ'`, `'ACNT'`/`'ARSP'`, unshifted DES, `'dle2'` containers, `'aete'`/`'aeut'`) are **MATCH**, but **10 wire mismatches** (including a stunning authentic Apple bug in Mac OS 9.2.2's HMAC-SHA1!) prevent real Classic Mac interoperability until fixed.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L766-L791`, `PPCClient.swift#L387-L399`, `PPCResponder.swift#L380-L384` | `IPCListPorts` (`'LPRT'`) returns **TWO** EOM messages: (1) `PortInfoRec[]` (`74*N` B), then (2) **6-byte `'LRSP'` + `UInt16 BE actualCount`** (`nlib -20987` `FUN_10008d70`/`8e80`/`8288`). |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L89-L92,L114-L121,L662-L673`, `PPCResponder.swift#L395-L425` | `'SAPT'` is 8 bytes (`'SAPT' + BE32(0)`, no wire `sessionRefNum`); ALL system/auth rejections return `'SREJ'` (`1,2`=`-906`, `3`=`-911`, `4`=`-927`, `5`=`-926`, `6`=`-932`, `7`=`-912`), while `'UREJ'` is strictly app `PPCReject`. |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L56,L471-L545`, `PPCClient.swift#L158-L178`, `PPCResponder.swift#L447-L478` | `PPCWrite`/`PPCRead` uses only a **12-byte header** (`blockCreator:4B`, `blockType:4B`, `userData:4B`) on the first chunk + ADSP EOM / COBS `0x00` (`FUN_10009044`/`9304`) — NO 24-byte `'PBLK'` header! |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L58,L66,L675-L677`, `PPCClient.swift#L283-L289` | `PPCEnd` closes ADSP (`dspClose` `csCode=0xfe`, `abort=1`) or TCP directly — NO `'PEND'` wire frame (`FUN_100073fc`/`28c8`). |
| **CRITICAL** | MISMATCH | `PPCClient.swift#L196-L205,L774`, `PPCResponder.swift#L456-L470`, `AEDescCodec.swift` | Classic Apple Events (`scod -16463 @ 0x7090`) send `blockCreator=eventClass`, `blockType=eventID`, `userData=0`, payload = **36-byte `HighLevelEventMsg`** + **Classic wire `'aevt'`** (NOT `'dle2'` + 136B OS X `AEFlattenDesc`!). `HighLevelEventMsg` in `PPCWire.swift#L387-L467` is currently dead code. |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L804-L806`, `PPCClient.swift#L802-L814` | Mac OS 9.2.2 `eppc://` 12-byte `'PPCT'` handshake is **symmetric** (`FUN_10006b54`, `0x100101a8`): BOTH sides send `'PPCT' + BE32(0) + BE32(0)` and check `peerMin <= myMax && myMin <= peerMax`. |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L851-L955` | Mac OS 9.2.2 COBS-ZPE (`FUN_1000bf9c`/`c10c`): **ALL** zero-emitting codes (`0x01..0xCF`, `0xD3..0xDF`, AND `0xE0..0xFE`) suppress 1 trailing zero before `0x00`; empty payload encodes as `01 00`. |
| **CRITICAL** | MISMATCH | `PPCClient.swift#L718-L767,L816-L842` | Mac OS 9.2.2 ALWAYS appends/strips a **20-byte trailer** on EVERY COBS-ZPE frame (20 zero bytes before `'SAPT'`, chained MAC after `'SAPT'`, `FUN_100029fc`/`2df0`). |
| **CRITICAL** | MISMATCH | `PPCWire.swift#L1066-L1085,L1138-L1167` | **Authentic Apple Mac OS 9.2.2 HMAC-SHA1 bug (`FUN_1000c41c @ 0x1000c4a0`: `li r5, 0x10`)**: feeds only **16 bytes** (not 20!) of the inner SHA-1 digest into the outer SHA-1 for **BOTH** `PBKDF2(pw8, salt8, 1000, 20)` AND post-`'SAPT'` chained MAC! |
| **LOW** | MISMATCH | `AEDesc.swift#L213` | System 7.6.1 Finder `'aete'` defines `sleep` as `'fndr'`/`'snoz'` (not `'slep'`). |
| — | MISSING | `PPCClient.swift#L745-L746`, `PPCResponder.swift` | TCP 3031 rejects guest unconditionally (`'SREJ'` code `6` = `-932`, `FUN_100087ec @ 0x100088c8`); no TCP 3031 `EPPCResponder` exists yet. |


---

## Workstream 05 — Classic AppleTalk Printers, GrayShare & LPR ([05-printers.md](./05-printers.md))

> **Verdict on `Sources/PAPProtocol/`:** Classic Mac **LPR (RFC 1179)** is a **100% MATCH** and ImageWriter/DeskWriter core raster decoders match, but **7 mismatches + 4 missing handlers** block real Classic Mac printing on ImageWriter II/LQ, DeskWriter, GrayShare/StyleWriter, and dynamic LaserWriter 8 queries.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `ClassicPrinterType.swift#L147-L148,L158-L159`, `PAPServer.swift` | ImageWriter II/LQ (`PDEF 5` `FUN_0000137a` `_BitTst`) expects a **2-byte binary PAP status bitmask** (`[0x80, 0x00]` idle color / `[0x00, 0x00]` mono; `[0x80, 0x80]` busy). ASCII `"status: idle"` sets `'s'` (`0x73`) -> triggers **Out of Paper + Cover Open** and aborts printing! |
| **CRITICAL** | MISSING | `ClassicPrinterType.swift#L180`, `PAPServer.swift#L943` | ImageWriter LQ (`PDEF 5` `0x1820`/`0x1dac`/`0x1ce6`) sends interactive `ESC ?` (`0x1B 0x3F`) at job start & end and aborts with Alert `-8136` unless it receives `"LQ[C][E/Fn][P]\r"`. |
| **CRITICAL** | MISMATCH | `ClassicPrinterType.swift#L149,L160` | DeskWriter (`PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`) requires **`"status:idle\r"` / `"status:busy\r"`** (CR-terminated, NO space after `:`). |
| **CRITICAL** | MISMATCH | `PAPServer.swift`, `ClassicPrinterType.swift#L61,L71,L88-L90,L227`, `StyleWriterDecoder.swift` | **GrayShare / Color StyleWriter** (`Printer Share` v1.1.3 `CODE 13`) uses **ADSP** (NOT PAP!), NBP types with **NO spaces** (`"StyleWriter1200"`, `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`), and a 12-opcode ADSP RPC (`0x00..0x17`) streaming a **print file with a QuickDraw picture per page** (`05-printers.md` §4.4, NOT raw BubbleJet/PCL3 raster bands!). |
| **HIGH** | MISMATCH | `PostScriptDSC.swift#L348-L355,L370-L385` | LaserWriter 8.5.1 (`PSUtilsLib` `0x10009329`, `TEXT 1004`, `STR# 1014`): sends `%%?BeginFeatureQuery: *?^p\r` (with `*?` prefix) and empty-arg `%%?BeginQuery:` (`IMASpooler` default); also queries `*Resolution`, `*InstalledMemory`, `*Duplex`, and `ADOIsBinaryOK?`. |
| **MEDIUM** | MISSING | `ImageWriterDecoder.swift#L485-L489` | Missing LQ `ESC U nnnn b0 b1 b2` (`0x55`) 24-pin repeated column command (`PDEF 5` `FUN_00000416`). |
| **MEDIUM** | MISSING | `PCL3Decoder.swift#L412-L439` | Missing DeskWriter PCL3 `ESC * b <n> X` (`(0x2A, 0x62, 0x58)`) horizontal X-offset inside raster blocks (`CODE 8170` `FUN_00000270`). |
| — | MATCH | `LPRProtocol.swift`, `LPRServer.swift` | Classic Mac LPR (`PCFSharedLib68K`/`PPC`) is a **100% MATCH** (port 515, queue `"lp"`, 6-line control file, `'o'` default format, 0-length streaming + TCP FIN + `0x00` ACK). |


---

## Workstream 07 — Classic Mac NetBoot 1.0/2.0 & Mac OS 9.2.2 SLPv1/v2 ([07-netboot-slp.md](./07-netboot-slp.md))

> **Verdict:** **SLPv2 (`Sources/AppleTalkCore/SLP/`)** is a near-total **MATCH** against Mac OS 9.2.2 `SLPPlugin 1.1.5` (1 minor SLPv1 default-scope fix). **NetBoot (`Sources/NetBootServer/`)** matches BSDP `AAPLBSDPC` sub-options `1–11` and TFTP `OACK`, but has **8 critical/high Classic Mac OS 9 wire & AFP mismatches** that prevent `Mac OS ROM` and `.LANDisk` from booting.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `BOOTPWire.swift#L1244-L1474,L1875` | `Mac OS ROM` (`FUN_0020c980`) & `NetBoot Desktop Admin` (`DecodeDHCP_Tags @ 0x1007980c`) read `macnc` tags **`230–239` (`0xE6–0xEF`) as TOP-LEVEL DHCP options** — NEVER inside Option 43! |
| **CRITICAL** | MISMATCH | `BOOTPWire.swift#L1744-L1792` | Classic Mac OS 9 BSDP `SELECT` ACK (`kind == 0`, `FUN_0020d234` + `FUN_0020c980`) reads top-level DHCP options `230, 232, 233, 234, [235], 237, 238, [239]` from `/chosen/bsdp-response`; `Mac OS ROM` ignores Option 17 & Option 43 tags `128/129/130`! |
| **CRITICAL** | MISMATCH | `BOOTPWire.swift#L1244-L1263,L1344-L1379` | All `MacNCTag` numbers `230–239` are misassigned: actual tags are `230=SERVER_VERS` (4B BE `0`), `231=SERVER_INFO`, `232=USER_NAME` (ASCII), `233=PASSWORD` (ASCII <=8B), `234=SSW_BOOT`, `235=SSW_PRIVATE`, `236=VM_FILE`, `237=MACOS_MACHINE_NAME`, `238=SSW_SHADOW_BOOT`, `239=SSW_SHADOW_PRIVATE` (no `MacNCAFPAuth` struct!). |
| **CRITICAL** | MISMATCH | `BOOTPWire.swift#L1299-L1341` | `MacNCAFPPath` (`TakeApartFilenameTags @ 0x0020c788`, `CopyAFPPath @ 0x100795e8`): wire format is `[4B IP][2B Port][1B volLen][volName][4B dirID][1B pathType=0x02][1B pathLen][NUL-sep path]` — NO leading `0x00`, and mandatory `0x02` (`kFPLongName`) after `dirID`! |
| **CRITICAL** | MISMATCH | `NetBootImageManager.swift#L298-L334` | Official `MacOS92Default.nbi/NBImageInfo.plist` uses `SharedImage = "NetBoot HD.img"`, `PrivateImage = "Applications HD.img"`, `Type = "Classic"` (no `RootPath`); alphabetical fallback picks `"Applications HD.img"` instead of `"NetBoot HD.img"`. |
| **CRITICAL** | MISMATCH | `NetBootImageManager.swift#L473-L487` | `Mac OS ROM` hardcodes UAM `"Cleartxt Passwrd"` (`0x1064DB`); `.LANDisk` (`afp_login @ 0x10002840`) connects to port 548, skips `FPGetSrvrInfo`, and sends `FPLogin("AFP2.2", "Cleartxt Passwrd", user, pass)` with NO guest fallback. |
| **CRITICAL** | MISMATCH | `NetBootImageManager.swift#L239-L247`, `AFPServerVolume.swift#L61` | `.LANDisk` (`.OpenImageFile @ 0x10001f08`) calls `FPGetForkParms(FinderInfo)` and **aborts mount** if HFS File Type != `'dimg'` (`0x64696D67`) on EITHER shared `.img` or shadow `.img`. |
| **HIGH** | MISMATCH | `BOOTPWire.swift` | Multi-chunk BSDP Option 43 replies (>255B) must split only on complete sub-option boundaries because `Startup Disk 9.2.6` does not pre-concatenate RFC 3396 Option 43 chunks. |
| **MEDIUM** | MISMATCH | `Sources/AppleTalkCore/SLP/SLPUserAgent.swift#L402-L409,L449-L456` | SLPv1 `SrvRqst` passes `["DEFAULT"]` verbatim instead of `[]` (empty scope per RFC 2165). |
| — | MISSING | `Sources/AppleTalkCore/SLP/` | Optional: SLP Directory Agent (`DAAdvert`/`SrvReg`/`SrvDeReg`/`SrvAck`) and SLPv1 service-specific multicast (`224.0.1.35 + hash`) / broadcast fallback. |
| — | MATCH | `SLPProtocol.swift`, `SLPServiceAgent.swift`, `TFTPWire.swift`, `BSDPServer.swift` | SLPv2 header/MTU/flags/`239.255.255.253`/bare `"afp"`/`afp:/at/`/`SAAdvert` are 100% MATCH; BSDP Option 43 sub-options `1–11` & TFTP `OACK` (`blksize`/`tsize`/`timeout`) are MATCH. |


---

## Workstream 06 — AFP / AppleShare Clients 3.7.4–3.9.4 & ASIP 5.0.3–6.3.3 ([06-afp-appleshare.md](./06-afp-appleshare.md))

> **Verdict on `Sources/AFPProtocol/` & `Sources/AFPServer/`:** Core UAM negotiation, 2-Way Randnum shift, DHCAST128 math, ASP Attention (`SPFunction=8`), and `FPGetSrvrMsg` (`0x26`) framing are **MATCH**. **9 mismatches** (DSI Attention reply, DHCAST128 Stage 1 zero-pad check, ASIP shutdown countdown cadence & cancel, `0x3001` notify, `FPGetSrvrInfo` offsets, MacRoman `FastRelString`, Desktop DB limits, DSI login throttle) and **2 major missing features** (`FPChangePassword` `#91` for all UAMs + Server `DHCAST128` UAM) are fully documented from Apple's original binaries.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **HIGH** | MISMATCH | `DSISession.swift#L435-L487` | `AppleShareCFM` (`mDog 128`, `10003724`) immediately sends a **16-byte DSI Reply** (`flags=1, cmd=8, reqID=serverReqID, err=0, len=0, res=0`) on `DSIAttention` (and `DSICloseSession` reply for server `cmd=1`). |
| **HIGH** | MISMATCH | `DHXAuth.swift#L380-L411` | `DHX UAM` (`uamc 0 @ 0x1104`, `uamc -4096 @ 0x0f58`) strictly requires decrypted bytes `16..31` of Stage 1 reply to be **16 zero bytes**, failing with `-5023` otherwise. |
| **HIGH** | MISSING | `AFPCommands.swift#L28`, `AFPSessionHandler.swift#L318-L323`, `AFPServerCore.swift#L576-L578` | **`FPChangePassword` (`0x24`, `#91`)** verified for all UAMs: Cleartext (`old[8]\|new[8]`), Randnum (`DES(new,old)\|DES(old,new)` unshifted), **2-Way Randnum rejected with `-5002` (clients MUST fall back to `"Randnum Exchange"`)**, and **DHCAST128 2-round-trip `0x24`** (`RT2` encrypts `(nonce+1)[16] \|\| newPwd[64] \|\| oldPwd[64]` — **`newPwd` FIRST!**). |
| **HIGH** | MISSING | `AFPServerConfig.swift#L273-L286`, `AFPSessionHandler+Commands.swift#L267-L339` | Server-side `DHCAST128` UAM (preferred first by AppleShare Client 3.8.8/3.9.4). |
| **MEDIUM** | MISMATCH | `AFPServerCore.swift#L124,L446-L520` | Authentic ASIP 6.2.0 shutdown countdown cadence (`10137064`): hourly >60m → every 10m (`60..10`) → `5m` (blocks new logins `-5027`) → `2m` → `1m` → `0m` (drain pause → close); rounds `(secs+30)/60`. |
| **MEDIUM** | MISMATCH | `AFPServerCore.swift#L117-L119,L419-L430`, `AFPServerMessage.swift#L120-L165`, `AFPClient.swift#L319-L388`, `DSIResponseParser.swift#L134` | Wire `cancelShutdown()` (`0x8FFF`/`0xAFFF`, bit 12 clear!) & targeted user disconnect (`0x9xxx`/`0xBxxx`); client skips `FPGetSrvrMsg` when `(code & 0x8000) && (code & 0x0FFF) == 0` (`DRVR 41 @ 0x0cde`) and recognizes `0x3001` Server Notification (`0x282e`). |
| **MEDIUM** | MISMATCH | `AFPTypes.swift#L127-L135,L197-L198`, `AFPServerCore.swift#L577-L615` | `AFPServerCore` can advertise `supportsServerSignature` with `includeTCPMeta == false` (no signature bytes written); parse positional offset slots in `AFPTypes.swift`. |
| **MEDIUM** | MISMATCH | `AFPSessionHandler.swift#L452`, `AFPServerVolume.swift#L218,L616-L625`, `AFPDesktopDatabase.swift#L141,L153` | Authentic ASIP 6.2.0 MacRoman `FastRelString` (`s1[0x2904c]`): folds ASCII `A-Z↔a-z`, 13 Table D-2 pairs, **plus `0xCA` (NBSP) ↔ `0x20` (Space)**; does NOT fold System 6/7 accented letters `0xE5..0xF4`/`0xD8`/`0xD9`. |
| **MEDIUM** | MISMATCH | `AFPDesktopDatabase.swift#L16,L127`, `AFPSessionHandler+Commands.swift#L518-L707`, `DSIServer.swift#L622` | `FPAddIcon` enforces `1 <= size <= 1024`; `FPGetIcon` rejects signed negative `length > 32767`; DSI login throttle key is currently `nil` (all TCP clients share bucket `0`!) and fails to reset `loginFailures = 0` on login. |


---

## Workstream 08 — StuffIt 5.5/7.0 & Disk Copy 4.2/6.3.2 ([08-archives-media.md](./08-archives-media.md))

> **Verdict on `Sources/ClassicMacArchives/`:** MacBinary I/II/III, BinHex 4.0, CRC-16-CCITT/IBM, CRC-32, StuffIt Classic 22B/112B & LZW/RLE, DC42 84B + ROR-1 data checksum, and HFS/APM/B-Tree are **MATCH**, but **StuffIt 5 header parsing, Method 13, Method 15 Arsenic range coder, and Disk Copy 6 file types** have **11 confirmed bugs** (plus 4 missing features: SIT5 CRCs, Method 5 LZHUF, DC42 tag checksum, NDIF `bcem`).

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `StuffItArchive.swift#L591` | StuffIt 5 secondary header size swapped (`UnStuffEnginePPC.pef` `FUN_1000d334`/`FUN_1000ef30`): **`version == 1` (Mac) = `36` B**, **`version == 3` (Unix) = `32` B**, `version == 2` = `4` B, `version == 4` = `14` B. Off-by-4 breaks every StuffIt 5 Mac file! |
| **CRITICAL** | MISMATCH | `StuffItArchive.swift#L625` | StuffIt 5 folder `firstChildOffset` is at **`cursor + 34` (`+0x22`)**, NOT `+38` (`uncompressedFolderSize`) — currently skips all StuffIt 5 subdirectories! |
| **CRITICAL** | MISMATCH | `StuffItArchive.swift#L571,L603-L604` | StuffIt 5 `rsrcPassInfoLen` is at **`secPos + 10`** (not `secPos + 13`); files with non-zero **`cursor + 44`** (`dataPassInfoLen`) place extra bytes at `cursor + 48` before the filename. |
| **CRITICAL** | MISMATCH | `StuffItDecompressor.swift#L424-L575` | Method 13 diverges throughout (`FUN_100143a0`/`140cc`/`13e3c`/`13024`): preset `meta >> 4`, single-table `meta & 0x08`, offset count `(meta & 0x07) + 10`; 37-sym meta table is a **fixed ROM table (`0x10038548`)**; RLE `0..36`; **321 symbols** (`256..317` len `sym-253`, `318` `10b+65`, `319` `15b+65`, **`320` = EOF**); offset `0 → 1`, `s >= 1 → ((1 << (s-1)) \| extra) + 1`. |
| **CRITICAL** | MISMATCH | `StuffItDecompressor.swift#L669` | Method 15 (Arsenic) range coder missing last-symbol remainder rule (`FUN_1002b9d4`): `if cumulative + symFreq == total { range &-= renormFactor &* cumulative }`. |
| **HIGH** | MISMATCH | `StuffItArchive.swift#L369-L374,L408` | StuffIt Classic (`FUN_1000ce6c`) checks **both bit 4 (`0x10`) and bit 7 (`0x80`)** for encryption, plus **`48` (`0x30`) / `49` (`0x31`)** for encrypted start/end folders. |
| **MEDIUM** | MISMATCH | `ClassicMacFile.swift#L127` | Disk Copy 6 file types (`Disk_Copy_6.3.2.pef` `hdi6_32.bin`): authentic types are **`"dimg"`**, **`"rohd"`**, **`"hdro"`** (NOT `"ROhd"`), **`"hdc "`**, **`"hdcm"`**, **`"hdrv"`**, **`"DDim"`**, and `"dImg"` (DC42). |
| **MEDIUM** | MISSING | `StuffItArchive.swift#L505,L588`, `HFSDiskImage.swift#L18-L32,L348-L411`, `StuffItDecompressor.swift#L114` | Missing: StuffIt 5 archive & secondary header CRC-16-IBM checks; DC42 tag checksum (must skip first 12 tag bytes: `tagPtr + 12, tagSize - 12`, `FUN_00000566`/`08ea`); NDIF `bcem` (`0x00`/`0x02`/`0x80`–`0x83`/`0xFF`); StuffIt Method 5 (LZHUF). |


---

## Workstream 10 — Utilities: `dcmp 0–3`, ResourceFork, PICT, `snd `, `styl` & Icons ([10-utilities-dcmp-media.md](./10-utilities-dcmp-media.md))

> **Verdict on `Sources/Utilities/`:** Very strong foundation — empirically verified against real Classic Mac resources (`dcmp 0`: 254/254, `dcmp 3`: 108/108, `PICT`: 155/155, `snd `: 39/39, `clut 8`: 256/256, `ResourceFork`, `AppleDouble`, `MacRoman` 128/128, `styl` 100%). Caught **1 CRITICAL bug** (`dcmp 2` Type 9 header layout), **4 MEDIUM bugs** (`clut 4` palette, `DirectBits` `packType==0`, PICT reserved-opcode skip table, Mac OS 8/9 Font IDs), and **3 minor mismatches**.

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `ResourceDecompression.swift#L85-L115` | Type 9 compressed resource header (`System 7.6.1 PTCH 0`, `dcmp_2.bin` `0x0034`/`0x003E`/`0x005E`): swaps `extendedAttributes` (`+7`), 16-bit `expansionSize` (`+14..+15`), `param1` (`+16`), and `param2` (`+17`). Empirically produces garbage on real tagged/custom-table `dcmp 2` resources! |
| **MEDIUM** | MISMATCH | `MacIconParser.swift#L517-L534` | `palette4Bit` has **6 major color errors** vs authentic `quadra.rom` `clut 4` (`0x737D0`): indices 8 & 9 swapped/wrong (`(31,183,20)` bright green & `(0,100,17)` dark green), plus indices 10, 11, 12, 14. |
| **MEDIUM** | MISMATCH | `MacPICTDecoder.swift#L771` | `DirectBitsRect`/`DirectBitsRgn` treats `packType == 0` with `rowBytes >= 8` as uncompressed instead of default packing (`packType 3` for 16-bit, `packType 4` for 32-bit). |
| **MEDIUM** | MISMATCH | `MacPICTDecoder.swift#L994-L1003` | PICT v2 `skipUnknownOpcode` treats 0-byte, 4-byte, 8-byte `Rect`, 12-byte `Arc`, and self-inclusive `Poly`/`Rgn` reserved opcodes as 2-byte-length-prefixed, risking stream desync. |
| **MEDIUM** | MISMATCH | `MacStyledTextDecoder.swift#L360-L394` | Maps `Charcoal` to `2001` instead of authentic Mac OS 8.1 `FOND 1792`, and omits System suitcase `Chicago` `FOND 16383`. |
| **LOW** | MISMATCH | `ResourceDecompression_System3.swift#L411`, `MacSoundDecoder.swift#L256-L263`, `MacPICTDecoder.swift#L293-L294` | `dcmp 3` `readIntMaxA80` (`<= 0x288`) reads `4` bits instead of `dcmp_3.bin` `3` bits (unreachable); restrict `MacSoundDecoder` headerless fallback to `format == 2`; duplicate v2 `VersionOp` `0x0011` skips 2 bytes. |
| — | MISSING | `MacIconParser.swift` | Mac OS 8.5–9.2.2 `icns` container (`il32`/`is32`/`l8mk`/`s8mk`), `icm#`, `cicn`, `ICON`. |


---

## Workstream 09 — AppleTalk Core (ADSP/ATP/ASP/AARP/ELAP/DDP) & AURP ([09-appletalk-core-aurp.md](./09-appletalk-core-aurp.md))

> **Verdict on `Sources/AppleTalkCore/` & `Sources/AFPProtocol/AppleTalk/`:** Core framing across ADSP, AURP, ELAP/SNAP, DDP, ATP, and ASP **matches**, but decompiling `.XPP`, `.ATP`, `.DSP`, `EtherTalk2`, `OTLib$ddp`/`$atp`/`$adsp`, and `AIR 3.0.1` `IPTunnel`/`Router` uncovered **18 real interop bugs** (including 4 high-severity ASP bugs, 3 AARP bugs, 2 DDP RX validation bugs, and 7 AURP state-machine bugs).

| Severity | Status | Component / File | Finding (Verified Binary Citation) |
| :--- | :--- | :--- | :--- |
| **CRITICAL** | MISMATCH | `BackgroundPacketHandlers.swift#L58-L95` | Inbound ASP `Tickle` (func 5) MUST **NOT** send an ATP `TResp` (`.XPP` `0xaa0..0xae2` only resets the 120 s VBL timer) — sending `TResp` terminates Classic Mac AppleShare servers' infinite-retry tickle loop! |
| **HIGH** | MISMATCH | `ASPClient.swift#L153` | Outbound ASP `Tickle` bitmap must be **`0x00`** (`.XPP` `0x488..0x4b4`), NOT `0x01` (even AfterTalk's own `PacketDecoder+ATP_ASP.swift#L225` rejects `!= 0`!). |
| **HIGH** | MISMATCH | `ASPPacketBuilder.swift#L99-L105`, `ASPClient.swift#L395` | `ASPWrite` (func 6) has **NO 2-byte `CBSize` prefix** (`.XPP` `0x6d2..0x744` transmits raw `commandBlock`). |
| **HIGH** | MISMATCH | `ASPClient.swift#L322,L366,L409,L451-L524` | `ASPWrite` initial `TReq` sends `attempts: 1` (zero retries) instead of `.XPP` `0x724` `retryCount = 0xFFFF`. |
| **HIGH** | MISMATCH | `AppleTalkAddressAcquirer.swift#L14-L17`, `LocalAppleTalkService.swift#L736` | AARP probe interval is 20× too fast (`10 × 10 ms` vs `EtherTalk2` `10 × 200 ms`); startup range defaults to `0xFF00...0xFF00` instead of `0xFF00..0xFFFE`; unresolved AARP falls back to broadcasting unicast packets to `09-00-07-FF-FF-FF` instead of dropping (`-95`). |
| **MEDIUM** | MISMATCH | `LocalAppleTalkService.swift#L304`, `AURPTunnelService.swift#L1005` | Never call `DDPHelper.verifyChecksum` on RX; `LocalAppleTalkService` omits `lapType: 2` (allowing truncated EtherTalk frames to parse as Short DDP). |
| **MEDIUM** | MISMATCH | `ADSPWire.swift#L738-L749`, `ADSPError.swift#L161` | `.DSP` (`FUN_0000185a`) & `OTLib$adsp` (`FUN_10002c4c`) drop inbound `Attention`/`AttentionAck` with `PktAttnRecvWdw != 0`; data retransmit uses fixed `500 ms` instead of `5.0 s` initial + Jacobson SRTT/RTTVAR + adaptive cwnd. |
| **MEDIUM** | MISMATCH | `AppleTalkPacketDispatcher.swift#L315-L355,L547-L595`, `ATPPacketBuilder.swift#L80-L112` | ATP partial `TResp` does not reset retry timer (`.ATP` `0xf04` / `OTLib$atp` `FUN_10001cb8`); `TRel` timeout indicator bits `2..0` (`30s/1m/2m/4m/8m`) not encoded/decoded. |
| **MEDIUM** | MISMATCH | `AURPProtocol.swift#L347,L374-L395,L609,L713,L722-L730`, `AURPTunnelService.swift#L618-L633,L922-L988,L1042-L1280` | 7 AURP state/wire gaps vs `AIR 3.0.1`: `Zone-Req` subcode `2` rejected; `RI-Upd` `ZC` (event 5) no-op & `SZI` only on `NA`; inbound `Router-Down (seq=0)` on `senderConnID` omits `RI-Ack`; `close()` omits `Router-Down` on `senderConnID`; `RI-Req` unretried & `90 s` `LastHeard` unenforced; `ZI-Rsp` subcode `2` multi-packet tracking; missing hop `>= 15` / `len % 3` / `Open-Req` `connID`/`seq` / MTU pagination checks. |
