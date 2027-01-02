# Workstream 05 (`05-printers`): Classic Mac OS Printer Drivers, GrayShare & LPR Reverse Engineering Report

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering Campaign — Priority 1  
**Scope:** Authentic Classic Mac OS Chooser printer drivers (`ImageWriter` / `AppleTalk ImageWriter` / `LQ AppleTalk ImageWriter`, `DeskWriter 3.1` / `5.0`, `StyleWriter 1200` / `Color StyleWriter 1500` / `2200` / `2500` / `Pro` + `Printer Share` / **GrayShare**, `LaserWriter 8` / `PrintingLib` / `Desktop Printer Utility`)  
**Target Codebase Diff:** `Sources/PAPProtocol/` (read-only audit)  
**Vault Paths:**
- Extracted binaries & resources: `~/AfterTalkRE/extracted/05-printers/`
- Ghidra 11.3.2 projects: `~/AfterTalkRE/ghidra_projects/05-printers/`
- Disassembly / C pseudocode / symbols: `~/AfterTalkRE/disassembly/05-printers/`

---

## Executive Summary of Critical Findings

Reverse engineering the authentic 68k and PowerPC Classic Mac OS printer drivers uncovered **seven high-impact wire-protocol mismatches** (including one complete transport-layer misconception) against AfterTalk's current `Sources/PAPProtocol/` implementation:

1. **GrayShare / Color StyleWriter is NOT PAP and does NOT send raster bands (`MISMATCH — ARCHITECTURAL`)**:
   - Authentic `Printer Share` v1.1.3 (`INIT/pbc2`) and `StyleWriter 1200` / `Color SW 1500` / `Color SW 2500` / `Color SW Pro` run over **ADSP (AppleTalk Data Stream Protocol)** — never PAP.
   - Their real NBP entity types have **no spaces**: `"StyleWriter1200"`, `"ColorStyleWriter2400"` (used by 2200/2400/2500), and `"ColorStyleWriterPro"` — none of AfterTalk's `"Color StyleWriter"`, `"StyleWriter"`, or `"GrayShare"` match Chooser lookups.
   - **Can we decode GrayShare raster bands directly to PNG/PDF? No — GrayShare does not transmit raster bands.** Over ADSP, the client uses a 12-opcode binary RPC protocol (`0x00..0x16`) to stream a **print file with one QuickDraw picture per page** (§4.4). Rasterization occurs exclusively on the host Mac.
2. **ImageWriter II & LQ PAP Status is a Binary Bitmask, NOT `"status: idle"` (`MISMATCH — BREAKS REAL DRIVERS`)**:
   - `AppleTalk ImageWriter` v7.0.1 and `LQ AppleTalk ImageWriter` v7.0.1 test individual bits in the PAP `Status` payload via `_BitTst` (`0xA85D`). Sending ASCII `"status: idle"` sets byte 0 to `'s'` (`0x73 = 0b0111_0011`), which asserts **Sheet Feeder + Out of Paper + Cover Open**, causing real Classic Mac drivers to immediately throw hardware-fault alerts and abort printing. Idle status must be binary `[0x80, 0x00]` (color ribbon) or `[0x00, 0x00]` (mono), and busy `[0x80, 0x80]`.
3. **ImageWriter LQ Requires Interactive `ESC ?` -> `"LQ[C][E/Fn][P]\r"` Device ID Handshake (`MISSING — BREAKS LQ`)**:
   - At job start and end, `LQ AppleTalk ImageWriter` posts an async `PAPRead` and sends `ESC ?` (`0x1B 0x3F`). If the printer does not reply with `"LQ...\r"`, the driver aborts with Alert `-8136` (*"The selected device is not responding as an ImageWriter LQ."*). AfterTalk's `PAPServer` currently only responds to PostScript DSC queries on `.laserWriter`.
4. **ImageWriter LQ Uses `ESC U nnnn b0 b1 b2` for 24-Pin Repeat Runs (`MISSING`)**:
   - When a 24-pin (3-byte) column repeats >= 5 times, `LQ AppleTalk ImageWriter` emits `ESC U nnnn b0 b1 b2`. `ImageWriterDecoder.swift` only handles `ESC V` (8-pin repeat) and `ESC C` (24-pin literal), causing `ESC U` payloads to corrupt output as text.
5. **DeskWriter PAP Status Requires `\r` Terminator and No Space After `:` (`MISMATCH — BREAKS DESKWRITER`)**:
   - `DW 3.1 (AppleTalk)` loops until `'\r'` (`0x0D`) without skipping spaces after `':'`. AfterTalk's `"status: idle"` (no `\r`, space after `:`) causes the driver to scan past the status buffer into uninitialized stack memory and fail to parse `'i'`/`'b'`. Must be `"status:idle\r"` and `"status:busy\r"`.
6. **DeskWriter PCL3 Emits `ESC * b <n> X` Horizontal Raster X-Offset (`MISSING`)**:
   - `DW 3.1` emits lowercase combined `<n> x` (`ESC * b <n> X`) within raster blocks; `PCL3Decoder.swift` omits `case (0x2A, 0x62, 0x58)`, misaligning indented bands.
7. **LaserWriter 8.5.1 DSC Query Gaps (`MISMATCH / MISSING`)**:
   - Dynamic PPD feature queries from `PSUtilsLib.pef` use **`*?`** prefix (`%%?BeginFeatureQuery: *?LanguageLevel`), whereas `PostScriptDSC.swift` only matches `*LanguageLevel`.
   - `PrintingLib` `TEXT 1004` sends an empty-argument `%%?BeginQuery:\r(OK) = flush\r%%?EndQuery: IMASpooler\r` spooler probe (not `rUaSpooler`), and `STR# 1014` queries `*Resolution`, `*InstalledMemory`, `*Duplex`, and `ADOIsBinaryOK?`, all missing from `PostScriptDSC.swift`.
   - **Good news on Classic Mac LPR (RFC 1179):** `PrintingLib 8.5.1` (`PCFSharedLib68K`/`PCFSharedLibPPC`) matches AfterTalk's `LPRProtocol.swift` & `LPRServer.swift` byte-for-byte (port 515, ephemeral source port, default queue `"lp"`, control-file-first handshake, 6-line control file `H/P/<fmt>dfA/UdfA/N/J` with default format `'o'`, and `0`-length streaming + final `0x00` ACK).

---

## 1. Exact Binaries Analyzed

All disk images were read **strictly read-only** (pure Python HFS reader / `unar` + `hmount`/`hcopy` on temporary copies in the vault; zero writes to `/Volumes/mediaz/Retro Mac/`). Note: `ImageWriter 7.0.1.img`, `ImageWriter II-LQ AppleTalk.img`, and `StyleWriter II Install.img` on the media share are data-fork-only NDIF/ADC-compressed images missing their `bcem` resource forks; the exact uncompressed v7.0.1 ImageWriter/LQ drivers and Mac OS 8.0 StyleWriter/Printer Share/LaserWriter 8.5.1/PrintingLib/Desktop Printer Utility binaries were extracted from `HD00_512 Ultimate System 7.1.hda` and `MacOS8.0.img`. `Color_SW_2200.sit` (`Color SW 2200 2.1.2`, KenCode `kc\x00\x01` Tome) and `deskwriter-driver-50.hqx` (`GCcm/CMap` installer) were also unpacked and inspected; their driver architectures match the uncompressed `DW 3.1 (AppleTalk)` and `Color SW 2500` / `StyleWriter 1200` / `Printer Share` binaries analyzed in full below.

### 1.1 Extracted Binaries & Provenance

| Driver / Binary | Version | Type / Creator | Arch | Size (B) | SHA-256 (MacBinary `.bin` or PEF) | Source Media |
|---|---|---|---|---:|---|---|
| `AppleTalk ImageWriter` | 7.0.1 | `PRER` / `IWRX` | 68k | 51,712 | `a8cdc7ea125b3ca8afc98a80d79e2fadeedccf22128bc4d09b490ce513fe957b` | `HD00_512 Ultimate System 7.1.hda` |
| `ImageWriter` | 7.0.1 | `PRES` / `IWRT` | 68k | 46,336 | `4edc36265f556944d41afcfa4486ed67c0df0cc391328a237b3d8f707ecc8cbf` | `HD00_512 Ultimate System 7.1.hda` |
| `LQ AppleTalk ImageWriter` | 7.0.1 | `PRER` / `BWRX` | 68k | 74,368 | `9b5ac332e2f4828c8919106debb17aca80c702691bb4303cdc63b4d71f80d026` | `HD00_512 Ultimate System 7.1.hda` |
| `LQ ImageWriter` | 7.0.1 | `PRES` / `BWRT` | 68k | 66,048 | `6704b54cd964bf82ccd49cc0bd78246d9bb6c415169b59f173536276d1871d13` | `HD00_512 Ultimate System 7.1.hda` |
| `DW 3.1 (AppleTalk)` | 3.1 | `PRER` / `ZAM ` | 68k | 386,432 | `e033ad2f3adfe07b1caa17a89a60c9e06e236a9d3c04998448a3d3e0389a981f` | `deskwriter3.1.hqx` |
| `DW Series 5.0 (AppleTalk)` | 5.0 | `GCcm` / `CMap` | 68k (packed) | 121,600 | `0e6fa963ca23522e67f69f5d85348bd1fc51f4b49b7f1130db4daff0f5b3506c` | `deskwriter-driver-50.hqx` |
| `Printer Share` (GrayShare) | 1.1.3 | `INIT` / `pbc2` | 68k | 80,640 | `df053d88018ed9d5828ff777cb384a29d5a0b7dde29ee7d7ec3f2d45e2bbdba2` | `MacOS8.0.img` |
| `StyleWriter 1200` | 2.1.1 | `PRER` / `dblo` | 68k/fat | 809,216 | `cde0a2b24ae852d75faec3f4b07ee3ea626a5afe42d915b842329896ba660486` | `MacOS8.0.img` |
| `Color SW 1500` | 2.2.1 | `PRER` / `chle` | 68k/fat | 828,160 | `65d1e7d5de5be4a37f80da759110495add61807fefee2067a0973c03efd501f0` | `MacOS8.0.img` |
| `Color SW 2500` | 2.2.1 | `PRER` / `auro` | 68k/fat | 828,544 | `2b8ee6dbc681c790b56606410217709f5ff28ccbaba62a49c9f36ab06f6d355a` | `MacOS8.0.img` |
| `Color SW Pro` | 1.5.2 | `PRER` / `CRKt` | 68k | 410,624 | `ecad93dad06b3b48198355d14efd5a08bd268689618610613e363169aadd52b` | `MacOS8.0.img` |
| `LaserWriter 8` | 8.5.1 | `PRER` / `vgrd` | PPC + 68k | 866,944 | `dc9052e8c915c3146b63980cdcee5ed8439b7c028221c887a3416e822bc75373` | `MacOS8.0.img` |
| `PrintingLib` | 8.5.1 | `shlb` / `vgrd` | PPC + 68k | 1,120,256 | `bca2446e01333144edc03f109f1c05eb3be109ff3503ab71a5d859289e9db12e` | `MacOS8.0.img` |
| `Desktop Printer Utility` | 1.0 | `APPL` / `dtpu` | PPC + 68k | 1,029,760 | `4ce4691dcf3cdfa23e4980bbea7fad0720b1b46da6eba2820389449fa668557c` | `MacOS8.0.img` |
| `Desktop Printer Spooler` | 2.1 | `appe` / `dtps` | PPC + 68k | 44,544 | `63e4d0d690b07a486fedf0582d0e2beab023531be4c20d09443ee4d571080357` | `MacOS8.0.img` |

### 1.2 Key Code Resources & PEF Fragments Decompiled (Ghidra 11.3.2 & `r2`)

| Ghidra Project | Resource / PEF Fragment | Arch | Size (B) | SHA-256 (PEF) / Key Functions Analyzed |
|---|---|---|---:|---|
| `iw_lq` | `AppleTalk ImageWriter` `DRVR -8192`, `PDEF 0`, `PDEF 5`, `PDEF 10` | 68k | — | `DRVR` `0x035e` (init ESC), `FUN_000003dc` (512B PAP write); `PDEF 5` `FUN_0000137a` (bitmask status), `0x1288` (pitch), `0x12de`/`0x16b8` (`ESC K`), `0x159e..0x168a` (`ESC F/G/T/H`); `PDEF 10` `0x0026` (`PAPStatus`) |
| `iw_lq` | `LQ AppleTalk ImageWriter` `DRVR -8192`, `PDEF 5`, `PDEF 10` | 68k | — | `PDEF 5` `FUN_00000416` (`ESC C` / `ESC U`), `FUN_0000058c` (24-pin bit packing), `0x1710..0x173e` (status bits), `0x1820` (`PAPRead` + `ESC ?`), `0x1dac` (open + query), `0x1ce6` (end verify `"LQ"`) |
| `deskwriter` | `DW 3.1 (AppleTalk)` `PAP 0`, `PDEF 100`, `CODE 8157/8159/8166/8168/8170/8178/8188/8191` | 68k | — | `PAP 0` `0x09dc` (status copy); `PDEF 100` `FUN_00000b3c`, `FUN_00000d48`, `FUN_00000dfc` (status parser); `CODE 8170` `FUN_00000270` (`*b` `y/m/x/v/w`), `FUN_000005f2` (`*r B`); `CODE 8188` `0x0312` (`*r 1 U` / `*r -3 U`) |
| `printer_share` | `Printer Share` `CODE 1` (Main), `6` (File), `7` (Chsr), `9` (Stream), `12` (adspRecipient), `13` (server), `17` (adspStream), `20` (port) | 68k | — | `CODE 13` `FUN_00000582`/`0074` (ADSP listener `dspCLInit`/`dspCLListen`/`ocAccept`); `CODE 12` `FUN_000000b2` (12-opcode dispatch `0x00..0x16`), `FUN_0000045a` (XOR auth), `FUN_000016e6` (data fork), `FUN_00000d86` (resource fork) |
| `stylewriter_gs` | `StyleWriter 1200` / `Color SW 1500` / `Color SW 2500` `CODE` (`Chooser`, `RemotePrinter`, `EngineComm`) | 68k | — | `Chooser` `0x10f2`/`0x38cc` (`STR -9001` NBP lookup); `RemotePrinter` `FUN_00000cd4` (XOR cipher + `dspWrite`/`dspRead`); `strm 128` QuickDraw spool tags |
| `lw8_lpr` | `PrintingLib/pef_6_PCFSharedLibPPC.pef` | PPC PEF | 131,792 | `a083c9f47de650b3c17062076dd58d1113bd05411ae8d252216b353917c10b15` — 392 funcs: `FUN_1000381c` (`STR# 1014` DSC queries), `FUN_10012e0c` (`PAPA` `'TAGS'`), `LPRConnData` default `'o'` (`0x6f` @ line 8418) |
| `pcf68k` | `PrintingLib/pef_15_PCFSharedLib68K.pef` | 68k CFM | 99,968 | `e58d6c1da78347d4dcffb8b9bee01fb212bfc1281a78a3cb166a7d60a4f2479c` — Unstripped symbols: `allocLPRConnData`, `OpenLPRPrinter`, `send_LPRHandshake`, `send_LPRClosingData`, `CreateLPRCtrlFileData`, `CreateLPRCommandData`, `GetLPRPrinterStatus` |
| `lw8_lpr` | `PrintingLib/pef_0_PSUtilsLib.pef` | PPC PEF | 40,816 | `63a8710904893d0013b57e7cc2d1e261b602d2c19559df936beb1c76ef69a794` — `0x10009329` (`%%?BeginFeatureQuery: *?^p\r`) |
| `lw8_lpr` | `PrintingLib/pef_3_PPDLib.pef` | PPC PEF | 64,298 | `56939d49c11a5cee06e7e8d298981f6cc176144f66f240cf2e979f3db6ee9d94` — PAP `"status: "` & `"status: PrinterError: "` parsing |
| `lw8_lpr` | `LaserWriter_8/pef_2_PrDraftLib.pef` | PPC PEF | 114,860 | `eafe2c0364c02a9f430d5b94e95a2612483a18b038be21a3fa2e4da95125ca30` — Draft/PostScript job orchestration |

---

## 2. ImageWriter II & LQ AppleTalk (`AppleTalk ImageWriter` v7.0.1 & `LQ AppleTalk ImageWriter` v7.0.1)

### 2.1 NBP Entity Types
- `AppleTalk ImageWriter` (`STR -4096`, `STR# -4092`, `PAPA -8192`): **`"ImageWriter"`**
- `LQ AppleTalk ImageWriter` (`STR -4096`, `STR# -4092`, `PAPA -8192`): **`"LQ"`**
- Chooser `STR# -4093` stores the escape query marker `ESC b` (`0x1B 0x62`).

### 2.2 PAP `SendStatus` / `Status` & `OpenConnReply` Binary Bitmask (CRITICAL)
Unlike PostScript LaserWriters, **AppleTalk ImageWriter II and LQ do NOT use ASCII `"status: idle"` strings.**

- In `PDEF_IW_AT_10` (`PAPStatus` @ `0x0026`, `0x006e..0x0082`), the driver copies the raw PAP `Status` ATP TResp payload (`[4B unused 0x00000000][1B Pascal length][status bytes...]`) directly into `statusBuff` (`A4` in `PDEF_IW_AT_5`).
- In `PDEF_IW_AT_5` (`FUN_0000137a`, `0x137a..0x150e`) and `PDEF_LQ_AT_5` (`0x1710..0x173e`), the driver tests individual bits relative to base `A4` using the classic Mac OS QuickDraw trap `_BitTst` (`0xA85D`), which uses **MSB-first bit numbering** (`bit N` = `byte[N / 8] & (0x80 >> (N % 8))`):

| Offset from `A4` | Status Payload Byte | `_BitTst` Bit # | Bit Mask | Hardware Meaning | Driver Behavior When Set |
|---:|---:|---:|---:|---|---|
| `A4 + 0..3` | (4B ATP unused) | `0x00..0x1F` | — | PAP unused header (`0x00000000`) | Skipped |
| `A4 + 4` | Pascal length | `0x20..0x27` | — | Length of status bytes (typically `2`) | Length prefix |
| `A4 + 5` | **Byte 0** | **`0x28`** (40) | `0x80` | **Color ribbon installed** | Sets `colorRibbon` flag (`0xCF(A4)`) |
| `A4 + 5` | **Byte 0** | **`0x29`** (41) | `0x40` | **Sheet feeder installed** | Sets `sheetFeeder` flag (`0xCE(A4)`) |
| `A4 + 5` | **Byte 0** | **`0x2A`** (42) | `0x20` | **Out of paper** | **Aborts/halts with Alert `-8178` (`0xE00E`)** |
| `A4 + 5` | **Byte 0** | **`0x2B`** (43) | `0x10` | **Cover open** | **Aborts/halts with Alert `-8177` (`0xE00F`)** |
| `A4 + 5` | **Byte 0** | **`0x2C`** (44) | `0x08` | **Printer off-line / deselected** | **Aborts/halts with Alert `-8175` (`0xE011`)** |
| `A4 + 5` | **Byte 0** | **`0x2D`** (45) | `0x04` | **Paper jam / sheet feeder empty** | **Aborts/halts with Alert `-8176` (`0xE010`)** |
| `A4 + 6` | **Byte 1** | **`0x30`** (48) | `0x80` | **Printer busy / waiting** | Displays Dialog `-8171` (`0xE015`: *"Waiting for ImageWriter..."*) |

- **Why AfterTalk's current `"status: idle"` breaks real Macs:** Byte 0 is ASCII `'s'` (`0x73 = 0b0111_0011`), which sets bits `0x29` (sheet feeder), `0x2A` (**Out of paper**), and `0x2B` (**Cover open**)! Real Classic Mac `AppleTalk ImageWriter` and `LQ AppleTalk ImageWriter` drivers immediately fail with fault alerts before sending a single page.
- **Required PAP status payloads (raw bytes after the 1-byte Pascal length):**
  - Idle (color ribbon): `Data([0x80, 0x00])` (or `Data([0x00, 0x00])` for monochrome)
  - Busy (color ribbon): `Data([0x80, 0x80])`

### 2.3 LQ AppleTalk ImageWriter Interactive `ESC ?` Device Identification Query (CRITICAL)
Verified in `PDEF_LQ_AT_5`:
1. **Job Start (`FUN_00001dac`, `0x1dac..0x1f20`):**
   - Calls `0x15a0` (`OpenPAP` via `PAPA -8192`).
   - Calls `FUN_00001820(buf=0xa8(a0), sendQueryFlag=1, timeout=1)` (`0x1820..0x18ba`):
     - `0x18a2`: Posts an asynchronous **`PAPRead`** FIRST (into `0xa8(a0)`).
     - `0x18ae..0x18b6`: Calls `EmitESC('?')` (`0x1cca` -> `0x1B 0x3F`) and flushes over PAP (`0x1c3c`, `EOF=0`).
   - Parses the CR-terminated (`0x0D`) ASCII response in `0xa8(a0)` (`0x1e18..0x1eb6`):
     - Bytes 0–1 **MUST be `'L'` (`0x4C`), `'Q'` (`0x51`)** — otherwise aborts with Alert `-8136` (`0xE038`: *"The selected device is not responding as an ImageWriter LQ."*).
     - Optional capability letters before `'\r'` (`0x0D`):
       - `'C'` (`0x43`): Color ribbon installed
       - `'E'` (`0x45`) or `'F'` (`0x46`) followed by `'1'..'3'`: Cut-sheet feeder + bin count
       - `'P'` (`0x50`): Push tractor installed
   - **Recommended AfterTalk response to `ESC ?` on `.imageWriterLQ`:** `"LQC\r"` (color-capable LQ) or `"LQ\r"` (mono).
2. **Job End (`FUN_00001ce6`, `0x1ce6..0x1da6`, called from `0x2180`):**
   - Calls `0x1bf4` (flushes remaining print data with `EOF=1`).
   - Calls `0x1820(buf=0xa8(a0), sendQueryFlag=1, timeout=0x1e)` (30 s timeout), sends `ESC ?` and verifies the `"LQ"` reply (`0x1d3a..0x1d5c`) before closing.

### 2.4 ESC Init, Raster, Pitch, Color Ribbon & Bit Ordering
- **PAP write framing (`DRVR_IW_AT_8192` `FUN_000003dc`):** Chunks writes to `0x200` (512 bytes) with `0x4B0` (1200 ticks = 20 s) timeout.
- **Init sequence (`DRVR_IW_AT_8192` `@0x035e`):** `ESC c` (reset), `ESC T 24` (24/144" = 6 lpi), `ESC E` (elite), `ESC <` (bidirectional), `ESC "` (bold off), `FF` (`0x0C`).
- **Pitch / horizontal graphics DPI (`PDEF_IW_AT_5` `0x1288`):** `ESC n` (72 dpi), `ESC N` (80 dpi), `ESC E` (96 dpi), `ESC q` (120 dpi), `ESC Q` (136 dpi), `ESC p` (144 dpi), `ESC P` (160 dpi).
- **Color ribbon (`PDEF_IW_AT_5` `0x12de`, `0x16b8`):** `ESC K 1` (Yellow), `ESC K 2` (Magenta), `ESC K 3` (Cyan), `ESC K 0` (Black).
- **Positioning & graphics (`PDEF_IW_AT_5` `0x159e..0x168a`):** `ESC F nnnn` (absolute dot X), `ESC G nnnn` (8-pin literal), `ESC V nnnn b` (8-pin repeat), `ESC T nn` (line spacing `nn/144"`), `ESC H nnnn` (form length), `ESC f` / `ESC r` (forward/reverse feed), `ESC <` / `ESC >`, `ESC !` / `ESC "`.
- **8-pin & 24-pin bit ordering (`PDEF_LQ_AT_5` `FUN_0000058c`):** LSB (`bit 0`, `0x01`) = top pin, MSB (`bit 7`, `0x80`) = bottom pin. On LQ 24-pin, each vertical column is 3 bytes emitted top-to-bottom (byte 0 = pins 0–7, byte 1 = pins 8–15, byte 2 = pins 16–23).
- **MISSING IN AFTERTALK — `ESC U nnnn b0 b1 b2` (LQ 24-Pin Repeat Command):**
  - Verified in `PDEF_LQ_AT_5` `FUN_00000416` (`0x0416..0x048e`): when a 3-byte (24-pin) vertical column repeats `>= 5` times (`unaff_D5 >= 5`), the driver emits **`0x1B 0x55` (`ESC U`) + 4 ASCII decimal digits (`nnnn`) + 3 vertical pin bytes (`b0 b1 b2`)**. When `< 5`, it emits `0x1B 0x43` (`ESC C`) + 4 ASCII decimal digits + `3 * nnnn` literal bytes.
  - `ImageWriterDecoder.swift:488-489` implements `0x56` (`ESC V`) and `0x43` (`ESC C`), but **omits `0x55` (`ESC U`)**.

---

## 3. DeskWriter 3.1 / 5.0 (`DW 3.1 (AppleTalk)` & `DW Series 5.0 (AppleTalk)`)

### 3.1 NBP Type & PAP Status Format (CRITICAL)
- **NBP type (`STR -4096`):** **`"DeskWriter"`**
- **PAP `Status` / `OpenConnReply` string parsing (`PAP_DW31_0` `0x09dc`; `PDEF_DW31_100` `FUN_00000b3c`, `FUN_00000d48`, `FUN_00000dfc`):**
  1. `PAP_DW31_0` copies the raw Pascal status string from the PAP TResp into `auStack_20c` **without appending a CR or NUL**.
  2. `PDEF_DW31_100` `FUN_00000b3c` parses key/value pairs in a loop: **`while (*local_108 != '\r')`** (`0x0D`), splitting key names on `':'` and values on `';'` or `'\r'` via `FUN_00000dfc`.
  3. **`FUN_00000dfc` does NOT skip leading whitespace after `':'`!**
  4. `FUN_00000d48` compares the very first character immediately following `status:` against:
     - `'i'` (`idle`): sets `isIdle` flag at offset `0x6E = 1` (note: if seen mid-job, triggers error `0xE057`).
     - `'b'` (`busy`): clears `isIdle` (`0x6E = 0`).
     - `'w'` (`waiting`): waiting state.
     - `'P'` (`PrinterError:`): checks next token for `'j'` (paper jam) or 2nd char `'u'` (out of paper).
- **Why AfterTalk's `"status: idle"` / `"status: busy"` fails:**
  1. Missing trailing `'\r'` causes `FUN_00000b3c` to read past the end of the string into stack garbage until a random `0x0D` byte is hit.
  2. The space after `':'` causes `FUN_00000d48` to read `' '` instead of `'i'` or `'b'`.
- **Required PAP status strings for `.deskWriter`:**
  - Idle: **`"status:idle\r"`**
  - Busy: **`"status:busy\r"`**

### 3.2 PCL3 Init, Compression Modes, Color Planes & Missing `ESC * b <n> X`
Verified in `CODE_DW31_8157`, `8159`, `8166`, `8168`, `8170`, `8178`, `8188`, `8191`:
- **Init & page setup:** `ESC E` (printer reset), `ESC * t 300 R` (300 dpi, from `RESL -8192 = 0x012C`), `ESC & l <n> A` (paper size), `ESC & l <n> H` (media source / eject), `ESC * p <n> X` (horizontal CAP in dots), `ESC * r 0 A` / `ESC * r 1 A` (start raster at margin / CAP), `ESC * r B` (end raster, `CODE_DW31_8170` `FUN_000005f2`).
- **Color plane selection (`CODE_DW31_8188` `0x0312..0x034a`):**
  - `ESC * r 1 U`: 1-plane monochrome (black).
  - `ESC * r -3 U` (`-3` = `0xFD` signed): 3-plane CMY (`v` = Cyan, `v` = Magenta, `w` = Yellow + advance row).
- **Compression modes:** Modes 0 (uncompressed), 1 (RLE), 2 (TIFF PackBits), and 3 (Delta Row) selected dynamically per scanline via `ESC * b <m> m` (or `<m> M`).
- **Combined lowercase PCL3 raster stream (`CODE_DW31_8170` `FUN_00000270`, `0x0270..0x0380`):**
  - Opens a combined `*b` sequence (`ESC * b ...`) and chains lowercase subcommands:
    - `+<Y> y` (`ESC * b +<n> Y`: vertical Y-offset)
    - `<m> m` (`ESC * b <m> M`: compression mode)
    - **`<X> x` (`0x78` -> `ESC * b <n> X`: horizontal raster X-offset in dots/pixels!)**
    - `<n> v <bytes>` (transfer raster plane) / `<n> w <bytes>` (transfer final plane/row)
    - Terminates block with uppercase `<m> M` + `ESC * r B`.
  - **MISSING IN AFTERTALK:** `PCL3Decoder.swift:412-439` implements `*b M`, `*b Y`, `*b V`, `*b W` (including lowercase combined continuation), but **has no handler for `case (0x2A, 0x62, 0x58)` (`ESC * b <n> X`)**, silently discarding horizontal X-offsets and left-aligning indented raster bands.
- **DeskWriter-specific status/quality extensions (safely ignored by `PCL3Decoder`):** `ESC * r 1 Q` (print quality), `ESC * o 3 D` / `ESC * o 0 D` (depletion/shingling), `ESC * o 12i12n13i12N` + `ESC * o S` (status/config query), `ESC * r +3 K` / `+2 K` / `0 K`, `ESC & p 0 A`.

### 3.3 EPSON Stylus with an AppleTalk card (`EPSONLQ2`)

**Test setup for §§3.3, 3.5, 4.6 and 4.7 ([#676](https://github.com/codebutler/AfterTalk/issues/676), January 2027).**
All 13 starter files matched the byte counts and SHA-256 values in the issue. We installed the drivers on disposable Mac OS 8.1 (Basilisk II) and 9.0.4 (SheepShaver) disks. The Macs used EtherTalk on an isolated Linux bridge. For the card printers, a temporary build of `aft print serve --type deskwriter --output-format raw` let us change the NBP type, status and model reply and record PAP writes. For sharing, a second Mac ran the same vendor software as the host. The test document was a SimpleText window containing `aft test`. **No physical printer was tried.** Fork hashes below are SHA-256 of the indicated fork alone.

**SC 1520(AT) 5.12E**, Mac OS 8.1, VISE Easy Install from `sc1520`. Resource fork `191ae2be0c472314eed8b6ef4908ae2c48a3fc49aaa6bcf64695ec1a1ceb1f8c`.

- The Chooser looked up the type in `STR  -4096`, `EPSONLQ2`. A PAP status of `status: idle` got the printer listed but failed the model check. With `status: idle CR model: Stylus COLOR 1520 CR` (CR denotes one byte, no padding around it), the Chooser accepted the printer. See `Xprt 329` offset `0x1c94` for the `model: ` field and `STR# -8191` for the name.
- At 360 dpi, plain paper, colour, the driver sent a **3,577-byte** PAP job (SHA-256 `ac916f0ea683863f6236a6f050516126d96fd008fe56393c58fe10b3aab22147`). The raw spool file matched the concatenated writes. It starts with `ESC ( R 08 00 00 REMOTE1`, commands `AP`, `SN`, `EX`, then `ESC 00 00 00`. Only then come `ESC @`, graphics mode `ESC ( G`, unit `ESC ( U` with value 10, page length and margins. The sample uses uncompressed one-row `ESC .` raster records.
- After the final row come `CR FF`, `ESC ( e 02 00 00 02`, `ESC @`, another `ESC ( R 08 00 00 REMOTE1`, `AP 02 00 00 01`, `LD 00 00` and `ESC 00 00 00`. Here two-digit numbers are hex. A text page and a full-color page (63,189 bytes) had the same start and end. The driver ends with an empty write that has the PAP EOF flag, and then closes the connection. AfterTalk's page uses the same commands for graphics mode, units, feeding, inks and `ESC .`, and the same form feed and `ESC @` at the end. It leaves out the two remote blocks on purpose: `REMOTE1` isn't in the *ESC/P Reference Manual*, Gutenprint 5.3.4 prints without it on the Stylus COLOR, 500, 800 and 1520 (`escp2/model/model_0`, `1`, `4` and `6.xml`), and a printer that doesn't know it would print its bytes as text.
- The VISE installer data fork names `EPSON Stylus(AT)` (creator `J3AT`, offset 1,184,631) separately from `SC 1520(AT)` (`JL2a`, offset 1,180,459). Easy Install produced only the latter network driver. The former's lookup and job boundaries remain unverified.

**Published references and generic driver policy**

- **NBP type `EPSONLQ2`, PAP.** Axis' OfficeBasic manual tells Mac users to pick "EPSONLQ2" for EPSON inkjets and "DeskWriter" for HP inkjets, and passes the data on unchanged. Gutenprint's FAQ shows the queue `pap://*/Stylus%20PHOTO%20EX/EPSONLQ2`.
- **Language: ESC/P 2**, *EPSON ESC/P Reference Manual* (December 1997): `ESC @` (R-4), `ESC ( G` (C-169), `ESC ( U` (C-50), `ESC ( v` (C-39), `ESC .` (C-172), `ESC r` (C-193).
- **The end of a job may never be confirmed.** netatalk-admins (1997, messages 0801 and 0809) describes a Stylus COLOR 800 that takes the whole job, never ends its side, and stays busy until it is unplugged. netatalk's `pap` has `-E` for such printers. AfterTalk waits 10 seconds after the last data and then sends `CloseConn`.
- **Left out on purpose:** USB-era models want `ESC 01 @EJL 1284.4` first (Gutenprint manual, chapter 5). Nothing says that a LocalTalk card accepts it.

### 3.4 Color StyleWriter 6500 (`ColorStyleWriter6000`), a DeskJet with a LocalTalk port

Seen live: Apple's `CSW 6000 Series` 3.1.1 (from a Mac OS 9.0.4 installation, folder `Extensions (Disabled)`) on an emulated Mac with Mac OS 8.1, printing to `aft`.

- **NBP type `ColorStyleWriter6000`, PAP.** The driver lists printers of this type in the Chooser.
- **Status:** it knows `status:idle`, `status:busy`, `status:waiting...` and `status:Printer ...` (`CODE -8241`), without a space after the colon. A printer that says `status:idle;` is used.
- **Model query:** `ESC * r 0 K`, like the DeskWriter driver. It then expects one of the names in its `HPM# 1` resource (`C5922A`, `C5881A`, `C4555A`) and `CR`. The `ESC \ 0 k` frame of a DeskWriter around the name is not accepted.
- **Start of a job:** `ESC %-12345X@PJL ENTER LANGUAGE=PCL3GUI LF`, `ESC E`, `ESC & l 1 H`, `ESC * o 7 W 08 09 00 00 07 01 00`, `ESC & l -2 H` (load a sheet). Each write has the PAP EOF flag, so a server must read on until `CloseConn`.
- **No picture was captured.** The driver first says that the ink cartridges need to be aligned; after Continue it sends the `ESC * o 7 W` part, shows "15% Complete Sending Page #1" and closes the connection. This was the same in color, in draft quality, without ColorSync and in the foreground. The cause is unknown.
- **The page itself is not taken from Apple's driver.** foomatic's printer list calls this printer equivalent to the DeskJet 800 series. AfterTalk sends what Martin Lottermoser's `pcl3` 3.3 driver (Ghostscript, `contrib/pcl3`) sends to a DeskJet 850C, and what was reported to work there (`doc/reports.txt`): `ESC * r -4 U` or `1 U`, 300 dpi, `ESC & l 0 L`. Margins from `pclcap.c`: 6.4 mm at the sides, 1 mm above, 11.7 mm below.

### 3.5 Color StyleWriter 4100 and 4500 (`ColorStyleWriter4000`)

Apple's UK Easy Install on Mac OS 8.1 requests **four disks**. Strip the 84-byte Disk Copy header from each image. The extra images in the same `FloppyImages` directory are `CSW_4000_Series_Disk_3.image` and `CSW_4000_Series_Disk_4.image` (fonts). The installed `CSW 4000 Series (AT)` B1-1.0.3 has resource fork `e883fa4d8deaf7f1722ff3ee96997528e2314a6ee47d4b38385cfcaa571a764e` and data fork `5610603b80235d7bf82b2ce79c9dc74ae141f407d63913eebd2a1e4358282065`.

- **Discovery.** The live NBP lookup was `=:ColorStyleWriter4000@*` (`STR# -4080`, item 2). The Chooser listed the PAP server with `status: idle` including the space (`STR# -8102`, item 10). The disk 1 Read Me recommends foreground printing on LocalTalk.
- **Status.** `PDEF 100` (and `CODE -8146` at `0x452`) reads `key: value;` items by the first letter of the key. Spaces and tabs after the colon are skipped, and the last item may end without a semicolon. Keys: `job`, `document`, `status`, `source`, and `e…` with eight hex digits of error bits. Status values: `idle`, `busy`, `waiting`, `Printer…`. While a connection is open the printer must say `busy`. After more than two `idle` answers the driver stops with error -27, "cancelled because of an AppleTalk error".
- **Identification.** The driver writes `ESC * r 0 K` (`PACK -4096` at 9686 and `CODE -8135` at 2518) at the start of each job. The Chooser asks the same on a short connection of its own. The answer must be **11 bytes long when it starts with `C`**, otherwise 10, and is compared with the start of the names in `STR# -8147`. `C5882A` and five spaces give a StyleWriter **4100**, `C5881A` a **4500**. Setup also allows manual selection.
- **Pages.** With these two answers right, the driver printed a text page (Setup on 4500) and two color pages (4100) from SimpleText to the end, in the foreground, normal quality, A4. We decoded the recorded jobs, and the pictures matched the documents. With the real ID of the 4500, a color job waits after `ESC & l 1 H` for something that the pretend printer doesn't answer. No write has the PAP EOF flag.

The job, with data bytes in hex:

| Part | Commands |
|------|----------|
| Name | `ESC & b 9 W` `JOB Owner`, `ESC & b <n> W` `DOCUMENT <title>`, `ESC * r 0 K` |
| Start | 646 zero bytes, `ESC * o 5 W` `04 0D 00 2F 17`, `ESC %-12345X@PJL ENTER LANGUAGE=PCLSLEEK LF`, `ESC E`, `ESC & l 0 L`, `ESC * o 5 W` `04 09 00 00 00` |
| Paper | `ESC & l 1 H`, `ESC * o 0 M`, `ESC & l 1 M`, `ESC & l 26 A` (A4), `ESC & l -2 H`, `ESC * b 2 B`, `ESC * o 5 W` `04 0C 00 00 00`, `ESC * o 1 D`, `ESC & l 0 E` |
| Inks, black only | `ESC * g 8 W` `02 01` `0258 012C 0002`: one ink, 600 dpi across, 300 down, two levels |
| Inks, color | `ESC * g 26 W` `02 04` `0258 012C 0002` and three times `012C 012C 0002`: black at 600 by 300 dpi, then cyan, magenta and yellow at 300 |
| Picture | `ESC * p <y> Y`, `ESC * p <x> X` in 1/300 inch, `ESC * r 1 A`, `ESC * b 9 M`, and for each row `ESC * b <n> V` for every ink but the last and `W` for the last. `ESC * b +<n> Y` skips rows, `ESC * r b C` ends the picture |
| End | `FF`, `ESC & b 16 W` `PML ` `04 00 06 01 04 01 05 01 04 20 01 03`, `ESC & l 1 H`, `ESC E`, `ESC %-12345X` |

- **Four inks on both models.** The 4100 got black as its own ink too, also for a picture made only of grays (19,826 black dots, about 3,000 each of cyan and magenta, no yellow).
- **Compression method 9** starts each ink from a row of zeros after `ESC * r 1 A`. A command byte is `1ooccccc` for a run (offset up to 2, count less 2 up to 30) or `0ooooccc` for literal bytes (offset up to 14, count less 1 up to 6). The largest value of a field means that more bytes follow, each added, until one isn't `FF`.
- **What AfterTalk sends** is this job without the name part and the `PML` command, and with one picture for the whole page. It doesn't ask for the model, because the job is the same for both. What `ESC * o <n> W` sets isn't known, so AfterTalk sends Apple's bytes unchanged. The AirPrint Bridge still offers both models in black only until color is turned on, because a DeskJet 600, which the 4100 is like, holds one cartridge, black or color.
- **Margins** are those of the DeskJet 600 series in Martin Lottermoser's `pcl3` 3.3 (`hpdj6xx_and_8xx_sizes`, `hpdj680c_sizes`): 0.25 inches at the sides on Letter, 0.04 above, 0.46 below, and 0.13 more below in color.

---

## 4. Color StyleWriter & StyleWriter II / `GrayShare` (`Printer Share` v1.1.3)

This is the single biggest discovery of Workstream 05: **AfterTalk's current `.styleWriter` implementation (PAP transport, `"Color StyleWriter"`/`"StyleWriter"`/`"GrayShare"` NBP types, and assumption of PCL3/BubbleJet raster bands over PAP) does not match how authentic Classic Mac GrayShare / Color StyleWriter sharing works.**

### 4.1 Transport Protocol is ADSP — NEVER PAP!
- `Printer Share` v1.1.3 (`INIT/pbc2`) `STR# 128` explicitly states:
  > *"Printer Share is unavailable because ADSP is not installed in your system software."*
- `Printer Share` `CODE_13_server_Seg` (`FUN_00000582`, `FUN_0000089a`, `FUN_00000074`) opens an **ADSP Connection Listener** using AppleTalk Device Manager `PBControl` calls on `.MPP`/`.DSP`:
  - `csCode = 0xFB` (`dspCLInit`): Initialize ADSP Connection Listener
  - `csCode = 0xF9` (`dspCLListen`): Listen for incoming StyleWriter client connections
  - `csCode = 0xF8` (`dspCLDeny`): Deny connection when busy/disabled
  - `csCode = 0xFA` (`dspCLRemove`): Remove listener on shutdown
  - `csCode = 0xFD` (`dspOpen`, `ocMode = 3` `ocAccept`): Accept client ADSP session
- Client Chooser drivers (`StyleWriter 1200`, `Color SW 1500`, `Color SW 2500`, `Color SW Pro`) communicate exclusively via **ADSP** (`dspOpen` `ocRequest`, `dspWrite` `0xF5`, `dspRead` `0xF6`, `dspRemove` `0xFE`) in `CODE RemotePrinter` — they never send a single PAP packet.

### 4.2 Exact NBP Entity Types (NO SPACES!)
Verified from `StyleWriter 1200` / `Color SW 1500` / `Color SW 2500` `CODE_-8224_Chooser` (`0x10f2`, `0x38cc`, which loads `STR -9001` = `0xDCD7` as the NBP type) and `Color SW Pro` (`PSEL -8192`):

| Classic Mac OS Driver | Version | Resource | Exact NBP Type String |
|---|---|---|---|
| `StyleWriter 1200` | 2.1.1 | `STR -9001` | **`"StyleWriter1200"`** |
| `Color SW 1500` | 2.2.1 | `STR -9001` | **`"StyleWriter1200"`** |
| `Color SW 2500` (and 2200 / 2400 series) | 2.2.1 | `STR -9001` | **`"ColorStyleWriter2400"`** |
| `Color SW Pro` | 1.5.2 | `PSEL -8192` | **`"ColorStyleWriterPro"`** |
| `StyleWriter II` (System 7.5.5) | 1.2 | seen on the network | **`"StyleWriterII"`** |
| `LaserWriter 300` (System 7.5.5) | 1.2 | `STR -4096`, and seen on the network | **`"LWSelect300"`** |

None of AfterTalk's current NBP types (`"Color StyleWriter"`, `"StyleWriter"`, `"GrayShare"` in `ClassicPrinterType.swift:59,71,88-90`) match any real Classic Mac Chooser driver!

### 4.3 Complete GrayShare / PrinterShare ADSP Wire Protocol
Decoded from `Printer Share` `CODE_12_adspRecipient_Seg` (`FUN_000000b2` dispatch table) and `StyleWriter 1200` / `Color SW 1500` `CODE_-8236_RemotePrinter`:

#### Message Framing (Big-Endian over ADSP Stream)
- **Client Request Header (10 bytes):**
  ```
  Offset  Size  Field
  0x00    1     opcode      (even: 0x00, 0x02, ..., 0x16)
  0x01    1     pad         (0x00)
  0x02    4     txID        (uint32 BE transaction/correlation ID, echoed in reply)
  0x06    4     payloadLen  (uint32 BE byte length of following payload)
  0x0A    N     payload     (payloadLen bytes)
  ```
- **Server Reply Header (12 bytes):**
  ```
  Offset  Size  Field
  0x00    1     opcode      (odd: request_opcode + 1 -> 0x01, 0x03, ..., 0x17)
  0x01    1     pad         (0x00)
  0x02    4     txID        (uint32 BE echoed from request)
  0x06    4     payloadLen  (uint32 BE byte length of following payload)
  0x0A    2     errorCode   (int16 BE Mac OS OSErr; 0 = noErr, 0x0702 = bad password)
  0x0C    M     payload     (payloadLen bytes)
  ```

#### Complete 12-Opcode RPC Table (`CODE_PS_12_adspRecipient` `FUN_000000b2`)

| Req | Rep | Server Function | Operation | Request Payload | Reply Payload |
|---:|---:|---|---|---|---|
| `0x00` | `0x01` | `FUN_000001ec` | **Open / Hello** | (empty / client info) | **8 B:** `[version: u16 = 0x0100][jobToken: u32][passwordRequired: u8][pad: u8]` |
| `0x02` | `0x03` | `FUN_00000300` | **Close / Abort Session** | `jobToken (4B)` | (empty) |
| `0x04` | `0x05` | `FUN_0000045a` | **Authenticate** | **70 B:** `jobToken (4B)` + `scrambledPassword (66B)` | (empty; `errorCode = 0x0702` if mismatch) |
| `0x06` | `0x07` | `FUN_00000622` | **Query Printer Capability** | **8 B:** `jobToken (4B)` + `selector (u32)` | **4 B:** `value (u32)` |
| `0x08` | `0x09` | `FUN_000007ae` | **Query Installed Fonts** | `jobToken (4B)` + `count (u16)` + `listBytes (u32)`, then the Pascal font names. `payloadLen` counts only the 10 bytes before the names | Array of **4 B** entries: `(fontID: i16 or -1, index: u16)` checked via `_GetFNum`/`_GetFontName` |
| `0x0A` | `0x0B` | `FUN_00001398` | **Create Spool File** | `jobToken (4B)` | **4 B:** `spoolToken (u32)`, which `0x0C` and `0x0E` take instead of `jobToken` |
| `0x0C` | `0x0D` | `FUN_00001508` | **Commit / Cancel Job** | **6 B:** `jobToken (4B)` + `cancelFlag (u16)` | (empty; `cancelFlag == 0` commits spool file to queue, non-zero deletes) |
| `0x0E` | `0x0F` | `FUN_000016e6` (`192a`/`1b74`) | **Write a Fork of the Spool File** | **10 B header:** `[spoolToken: u32][fork: u8][pad: u8][byteCount: u32]` + the whole fork, in `0x200`-byte ADSP chunks. Fork 0 is the data fork, 1 the resource fork | (empty) |
| `0x10` | `0x11` | `FUN_00000b16` | **Get Driver Resource** | `jobToken (4B)` + `resType (4B)` + `resID (i16)` | `byteCount (u32)` + raw resource bytes from host printer file (`_Get1Resource`) |
| `0x12` | `0x13` | `FUN_00000f9a` | **Count / Check Resource** | `jobToken (4B)` + `resType (4B)` | Count / presence info |
| `0x14` | `0x15` | `FUN_0000111a` | **Send Named Resource / Profile** | `jobToken (4B)` + two chunked handles (`0x200` B chunks, e.g., ColorSync / font data) | (empty) |
| `0x16` | `0x17` | `FUN_00000d86` | **Add Resource to Spool File** | **16 B header:** `[jobToken: u32][resType: u32][resID: i16][useIDFlag: u16][byteCount: u32]` + raw resource bytes | (empty; written to spool resource fork via `_AddResource`) |

- **Password XOR Cipher (`CODE_PS_12_adspRecipient` `FUN_0000045a` & `CODE_CSW1500_RemotePrinter` `FUN_00000cd4`):** Uses a deterministic PRNG-based XOR stream initialized with constants `0x7607` and `0xAB` over the 66-byte password block (when `passwordRequired == 0` in `0x01`, `0x04` is skipped).

### 4.4 The Print File

The network carries no raster bands. The client sends a file with QuickDraw pictures, and the Mac that shares the printer makes the ink bands with its own driver (`EnginePrinting` / `BandColor` / `EngineDiffusion` segments).

An earlier version of this section described the data fork as the 12 record types of `strm 128` (`Indx`, `Shpe`, `Text`, ...), concluded from the drivers' code alone. None of them is in the recorded files.

Recorded between two emulated Macs with System 7.5.5: `StyleWriter II` 1.2 (creator `IJR2`) printing to `Printer Share` 1.1.1. Three files of two pages each: shapes, text and a gray image.

**Color drivers** make the same file. Recorded from `Color SW 1500` 2.2.1 (to `aft print serve`), `Color SW 2500` 2.3 and `Color SW Pro` 1.5.2 (each to a second Mac with the same driver). What differs from the `StyleWriter II`:

| Driver | NBP type | `PREC 124` | Creator in `PREC 126` | `iPrVersion` | `rPage` |
|---|---|---|---|---:|---|
| `Color SW 1500` | `StyleWriter1200` | `Color StyleWriter 1500` | `chle` | 15 | 760 × 584 |
| `Color SW 2500` | `ColorStyleWriter2400` | `Color StyleWriter 2500` | `auro` | 15 | 760 × 584 |
| `Color SW Pro` | `ColorStyleWriterPro` | `Color StyleWriter Pro` | `CRKt` | 12 | 752 × 576 |

`Color SW 1500` and `2500` first ask for `vers` 1 of the sharing Mac's driver, and stop if it isn't their own version: "The print drivers on your Macintosh and the Macintosh directly connected to the printer do not match." `aft print serve` answers 2.2.1, so a 2.3 driver refuses it.

**Order of requests:** `0x00` open, `0x06` `'qd  '`, `0x08` if the document has text, `0x0A`, `0x0E` with fork 0, `0x0E` with fork 1, `0x0C`, `0x02`.

**Data fork** (big-endian):

```
Offset  Size  Field
0x00    2     version = 1
0x02    4     length of the data fork
0x06    4     0
0x0A    2     number of pages
0x0C    120   print record (TPrint, Imaging With QuickDraw p. 9-47)
0x84          the pages, each:
        4     0
        N     version 2 picture (Imaging With QuickDraw, Appendix A)
        4     offset of the page's first byte (its 0) in the data fork
```

The pictures use points, from the top left of the printable area. For US Letter that is 576 × 752 points, on paper that reaches from (-17, -19) to (594, 772). Images come in bands of 40 rows.

**Resource fork**, sent whole:

| Resource | Size | Content |
|---|---:|---|
| `STR -8189` | 80 | the document's title as a Pascal string |
| `STR -7998` | 32 | the user's name |
| `PREC -6900` | 120 | the print record again, but with `fFromUsr` 0 and the first word of `printX` 0 instead of `4000`. |
| `PREC 124` | 15 | `StyleWriter II` |
| `PREC 126` | 25 | `0001 0000`, the number of pages (u16), `0001`, `IJR2`, and the program that printed as a Pascal string. PrintMonitor shows both: "2 pages from PrintMonitor" |
| `PSEL -8191` | 274 | `FFFF`, then eight names of 34 bytes: user; the printer's name, type and zone; an empty one; and the client's name, `Printer Share...` and zone, for messages back |
| `ics# 131` | 64 | small icon of the application that printed |

**What `Printer Share` 1.1.1 does with it** (System 7.5.5, tried with files from `aft print send`): without a resource fork, `0x0C` fails with error -39 (`eofErr`). With one, the file becomes `Spool File 1` (type `pjob`, creator `prmt`) in `PrintMonitor Documents`, where `Printer Share` adds `STR -8192` (33 bytes) and `alis -8192`. PrintMonitor shows the title from `STR -8189` and the icon from `ics# 131`, or a printer icon without it.

**How the drivers check it.** When the sharing Mac prints the job, its driver compares the job's `PREC 124`, creator and print record with its own. With the values of a `StyleWriter II`, `Color SW 1500`, `2500` and `Pro` all refuse: "Someone tried to print document … using out-of-date printer software" (`$0201`). With their own values from the table above they start to print. AfterTalk asks for the sharing Mac's `PREC 124` with opcode `0x10` and makes the file to match.

**How far it was tried** (emulated Macs, January 2027). On the serial port was a pretend printer that answers as a `StyleWriter II`. `StyleWriter II` 1.2 printed a letter of three pages to it completely; the raster, turned back into a picture, shows the whole text. `Color SW 1500` and `2500` reach "Capturing Page #1" and `Pro` "Identifying printer", and then stop because the pretend printer doesn't know their commands.

**Grays need memory.** PrintMonitor 7.1's `SIZE` gives it 160 KB. That is too little for `StyleWriter II` 1.2 to turn a wide gray image (8 bits per pixel) into dots: 200 × 150 pixels print, 576 × 150 stop with "There is not enough memory to print … Do you want PrintMonitor to adjust its memory size and try again?". With 1.5 MB a page of grays prints. An image of black dots (`BitMap`, 1 bit per pixel) prints in the 160 KB, also as a full page, so AfterTalk sends pictures without color that way. How much the Color StyleWriter drivers need for color is not known.

### 4.5 LaserWriter 300

The `LaserWriter 300` driver 1.2 (`PRER` / `LWL2`, 318,156 bytes, June 30, 1993) is for the QuickDraw laser printers on a serial cable: Personal LaserWriter LS and 300, and LaserWriter Select 300. Its Setup dialog has "Share this Printer", and `Printer Share` offers the printer over ADSP like a StyleWriter (§4.3). Read from the System 7.5.5 disk of the emulated Macs (`System-7.5-v2.HD.dsk`, SHA-256 `c1b8ce42effb052007cbbdc735e67c8582ae1a23f1f2ce610ea894edc002a089`), and recorded between two such Macs in January 2027.

The requests and the print file are those of §4.4. These values differ:

| | `StyleWriter II` 1.2 | `LaserWriter 300` 1.2 |
|---|---|---|
| `STR -4096` (NBP type) | `StyleWriterII` | `LWSelect300` |
| `PREC 124` | `StyleWriter II` | `LaserWriter 300` |
| Creator in `PREC 126` | `IJR2` | `LWL2` |
| `rPage`, US Letter | 0, 0, 752, 576 | 0, 0, 762, 576 |
| `rPaper` | -19, -17, 772, 594 | -14, -17, 777, 594 |
| `wDev` | `6402` | `2A02` |
| `prInfoPT`: dpi and page | 360; 3760 × 2880 | 300; 3175 × 2400 |
| `prXInfo`, fourth and fifth word | `0001 0000` | `0000 0101` |
| `printX`, the paper in dots | -99, -89, 3860, 2970 | -61, -74, 3237, 2475 |

The driver's own `PREC 0` has a taller page (792 × 576), but no job used it.

**Images.** 300 dots per inch are 25 dots for 6 points, so AfterTalk cuts an image at multiples of 25 dots and into bands of 50 rows. Then all pieces start and end on whole points.

**How far it was tried** (emulated Macs, January 2027). A text of three pages and a picture from `aft print send` appear in PrintMonitor, and when they are printed, the driver says "Identifying printer" and sends `84 01 85 81 00 81 83 40 C3` to the serial port. It does the same with a job from Apple's driver on another Mac. Then it waits for an answer. The printers' serial protocol is not known, so no page was printed.

---

### 4.6 Canon BJC-4550 sharing (ADSP)

Two Mac OS 8.1 guests used Canon 1.00B from the two BJC-4550 floppies. The installed `BJC-4550(Server)` resource fork before setup was `5926f6c9c0be1d4792fc8c1f01b45e562de295b01e6410e040b2a3d9ca77e189`.

- On the host choose **BJC-4550 → Modem Port → Share → Setup**. On the client choose **BJC-4550(Server)**. The host registered `BJC-4550 Server:BJC-4550.Backgrounder@*` and the client found it. The object and type match `STR  -8189` and `STR  -4096` respectively.
- `PRNT -8173` refers to `.DSP` at `0x3cf`. The 68k control blocks set `csCode` to `0xfb` at `0xa10` (listener init), `0xf9` at `0xde8` (listen), `0xfd` at `0xe64` (open), `0xf6` at `0x1026` (read) and `0xf5` at `0x1112` (write). The live transfer used DDP type 7, ADSP open controls 1/3/2 and EOM-delimited data (*Inside AppleTalk*, 2nd ed., ch. 12, “Connection Opening” and “Data Transfer”). The first data packets carried 302 bytes each after the 13-byte ADSP header. The document text appeared in the stream.
- The receiving Mac creates `System Folder:Canon Spool Folder:Spool File001`, type/creator `Cf01/Cso1`. Its data fork is the data of the job, unchanged (compared byte by byte, 54,578 bytes). Without `BJ PrintMonitor` in the Extensions folder, it takes jobs and says that it can't print them.
- The BJC-2100 shares in the same way, with another description of the pages. See “BJC-2100” below.

**Messages.** Recorded from `BJC-4550(Server)` on 8.1, and read from `PRNT -8173` (the sender) and `BJ Backgrounder` `CODE 3` and `6` (the receiver). Each ends with ADSP's EOM bit and starts with 302 bytes, big-endian:

| Offset | Size | Meaning |
|---|---|---|
| 0 | 1 | 0 |
| 1 | 1 | 0 before the job is accepted, 1 for the job itself |
| 2 | 1 | Command |
| 3 | 1 | 0 |
| 4 | 4 | A number that depends on the command |
| 8 | 4 | Length of the body after these 302 bytes |
| 12 | 34 | User, a Pascal string, only in the hello |
| 46 | 256 | Document, a Pascal string, only in the hello |

Canon's sender leaves old memory in the unused parts of the strings. Zeros do as well.

| Byte 1, 2 | From | Meaning |
|---|---|---|
| 0, 1 | sender | Hello, with the user and the document |
| 0, 4 | receiver | Answer. The length field has the number of jobs that go first, and 0 means go on. While the sender waits, another answer comes when the number changes |
| 1, 0 | sender | A piece of the data fork, at most 3,072 bytes. The number is 1 |
| 1, 1 | sender | End of the data fork |
| 1, 4 | sender | Resources. The number says how many. Each is type (4), id (2), size (2) and data. Canon sends two such messages |
| 1, 255 | sender | The number is the length of the data fork. If it is right, the receiver answers 0, 4, else it closes the connection |
| 1, 2 | sender | Print it. Then the sender closes the connection |

The receiver reports a file error with an ADSP attention message, whose data is the Mac OS error number (2 bytes).

**Data fork.** 512 zeros, then for each page a version 2 picture as large as the printable area, and 53,056 bytes that describe it:

| Offset | Size | Meaning |
|---|---|---|
| 0 | 2, 2 | First row with ink and the row after the last one, in dots (360 dpi) |
| 4 | 6 per row | 255 if the row has pixels in gray or color and 0 for black dots, lines and text; left end; right end. All 0 for a blank row |
| after the last row | | Zeros, room for larger paper |
| 51,000 | 8 | Color table header: seed (4), 0, and the number of colors minus 1, or -1 for an image with its own colors (`DirectBitsRect`) |
| 51,008 | 2,048 | 256 entries: number, red, green, blue. Unused ones are white |

Canon's driver adds 25 dots on each side of the ink. For text it used the full width of the page. AfterTalk says that all of the page has ink.

**Resources.** First message: `PREC 1` (the print record, `TPrint`), `STR  0` (document), 1 (user), 2 (application), 3 (`BJC-4550`) and 5 (`Canon Back Grounder`). Second message: `Page -8192` (size of the largest picture), `Page -7840` (0), `Page 0` (number of pages), and `Page 1` and up with the start and the end of the picture in the data fork, 4 bytes each. The receiver adds `STR  4` and `Stng` resources about the port.

**Print record** for US Letter: `rPage` (0, 0, 763, 592), `rPaper` (-8, -9, 784, 603), 3,815 by 2,960 dots, `wDev` `0xB302`. The word at offset 94 is the number of pages. For A4, the default of this version, `rPage` is (0, 0, 813, 576) and the page has 4,065 by 2,880 dots.

**BJC-2100.** Driver 3.42, resource forks: `BJC-2100` `29de538c…49d0`, `BJC-2100(Server)` `fa32e3aa…6201`, `BJ Backgrounder` `40060b85…12cc`. Sharing can't be switched on in the emulator, because the driver first looks for a connected printer. So `BJC-2100(Server)` on 8.1 printed to a pretend host that we wrote from the messages above, registered as `BJC-2100 Server:BJC-2100.Backgrounder@*` (`STR  -4096`). It accepted the answers and sent two whole jobs, one page in color and two pages of text, on US Letter. The messages and their order are the same as for the BJC-4550. These parts differ:

- **Data fork:** only the version 2 pictures, one after the other. There are no zeros before them and no description of the page after them. The recorded color picture is a `DirectBitsRect`, and text stays text.
- **Resources, first message:** the same as above with `STR  3` `BJC-2100`, and also `cPin -8192` (`8801`), `Rdrt -8193` (360, 360: the resolution) and `sTan -8140` (names of the units in the dialog).
- **Resources, second message:** `Page -8192` (size of the largest picture), `Page -7840` (now 6 bytes, all 0) and `Page 0` (number of pages).
- **Resources, third message:** `Page 1`, always 12,800 bytes, describes all pages: `8002`, 18 zero bytes, then 24 bytes for each page. Of those, bytes 6 to 7 are 0 for a page of text and -1 for the page in color, 8 to 11 the start of the picture in the data fork, 12 to 15 its end, 16 to 19 the height of the page in dots (3,820), and the rest 0.
- **Print record** for US Letter: `rPage` (0, 0, 764, 576), `rPaper` (-8, -17, 784, 595), 3,820 by 2,880 dots, `wDev` `0xB402`.

Not known: the page description for more than 532 pages, which is all that fits, and what a real host prints.

**What is not known.** `BJ PrintMonitor` lists the jobs with title, user and pages. But no page was ever printed: the `OutpHSS` component of `BJ Printing Module` drives the serial chip itself, with a protocol like LocalTalk's, and the emulator can't do that. The Mac then hangs, also with a job from Canon's own driver.

### 4.7 EPSON Stylus COLOR 880 sharing (ATP)

The 6.40E installer requires PowerPC. Two Mac OS 9.0.4 guests used `sc880_v64`. `Extensions:Epson Folder:EPSON Printer Server` (`appe/J6SV`) data fork `4cd6897420bf6d28f6192c05e4f0fd82d300d4da2f335ae6e1d3da45341348d8` imports `OTRegisterName` and `OTRcvURequest` (offsets `0xa6c`, `0xa82`) and names `ATPEndpoint` at `0xf394`.

Follow `NETWK_3.HTM` on the host, **SC 880 → Modem Port → Setup → Share this Printer**. The second Mac's SC 880 port list showed `Shared Stylus COLOR 880`. Its NBP lookup used **`EPSON Stylus COLOR 880`** even though SC 880 has an `EPSONLQ2` string in `STR  -4096`.

**One passwordless transfer**, DDP type 3, ATP XO requests with bitmap `ff` and four zero ATP user bytes throughout (*Inside AppleTalk*, 2nd ed., ch. 9, transaction request and response packets). Sizes exclude the eight-byte ATP header. Each row is a new transaction. The host pulls the forks from the client.

| Requester | Request bytes | Response bytes | Observed payload |
|---|---:|---:|---|
| Client | 202 | 4 | Request begins `04 01`, then the Pascal share name |
| Host | 4 | 8 | Reply starts `00 05 03 00` |
| Host | 260 | 4 | Reply `00 05 05 00` |
| Client | 108 | 58 | Request begins `00 01`, then the name |
| Client | 212 | 4 | Request begins `01 01`, then the name. Reply `00 06 00 00` |
| Host | 4 | 578 + 270 | `00 06 04 00` followed by the data fork |
| Host | 4 | 7 × 578 + 499 | `00 06 04 00` followed by a resource fork |

The two-byte values 5 and 6 varied between jobs. The receiver saved three `PFIL/J5MT` files under `System Folder:PrintMonitor Documents:EPSON Spool Folder6:`. For the last job the 844 data bytes matched the saved fork byte for byte, including a QuickDraw v2 marker at 656 and text at 773. Of 13 resources in the 4,541-byte wire fork, 12 matched the saved resources exactly. `PREC 505` shrank from 146 to 10 bytes on disk. The other resources were `PREC 40–45, 50, 506, 600`, `ESRC 0`, `PRVW 99` and `CSCN 0`.

**Submitting a job from AfterTalk.** The host accepts commands 0 and 1 without the preliminary command 4 exchange on a passwordless share. Offsets below start at the first ATP payload byte. Multi-byte fields are big-endian.

- Both commands start with the opcode, byte 1 and the Pascal NBP object at offset 2. For command 0 the requested size at 72 is 54. Expect a four-byte zero result and 54 bytes of server information.
- For command 1 put 1 at 73, creator and type at 74 and 78, fork lengths at 86 and 90, Mac timestamps at 94 and 98, `ffff` at 142 and a Pascal spool filename at 148. The first two bytes of the four-byte reply identify the transfer and the remaining two were zero on success.
- The host uses another socket to pull data first and resources second with four zero bytes per request. A two-page 9,348-byte data fork took three pulls of 4,616, 4,616 and 116 bytes. Prefix each response with the transfer ID and `00 00` for continuation or `04 00` for the last block of that fork. The flag is independent of ATP EOM, which terminates each response (*Inside AppleTalk*, ch. 9, p. 9-10).
- The data fork starts with a 120-byte TPrint, a 16-bit page count and space for 129 four-byte offsets, including the end of file. Pages start at 638. Each has an eight-byte rectangle followed by a version 2 PICT. PREC 41 mirrors the table and PREC 44 mirrors the header. PREC 40 carries the document name at 14 and the application at 270. PREC 50 describes available paper sizes. ESRC 0 uses four-character tags and 32-bit lengths including the eight-byte header. PNam, MNam and UNam hold paper, media and user. Omitting the settings and paper list allowed transfer but produced an essential resource error in Monitor3.

**Live check with SC 880 6.40E.** On isolated EtherTalk the compiled `aft` found the share at 65495.69.245 and reported its status. With the queue held, CLI text, an IPP PNG through AirPrint, MCP `print_send` text and a multi-block CLI document created four PFIL/J5MT files on the Mac (754, 3,256, 742 and 7,736 data bytes respectively, each with a 3,454-byte resource fork after local conversion). EPSON Monitor3 displayed all four titles with Letter, plain paper and one copy. Starting the queue drained all four files without the earlier resource alert. This verifies submission to the sharing Mac. No physical printer was tried.

Password exchange, exact meanings of the remaining control fields and physical serial printing remain open.

---

## 5. LaserWriter 8.5.1, `PrintingLib` 8.5.1 & `Desktop Printer Utility` 1.0

### 5.1 NBP Types & PAP Status / EOF Flow
- **NBP types:** `"LaserWriter"` (`LaserWriter_8` `STR -4096`), plus `"LaserWriter_CSCP"` referenced in `PCFSharedLibPPC`.
- **PAP status strings (`PrintingLib` `STR# 1013` & `PPDLib.pef`):** Expects `"status: "` prefix (`"status: idle"`, `"status: busy; source: AppleTalk"`, `"status: processing"`, `"status: unknown"`) and `"status: PrinterError: <reason>"`. **Matches AfterTalk `ClassicPrinterType.laserWriter`.**
- **PAP EOF / Query framing:** Each DSC query is sent as a self-contained PAP write ending with `EOF = 1` (`%%EOF`), followed by a `PAPRead` waiting for the printer's CR-terminated answer ending with `EOF = 1`.

### 5.2 Complete DSC 2.0/3.0 Query Inventory
1. **Standard 11-Query Auto-Setup Sequence (`PrintingLib` `STR# 1014`, sent sequentially by `PCFSharedLibPPC` `FUN_1000381c`):**
   Every query starts with `%!PS-Adobe-3.0 Query\r` and ends with `%%EOF`:
   1. `%%?BeginPrinterQuery` / `%%?EndPrinterQuery:NoPrinterQueryInfo` -> **MATCH** (`PostScriptDSC.swift:364`)
   2. `%%?BeginFeatureQuery: *LanguageLevel` -> **MATCH** (`PostScriptDSC.swift:372`)
   3. `%%?BeginFeatureQuery: *Resolution` -> **MISSING** (returns default/Unknown instead of e.g. `600dpi\r`)
   4. `%%?BeginFeatureQuery: *InstalledMemory` -> **MISSING** (returns default/Unknown instead of e.g. `16Meg\r`)
   5. `%%?BeginFeatureQuery: *FreeVM` -> **MATCH** (`PostScriptDSC.swift:378`)
   6. `%%?BeginFeatureQuery: *ColorDevice` -> **MATCH** (`PostScriptDSC.swift:374`)
   7. `%%?BeginFeatureQuery: *FaxSupport` -> default fallback OK (`False` / `None`)
   8. `%%?BeginFeatureQuery: *OptionalCassette1` -> default fallback OK
   9. `%%?BeginFeatureQuery: *OptionalEnvelopeFeeder` -> default fallback OK
   10. `%%?BeginFeatureQuery: *Duplex` -> **MISSING** (returns default/Unknown instead of `None\r` or `True\r`/`False\r`)
   11. `%%?BeginQuery: ADOIsBinaryOK?` / `%%?EndQuery: NoADOIsBinaryOKInfo` -> **MISSING** (`PostScriptDSC.swift:348-355` only handles `rUaSpooler`; should answer `True\r` or `False\r` for binary PostScript support!)
2. **Dynamic PPD Feature Queries (`PSUtilsLib.pef` `@0x10009329`):**
   - Template string is **`%%?BeginFeatureQuery: *?^p\r`** — note the **`*?`** prefix (e.g. `*?LanguageLevel`, `*?ColorDevice`, `*?TTRasterizer`, `*?FreeVM`, `*?Product`, `*?PSVersion`)!
   - **MISMATCH:** `PostScriptDSC.swift:370-385` only matches `*LanguageLevel` (without `?`). Stripping an optional leading `?` after `*` fixes all dynamic PPD queries.
3. **Spooler Detection Query (`PrintingLib` `TEXT 1004`):**
   ```postscript
   %!PS-Adobe-3.0 Query
   %%?BeginQuery:
   (OK) = flush
   %%?EndQuery: IMASpooler
   %%EOF
   ```
   - **MISMATCH:** Because `%%?BeginQuery:` has an **empty argument**, `PostScriptDSC.swift:348-355` falls through to `defaultLine("IMASpooler")` -> `"IMASpooler\r"` even when `profile.isSpooler == false`! When `args` is empty and `defaultResponse == "IMASpooler"`, a non-spooler virtual printer should answer `"OK\r"` (or `"IMASpooler\r"` if `profile.isSpooler == true`).
4. **Font List Query (`PrintingLib` `TEXT 1005`):**
   - `%%?BeginFontListQuery` / `%%?EndFontListQuery: unknown` -> expects one font name per CR-terminated line ending with `*\r`. **MATCH** (`PostScriptDSC.swift:388`).

### 5.3 Classic Mac OS LPR (RFC 1179) (`PCFSharedLib68K.pef` & `PCFSharedLibPPC.pef`)
Verified from `PrintingLib` v8.5.1 (`vers 2 = "Mac OS 8.1"`, SHA-256 `bca2446e01333144edc03f109f1c05eb3be109ff3503ab71a5d859289e9db12e`), unstripped 68k CFM fragment `PCFSharedLib68K.pef` (SHA-256 `e58d6c1da78347d4dcffb8b9bee01fb212bfc1281a78a3cb166a7d60a4f2479c`: `allocLPRConnData`, `OpenLPRPrinter`, `WriteLPRPrinter`, `xTCPSend`, `myTCPWriteSyncCompletionRoutine`, `CloseLPRPrinter`, `tcpip_Close`, `send_LPRHandshake`, `send_LPRClosingData`, `CreateLPRCtrlFileData`, `CreateLPRCommandData`, `GetLPRPrinterStatus`), and PPC fragment `PCFSharedLibPPC.pef` (SHA-256 `a083c9f47de650b3c17062076dd58d1113bd05411ae8d252216b353917c10b15`):

1. **Desktop Printer `PAPA -8192` Extended Tags (`PCFSharedLibPPC` `FUN_10012e0c`):**
   - Magic `'TAGS'` (`0x54414753`) at offset `0x68`, version `2` (`0x0002`) at offset `0x6C`, followed by tagged records:
     - `'TCP '`: IP address or DNS hostname of LPR server
     - `'Q   '`: LPR queue name
     - `'TYPE'`: `'=LPR'` (selects LPR transport in `PrintingLib`)
2. **Transport & Ports (`PCFSharedLib68K` `xTCPSend` `0x44aa`, `PCFSharedLibPPC` `FUN_100144cc`):**
   - `PCFSharedLib68K.pef` imports **only `InterfaceLib`** (zero Open Transport imports) and drives MacTCP (`.IPP`) via `PBControlAsync`/`PBControlSync` (`csCode` `0x1e` TCPCreate, `0x20` TCPActiveOpen, `0x22` TCPSend, `0x25` TCPRcv, `0x26` TCPClose, `0x2a` TCPRelease). `PCFSharedLibPPC.pef` uses Open Transport when available, falling back to MacTCP.
   - Connects to remote TCP port **`515` (`0x0203`)** from local source ports `1007..1023` (`0x3ef..0x3ff` decrementing wraparound in `FUN_100144cc`, not strictly RFC 1179 721–731). (**MATCH** `LPRServer.swift`)
3. **Default Queue & Job Names (`PrintingLib` `STR# 1011` = `0x03F3`):**
   - Index 3 (default queue): **`"lp"`** (`0x02 "lp"`) (**MATCH** `LPRProtocol.swift`)
   - Index 4 (fallback document name): **`"postscriptJob.ps"`**
4. **Exact Handshake & Completion Flow (`OpenLPRPrinter` `0x39b6`, `myTCPOpenPart1..5CompletionRoutine` `0x4c70..0x4fa0`, `tcpip_Close` `0x48d0..0x4988`, `send_LPRClosingData` `0x4b8a..0x4c52`, `send_LPRHandshake` `0x4afa..0x4b70`):**
   - **`dataLen == 0` is rejected in LaserWriter 8.5.1:** `OpenLPRPrinter` (`68k: 0x39b6..0x39c0`, `PPC: FUN_1000afac`) returns `-0x1ba8` (`-7080`) if `dataLen == 0`; `PCFSyncDownloadPSFile` (`68k: 0x679e..0x6816`) precomputes fixed `dataLen = exitServerLen + headerLen + GetFileLength(psFile) + trailerLen` and sets control-file format `'l'` (`0x6c`, raw) at `0x6816`.
   - Step 1: Send `0x02 <queue>\n` (Receive a printer job) -> read 1-byte `0x00` ACK.
   - Step 2 (**Data file FIRST**): Send `0x03 <dataLen> dfA<nnn><hostname>\n` -> read `0x00` ACK -> stream PostScript data in `0x1000`-byte `FSRead` chunks (`GenericSyncDownloadPSFile` `0x0620..0x0a44` -> `WriteLPRPrinter` `0x3ce0` -> `xTCPSend` `0x44aa`).
   - Step 3 (**Data Terminator & Blind Byte Accounting Quirk**): `myTCPWriteSyncCompletionRoutine` (`68k: 0x788c..0x789a`) blindly credits `bytesWritten += wds[0].length` (requested length, not actual bytes transmitted by `.IPP`). `tcpip_Close` (`0x48fe..0x4930`) checks `bytesWritten == declaredDataLen` and then calls `send_LPRClosingData` -> `send_LPRHandshake(conn, 1)` (`0x4afa`), which sends the trailing `0x00` terminator and **blocks in `tcpip_ReadDataSync(1)` awaiting the server's `0x00` ACK** (keeping TCP `ESTABLISHED` with no FIN).
     - Live PR #142 capture against Mac OS 8.1 demonstrated a guest shortfall (`314071` data bytes ending in `%%EO\r` + `0x00` = `314072` vs declared `314073`), deadlocking a strict RFC 1179 receiver in `ESTABLISHED` state. AfterTalk's `LPRSessionStateMachine` + `LPRServer` recover via bounded shortfall idle confirmation (`finishShortfallOnIdle()`) and peer-EOF salvage (`finishEOF()`), returning `0x00` ACK so LW 8.5.1 proceeds to Step 4.
   - Step 4 (**Control file SECOND**): Send `0x02 <ctrlLen> cfA<nnn><hostname>\n` -> read `0x00` ACK -> send `<ctrlFileBytes>` + `0x00` -> read `0x00` ACK -> close TCP.
   - (Later streaming LPR clients that send `0x03 0 <name>\n` + TCP write half-close FIN are also supported in `LPRProtocol.swift` / `LPRServer.swift`.)
5. **Exact 6-Line Control File Format (`CreateLPRCtrlFileData` `0x985a..0x9b11` / `FUN_10013c4c`, LF `0x0A` terminated):**
   ```text
   H<hostname>
   P<username>
   <fmt>dfA<nnn><hostname>
   UdfA<nnn><hostname>
   N<docName>
   J<docName>
   ```
   - Job number `<nnn>` is 3-digit zero-padded `000..999` computed via `(jobID % 1000) + 1000` with leading `'1'` stripped (`PCFSharedLibPPC` line 9985).
   - Initial default format specifier `<fmt>` at `LPRConnData + 0x40` (`PCFSharedLibPPC` line 8418) is `'o'` (`0x6f`), overridden to **`'l'` (`0x6c`, raw)** by `PCFSyncDownloadPSFile` (`68k: 0x6816`).
   - `<docName>` is truncated to at most **33 bytes (`0x21`)**.
   - (**MATCH** `LPRControlFile.parse` in `LPRProtocol.swift`!)

   - **Mac OS 9.2.2 LaserWriter 8.7 Multi-Query Single-Connection PAP Quirk (Live PCAP Verified):**
     - During Chooser Auto Setup, Mac OS 9.2.2 LaserWriter 8.7 (`PrintingLib` over Open Transport PAP) treats PAP `EOF=1` as a per-query TSDU boundary and sends **multiple sequential EOF-delimited DSC queries over a single PAP connection**: Query #1 is the PSSP UAM probe `%%?BeginQuery: RBIUAMListQuery` (`(*)= flush` → `"*\r"`), immediately followed (~0.12 ms after `TRel`) by `SendData(seq=2)` awaiting subsequent PPD Auto Setup queries on the **same** connection.
     - Per *Inside AppleTalk, 2nd Ed.* Ch. 10 pp. 10-10–10-11, PAP is pull-driven and connection teardown is client-driven: after sending the `EOF=1` reply to a DSC query, `PAPServer` MUST loop back to `connection.read()` (`SendData(seq=N+1)`) rather than calling `waitForPeerClose` and unilaterally sending `CloseConn` (which leaves Chooser 7.6.2 hung on `"Status: starting job"`).

---

## 6. Diff Table vs Current AfterTalk `Sources/PAPProtocol/`

| Area / Protocol Feature | Authentic Classic Mac OS Behavior (Verified from Binary) | Current AfterTalk Implementation (`Sources/PAPProtocol/`) | Status |
|---|---|---|---|
| **ImageWriter II NBP Type** | `"ImageWriter"` (`AppleTalk ImageWriter` v7.0.1 `STR -4096`) | `"ImageWriter"` (`ClassicPrinterType.swift:58`) | **MATCH** |
| **ImageWriter LQ NBP Type** | `"LQ"` (`LQ AppleTalk ImageWriter` v7.0.1 `STR -4096`) | `"LQ"` (`ClassicPrinterType.swift:59`) | **MATCH** |
| **ImageWriter II / LQ PAP Status** | **Binary 2-byte bitmask** (`[0x80, 0x00]` idle color / `[0x00, 0x00]` idle mono; `[0x80, 0x80]` busy; `PDEF 5` `FUN_0000137a` `_BitTst` bits `0x28..0x2D`, `0x30`) | ASCII `"status: idle"` / `"status: busy"` (`ClassicPrinterType.swift:147-148,158-159`) — `'s'` (`0x73`) trips Out-of-Paper + Cover-Open alerts! | **MISMATCH — FIX REQUIRED** |
| **ImageWriter LQ `ESC ?` Device ID Query** | Sends `ESC ?` (`0x1B 0x3F`) at job start & end (`PDEF 5` `0x1820`/`0x1dac`/`0x1ce6`); requires `"LQ[C][E/Fn][P]\r"` or aborts with Alert `-8136` | Only `.laserWriter` answers interactive queries (`ClassicPrinterType.swift:180`, `PAPServer.swift:943`); `.imageWriterLQ` never replies to `ESC ?` | **MISSING — FIX REQUIRED** |
| **ImageWriter LQ `ESC U nnnn b0 b1 b2`** | Emits `ESC U` + 4 ASCII digits + 3 pin bytes for >=5 identical 24-pin columns (`PDEF 5` `FUN_00000416`) | `ImageWriterDecoder.swift:485-489` handles `ESC G/g/S/V/C` but has no `0x55` (`ESC U`) case | **MISSING — FIX REQUIRED** |
| **ImageWriter Pitch / `ESC K` / 8-pin & 24-pin Bits** | `ESC n/N/E/q/Q/p/P`, `ESC K 0..3` (K/Y/M/C), `ESC F/G/T/H`, LSB=top pin, 3B/col top-down (`PDEF 5`) | Implemented identically (`ImageWriterDecoder.swift:455-510`) | **MATCH** |
| **DeskWriter NBP Type** | `"DeskWriter"` (`DW 3.1` `STR -4096`) | `"DeskWriter"` (`ClassicPrinterType.swift:60`) | **MATCH** |
| **DeskWriter PAP Status String** | **`"status:idle\r"` / `"status:busy\r"`** — CR-terminated, **no space** after `:` (`PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`) | `"status: idle"` / `"status: busy"` — missing `\r` & extra space (`ClassicPrinterType.swift:149,160`) | **MISMATCH — FIX REQUIRED** |
| **DeskWriter PCL3 `ESC * b <n> X`** | Emits lowercase combined `<n> x` horizontal X-offset inside raster blocks (`CODE 8170` `FUN_00000270`) | `PCL3Decoder.swift:412-439` handles `*b M/Y/V/W` only; omits `(0x2A, 0x62, 0x58)` | **MISSING — FIX REQUIRED** |
| **DeskWriter PCL3 Init, Modes 0–3, `-3 U` CMY** | `ESC E`, `*t 300 R`, `*r 1 U` / `*r -3 U`, modes 0–3, combined lowercase `v`/`w` (`CODE 8170`/`8188`) | Implemented (`PCL3Decoder.swift:385-445`) | **MATCH** |
| **GrayShare / StyleWriter Transport** | **ADSP** Connection Listener (`Printer Share` v1.1.3 `CODE 13` `dspCLInit`/`dspCLListen`/`ocAccept`; drivers `CODE RemotePrinter`) | Served over **PAP** (`PAPServer.swift`, `ClassicPrinterType.swift:61`, `StyleWriterDecoder.swift:14`) | **MISMATCH — FIX REQUIRED** |
| **GrayShare / StyleWriter NBP Types** | **`"StyleWriter1200"`**, **`"ColorStyleWriter2400"`**, **`"ColorStyleWriterPro"`** (no spaces; `STR -9001` / `PSEL -8192`) | `"Color StyleWriter"`, `"StyleWriter"`, `"GrayShare"` (`ClassicPrinterType.swift:61,71,88-90,227`) | **MISMATCH — FIX REQUIRED** |
| **GrayShare Wire Protocol & Payload** | 12-opcode ADSP RPC (`0x00..0x17`, 10B req / 12B rep) streaming dual-fork **QuickDraw `strm` spool** (`Indx/Shpe/Text/BitM/PixM/...` + resources) | Expects raw PCL3/BubbleJet raster over PAP (`StyleWriterDecoder.swift:16-22,83-185`) | **MISMATCH — FIX REQUIRED** |
| **LaserWriter 8 NBP & PAP Status** | `"LaserWriter"`, `"status: idle"` / `"status: busy; source: AppleTalk"` / `"status: PrinterError: ..."` (`PPDLib`, `STR# 1013`) | `"LaserWriter"`, `"status: idle"`, `"status: busy; source: AppleTalk"` (`ClassicPrinterType.swift:57,146,157`) | **MATCH** |
| **LaserWriter 8 Dynamic PPD `*?` Queries** | `PSUtilsLib` `0x10009329` sends `%%?BeginFeatureQuery: *?^p\r` (with **`*?`**) | `PostScriptDSC.swift:370-385` only matches `*LanguageLevel` (no `?`) | **MISMATCH — FIX REQUIRED** |
| **LaserWriter 8 `TEXT 1004` Spooler Probe** | Sends empty-arg `%%?BeginQuery:\r(OK) = flush\r%%?EndQuery: IMASpooler\r` | `PostScriptDSC.swift:348-355` only checks `rUaSpooler`, always returns `IMASpooler\r` for empty arg | **MISMATCH — FIX REQUIRED** |
| **LaserWriter 8 `STR# 1014` Additional Queries** | Queries `*Resolution`, `*InstalledMemory`, `*Duplex`, and `ADOIsBinaryOK?` (`PCFSharedLibPPC` `FUN_1000381c`) | Not handled in `PostScriptDSC.swift:348-385` (fall through to default/Unknown) | **MISSING — FIX REQUIRED** |
| **LaserWriter 8 Standard DSC Queries** | `BeginPrinterQuery`, `*LanguageLevel`, `*ColorDevice`, `*FreeVM`, `BeginFontListQuery` (`*\r` terminator) | Implemented accurately (`PostScriptDSC.swift:364-396`) | **MATCH** |
| **Classic Mac LPR (RFC 1179) Wire Format** | Port 515, ephemeral src port, default queue `"lp"`, ctrl-first handshake, 6-line ctrl (`H/P/odfA/UdfA/N/J`), `0`-len streaming + FIN + `0x00` ACK (`PCFSharedLib68K`/`PPC`) | Fully matches (`LPRProtocol.swift:137-145,283-335,636,715,746`; `LPRServer.swift:195,345`) | **MATCH** |

---

## 7. Prioritized Fix Recommendations for AfterTalk (For Follow-Up Implementation PR)

1. **P0 (Quick, High-Impact Fixes in `PAPProtocol`):**
   - **`ClassicPrinterType.swift` & `PAPServer.swift`:** Change `.imageWriterII` / `.imageWriterLQ` PAP status payload from ASCII string to raw `Data` (`[0x80, 0x00]` idle / `[0x80, 0x80]` busy) and change `.deskWriter` status to `"status:idle\r"` / `"status:busy\r"`.
   - **`PAPServer.swift`:** Respond with `"LQC\r"` (or `"LQ\r"`) whenever a `.imageWriterLQ` session receives `ESC ?` (`0x1B 0x3F`).
   - **`ImageWriterDecoder.swift`:** Add `case 0x55` (`ESC U nnnn b0 b1 b2`) 24-pin column repeat decoder.
   - **`PCL3Decoder.swift`:** Add `case (0x2A, 0x62, 0x58)` (`ESC * b <n> X`) horizontal raster X-offset handler.
   - **`PostScriptDSC.swift`:** Normalize `*?<Feature>` -> `*<Feature>`, add `*Resolution`, `*InstalledMemory`, `*Duplex`, and `ADOIsBinaryOK?`, and handle empty-argument `%%?BeginQuery:` (`IMASpooler` default -> `"OK\r"` when `!profile.isSpooler`).
2. **P1 (Architectural — GrayShare / Color StyleWriter Server):**
   - Replace PAP registration for `.styleWriter` with an **ADSP Connection Listener** advertising `"StyleWriter1200"`, `"ColorStyleWriter2400"`, and `"ColorStyleWriterPro"`, implementing the 12-opcode GrayShare RPC protocol (`0x00..0x17`) documented in Section 4.3 and capturing/rendering the dual-fork QuickDraw `strm` spool file.
