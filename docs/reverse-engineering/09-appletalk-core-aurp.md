# Workstream 09 (`09-appletalk-core-aurp`) — Classic Mac OS Core AppleTalk Stack & AIR 3.0.1 AURP Reverse-Engineering Audit

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering Campaign — Wave 2  
**Scope:** Open Transport 1.1.2 PowerPC PEF STREAMS modules (`Open Tpt AppleTalk Library`), Classic Mac OS System 7.6.1 / Mac OS 9.2.2 68k drivers (`.MPP`, `.ATP`, `.XPP`, `.DSP`), EtherTalk Phase 2 `atlk`, and Apple Internet Router 3.0.1 (`Router` `CODE:1`/`CODE:2`/`CODE:3`, `UCns:0`, `IPTunnel` `atlk:4`)  
**Audit Targets (Read-Only):** `Sources/AppleTalkCore/` and `Sources/AFPProtocol/AppleTalk/`  
**Vault Artifacts:**
- Extracted binaries & resources: `~/AfterTalkRE/extracted/09-appletalk-core-aurp/` (full manifest in `manifest.json`)
- Ghidra 11.3.2 project: `~/AfterTalkRE/ghidra_projects/09-appletalk-core-aurp/core_aurp`
- Decompiled C & 68k disassemblies: `~/AfterTalkRE/disassembly/09-appletalk-core-aurp/`

---

## 1. Exact Binaries Analyzed

All binaries were extracted strictly read-only from archival Classic Mac OS images and archives (`OpenTransport-1.1.2.sit`, System 7.6.1 `System`, Mac OS 9.2.2 `Open Transport` v2.7.9, and `Apple Internet Router 3.0.1.sit`). Mac OS 9.2.2 `Open Transport` v2.7.9 was cross-checked and confirmed to carry byte-identical 68k compatibility driver sizes for `.MPP` (5,176 B) and `.ATP` (4,596 B).

| Source OS / Product | Filename / Resource | Arch / Format | Size (B) | SHA-256 | Key Functions / Offsets Analyzed |
|---|---|---|---:|---|---|
| **Open Transport 1.1.2** (`Open Tpt AppleTalk Library`) | `CD30:30` (`OTLib$adsp`) | PowerPC PEF (`Joy!peff`) | 26,000 | `9b12f8e9ea73bc901572dab715160f0952e57791f448e1d157adb279e3d8ead1` | `FUN_10001044` (Open tx), `FUN_100013b8` (Data/EOM tx), `FUN_10002698` (probe timeout), `FUN_10002b8c` (SRTT/RTTVAR), `FUN_10002c4c` (Attn rx), `FUN_10003108`/`FUN_10003260` (FwdReset/Ack), `FUN_10003ae4` (Open rx) |
| **Open Transport 1.1.2** (`Open Tpt AppleTalk Library`) | `CD25:25` (`OTLib$atp`) | PowerPC PEF (`Joy!peff`) | 20,512 | `e2a022aaaa49bb5748b2ffd7012ad2e44668a5ae396df8dacb9df76f776816c9` | `FUN_10001568` (TReq/TRel tx), `FUN_10001cb8` (TResp rx & retry timer reset), `FUN_10002188` (TRel timer table), `FUN_100028dc` (TRel rx) |
| **Open Transport 1.1.2** (`Open Tpt AppleTalk Library`) | `CD20:20` (`OTLib$ddp`) | PowerPC PEF (`Joy!peff`) | 61,760 | `1c30034e6faabefb1f6b9270fca8bd3692af9a0a0b6a7048910fe6c3db57a8c3` | `FUN_10003f24` (DDP checksum), `FUN_1000413c` (DDP tx), `FUN_10005380` (DDP/RTMP rx), `FUN_10007ce4`/`FUN_10007d44` (startup range `0xFF00..0xFFFE`, node bounds `1..253` / `1..254`) |
| **Open Transport 1.1.2** (`Open Tpt AppleTalk Library`) | `CD24:24` (`OTLib$adev802x`) | PowerPC PEF (`Joy!peff`) | 28,016 | `8628f2c27e0902fd56cd7a8501425c8eef0ab25de7531de3e03736b148942104` | `FUN_10002490` (AARP pkt builder), `FUN_10002724` (AARP rx/AMT), SNAP `08-00-07-80-9B` (`@0x6c2d`), Broadcast MAC `09-00-07-FF-FF-FF` (`@0x6ca1`) |
| **System 7.6.1** (`System` suitcase) | `DRVR:126` (`.DSP`) | 68k `DRVR` | 17,082 | `046fec5741d04a8cbf25490e422e7831516c60edaa59e2f3a3d010c3d89dabf6` | `FUN_000006bc` (Open pkt), `FUN_00000f5c` (probe count=4), `FUN_000011d4` (OpenDeny on ver mismatch), `FUN_0000153c` (ctrl dispatch), `FUN_0000185a` (Attn rx `recvWdw==0`), `FUN_000019a4` (Jacobson RTT), `FUN_00001cf2` (EOM seq), `FUN_00001fd4` (probe expiry), `FUN_0000238e` (default timers), `FUN_000038de` (Attn max 570 B), `FUN_00003a10`/`FUN_00003ac8` (FwdReset/Ack) |
| **System 7.6.1** (`System` suitcase) | `DRVR:40` (`.XPP`) | 68k `DRVR` | 3,534 | `d2c6dd8f802592309f1d181377c6d2b0aa6b9e9a3d02a120639dd4fff117e883` | `0x488..0x4b4` (ASP Tickle `bitmap=0x00`, `30s`, `retryCount=0xFFFF`), `0x6c0..0x744` (ASPCommand / ASPWrite raw `commandBlock`, no 2B `CBSize`), `0xaa0..0xae2` (inbound Tickle resets `0x1c20` = 120s VBL, **no TResp**), `aspMaxCmdSize=578`, `aspQuantumSize=4624` |
| **System 7.6.1** (`System` suitcase) | `DRVR:10` (`.ATP`) | 68k `DRVR` | 4,596 | `4c2882b2c310705d8d986d34b78c406a6403974c13bb3ab804ae50c6c477e963` | `0x854..0x86a` (TRel timeout indicator bits `2..0`: `30s/1m/2m/4m/8m`), `0xf04` (retry timer reset on partial `TResp`), XO/ALO TID & STS bitmap handling |
| **System 7.6.1** (`System` suitcase) | `DRVR:9` (`.MPP`) | 68k `DRVR` | 5,176 | `0e2f7422dca065097a210095279738ee429548152f14d6330822103412510af0` | DDP socket table / protocol dispatch & checksum handling |
| **Apple Internet Router 3.0.1** (`EtherTalk Phase 2`) | `atlk:10` | 68k `atlk` | 4,276 | `e159cbef0c642301123b254831737f1d63d0b691fa8f00e079950315abe841c6` | `0x134`, `0x7d8..0x816` (AARP Probe `10 × 200ms`), `0x5d8..0x632` (AARP Request `10 × 100ms`, error `-95` drop on failure), `0x292..0x2c8` & `0x53a..0x576` (SNAP OUIs & multicast MAC), `0x43a`/`0x4b8` (node max `0xFD`=253) |
| **Apple Internet Router 3.0.1** (`IPTunnel`) | `atlk:4` (`ATLK`) | 68k `atlk` | 5,474 | `60f226a4dc421a3c44e3e64dee29c80d055ef45e4d53a5cc15296e295b776b92` | `0x1dc..0x214` (IPv4 Domain ID `[0x07,0x01,dist,ip]` + `'DInd':0`), `0x240`/`0x3fe` (UDP port `0x0183` = 387), `0x47a` (22-byte IP Domain Header) |
| **Apple Internet Router 3.0.1** (`Router`) | `CODE:3` (`Main2`) | 68k `CODE` | 33,136 | `5117e321391de07a759af6445e9396089ef4ad78728b577f8abdaa72cb35b7fe` | `0x0000..0x03ba` (InitAURP, Domain Header `ver=1`, `type=2/3`, Null/IPv4 DI), `0x3666` (`InitTunnel`, reads `'UCns':0`, `'KRSz':0`, `'RmSz':0`), `0x37f0..0x552c` (complete AURP state machine, `RouteReceive` jump table `0x4552`), `0x62c0..0x63a0` (tuple length helpers) |
| **Apple Internet Router 3.0.1** (`Router`) | `CODE:1` (`Entry`) | 68k `CODE` | 32,640 | `e9de82981c60b379ceb64e38a7eaaa9405a40aa02294f7ec389201cf3bc006a3` | `RTMGETNETFUNC` (`0x5d32`), `FillInExtNetInfo` (`0x5ec6`), `FillInNonExtNetInfo` (`0x5f1c`), `RTMPOSTNETFUNC` (`0x5f5c`), `RTMPOSTUPDATEFUNC` (`0x60fc`), `RTMGETZONEFUNC` (`0x641a`), `RTMPOSTZONEFUNC` (`0x6ce8`), `RTMPOSTEXTZONEFUNC` (`0x6f72`), `RTMGETZONENETSFUNC` (`0x7296`), `RTMGETDOMAINZONESFUNC` (`0x73ee`), `BuildDomainZoneList` (`0x7518`), `ZMPROCZITUPLESFUNC` (`0x77ee`) |
| **Apple Internet Router 3.0.1** (`Router`) | `CODE:2` (`Main`) | 68k `CODE` | 27,480 | `a1dd19a8adedc1a36faaf9bea05ab0eaabfc1dd44b742ac01413f10346ca9ced` | Core router forwarding / timer support |
| **Apple Internet Router 3.0.1** (`Router`) | `UCns:0`, `KRSz:0`, `RmSz:0` | Mac Resource | 46 / 2 / 2 | Extracted in `air301_rsrc/resources/` | Exact AURP default timers, retry counts, SUI flags (`0x7800`), buffer pool sizes, known-router table max (`768`), remap max (`512`) |

*(Supporting OT 1.1.2 modules `CD02`, `CD10`, `CD22`, `CD32`, `CD90`, `CD95`, `CD99` and AIR `Router_CODE_0`, `Router_AINI_29500`, `IPTunnel_adev_4`, `EtherTalk2_adev_10` were also extracted and hashed in `manifest.json`.)*

---

## 2. ADSP Analysis (`.DSP` `DRVR:126` & Open Transport 1.1.2 `OTLib$adsp`)

### 2.1 Wire Framing & Open-Connection Handshake
- **13-byte fixed ADSP header** (`SrcConnID:2`, `PktFirstByteSeq:4`, `PktNextRecvSeq:4`, `PktRecvWdw:2`, `Descriptor:1`) followed on Open control packets (`0x81 OpenReq`, `0x82 OpenAck`, `0x83 OpenReqAck`, `0x84 OpenDeny`) by an **8-byte parameter block**: `VersionStamp:2 = 0x0100`, `DstConnID:2`, `PktAttnRecvSeq:4` (`OTLib$adsp` `FUN_10001044`, `.DSP` `FUN_000006bc`).
- **Version mismatch (`!= 0x0100`):** Classic `.DSP` (`FUN_000011d4`) actively replies with `OpenDenial (0x84)` carrying `0x0100`, matching *Inside AppleTalk* Ch. 12 and AfterTalk (`ADSPStateMachine.swift`). Open Transport `OTLib$adsp` (`FUN_10003ae4`) silently drops mismatched-version open requests.

### 2.2 Sequence Numbers, Receive Window & `EOM`
- **32-bit signed modular arithmetic** (`(Int32)(a - b)`): confirmed across `.DSP` and `OTLib$adsp`.
- **`EOM` (`0x20`) consumes 1 sequence unit** in both `.DSP` (`FUN_00001cf2`) and `OTLib$adsp` (`FUN_100013b8`), so a zero-length EOM packet advances `SendSeq` / `RecvSeq` by `1`.
- **EOM + AckReq bundling:** When transmitting an EOM data packet, `OTLib$adsp` (`FUN_100013b8`) sets descriptor `0x60` (`EOM | AckReq`), requesting prompt acknowledgment at message boundaries.
- **Retransmit Advice (`0x88`):** `.DSP` (`FUN_0000238e`, offset `+0x82`) initializes `badSeqMax = 3`, matching `ADSPError.swift:176`.

### 2.3 Probe Timer, Retransmit Timer & Congestion Control
- **`.DSP` default timer table (`FUN_0000238e`, ticks in 1/6-second units = 166.67 ms):**
  - **Probe interval:** `0xB4` = 180 × 1/6 s = **30.0 s**.
  - **Max probe retries (`FUN_00000f5c`):** **4** intervals (3 unanswered probes + teardown at **120 s**).
  - **Probe timeout behavior:** On the 4th probe timeout, neither `.DSP` (`FUN_00001fd4`) nor `OTLib$adsp` (`FUN_10002698`) transmits a `CloseAdvice (0x85)` packet (they simply tear down locally with `eTearDown`). AfterTalk transmits `CloseAdvice` per *Inside AppleTalk* Fig. 12-6 (benign / spec-compliant).
  - **Initial retransmit interval:** `0x1E` = 30 × 1/6 s = **5.0 s**, dynamically adjusted via **Jacobson SRTT/RTTVAR** estimation (`.DSP` `FUN_000019a4`, `OTLib$adsp` `FUN_10002b8c`) plus an adaptive congestion window starting at 1 packet (max 50 in `.DSP`, halving on timeout).
  - **Details in `OTLib$adsp` `FUN_10002b8c` (decompiled lines):** the variance is kept at or below SRTT (1437–1439), the timeout is `SRTT + 2 × RTTVAR` (1440), and the window grows by 1 when a full burst is acknowledged without a retransmission (1550–1555; bit 8 marks a burst with one).
  - **Discrepancy vs AfterTalk:** `ADSPError.swift:161` uses a **fixed 500 ms** `retransmitInterval` with no RTT estimation, backoff, or congestion window. Over WAN/AURP/ARAP or slow 68k Mac links, 500 ms causes spurious retransmissions.

### 2.4 Attention Packets (`0x50` / `0x90`)
- **Max payload:** `0x23A` = **570 bytes** (`.DSP` `FUN_000038de` checks `< 0x23B`; `ADSP.h` `attnBufSize = 570`).
- **Attention code range (`0x0000..0xEFFF` vs `0xF000..0xFFFF`):** Neither `.DSP` nor `OTLib$adsp` enforces the `<= 0xEFFF` client bound inside the wire driver itself (relying on API contract), whereas AfterTalk strictly enforces `<= 0xEFFF` on outbound encode (`ADSPWire.swift:673`) while preserving `0xF000..0xFFFF` on decode (`ADSPWire.swift:727`) for packet diagnostics.
- **`PktAttnRecvWdw == 0` validation (MISMATCH):** **Both** `.DSP` (`FUN_0000185a`) and `OTLib$adsp` (`FUN_10002c4c`) explicitly require `PktAttnRecvWdw == 0` on inbound `Attention (0x50)` and `AttentionAck (0x90)` packets and **drop** any packet with a non-zero window field. AfterTalk forces `0` on encode (`ADSPWire.swift:681, 689`) but does **not** reject non-zero `recvWindow` on decode or receipt (`ADSPWire.swift:738-749`).
- **Out-of-order / future Attention:** Both `.DSP` and `OTLib$adsp` withhold `AttentionAck (0x90)` when `PktAttnSendSeq > AttnRecvSeq` (future sequence) or when the client attention buffer is busy. AfterTalk always replies with `0x90` carrying current `attnRecvSeq` (`ADSPStateMachine.swift`, spec-permitted because `AckReq=1`).

### 2.5 Forward Reset (`0x86` / `0x87`) & Close Advice (`0x85`)
- **Forward Reset (`0x86`) receiver validation:** Classic `.DSP` (`FUN_00003a10`) accepts and resets only when `RecvSeq <= PktFirstByteSeq <= RecvSeq + RecvWdw` and only emits `FwdResetAck (0x87)` if `PktFirstByteSeq <= RecvSeq + RecvWdw` (silently dropping future out-of-window resets). `OTLib$adsp` (`FUN_10003108`) relaxes the upper bound and checks `PktFirstByteSeq >= RecvSeq`.
- **Forward Reset Ack (`0x87`) validation:** Both `.DSP` (`FUN_00003ac8`) and `OTLib$adsp` (`FUN_10003260`) validate `SendSeq <= PktNextRecvSeq <= SendWdwSeq + 1`, matching AfterTalk.
- **Close Advice (`0x85`):** `.DSP` (`FUN_0000153c` case 5) closes immediately on `0x85` without checking `PktFirstByteSeq == RecvSeq`; AfterTalk implements the stricter *Inside AppleTalk* p. 12-39 rule (close immediately at `RecvSeq`, defer if in-window).

---

## 3. AURP Analysis (`Apple Internet Router 3.0.1` `IPTunnel` + `Router` `CODE:1`/`CODE:3` + `UCns:0`)

### 3.1 UDP Port 387 & Domain Header (`IPTunnel` `atlk:4`, `CODE:3` `0x0000..0x03ba`)
- **Transport:** UDP port **`387` (`0x0183`)** (`IPTunnel_atlk_4` `0x240`, `0x3fe`), minimum IP Domain Header length check = **22 bytes (`0x16`)** (`0x47a`).
- **Domain Identifier (DI) rules:**
  - **IPv4 DI (8 bytes):** `[0x07, 0x01, distHi, distLo, ip0, ip1, ip2, ip3]` (`IPTunnel_atlk_4` `0x1dc..0x214`; reads optional `'DInd':0` resource for the 16-bit distinguisher, defaulting to `0x0000`).
  - **Null DI (2 bytes):** `[0x01, 0x00]` (`CODE:3` `0x82..0x94`, `0x1b8..0x1c4`).
- **Domain Header layout:** `[dstDI][srcDI][version = 0x0001 (2B)][reserved = 0x0000 (2B)][packetType (2B)]`:
  - `packetType = 0x0002`: Encapsulated 13-byte Long DDP packet (`CODE:3` `0x4c..0x50`, RX dispatch `0x27a -> 0x2a0`).
  - `packetType = 0x0003`: AURP routing/control packet (`CODE:3` `0xa2..0xa6`, RX dispatch `0x280 -> 0x25e -> 0x44ca RouteReceive`).

### 3.2 AURP Default Timers & Constants (`Router` `'UCns':0`, `'KRSz':0`, `'RmSz':0` loaded by `InitTunnel` `CODE:3:0x3666`)
Raw `'UCns':0` (46 bytes): `0000001e 0003 0000005a 0000001e 0003 0005 0400 0002 0001 012c 00000078 7800 0018 0006 0007 001e 0023 02 ff 000d`.

| `UCns:0` Offset | `CODE:3` Field | Value | Meaning |
|---:|---|---:|---|
| `+0x00` (4B) | `0x74(a1)` | `30` (`0x1e`) | Default `UpdateRate` (30 s) |
| `+0x04` (2B) | `0x6e(a1)` | `3` | `Open-Rsp` `UpdateRate` field (3 × 10 s = **30 s**) |
| `+0x06` (4B) | `0x70(a1)` | `90` (`0x5a`) | **`LastHeard` / `Tickle` timeout (90 s = 3 × 30 s)** |
| `+0x0a` (4B) | `0x78(a1)` | `30` (`0x1e`) | `Tickle` / keepalive interval (**30 s**) |
| `+0x0e` (2B) | `0x7c(a1)` | `3` | Max retries for `RI-Req` / `RI-Rsp` / `RI-Upd` / `RD` (**3**) |
| `+0x10` (2B) | `0x7e(a1)` | `5` | Initial reconnect / probe retry count (`5`) |
| `+0x12` (2B) | `0x80(a1)` | `1024` (`0x400`) | Max AURP packet / buffer size |
| `+0x14` (2B) | `0x82(a1)` | `2` | Retransmit interval (`2 s`) |
| `+0x16` (2B) | `0x84(a1)` | `1` | Short retry counter (`1`) |
| `+0x18` (2B) | `0x86(a1)` | `300` (`0x12c`) | Reconnect backoff interval (**300 s = 5 min**) |
| `+0x1a` (4B) | `0x88(a1)` | `120` (`0x78`) | Route holddown / aging interval (**120 s**) |
| `+0x1e` (2B) | `0x8c(a1)` | `0x7800` | Default **SUI flags** (`NA | ND+NRC | NDC | ZC`) |
| `+0x20`/`+0x22` | `0x4a`/`0x4c` | `24` / `6` | Total / minimum reserved packet buffers |
| `+0x26` (2B) | `0x92(a1)` | `30` (`0x1e`) | Secondary timer (30 s) |
| `'KRSz':0` / `'RmSz':0` | `0x10` / `0x06` | `768` / `512` | Max known exterior routers / max remapped networks |

### 3.3 Command Dispatch, Sequence Numbers & State Machine (`CODE:3` `RouteReceive` `0x4530..0x552c`)
- **8-byte AURP header:** `[connID:2][seq:2][cmd:2][flags:2]`.
- **Sequence arithmetic (`CODE:3:0x3c1e`):** Sequenced commands (`RI-Rsp`, `RI-Upd`, sender-initiated `Router-Down`) increment `1..65535`, **skipping `0`** (`65535 -> 1`). Unsequenced commands (`Open-Req`, `Open-Rsp`, `RI-Req`, `Zone-Req`, `Zone-Rsp`, `Tickle`, `Tickle-Ack`, receiver-initiated `Router-Down`) carry `seq = 0`.
- **Jump table (`CODE:3:0x4552`, `cmd 1..15`, `cmd 10..13` dropped):**
  - **`1` `RI-Req` (`0x4e46`):** Validates `connID == senderConnID` (`0x26(a2)`), `seq == 0`; masks SUI flags `& 0x7800`; invokes `RTMGETNETFUNC` (`cmd=1`) and streams paginated `RI-Rsp` packets (`0x4a86`), setting `Last` (`0x8000`) on the final packet.
  - **`2` `RI-Rsp` (`0x4b6a`):** Validates `connID == receiverConnID` (`0x0e(a2)`); checks `seq`; replies with `RI-Ack (cmd=3)` **setting `SZI` (`0x4000`, `bset #14, d2`)**; clears pending flag when `Last` (`0x8000`) is set.
  - **`3` `RI-Ack` (`0x48aa`):** Validates sender `connID` and `seq`; if `SZI` (`0x4000`) is set, triggers `RTMGETZONEFUNC` to push `Zone-Rsp` for the acknowledged networks.
  - **`4` `RI-Upd` (`0x46b8`):** Validates `connID == receiverConnID` and `seq`; replies with `RI-Ack (cmd=3)` **with `SZI` (`0x4000`) set** (`0x46c6`). Null update (`SendNullUpdate` `0x4fba`) sends 1-byte body `0x00`.
  - **`5` `Router-Down` (`0x5118..0x51a0`):**
    - If **`seq == 0`**: matches `senderConnID` (`0x26(a2)`), **replies with `RI-Ack (cmd=3, seq=0, connID=senderConnID)`** (`0x5130 -> 0x4df2`), and tears down sender state!
    - If **`seq != 0`**: matches `receiverConnID` (`0x0e(a2)`), validates sequence and replies with `RI-Ack (cmd=3, seq=pkt.seq, connID=receiverConnID)` (`0x513e -> 0x461a`), and tears down receiver state.
    - When **sending** `Router-Down` (`0x3b74`), if sender connection is open (`bit 7` of `0x10(a2)`), uses `senderConnID` + next sequence number; if only receiver connection is open (`bit 6`), uses `receiverConnID` + `seq = 0`. Error code `-1` (`0xFFFF`) = normal close.
  - **`6` `Zone-Req` (`0x51a4..0x5384`):** Jump table on 2-byte `subcode` (`1..4`):
    - **`subcode 1` & `subcode 2`** (`0x51ca`): Both handled identically! Validates `connID == senderConnID` and `seq == 0`, calls `RTMGETZONEFUNC` (`cmd=3`), transmits paginated `Zone-Rsp (cmd=7, seq=0)`.
    - **`subcode 3` (`GZN`, `0x5288`):** Validates `seq == 0`, `connID == senderConnID`, rejects empty zone (`len == 0`), copies `[0x0003][zoneLen][zoneName]`, calls `RTMGETZONENETSFUNC` (`cmd=0x0d`), replies `Zone-Rsp (cmd=7, flags=0, seq=0)`.
    - **`subcode 4` (`GDZL`, `0x5312`):** Validates `seq == 0`, `connID == senderConnID`, calls `RTMGETDOMAINZONESFUNC` (`cmd=0x0e`), translates the 2-byte `isLast` word returned at buffer offset 0 into AURP header **`Last` flag `0x8000`** (`0x5368..0x5370`), overwrites offset 0 with `subcode = 0x0004`, and sends `Zone-Rsp (cmd=7, seq=0)`.
  - **`7` `Zone-Rsp` (`0x5388..0x552c`):** Validates `connID == receiverConnID` and `seq == 0`; dispatches `subcode 1` -> `RTMPOSTZONEFUNC` and `subcode 2` -> `RTMPOSTEXTZONEFUNC` (note: `CODE:3` does not initiate client-side `GZN`/`GDZL` requests, so subcodes 3/4 jump back to `0x4686`).
  - **`8` `Open-Req` (`0x4ed0..0x4fb8`):** Checks `version == 0x0001` (else replies `Open-Rsp` with error `-5 = 0xFFFB` `invalidVersion` at `0x4fb4`), **rejects `connID == 0` (`0x4ee0`) and `seq != 0` (`0x4ee8`)**! If `senderConnID` is already open with a *different* `connID`, sends a Null `RI-Upd` (`0x4f26 -> 0x4fba`) instead of blindly overwriting. Unknown peer when learning disabled -> `-7` (`0xFFF9` auth error); table full -> `-6` (`0xFFFA` insufficient resources). Replies `Open-Rsp (cmd=9, seq=0, body=[updateRate=3 (2B), optCount=0 (1B)])`.
  - **`9` `Open-Rsp` (`0x5052..0x5114`):** Validates `connID == receiverConnID`, `seq == 0`; negative `updateRateOrError` (`bmi 0x50f4`) rejects; non-negative marks receiver open (`bset #6, 0x10(a2)`) and immediately sends `RI-Req` (`0x50f0 -> 0x38d2`).
  - **`14` `Tickle` (`0x4818`) / `15` `Tickle-Ack` (`0x483e`):** Both carry `seq = 0`, `flags = 0`, 0-byte body. `Tickle` matches `senderConnID` (`0x26(a2)`) and replies `Tickle-Ack`; `Tickle-Ack` matches `receiverConnID` (`0x0e(a2)`) and refreshes `lastHeard` (`0x16(a2)`).

### 3.4 Tuple Encodings, Events & Zone Pagination (`CODE:1` `0x5d00..0x7900`)
- **`RI-Rsp` & `GZN-Rsp` Route Tuples** (`RTMGETNETFUNC` `0x5d32`, `FillInExtNetInfo` `0x5ec6`, `FillInNonExtNetInfo` `0x5f1c`, `RTMPOSTNETFUNC` `0x5f5c`):
  - **Non-extended (3 bytes):** `[net:2 BE][dist:1]` (`bit 7 = 0`).
  - **Extended (6 bytes):** `[rangeStart:2 BE][0x80 | dist:1][rangeEnd:2 BE][0x00:1]`. On decode (`0x6090`), AIR skips byte 5 without requiring it to be `0x00`, **and aborts with error `-1100` if `dataLen % 3 != 0`** (`0x5f78..0x5f9c`). Adds tunnel hop cost (or uses port hop cost if Hop-Count Reduction active) and validates `0..15` hops.
- **`RI-Upd` Event Tuples** (`RTMPOSTUPDATEFUNC` `0x60fc`, confirmed in `CODE:3:0x6346` & `CODE:1:0x657c`):
  - **`0` Null:** **1 byte** (`[0x00]`).
  - **Non-extended:** **4 bytes** (`[event:1][net:2 BE][dist:1]`).
  - **Extended:** **6 bytes — NO trailing `0x00` byte!** (`[event:1][rangeStart:2 BE][0x80 | dist:1][rangeEnd:2 BE]`).
  - **Event codes (`0x624a..0x628c`):**
    - `1` (`NA` — Network Added) & `4` (`NDC` — Network Distance Change): identical route add/update handler (`0x6270 -> jsr 0x45a(a5)`), checks `distance >= 15`.
    - `2` (`ND` — Network Deleted) & `3` (`NRC` — Network Route Change): **identical route delete handler** (`0x628c -> jsr 0x462(a5)`)! (Confirmed directly from binary: per RFC 1504 p. 36, `NRC` means the sender's route shifted to another exterior router so the receiver must drop the route via this sender.)
    - `5` (`ZC` — Zone Change) and unknown `> 4`: consumes the 4B/6B tuple without mutating RTMP (`0x6252..0x6256`); zone refresh is handled via `SZI` / `ZI-Req`.
- **`ZI-Rsp` Subcode `1` vs `2` & Optimized Offsets** (`RTMGETZONEFUNC` `0x641a`, `RTMPOSTZONEFUNC` `0x6ce8`, `RTMPOSTEXTZONEFUNC` `0x6f72`, `ZMPROCZITUPLESFUNC` `0x77ee`):
  - **Subcode `1` (Non-Extended / Single-Packet):** `count` (bytes 2..3) = **exact tuple count in this packet**. Loop stops at `min(count, bufEnd)`, early-exits if `count == 0`, rejects raw zone string length `> 32` (`-1200`).
  - **Subcode `2` (Extended / Multi-Packet Single-Network):** Used **only** when one extended network's zone list spans multiple packets; `count` (bytes 2..3) = **TOTAL zones for that network across all packets**, NOT per-packet count! `RTMPOSTEXTZONEFUNC` tracks remaining zones until `0` and expects raw `[net:2][len:1][name]` tuples.
  - **Optimized Offset Tuple (`[net:2][0x8000 | offset:2]`):** `offset` (15-bit) is relative to **byte 6 of the `ZI-Rsp` body** (`subcode[2] + count[2] + firstNet[2]`, i.e., the length byte of the first zone name) — independently verified in 3 functions (`0x670a`, `0x6d78`, `0x7806`).
- **`GZN-Rsp` (`subcode 3`)** (`RTMGETZONENETSFUNC` `0x7296`): `[0x0003:2][zoneLen:1][zoneName][tupleCount:Int16 BE][RI-Rsp tuples]`. Rejects empty zone name (`paramErr = -50`), returns `tupleCount = 0` when no routes match, truncates cleanly at packet MTU (`0x737c..0x73a0`).
- **`GDZL-Rsp` (`subcode 4`)** (`RTMGETDOMAINZONESFUNC` `0x73ee`, `BuildDomainZoneList` `0x7518`): **1-based `startIndex`** echoed in bytes `2..3`; **never** writes `-1` into `startIndex` for end-of-list, instead signaling end-of-list via AURP header **`Last` (`0x8000`)** while chunking zone Pascal strings cleanly within the packet buffer (`0x768c..0x76c2`).

---

## 4. AARP, ELAP/SNAP & DDP Analysis (`OTLib$ddp`, `OTLib$adev802x`, `EtherTalk2` `atlk:10`, `.MPP`)

### 4.1 AARP Probing, Resolution & Address Bounds
- **AARP Probe count & interval (`EtherTalk2_atlk_10` `0x134`, `0x7d8..0x816`):**
  - Sends **10 probes** (`dbra d3` with `d3 = 9`) spaced at **`2 × 6 = 12` Mac ticks = 200 ms** each (**2.0 s** total).
  - **CRITICAL MISMATCH in AfterTalk:** `AppleTalkAddressAcquirer.swift:14-15` sets `probeCount = 10` (MATCH) but **`probeIntervalSeconds = 0.01` (10 ms — 20× too fast!)**, finishing all 10 probes in 100 ms before slow Classic 68k Macs can reply with an AARP Response conflict!
- **AARP Request retries & failure behavior (`EtherTalk2_atlk_10` `0x5d8..0x632`):**
  - Sends up to **10 AARP Requests** spaced at **`6` ticks = 100 ms** each (1.0 s total).
  - On failure (all 10 unanswered), `EtherTalk2_atlk_10` (`0x632`) returns error `-95` (`0xa1`) and **drops the unicast DDP packet**.
  - **CRITICAL MISMATCH in AfterTalk:** `LocalAppleTalkService.swift:736` (`resolveMac`) falls back to returning **`EtherTalkConstants.broadcastMac` (`09-00-07-FF-FF-FF`)** when AARP resolution fails, broadcasting unicast traffic (such as AFP/ASP/ADSP packets) to the entire AppleTalk segment!
- **Startup network range (`OTLib$ddp` `FUN_10007d44`):**
  - Extended networks without a router pick random tentative networks across **`0xFF00..0xFFFE`** (255 networks).
  - **MISMATCH in AfterTalk:** `AppleTalkAddressAcquirer.swift:17` defaults `networkRange: ClosedRange<UInt16> = 0xFF00...0xFF00` (probing only single network `0xFF00`, ignoring `startupNetworkRange = 0xFF00...0xFFFE` declared right above it on line 9!).
- **Node ID bounds (`OTLib$ddp` `FUN_10007ce4`, `FUN_10007d44`; `EtherTalk2_atlk_10` `0x43a`, `0x4b8`):**
  - Extended (Phase 2 EtherTalk/TokenTalk): **`1..253` (`0x01..0xFD`)** (`0xFE` reserved on extended networks, `0xFF` broadcast). **MATCH** (`AppleTalkAddressAcquirer.swift:99`).
  - Non-extended (LocalTalk / Phase 1): **`1..254` (`0x01..0xFE`)**.

### 4.2 ELAP / IEEE 802.3 LLC/SNAP & Multicast MACs
- Confirmed byte-for-byte in `EtherTalk2_atlk_10` (`0x292..0x2c8`, `0x53a..0x576`) and `OTLib$adev802x` (`FUN_10002490`, data `@0x6c2d`, `@0x6ca1`):
  - **AppleTalk DDP SNAP:** `AA-AA-03 08-00-07 80-9B` — **MATCH** (`AppleTalkStack.swift:208-213`).
  - **AARP SNAP:** `AA-AA-03 00-00-00 80-F3` — **MATCH** (`AppleTalkStack.swift:212, 214`).
  - **AppleTalk Broadcast MAC:** `09-00-07-FF-FF-FF` — **MATCH** (`AppleTalkStack.swift:217`).
  - **Zone Multicast MAC:** `09-00-07-00-00-(DDP_checksum(upper(zone)) % 253)` — **MATCH** (`AppleTalkRouting.swift`).
  - **AARP Packet Header:** `hwType=0x0001`, `protoType=0x809B`, `hwLen=6`, `protoLen=4`, `func=1(Req)/2(Rsp)/3(Probe)`, 28 bytes total — **MATCH** (`AppleTalkStack.swift:911-946`).

### 4.3 DDP Checksum, Long Header Enforcement & Hop Count
- **DDP Checksum (`OTLib$ddp` `FUN_10003f24`):**
  - 16-bit checksum over bytes `4..<ddpLen`: for each byte, `sum = (sum + byte) & 0xFFFF; sum = ROL16(sum, 1)`; if final result is `0`, emit `0xFFFF` (`0x0000` means "no checksum").
  - `DDPHelper.computeChecksum` (`AppleTalkStack.swift:727-737`) matches the algorithm, **HOWEVER**:
    1. **MISMATCH — RX checksum never verified:** `LocalAppleTalkService.swift:304` and `AURPTunnelService.swift:1005` **never call `DDPHelper.verifyChecksum(ddp)`** on received datagrams, silently accepting corrupted frames with non-zero checksums.
    2. **MISMATCH — Missing `lapType: 2` on EtherTalk RX:** `LocalAppleTalkService.swift:304` calls `DDPHelper.parse(parsed.payload)` **without `lapType: 2`**, so malformed/truncated 5..12-byte EtherTalk Phase 2 frames are misparsed as Short DDP headers (which are illegal on EtherTalk Phase 2!).
- **Hop count limit:** 4-bit field in bits `13..10` (`0x3C00`), max **15 (`0x0F`)**; routers discard packets with `hopCount == 15` instead of forwarding. `AURPTunnelService.swift:1002` checks `hopCount < 15` (MATCH), and `DDPConstants.maxPayloadSize = 586` (MATCH).

---

## 5. ATP & ASP Analysis (`.ATP` `DRVR:10`, `.XPP` `DRVR:40`, `OTLib$atp`)

### 5.1 ATP (`DRVR:10` & `OTLib$atp` `CD25:25`)
- **Control byte (`byte 0`):**
  - Bits `7..6`: `0x40` = `TReq`, `0x80` = `TResp`, `0xC0` = `TRel`.
  - Bit `5` (`0x20`): `XO` (Exactly-Once).
  - Bit `4` (`0x10`): `EOM` (End-of-Message — `TResp` only, never `TReq`).
  - Bit `3` (`0x08`): `STS` (Send Transmission Status).
  - **Bits `2..0` (`0x07`): `TRel` timeout indicator** — confirmed in both `OTLib$atp` (`FUN_10001568`, `FUN_10002188`) and Classic `.ATP` (`DRVR_10_ATP_full.asm` `0x854..0x86a`):
    - `0` = 30 s, `1` = 1 min (60 s), `2` = 2 min (120 s), `3` = 4 min (240 s), `4` = 8 min (480 s); default `0` (30 s).
    - **MISSING in AfterTalk:** `ATPPacketBuilder.swift:80-112` always leaves bits `2..0 = 0` with no parameter to encode extended `TRelTime` (`NSendRequest` / `AppleTalk.h` `TRelTime`), and neither `PacketDecoder+ATP_ASP.swift:133-146` (`formatATPControl`) nor `AppleTalkStack.swift:835-846` (`atpControlName`) decodes bits `2..0` (and `atpControlName` omits `+STS` too).
- **Partial `TResp` Retry Timer Reset (MISMATCH):**
  - Both `OTLib$atp` (`FUN_10001cb8`) and Classic `.ATP` (`DRVR_10_ATP_full.asm` `0xf04`) **reset the request retry timer whenever any expected `TResp` packet arrives** in a multi-packet response (up to 8 packets).
  - AfterTalk's `AppleTalkPacketDispatcher.swift:315-355, 547-595` runs a fixed single deadline task without resetting the retry timer on partial `TResp` arrivals, causing premature retries/timeouts during large 8-packet AFP reads over slow links.
- **`TRel` byte 1 (`bitmapOrSeq`):** `OTLib$atp` (`FUN_10001568`) sets byte 1 = `0xFF`; responder `FUN_100028dc` ignores byte 1. AfterTalk sends `0x00` (`ATPPacketBuilder.swift:152`) — wire-compatible.

### 5.2 ASP (`DRVR:40` `.XPP` — Critical Interoperability Bugs Found!)
Direct 68k disassembly of System 7.6.1 `.XPP` (`DRVR_40_XPP_full.asm`) uncovered **four high-severity mismatches** in AfterTalk's ASP client/handlers:

1. **ASP `Tickle` (func `5`) MUST send `bitmap = 0x00` — MISMATCH (FIX REQUIRED):**
   - `.XPP` (`0x488..0x4b4`): issues ATP `NSendRequest` (`0xf8`) with `atpFlags = 0x00` (ALO), **`bitmap = 0x00`** (`numOfBuffs = 0`), `retryInterval = 0x1e` (**30 s**), `retryCount = 0xFFFF` (infinite).
   - AfterTalk `ASPClient.swift:153` sends Tickle with **`bitmap: ATPPacketBuilder.bitmapSingle` (`0x01`)**! Even AfterTalk's own `PacketDecoder+ATP_ASP.swift:225` rejects Tickles with `bitmapOrSeq != 0`!
2. **Inbound ASP `Tickle` MUST NOT send an ATP `TResp` — CRITICAL MISMATCH (FIX REQUIRED):**
   - `.XPP` (`0xaa0..0xae2`): receiving an inbound `Tickle (func 5)` resets the 120 s session maintenance VBL timer (`0x1c20` = 7,200 Mac ticks = **120.0 s** at `0xaca`) and **DOES NOT send any ATP `TResp`!**
   - AfterTalk `BackgroundPacketHandlers.swift:58-95` (`TickleHandler`) **transmits an ATP `TResp`** echoing `userBytes`! Because Classic Mac OS AppleShare servers send Tickles as a single infinite-retry ATP `NSendRequest` (`retryCount = 0xFFFF`, `bitmap = 0x00`), receiving a `TResp` **completes and kills the server's tickle loop**!
3. **ASP `Write` (func `6`) MUST NOT prepend a 2-byte `CBSize` prefix — MISMATCH (FIX REQUIRED):**
   - `.XPP` (`0x6d2..0x744`): `ASPWrite (func 6)` transmits the raw `commandBlock` directly (`reqLength = cbSize`, `reqPointer = cbPtr`), with **NO 2-byte `CBSize` length prefix** on the wire!
   - AfterTalk `ASPPacketBuilder.swift:99-105` (`writePayload`) prepends a 2-byte big-endian `commandBlock.count` before `commandBlock`, and `ASPClient.sendWrite` (`ASPClient.swift:383-418`) uses it! (This bogus prefix is why `AppleTalkTransport.swift:282` had to bypass `sendWrite` and use `sendCommandWithWriteData` / ASP Command func 2 as a workaround.)
4. **ASP `Write` Final Response Has No ATP Retries — MISMATCH (FIX REQUIRED):**
   - `.XPP` (`0x724`): both `ASPCommand` and `ASPWrite` use `retryCount = 0xFFFF` so the initial ATP `TReq` is retried until a `WriteContinue`/reply arrives or the 120 s session maintenance timer expires.
   - AfterTalk `ASPClient.swift:322, 366, 409, 451-524` (`handleWriteFlow`) fires the initial `TReq` once via `sendRequestWithoutWait` and times out with `ATPResponseTimeout(attempts: 1)` after a single wait with **zero ATP TReq retries** if the initial request or `WriteContinue` is lost.
- **Confirmed ASP Matches:**
  - Session maintenance timeout = `0x1c20` = 7,200 ticks = **120 s**; tickle interval = `0x1e` = **30 s** (`ASPClient.swift:27`: MATCH).
  - ASP sequence numbers start at `0`, post-incremented (`0x6c0..0x6c4`: MATCH).
  - `aspMaxCmdSize = 578` (`0x242`), `aspQuantumSize = 4624` (`0x1210` = 8 × 578) (MATCH).

### 5.3 A fast Write reply can freeze System 7.5.5
Read from the memory of a frozen emulated Mac (System 7.5.5, `.XPP` version 58.1.3; offsets count from the driver's header). The Mac sends nothing any more, its clock stops, and the processor is always busy.

A Write ends when two things have happened: the server has released the write data (ATP TRel for the WriteContinue), and its reply has arrived. Each has a completion routine, and the later one finishes the Write:

- The reply's routine (`0x748`, at `0x782`) sets a flag in the Write's parameter block (offset `0x1f`). If the WriteContinue's `ioResult` is no longer above 0, it finishes the Write.
- The release's routine (`0xc04`) finishes the Write if that flag is set.

The system stores the WriteContinue's `ioResult` just before it calls the release's routine. When the reply arrives between the two, the reply's routine finishes the Write, and then the release's routine finishes it again. To finish a Write, the driver takes it out of a list (`0x4e2`) with interrupts off, and the search (`0x4f2..0x4f8`) has no end for an entry that is not in the list.

So the server sends the reply first and the release after it (`ASPServerSessionImpl.releaseWriteData`). Then the reply's routine cannot run between the two steps of the release. *Inside AppleTalk* sets no order between the two transactions.

Checked with a Basilisk II that waits up to 5 ms for the next packet before the release's routine starts: with the release first, the Mac froze in its first upload (2 of 2).

---

## 6. Diff Table vs Current AfterTalk (`Sources/AppleTalkCore/` & `Sources/AFPProtocol/AppleTalk/`)

| Subsystem | Protocol Feature | Classic Mac OS Binary Truth | AfterTalk File & Line(s) | Verdict |
|---|---|---|---|---|
| **ADSP** | 13B header + 8B Open params (`ver=0x0100`), `EOM` = 1 seq + `0x60` (`EOM\|AckReq`), `badSeqMax = 3`, `probe = 30s × 4 (120s)`, Attn max `570 B` | `.DSP` `FUN_000006bc`, `0f5c`, `1cf2`, `238e`, `38de`; `OTLib$adsp` `FUN_10001044`, `13b8` | `ADSPWire.swift:60-64, 677`, `ADSPError.swift:159-160`, `ADSPStateMachine.swift:1204` | **MATCH** |
| **ADSP** | Attention `PktAttnRecvWdw == 0` check on RX | Both `.DSP` `FUN_0000185a` and `OTLib$adsp` `FUN_10002c4c` **drop** `0x50`/`0x90` if `recvWindow != 0` | `ADSPWire.swift:681, 689` (TX OK), `738-749` (RX does not reject `!= 0`) | **MISMATCH — FIX REQUIRED** |
| **ADSP** | Data retransmit timer & congestion control | `.DSP` `FUN_000019a4`, `238e` & `OTLib$adsp` `FUN_10002b8c`: initial `5.0 s`, Jacobson SRTT/RTTVAR + adaptive cwnd | `ADSPError.swift:161` (fixed `500 ms`, no RTT estimation or backoff) | **MISMATCH — FIX REQUIRED** |
| **ADSP** | Forward Reset (`0x86`) & Ack (`0x87`) bounds | `.DSP` `FUN_00003a10` checks `RecvSeq <= seq <= RecvSeq+Wdw`; Ack checks `SendSeq <= nextRecv <= SendWdw+1` | `ADSPStateMachine.swift` (matches Ack bounds; verify future out-of-window drop) | **MATCH** |
| **AURP** | UDP 387, 22B IPv4 Domain Header (`ver=1`, `type=2/3`), IPv4 & Null DIs, `cmd 1..9,14,15`, seq `1..65535` skipping `0` | `IPTunnel_atlk_4` `0x1dc..0x47a`; `CODE:3` `0x4c..0xa6`, `0x3c1e`, `0x4552` | `AURPProtocol.swift:23-32, 108-297, 332-341` | **MATCH** |
| **AURP** | `RI-Rsp`/`GZN-Rsp` tuples (3B / 6B w/ `0x00`), `RI-Upd` tuples (1B null / 4B / 6B no `0x00`), `NRC` deletes route, `ZI-Rsp` optimized offset base = byte 6, `GDZL` 1-based + `Last` flag | `CODE:1` `0x5ec6`, `0x5f1c`, `0x60fc`, `0x628c`, `0x670a`, `0x753a`; `CODE:3` `0x6330`, `0x6346` | `AURPProtocol.swift:361-471, 781-816`, `AURPTunnelService.swift:1082-1086, 1141-1160` | **MATCH** |
| **AURP** | `Zone-Req` subcode `2` (`zoneInfoExtended`) accepted on RX | `CODE:3` `0x51a4..0x51ca` accepts both subcode `1` and `2` identically | `AURPProtocol.swift:713` (`case .zoneInfoExtended: return nil`) | **MISMATCH — FIX REQUIRED** |
| **AURP** | `RI-Upd` `ZC` (Zone Change, event `5`) handling & `SZI` flag | `CODE:3` `0x46c6` always sets `SZI` (`0x4000`) on `RI-Ack` for `RI-Upd` and refreshes zones | `AURPTunnelService.swift:1096-1097` (`case .netZoneChange: break`), `1104` (only sets `SZI` on `addedAny`) | **MISMATCH — FIX REQUIRED** |
| **AURP** | Inbound `Router-Down` (`seq == 0`) on `senderConnID` MUST send `RI-Ack` | `CODE:3` `0x5128..0x5134` replies `RI-Ack (cmd=3, seq=0, connID=senderConnID)` | `AURPTunnelService.swift:1181-1183` (clears `senderConnID` without sending `RI-Ack`) | **MISMATCH — FIX REQUIRED** |
| **AURP** | `close()` sends `Router-Down` for active `senderConnID` | `CODE:3` `0x3b74` sends RD on sender connection (`senderConnID`, next seq) when open | `AURPTunnelService.swift:618-633` (only sends RD for `receiverConnID`, `seq=0`) | **MISMATCH — FIX REQUIRED** |
| **AURP** | `RI-Req` retries & `90 s` `LastHeard` dead-peer timeout | `UCns:0` `+0x06 = 90 s` (`LastHeard`), `+0x0e = 3` retries, `+0x14 = 2 s` retry interval | `AURPTunnelService.swift:922-931` (single unretried `RI-Req`), `975-988` (`lastHeardFromPeer` never checked!) | **MISMATCH — FIX REQUIRED** |
| **AURP** | `ZI-Rsp` subcode `2` (`isExtended`) multi-packet tracking & `declaredCount` / 32B limit | `CODE:1` `RTMPOSTZONEFUNC` (`0x6ce8`) & `RTMPOSTEXTZONEFUNC` (`0x6f72`): subcode 2 `count` = total zones across packets; rejects zone len `> 32` | `AURPProtocol.swift:609, 722-730, 781-816`, `AURPTunnelService.swift:1114-1126` (ignores `isExtended`/`declaredCount`, premature `finishZonesWait()`) | **MISMATCH — FIX REQUIRED** |
| **AURP** | `RI-Rsp` & `NA` hop-count `>= 15` filtering & `dataLen % 3` validation | `CODE:1` `RTMPOSTNETFUNC` (`0x5f78`, `0x6004..0x60ba`) & `RTMPOSTUPDATEFUNC` (`0x6270`) reject `len % 3 != 0` and hops `>= 15` | `AURPProtocol.swift:347, 374-395`, `AURPTunnelService.swift:1042, 1076-1081` | **MISMATCH — FIX REQUIRED** |
| **AURP** | `Open-Req` validation (`connID != 0`, `seq == 0`) & sender MTU pagination (`RI-Rsp`/`ZI-Rsp`/`GZN-Rsp`/`GDZL-Rsp`) | `CODE:3` `0x4ede..0x4ee8` rejects `connID==0`/`seq!=0`; `CODE:1` paginates all responses within MTU (`UCns:0 +0x12 = 1024`) | `AURPTunnelService.swift:1186-1280` (no `connID`/`seq` guard; single unchunked packets) | **MISSING / MISMATCH** |
| **AARP** | Probe count & interval (`10 × 200 ms`) | `EtherTalk2_atlk_10` `0x134`, `0x7d8..0x816`: **10 probes × 200 ms** (`12` ticks = 2.0 s total) | `AppleTalkAddressAcquirer.swift:14-15` (`probeCount = 10`, **`probeIntervalSeconds = 0.01`** = 10 ms!) | **MISMATCH — FIX REQUIRED** |
| **AARP** | Startup network range (`0xFF00..0xFFFE`) | `OTLib$ddp` `FUN_10007d44`: `0xFF00..0xFFFE` (255 networks) | `AppleTalkAddressAcquirer.swift:17` (default `0xFF00...0xFF00` ignores `startupNetworkRange` on line 9!) | **MISMATCH — FIX REQUIRED** |
| **AARP** | Unresolved AARP Request fallback (drop vs broadcast) | `EtherTalk2_atlk_10` `0x5d8..0x632`: 10 × 100 ms retries, then error `-95` and **drop packet** | `LocalAppleTalkService.swift:736` (returns `broadcastMac` `09-00-07-FF-FF-FF`!) | **MISMATCH — FIX REQUIRED** |
| **AARP / ELAP** | Node ID bounds (`1..253` ext), SNAP OUIs (`08-00-07-80-9B` / `00-00-00-80-F3`), Broadcast/Zone Multicast MACs | `OTLib$ddp` `FUN_10007ce4`, `OTLib$adev802x`, `EtherTalk2_atlk_10` `0x292..0x576` | `AppleTalkAddressAcquirer.swift:99`, `AppleTalkStack.swift:208-218, 911-946` | **MATCH** |
| **DDP** | RX Checksum verification & Long-header enforcement (`lapType: 2`) on EtherTalk | `OTLib$ddp` `FUN_10003f24` (ROL16, `0 -> 0xFFFF`); EtherTalk Phase 2 carries Long DDP only | `LocalAppleTalkService.swift:304` (calls `DDPHelper.parse` without `lapType: 2`, never calls `verifyChecksum`), `AURPTunnelService.swift:1005` (no `verifyChecksum`) | **MISMATCH — FIX REQUIRED** |
| **DDP** | Hop count limit (`< 15`) & max payload `586 B` | Max 15 hops (`0x0F`), 586 B payload | `AppleTalkStack.swift:230`, `AURPTunnelService.swift:1002` | **MATCH** |
| **ATP** | `TRel` timeout indicator bits `2..0` (`30s/1m/2m/4m/8m`) | `OTLib$atp` `FUN_10001568`/`2188`, `.ATP` `0x854..0x86a` encode/decode bits `2..0` | `ATPPacketBuilder.swift:80-112` (hardcoded `0`), `PacketDecoder+ATP_ASP.swift:133-146` & `AppleTalkStack.swift:835-846` (omit bits `2..0`; `atpControlName` omits `+STS`) | **MISSING** |
| **ATP** | Partial `TResp` resets retry timer | `OTLib$atp` `FUN_10001cb8` & `.ATP` `0xf04` reset retry timer on each expected `TResp` | `AppleTalkPacketDispatcher.swift:315-355, 547-595` (fixed single timeout, never reset on partial `TResp`) | **MISMATCH — FIX REQUIRED** |
| **ASP** | Outbound `Tickle` (func `5`) ATP bitmap | `.XPP` `0x488..0x4b4`: ALO (`0x00`), **`bitmap = 0x00`**, `30 s`, `retryCount = 0xFFFF` | `ASPClient.swift:153` (`bitmap: bitmapSingle` = **`0x01`**; even `PacketDecoder+ATP_ASP.swift:225` rejects `!= 0`!) | **MISMATCH — FIX REQUIRED** |
| **ASP** | Inbound `Tickle` (func `5`) MUST NOT send ATP `TResp` | `.XPP` `0xaa0..0xae2`: resets `0x1c20` (120 s) VBL timer and **sends NO `TResp`** | `BackgroundPacketHandlers.swift:58-95` (`TickleHandler` sends `TResp`, killing Classic Mac server tickle loops!) | **MISMATCH — FIX REQUIRED (CRITICAL)** |
| **ASP** | `ASPWrite` (func `6`) payload framing (NO 2-byte `CBSize` prefix) | `.XPP` `0x6d2..0x744`: sends raw `commandBlock` directly (`reqLength = cbSize`) | `ASPPacketBuilder.swift:99-105` & `ASPClient.swift:395` (prepends bogus 2-byte `CBSize`; worked around in `AppleTalkTransport.swift:282`) | **MISMATCH — FIX REQUIRED** |
| **ASP** | `ASPWrite` initial `TReq` retries | `.XPP` `0x724`: `retryCount = 0xFFFF` until reply or 120 s timeout | `ASPClient.swift:322, 366, 409, 451-524` (`sendRequestWithoutWait`, `attempts: 1`, zero retries) | **MISMATCH — FIX REQUIRED** |
| **ASP** | Maintenance timeout `120 s`, Tickle `30 s`, seq starts at `0`, `maxCmd=578`, `quantum=4624` | `.XPP` `0x49c`, `0x6c0..0x6c4`, `0xaca` (`0x1c20` ticks) | `ASPClient.swift:27`, `ASPPacketBuilder.swift` | **MATCH** |
