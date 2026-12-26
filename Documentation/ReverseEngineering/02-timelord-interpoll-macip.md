# Workstream 02 — TimeLord, InterPoll, MacIP & AppleTalk Routing Reverse-Engineering Report

**Workstream ID:** `02-timelord-interpoll-macip` (Issues `#79`, `#80`, `#81`)  
**Date:** 2026-12-25  
**Analyst:** Antigravity Reverse Engineering Worker  
**Output Vault:**
- Extracted binaries/sources: `~/AfterTalkRE/extracted/02-timelord-interpoll-macip/`
- Ghidra projects: `~/AfterTalkRE/ghidra_projects/02-timelord-interpoll-macip/`
- Disassembly / C pseudocode / strings / symbols: `~/AfterTalkRE/disassembly/02-timelord-interpoll-macip/`
- Canonical Report: `~/AfterTalkRE/analysis/02-timelord-interpoll-macip.md`

---

## Executive Summary

Reverse engineering of original Classic Mac OS 68k binaries and reference sources across **TimeLord**, **Inter•Poll**, **MacTCP 2.0.6**, **Apple IP Gateway 1.0**, and **Apple Internet Router 3.0.1** (including its `TCP/IP Connection` AURP `IPTunnel` extension) verified most of AfterTalk's AppleTalk core codecs (`AEP`, `NBP`, `RTMP`, `ZIP`, `AURP`) as **byte-accurate**, while uncovering **three critical/high interoperability bugs in `MacIPGateway`** and **one high-impact default timezone bug in `TimeLordServer`**:

1. **CRITICAL (`MacIPWire.swift` / `MacIPGateway.swift`) — Opcode `3` vs `5` swapped**: Both **MacTCP 2.0.6** (`iplp 128` `kipGetDNSAddr` @ `0x0776`) and **Apple IP Gateway 1.0** (`DRVR 69` @ `0x3a98` -> `FUN_00001982`) use **Opcode `3` = `IPGP_SERVER`** (query DNS server IP at reply offset `+8`). MacTCP 2.0.6 sends Opcode `3` **immediately after** Opcode `1` (`IPGP_ASSIGN`). Because AfterTalk maps `case ipRelease = 3` and executes `leases.release()` whenever `leases.hasActiveLease(for: client)` is true (`MacIPGateway.swift:693`), **AfterTalk deletes every MacTCP 2.0.6 client's dynamic lease 1 ms after assigning it!**
2. **CRITICAL (`MacIPGateway.swift`) — `=:IPGATEWAY@*` NBP object name**: MacTCP 2.0.6 (`iplp 128` `findKIP` @ `0x09c8`) queries `=:IPGATEWAY@<zone>` (`maxToGet = 1`) and **unconditionally parses `tuple.object` as dotted-decimal IPv4** (`FUN_00000bc4`, scanning linearly for `.` without bounds check). Apple IP Gateway 1.0 (`DRVR 69` `FUN_00001eb8`) registers `<gatewayIP>:IPGATEWAY@*`. AfterTalk returns `"AfterTalk MacIP"` for wildcard `=:IPGATEWAY@*` in standalone mode (`MacIPGateway.swift:495-502`) and registers `"AfterTalk MacIP"` first in `.node` mode (`lines 254-268`), causing MacTCP 2.0.6 to read garbage / corrupt memory.
3. **HIGH (`MacIPGateway.swift`) — Over-broad NBP Proxy ARP breaks Manual/Static MacTCP clients**: MacTCP 2.0.6 (`iplp 128` `Atlk_probe` @ `0x0834`) probes `<ip>:IPADDRESS@*` before registering its IP and aborts with a duplicate-address conflict if any node replies. AfterTalk's Proxy ARP (`MacIPGateway.swift:548`) answers for *every* non-leased IP (`!leases.isActiveClientIP(requestedIP)`), including unassigned **on-subnet** static IPs! Proxy ARP must only reply for `gatewayIP` and **off-subnet** IPs (`!configuration.subnet.contains(requestedIP)`).
4. **HIGH (`TimeLordServer.swift`) — Default `.gmt` mode sets Classic Mac clocks to UTC**: Both **Timelord 1.4** (`DRVR 45` @ `0x04b0`) and **Timelord 1990** read Mac low-memory global `Time` (`0x020C`, local wall-clock seconds since 1904-01-01), and both **tardis 1.6** (`NETW 128` @ `0x02aa`) and **tardis 1990** pass the raw 4-byte server reply directly to `_SetDateTime` (`0xA03A`) without calling `ReadLocation` or adding PRAM GMT offset. Defaulting `TimeLordServerConfiguration` to `.gmt` (`TimeLordServer.swift:41`) sets real Classic Mac `tardis` clocks to UTC instead of local time.

---

## 1. Inventory of Analyzed Binaries & Sources

| Target | Version / Product | File / Resource ID | Arch / Format | Size | SHA-256 |
|---|---|---|---|---:|---|
| TimeLord (C ref) | Netatalk / CAP `timelord` 1.0 (`v1.8 2005`) | `timelord.c` | C source | 5,912 B | `270762a4a8efc735d4960afb4413c2775fd24dfa704b210f9e74a8d7e3fb11c9` |
| TimeLord (Mac server) | Univ. of Melbourne `Timelord 1.4` (1992)* | `DRVR 45` (`.UMELTmld`) | 68k Classic DRVR | 6,434 B | `13243e8aa93fc4db7382ea54987e2b6aedfd7979767094f277dbd69a5541b753` |
| TimeLord (Mac server) | `Timelord 1.4` (1992) | `INIT 37` (`.UMELTmld`) | 68k Classic INIT | 1,372 B | `a01e3fc6875b44d5d8b52dc2fdf991c61762cc9c80a28bc85327065f58f29d4b` |
| TimeLord (Mac server) | `Timelord 1.4` (1992) | `cdev -4064` (`.UMELTmld`) | 68k Classic cdev | 1,812 B | `ce32c660ca59c619f5ba8386b0987a849c85d505710dead92fe9ece1a00ede65` |
| TimeLord (Mac server) | `Timelord 1.4` (1992) | `host 128` | Config resource | 352 B | `cda7e370e92af61b254aef6c8a48398da1921bbee2a943646e74aee42c566070` |
| TimeLord (Mac client) | Univ. of Melbourne `tardis 1.6` (1992)* | `NETW 128` (`.UMELTrds`) | 68k Classic code | 1,806 B | `8d570d8ea7734beab9121b061917cf1ab3ec391d775d27234b7a46825b7dbaac` |
| TimeLord (Mac client) | `tardis 1.6` (1992) | `DRVR 45` (`.UMELTrds`) | 68k Classic DRVR | 3,038 B | `741a50f2092d5638f779e4be021dc6fbae1d9f0d5232a263b861f1c143db199e` |
| TimeLord (Mac client) | `tardis 1.6` (1992) | `PACK -4096` (`.UMELTrds`) | 68k Chooser RDEV | 2,042 B | `afeee9ceff5d24e885d87f11a76c59ff260242b3fe5fa62b0d9669b877bf26a8` |
| TimeLord (1990 server) | `Timelord` (`TARDIS.CPT`, May 1990) | `DRVR 45` (`.UMELTmld`) | 68k Classic DRVR | 5,554 B | `0d49f51db79a8b328203733144f7910756e24dc2ae83b6b2f4ed4b1076ca1b5d` |
| TimeLord (1990 client) | `tardis` (`TARDIS.CPT`, Apr 1990) | `NETW 128` (`.UMELtardis`) | 68k Classic code | 2,788 B | `7e939a274c2105847fac0aaa8d1e39d752b79c8d195f8dd3aa9706d1b3cf48f8` |
| Inter•Poll | Apple `Inter•Poll Admin 1.0.1` (1987–89) | `Inter•Poll.bin` (MacBinary) | 68k Application | 124,416 B | `ad9020b3afcdcda7902e0cb48eb995d4ff4293a7d112c21034bed221afdaaa75` |
| Inter•Poll | `Inter•Poll 1.0.1` | `CODE 1` (`Main`) | 68k CODE seg | 27,354 B | `0cca89f5dc4156bf07a4d3d399e115b3a3ce6a81fc40552e350e9a8a3db3f2c1` |
| Inter•Poll | `Inter•Poll 1.0.1` | `CODE 3` (`Utils2`) | 68k CODE seg | 23,038 B | `2121a88e6894d53a53bf552b79941313b62ae99d10018ea98ee29721e11da40c` |
| Inter•Poll | `Inter•Poll 1.0.1` | `CODE 4` (`Utils`) | 68k CODE seg | 27,766 B | `5f082b69ad438dfe2f9a54dd05b896912a7e02d0d1ae67672173fc55bb1740eb` |
| Inter•Poll | `Inter•Poll 1.0.1` | `CODE 7` (`Zones`) | 68k CODE seg | 1,698 B | `e2eb8a0f460a0c6d09fe2fe6544c69e34d9df247e18518a641d8287251289b70` |
| Responder | Apple `Responder 1.0.1` (System 6.0.3) | `INIT 97` (`Responder`) | 68k Classic INIT | 4,784 B | `3ce8658ba57debbb0f7c6d079559f9b6311fe7321ea6d180a9a0b90918a08dba` |
| Apple IP Gateway | Apple `Apple IP Gateway 1.0` (1994) | `DRVR 69` (`.MacIP`) | 68k Classic DRVR | 25,924 B | `e91fea33b772896ecc96a4fe4dcf8ae63963634993288988780c6c73586f4fe0` |
| Apple IP Gateway | `Apple IP Gateway 1.0` (1994) | `AINI 32500` (`MacIP2`) | 68k Classic INIT | 4,110 B | `9e643611efd25a66bdb2caed03c49c6703af6407622fd33e27a6c4239a38fb99` |
| MacTCP | Apple `MacTCP 2.0.6` | `iplp 128` (`Atalk LAP`) | 68k MacIP LAP | 6,314 B | `00556c79425b7e51e082048efd663798cae414d1661bbab2f0d7dc3e2d1460d6` |
| MacTCP | Apple `MacTCP 2.0.6` | `DRVR 22` (`.ipp`) | 68k Classic DRVR | 37,544 B | `5a1c5de4914ab89e578d395290acf3065f2ab4dc782b3c6f1596db51e3cd96cf` |
| Apple Internet Router | Apple `Apple Internet Router 3.0.1` (1992) | `Router.bin` (MacBinary) | 68k Router Ext | 109,568 B | `62091e0dd64609321147fb5fbe30a1a7667751b07a804fc9de8a52dfffd2494a` |
| Apple Internet Router | `Router 3.0.1` | `CODE 1` (`Entry`) | 68k CODE seg | 32,640 B | `e9de82981c60b379ceb64e38a7eaaa9405a40aa02294f7ec389201cf3bc006a3` |
| Apple Internet Router | `Router 3.0.1` | `CODE 2` (`Main`) | 68k CODE seg | 27,480 B | `a1dd19a8adedc1a36faaf9bea05ab0eaabfc1dd44b742ac01413f10346ca9ced` |
| Apple Internet Router | `Router 3.0.1` | `CODE 3` (`Main2`) | 68k CODE seg | 33,136 B | `5117e321391de07a759af6445e9396089ef4ad78728b577f8abdaa72cb35b7fe` |
| AIR TCP/IP Connection | Apple `Router IP Extension 1.0` (`IPTunnel`) | `atlk 4` (`ATLK`) | 68k AURP ATLK | 5,474 B | `60f226a4dc421a3c44e3e64dee29c80d055ef45e4d53a5cc15296e295b776b92` |

*\*Note: Archive `timelord_1_6_tardis_1_4.sit_.hqx` swaps the version numbers in its filename; the `vers 1` and `TRDS 0`/`TMLD 0` resources inside confirm `Timelord` is **1.4** (`Macintosh Time Server 1.4`) and `tardis` is **1.6** (`Macintosh Time Client 1.6`).*

---

## 2. TimeLord (`#79`) — Protocol Analysis

### 2.1 NBP Registration & Discovery
- **Server NBP Type (`Timelord 1.4`, `host 128` @ `+0x70`)**: Pascal string `\x08Timelord` (default object `\x06Server` or Chooser/Machine name from `STR -16096`/`STR -16413`, zone `*`). On duplicate NBP error (`-1027` / `0xFBFC` = `nbpDuplicate`, `DRVR 45` `doRegisterName` @ `0x0538..0x071e`), `Timelord 1.4` appends `-0`..`-9`, `-A`..`-Z` up to 36 retries.
- **Client NBP Lookup (`tardis 1.6`, `STR -4096` & `NETW 128` `FUN_0000008e`)**: Looks up `<STR -4065>:TimeLord@<STR -4066>` via `.MPP` `PLookupName` (`csCode = 0xFB`), `interval = 4` (32 ticks), `count = 5`, `retBuffSize = 0x200` (512 B), `maxToGet = 1`.
- **Unix `timelord.c` (line 183)**: Registers `nbp_rgstr(atp_sockaddr(atp), server, "TimeLord", "*")`. Because NBP matching is case-insensitive (*Inside AppleTalk*, App. D Table D-2), `"TimeLord"` and `"Timelord"` are equivalent.

### 2.2 ATP Request (`TReq`) Wire Layout
Verified identically in **`tardis 1.6` (`NETW 128` @ `0x0192` & `0x01f4`)**, **`tardis 1990` (`NETW 128` @ `0x02bc` & `0x0354`)**, **`Timelord 1.4` (`DRVR 45` `process` @ `0x045e..0x052c`)**, and **`timelord.c` (lines 201–218)**:
- **DDP Type**: `3` (ATP), destination socket = dynamic socket discovered via NBP.
- **ATP Control Byte**: `0x60` (`TReq` | `XO`, `atpFlags = 0x20` at `NETW 128` `0x01b0`).
- **ATP Bitmap**: `0x01` (1 response packet, `numOfBuffs = 1`, `BDS[0].buffSize = 0x0242` = 578 B).
- **Client Retry & Timeout (`tardis 1.6` `NETW 128` @ `0x01cc..0x01d2`, `0x027a`)**: `timeOutVal = 4` seconds, `retryCount = 2` retries (total 3 attempts over ~12 s).
- **ATP User Bytes (`0..3`)**: Big-endian `UInt32` command code = **`0x00000000`** (`TL_GETTIME = 0`). Note that in Netatalk `atp_rreq` / `atp_sresp`, `buf[0..3]` maps directly to the 4-byte ATP header `userBytes` (confirmed by `DRVR 45` `0x0470`: `tst.l 0x14e(a4)` checks `ATPParamBlock.userData` at offset `+0x12`, and `tardis 1.6` `0x0276`: `move.l #0, 0xd2(a4)` sets `ATPParamBlock.userData = 0`).
- **ATP Data Payload (`reqLength = userNameLen + 6`, optional)**:
  | Offset | Size | Field | Evidence |
  |---:|---:|---|---|
  | `0` | 1 B | `context` / `when`: `0` = Boot (`"Boot"`), `1` = Chooser (`"Chsr"`), `2` = Periodic (`"Prdc"`) | `tardis 1.6` `0x0268`, `Timelord 1.4` `host 128` strings `"Boot"`, `"Chsr"`, `"Prdc"` |
  | `1..4` | 4 B | `clientMacTime` (BE `UInt32` from low-mem `Time` `0x020C`) | `tardis 1.6` `0x024c..0x025c` |
  | `5..5+N` | N+1 B | NUL-terminated MacRoman Chooser user name (`STR -16096`, `PtoCstr`) | `tardis 1.6` `0x0208..0x0246` |

### 2.3 ATP Response (`TResp`) Wire Layout & Epoch / Timezone Semantics
- **Success (`TL_OK`)**:
  - **ATP Control Byte**: `0x90` (`TResp` | `EOM`), `seq = 0`. (Note: `Timelord 1.4` `DRVR 45` @ `0x04de` sets `atpFlags = 0x08` (`atpEOMvalue` in Apple's Mac OS `ATPParamBlock` equates — `AppleTalk.h` maps bit 3 `0x08` in `atpFlags` or `0x10` on wire!).)
  - **ATP User Bytes (`0..3`)**: **`0x0000000C`** (`12` = `TL_OK`, `DRVR 45` @ `0x04ce..0x04d4`; checked by `tardis 1.6` @ `0x028c`: `cmp.l (0x6e, A4), #0x0c`; mismatch returns `-1105` / `0xFBAF` `reqFailed`).
  - **ATP Data Payload (exact 4 bytes)**: Big-endian `UInt32` seconds since **`1904-01-01 00:00:00`** (`EPOCH = 0x7C25B080` = 2,082,844,800 seconds before 1970-01-01).
- **Error (`TL_BAD`)**:
  - **Mac `Timelord 1.4` (`DRVR 45` @ `0x0470`) & `Timelord 1990` (`DRVR 45` @ `0x0500`)**: If `userData != 0`, the Mac server silently ignores the request without replying.
  - **Unix `timelord.c` (lines 234–242)**: Replies with ATP user bytes = **`0x0000000A`** (`10` = `TL_BAD`), ATP data = `[len:1][ASCII "Bad request!"][0x00]` (Pascal + NUL hybrid, length = `strlen(bad) + 2`).
- **CRITICAL TIMEZONE / DST FINDING (NO GMT OFFSET ON WIRE!)**:
  - Neither `Timelord 1.4`, `Timelord 1990`, `tardis 1.6`, `tardis 1990`, nor `timelord.c` transmits any signed GMT offset or DST flag on the wire.
  - `Timelord 1.4` (`DRVR 45` @ `0x04b0`) executes `move.l (0x020C).w, -4(a6)` — reading Mac OS's local wall-clock `Time` global directly.
  - `tardis 1.6` (`NETW 128` @ `0x02a6..0x02aa`) executes `move.l -8(a6), D0; _SetDateTime (0xA03A)` directly — **never** calling `_ReadLocation` (`0xA0E4`) and **never** adjusting for PRAM GMT delta or DST!
  - Therefore, Classic Mac `tardis` clients expect **local wall-clock 1904-epoch seconds** (matching Mac `Timelord 1.4` and Netatalk `timelord -l`). Netatalk 1.5 `timelord.c` line 226 sent raw `tv.tv_sec + EPOCH` (UTC) as a known historical bug later addressed by the `-l` localtime flag.

---

## 3. Inter•Poll (`#80`) — Protocol Analysis

Extracted from NDIF KenCode (`0x80`) image `Inter•Poll Admin` (via `ndif2raw` + HFS dump): **`Inter•Poll 1.0.1`** (`CODE 1`, `CODE 3`, `CODE 4`, `CODE 7`) and **`Responder 1.0.1`** (`INIT 97`).

### 3.1 NBP Wildcard Queries (`CODE 3` `SETDEVICEENTITY` @ `0x30dc..0x31cb`)
- Default discovery uses Pascal strings **`0x01 0x3D` (`"="`)** for Object and **`0x01 0x3D` (`"="`)** for Type (`0x311e`, `0x315c`, `0x316c`, `0x3172`).
- Zone is iterated across every zone returned by `GetZoneList`, or `"*"` (`0x01 0x2A`) on a single/routerless network (`0x3178..0x31b0`).
- Supports user-defined partial/exact object & type filters and background confirmation (`OURCCONFIRM` / `BACKROUNDLOOKUPS`).

### 3.2 AEP Echo Payload & Timing (`CODE 3` `SENDANECHOPACKET` & `CODE 4` `WRITEDEECHO` / `GOTECHOPACKET`)
Inter•Poll sends AEP Echo Requests (`DDP type = 4`, `destSocket = 4`) in two distinct modes:
1. **Network-Wide Discovery Broadcast (`CODE 3` `SENDANECHOPACKET` @ `0x3240..0x32be`)**:
   - `dstNet` = target network from router/active net table, **`dstNode = 0xFF` (cable broadcast!)**, `dstSocket = 4`, `ddpType = 4`.
   - **Exact 11-byte (`0x0B`) payload** (`0x3240..0x3276`, `0x32a8`):
     - Byte `0`: `0x01` (`Echo Request`)
     - Byte `1`: low byte of network table metadata / hop value (`-0x1ace(a5) & 0xFF`)
     - Bytes `2..5`: ASCII **`"Echo"`** (`0x45 0x63 0x68 0x6F`)
     - Bytes `6..10`: 5 trailing bytes (total `0x0B` = 11 bytes)
2. **Directed Node Echo Test (`CODE 4` `WRITEDEECHO` @ `0x1a74..0x1aec` & `SENDDEECHO` @ `0x1afc..0x1c7e`)**:
   - `dstAddr` = selected device's `(net, node, socket 4)`, `ddpType = 4`.
   - Payload begins: Byte `0 = 0x01` (`Echo Request`), Byte `1 = 0xFF`, Bytes `2..5 = "Echo"` (`0x45 0x63 0x68 0x6F`).
   - Also supports **PAP Status** (`SENDDEECHO` @ `0x1b20..0x1b60`: ATP ALO `0x40`, bitmap `0x01`, TID `0x011F`, `userBytes = 0x00080000` = PAP `SendStatus`!) and **Responder System Info** (`ISSUENIPSTATUS` @ `0x158e..0x1780`).
3. **Reply Validation (`CODE 4` `GOTECHOPACKET` @ `0x10f6..0x125a`)**:
   - Checks `payload[0] == 0x02` (`Echo Reply`) and `ddpType == 4` (`0x111a..0x1130`).
   - If `sourceNet == 0`, substitutes local network (`0x1134..0x113e`).
4. **Default Intervals (`STR# 105 Default Settings`)**:
   - `['1.0', '1.0', '2.5', '8.0', '2.5', '1.5']` seconds (Echo/PAP/SysInfo intervals and NBP lookup/confirm timeouts).

### 3.3 ZIP Zone Queries (`CODE 1` `GETOURZONE` @ `0x0110..0x01be`, `CODE 7` `GETPZONES` @ `0x00c0..0x017a`)
- Both use **ATP At-Least-Once (`atpFlags = 0x00`, `0x40` on wire)** to local router (`A-ROUTER`) on **DDP socket `6` (ZIS)** with `reqLength = 0`, `BDS[0].buffSize = 0x0242` (578 B):
  - `GetMyZone`: `userData = 0x07000000` (`fn = 7`), `timeout = 2 s`, `retries = 4`.
  - `GetZoneList`: `userData = 0x08000000 + startIndex` (`fn = 8`, 1-based `UInt16`), `timeout = 1 s`, `retries = 5`.
- Because Inter•Poll 1.0.1 predates AppleTalk Phase 2 (1989), it uses ATP `GetMyZone` (7) / `GetZoneList` (8) exclusively and does not send DDP `GetNetInfo` (5).

---

## 4. MacIP & MacTCP (`#81`) — Protocol Analysis

Verified by side-by-side decompilation of **MacTCP 2.0.6 (`iplp 128 Atalk LAP`, full MacsBug symbols)** and **Apple IP Gateway 1.0 (`DRVR 69 .MacIP`)**, plus official `MacIP MIB` and `Read Me`.

### 4.1 NBP Entity Types, Registration & Proxy ARP
1. **Gateway Advertisement (`IPGATEWAY`)**:
   - **Apple IP Gateway 1.0 (`DRVR 69` `FUN_00001eb8`)**: Converts its own IPv4 address (`*(uint32*)(globals + 0x58)`) to dotted-decimal ASCII (`FUN_00004246`), opens DDP socket **`72` (`0x48`)**, and registers **`<gatewayIP>:IPGATEWAY@*`**.
   - **MacTCP 2.0.6 (`iplp 128` `findKIP` @ `0x09c8`)**: Issues NBP lookup **`=:IPGATEWAY@<zone>`** (`interval = 6`, `count = 3`, `maxToGet = 1`, `retBuffSize = 0x68`). On receiving the first tuple, it calls **`FUN_00000bc4(tuple.object)`**, which scans forward byte-by-byte searching for `.` separators to parse 4 decimal octets of the gateway's IPv4 address **without checking string length or non-numeric characters**!
   - **CRITICAL REQUIREMENT**: Any `IPGATEWAY` responding to `=:IPGATEWAY@*` **MUST** put its dotted-decimal IPv4 address (e.g., `192.168.100.1`) in the NBP Object field!
2. **Host Address Probing & Registration (`IPADDRESS`)**:
   - **MacTCP 2.0.6 (`iplp 128` `Atlk_probe` @ `0x0834..0x08d2`)**: Before using an IP (whether dynamically assigned or manually configured), MacTCP sends NBP lookup **`<myIP>:IPADDRESS@*`** (`maxToGet = 1`). It **requires `numGotten == 0`** (`0x08c0: tst.w -0xf0(a6); bne fail`); if any entity replies, MacTCP treats the IP as a duplicate conflict and refuses to initialize!
   - **MacTCP 2.0.6 (`iplp 128` `Atlk_register` @ `0x08e2..0x097e`)**: Registers **`<myIP>:IPADDRESS@*`** on **DDP socket `72` (`0x48`)** (`0x0934: move.b #0x48, 0x123(a3)`), `interval = 6`, `count = 3`, `verifyFlag = 1`.
   - **MacTCP 2.0.6 (`iplp 128` `getAtlkAddr` @ `0x0e88`)**: Resolves peer IPv4 addresses via NBP lookup **`<dstIP>:IPADDRESS@*`** (`interval = 6`, `count = 3`, `maxToGet = 1`).

### 4.2 ATP Control Plane (`kipGetIPAddr`, `kipGetDNSAddr`, Apple IP Gateway Socket 72 Listener)
- **MacTCP 2.0.6 Boot Sequence (`Atlk_configure` @ `0x07da..0x0820`)**:
  1. `findKIP` (`0x09c8`) — NBP lookup `=:IPGATEWAY@<zone>` -> gateway AppleTalk address & IP.
  2. `kipGetIPAddr` (`0x0712`) — sends **164-byte (`0xA4`)** ATP ALO `TReq` (`ATPsend` @ `0x06c0`: `atpFlags = 0x00`, `numOfBuffs = 1`, `timeOutVal = 5 s`, `retryCount = 4`) with `req[0..3] = 0x00000001` (**Opcode `1` = `IPGP_ASSIGN`**). Validates `reply[0..3] == 1` and reads assigned IP from `reply[4..7]`.
  3. **`kipGetDNSAddr` (`0x0776`)** — **immediately** sends **164-byte (`0xA4`)** ATP ALO `TReq` with `req[0..3] = 0x00000003` (**Opcode `3` = `IPGP_SERVER`**!). Validates `reply[0..3] == 3` and reads primary DNS server IP from **`reply[8..11]`**!
- **Apple IP Gateway 1.0 Socket 72 Listener (`DRVR 69` @ `0x3a2e..0x3b98`)**:
  - Reads up to `0x24A` (586 B) per DDP packet.
  - When `ddpType == 3` (ATP), dispatches **strictly** on `atpData[0..3]` (`0x8(a0)`):
    - **`0x00000001` (`IPGP_ASSIGN`)** -> `FUN_00001820` -> replies via **`FUN_00001706`**:
      - ATP Header: `0x90` (`TResp|EOM`), `seq = 0`, echoed `TID`, `userBytes = 0x00010000` (version 1).
      - Payload (`0x28` = 40 bytes zero-initialized):
        - `+0`: `1` (success) or `0xFFFFFFFF` (`-1`, error)
        - `+4`: assigned client IPv4 (`UInt32` BE)
        - `+8`: primary DNS IP (`globals + 0x68`)
        - `+12`: broadcast IP (`globals + 0x64`)
        - `+16`: `0` (file server / gateway)
        - `+20`: subnet mask (`globals + 0x60`)
        - `+24..39`: zeros
      - Note from `Read Me`: when dynamic pool is exhausted and multiple gateways share a zone, Apple IP Gateway ceases answering so another gateway can respond.
    - **`0x00000003` (`IPGP_SERVER`)** -> replies via **`FUN_00001982`**:
      - ATP Header: `0x90`, `seq = 0`, echoed `TID`, `userBytes = 0x00010000`.
      - Payload (`0x28` = 40 bytes zero-initialized):
        - `+0`: **`3`** (`IPGP_SERVER`)
        - `+8`: primary DNS IP (`globals + 0x68`)
        - **Does NOT release any lease!**
    - All other ATP opcodes are ignored by Apple IP Gateway 1.0 (note: IETF `draft-ietf-appleip-MacIP` & Netatalk `macipgw` define `1=ASSIGN, 2=NAME, 3=SERVER, 4=STATIC, 5=RELEASE, 6=BROADCAST`).

### 4.3 DDP Type 22 IP Encapsulation & MTU
- **DDP Socket**: `72` (`0x48`) on both client (`iplp 128` `0x05f2`, `0x0934`) and gateway (`DRVR 69` `0x08fe`, `0x2456`).
- **DDP Protocol Type**: `22` (`0x16`) (`iplp 128` `Atlk_write` @ `0x054e`, `Atlk_read_ph` @ `0x0350`; `DRVR 69` `FUN_000023fa` @ `0x2456`).
- **Framing**: Raw IPv4 header starts immediately at byte `0` of the DDP payload (zero extra encapsulation bytes). Both Short DDP (8-byte) and Long DDP (16-byte) headers are accepted on receive (`iplp 128` `0x0350`, `DRVR 69` `0x3a6a`).
- **MTU**: `iplp 128` `entry_0` sets `in_A0 + 0xEA = 0x0240` (**576 bytes** IPv4 MTU), max DDP payload = `0x024A` (**586 bytes**), receive buffer = `600` bytes.
- **Broadcast Detection (`iplp 128` `broadcastAddr` @ `0x128c`)**: Treats `255.255.255.255`, `224.0.0.0/4`, subnet directed broadcast, classful directed broadcast, and `0.0.0.0` as broadcast (`dstNode = 0xFF`, `dstSocket = 0x48`).

---

## 5. Apple Internet Router 3.0.1 (`#81`) — Protocol Analysis

Analyzed from `Router` (`CODE 1 Entry`, `CODE 2 Main`, `CODE 3 Main2` — all with unstripped MacsBug symbols!) and `TCP/IP Connection / IPTunnel` (`atlk 4 ATLK`).

### 5.1 RTMP Tuple Encoding, Split-Horizon & Poison Reverse (`CODE 2`)
- **`makeXtuple` (`0x34bc..0x35ba`) — Extended 6-byte RTMP Tuple**:
  - `[rangeStart:2 BE][0x80 | distance:1][rangeEnd:2 BE][0x82]`
  - When route state `0x9(a4)` is `1` or `2` (bad/expiring), emits **`0x9F`** (`0x80 | 31`, Notify Neighbor poison reverse, `0x3504`).
  - Drops tuples whose effective distance exceeds `15` (`0x354c`).
- **`maketuple` (`0x35ca..0x3686`) — Non-Extended 3-byte RTMP Tuple**:
  - `[network:2 BE][distance:1]` (bit 7 = `0`); emits **`0x1F`** (`31`) for bad/expiring routes (`0x360e`).
- **RTMP Request / Route Data Request (`actChkNet` @ `0x1086`, `RDRBROADCAST` @ `0x398c`, `SENDRDR` @ `0x3a46`, `RTMPREPLY` @ `0x3694`)**:
  - Startup discovery (`actChkNet` @ `0x10da`) sends **DDP Type `5` (RTMP Request), payload `[0x02]` (Route Data Request with split-horizon)** to `(0, 0xFF, socket 1)` AND **`SendGNIReq` (`0x0fbc`)** (`ZIP GetNetInfo`, `[0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]`) to `(0, 0xFF, socket 6)`.
  - `RTMPREPLY` respects `0x01` (RTMP Request -> header + port range only), `0x02` (RDR with split horizon), and `0x03` (RDR without split horizon), keeping each DDP packet `<= 0x240`..`0x24A` bytes without splitting tuples.
  - Seed conflict check (`STR# -6667` & `VerifyPorts` / `PORTINFOCHECK`): if a seed port hears a different network range or zone list on the cable, AIR logs an explicit conflict and refuses to start that port.

### 5.2 ZIP `GetNetInfo`, `Query`/`Reply`/`ExtendedReply`, and ATP Queries (`CODE 2`)
- **`GNIREPLY` (`0x4010..0x430a`)**:
  - Byte `0 = 0x06` (`GetNetInfoReply`); Byte `1 = flags`:
    - `0x80` (`ZoneInvalid`) — if set, appends `DefaultZone` Pascal string after multicast address (`0x41ce`).
    - `0x40` (`UseBroadcast`) — set (`0x4190`) if `GetZoneMulticast` fails/unavailable, writing multicast length `0` (`0x419a`).
    - `0x20` (`OnlyOneZone`) — set (`0x41be`) when `GetZoneCount(port) == 1`.
- **`ZIPREPLY` (`0x3ad0..0x3d52`) & `ExtZIPReply` (`0x3d60..0x3f92`)**:
  - Packs networks whose complete zone list fits within `0x24A` (586 B) into `ZIP Reply (0x02)` (`0x3b68`); switches to `ZIP Extended Reply (0x08)` for multi-packet single-network zone lists. Never replies for incomplete (`state == 0`) entries (`0x3b20`).
- **`GMZReply` (`0x4f02..0x5030`), `GZLReply` (`0x4b9f`), `GLZReply` (`0x4ef9`)**:
  - ATP `TResp|EOM` (`0x90`, `seq = 0`, echoed `TID`), `userBytes = [lastFlag, 0x00, countHi, countLo]`.
  - `GMZReply` (`0x4f2a..0x4fae`) sets `lastFlag = 0`, `count = 1` (or `0` if unknown), and copies the Pascal zone name at offset `+8`.

### 5.3 AURP (`CODE 3 Main2` & `IPTunnel atlk 4`)
- **Confirmed present in Apple Internet Router 3.0.1!**
- **`IPTunnel` (`atlk 4` @ `0x0242`, `0x0400`)**: Uses **UDP port `387` (`0x0183`)** (RFC 1504 AURP over IP).
- **`CODE 3` AURP Engine (`InitAURP` `0x03bd`, `TryToConnect` `0x4233`, `SendTickle` `0x4244`, `RouteReceive` `0x436c..0x46a8`, `SendAckPkt` `0x4e37`, `SendNullUpdate` `0x503f`)**:
  - 8-byte AURP-Tr/AURP header `[connID:2][seqNum:2][cmdCode:2][flags:2]`:
    - `SendTickle` (`0x42a4..0x42b6`): `seq = 0`, `cmdCode = 0x000E` (`14`), `flags = 0`.
    - `Open-Rsp` (`0x45b4..0x45c4`): `seq = 0`, `cmdCode = 0x0009` (`9`).
  - Sequence number arithmetic (`0x4640..0x464c`): increments `UInt16`, skips `0` on wrap (`65535 -> 1`).
  - Supports network remapping (`InitRemapTbl`, `AddClusterNet`, `RemapLNet`, `RemapRNet`) and hop-count reduction.

---

## 6. Diff Table vs. Current AfterTalk Swift Code

| # | Protocol / Area | Feature / Wire Detail | Status | Severity | Binary Evidence | AfterTalk Swift Location | Required Action |
|---|---|---|---|---|---|---|---|
| 1 | **MacIP** | ATP Opcode `3` (`IPGP_SERVER`) vs `5` (`IPRELEASE`) | **MISMATCH — FIX REQUIRED** | **CRITICAL** | MacTCP 2.0.6 `iplp 128` `kipGetDNSAddr` @ `0x0776` & `Atlk_configure` @ `0x07da`; Apple IP Gateway 1.0 `DRVR 69` @ `0x3a98` & `FUN_00001982` | `Libraries/MacIPGateway/MacIPWire.swift:25-33`, `MacIPGateway.swift:690-709` | Change `KIPOpcode` so `ipServer = 3` and `ipRelease = 5`; NEVER delete lease on opcode `3`! |
| 2 | **MacIP** | NBP `=:IPGATEWAY@*` object name must be dotted-decimal gateway IP | **MISMATCH — FIX REQUIRED** | **CRITICAL** | MacTCP 2.0.6 `iplp 128` `findKIP` @ `0x09c8` -> `FUN_00000bc4`; Apple IP Gateway 1.0 `DRVR 69` `FUN_00001eb8` | `Libraries/MacIPGateway/MacIPGateway.swift:254-275`, `493-502` | Return `<gatewayIP>:IPGATEWAY@*` for wildcard `=:IPGATEWAY@*` (and register `<gatewayIP>` first/exclusively for `IPGATEWAY` in `.node` mode). |
| 3 | **MacIP** | NBP Proxy ARP (`<ip>:IPADDRESS@*`) must not answer unassigned on-subnet IPs | **MISMATCH — FIX REQUIRED** | **HIGH** | MacTCP 2.0.6 `iplp 128` `Atlk_probe` @ `0x0834` (aborts if `numGotten != 0`) | `Libraries/MacIPGateway/MacIPGateway.swift:547-556` | Restrict Proxy ARP to `requestedIP == configuration.gatewayIP \|\| !configuration.subnet.contains(requestedIP)`. |
| 4 | **TimeLord** | Default timestamp timezone mode (`.gmt` vs `.local`) | **MISMATCH — FIX REQUIRED** | **HIGH** | `Timelord 1.4` `DRVR 45` @ `0x04b0` (`0x020C` local `Time`); `tardis 1.6` `NETW 128` @ `0x02aa` (`_SetDateTime` raw, no GMT offset) | `Libraries/TimeServer/TimeLordServer.swift:41` | Default `TimeLordServerConfiguration.timeZoneMode` to `.local` so real Classic Mac `tardis` clients set local wall-clock time (keep `.gmt` as opt-in). |
| 5 | **TimeLord** | `tardis 1.6` request context byte `2` (`Periodic` / `"Prdc"`) | **MISMATCH — FIX REQUIRED** | **LOW** | `Timelord 1.4` `host 128` (`"Boot"`, `"Chsr"`, `"Prdc"`); `tardis 1.6` `DRVR 45` | `Libraries/TimeServer/TimeLordWire.swift:355-360`, `394` | Add `.periodic` (`0x02`) case to `TimeLordRequestContext` instead of mapping `2` to `.inChooser`. |
| 6 | **TimeLord** | ATP `TReq`/`TResp` header, user bytes (`0`/`12`/`10`), 1904 epoch `0x7C25B080`, 4B timestamp, `TL_BAD` Pascal+NUL, NBP `TimeLord` | **MATCH** | — | `timelord.c`, `Timelord 1.4` `DRVR 45` @ `0x045e`, `tardis 1.6` `NETW 128` @ `0x0192..0x02b6` | `Libraries/TimeServer/TimeLordWire.swift:45-581`, `TimeLordServer.swift:525-620` | Verified byte-exact. |
| 7 | **MacIP** | DDP socket `72` (`0x48`), DDP type `22` (`0x16`), raw IPv4 payload at byte 0, MTU `576` (`0x240`), max DDP `586` (`0x24A`), ATP `userBytes = 0x00010000`, `TResp = 0x90`, `IPGP_ASSIGN` offsets (`+0/+4/+8/+12/+20`) | **MATCH** | — | MacTCP 2.0.6 `iplp 128` `entry_0`, `Atlk_read_ph`, `Atlk_write`, `kipGetIPAddr`; Apple IP Gateway 1.0 `DRVR 69` `FUN_00001706` | `Libraries/MacIPGateway/MacIPWire.swift:12-20`, `117-180`, `IPPacket.swift:18-24` | Verified byte-exact. |
| 8 | **InterPoll** | Wildcard NBP queries (`=:=@<zone>` / `=:=@*`), AEP Echo Request (`0x01`) -> Reply (`0x02`) on socket 4 including cable broadcast `0xFF`, ATP ALO ZIP `GetMyZone`/`GetZoneList` | **MATCH** | — | `Inter•Poll 1.0.1` `CODE 3` `SETDEVICEENTITY`, `SENDANECHOPACKET` (`0x3240`), `CODE 4` `WRITEDEECHO` (`0x1a74`), `GOTECHOPACKET` (`0x10f6`), `CODE 7` `GETPZONES` (`0x00c0`) | `Libraries/AppleTalkCore/AEP.swift:380-440`, `NBPZoneInspector.swift:750-980`, `AppleTalkRouting.swift:610-635` | Verified byte-exact. |
| 9 | **InterPoll** | Apple `Responder` System Info ATP probe (`INIT 97`) & PAP `SendStatus` diagnostic probe | **MISSING** | **LOW** | `Inter•Poll 1.0.1` `CODE 4` `SENDDEECHO` (`0x1b20`), `ISSUENIPSTATUS` (`0x158e`), `Responder` `INIT 97` | `Libraries/AppleTalkCore/NBPZoneInspector.swift` | Optional diagnostic enhancement. |
| 10 | **AIR 3.0.1** | RTMP extended 6B (`0x80\|d`, `0x82`, `0x9F` poison) & non-extended 3B (`d`, `0x1F` poison) tuples, split-horizon, validity aging, overlapping-range rejection | **MATCH** | — | `Router 3.0.1` `CODE 2` `makeXtuple` (`0x34bc`), `maketuple` (`0x35ca`), `RTMPUPDATE` (`0x3250`), `RTMPREPLY` (`0x3694`) | `Libraries/AppleTalkCore/AppleTalkRouting.swift:178-365`, `Libraries/AppleTalkRouter/RoutingTable.swift:169-280` | Verified byte-exact. |
| 11 | **AIR 3.0.1** | Non-seed / soft-seed initial RTMP discovery probe uses RDR `0x02` (full table) vs `0x01` (header only) | **MISMATCH — FIX REQUIRED** | **LOW** | `Router 3.0.1` `CODE 2` `actChkNet` (`0x1086..0x1112`) & `SENDRDR` (`0x3a46`) send DDP type 5 payload `[0x02]` | `Libraries/AppleTalkRouter/AppleTalkRouter.swift:459-468` | Send `[RTMPConstants.routeDataRequestSplitHorizon]` (`0x02`) (or both `0x01` + `0x02`) so non-seed/soft-seed ports populate remote routes immediately instead of waiting up to 10s. |
| 12 | **AIR 3.0.1** | ZIP `GetNetInfo` flags (`0x80`/`0x40`/`0x20`) & conditional `DefaultZone`, `ZIP Query`/`Reply`/`ExtendedReply`, ATP `GetMyZone` (`lastFlag=0, count=1`) / `GetZoneList` / `GetLocalZones` | **MATCH** | — | `Router 3.0.1` `CODE 2` `GNIREPLY` (`0x4010`), `ZIPREPLY` (`0x3ad0`), `ExtZIPReply` (`0x3d60`), `GMZReply` (`0x4f02`), `GZLReply` (`0x4b9f`), `GLZReply` (`0x4ef9`) | `Libraries/AppleTalkCore/AppleTalkRouting.swift:525-720`, `Libraries/AppleTalkRouter/ZoneInformationTable.swift:120-319` | Verified byte-exact. |
| 13 | **AIR 3.0.1** | AURP over UDP port `387`, 8B AURP header (`connID`/`seq`/`cmd`/`flags`), `Tickle=14`, `Open-Rsp=9`, `1..65535` seq wrap skipping `0` | **MATCH** | — | `IPTunnel` `atlk 4` (`0x0183` @ `0x242`, `0x400`); `Router 3.0.1` `CODE 3` `SendTickle` (`0x4244`), `RouteReceive` (`0x45b4`, `0x4640`) | `Libraries/AppleTalkCore/AURPProtocol.swift:17-370` | Verified byte-exact. |
