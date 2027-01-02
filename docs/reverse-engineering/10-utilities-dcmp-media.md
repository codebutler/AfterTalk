# Workstream 10: Core Utilities, System `dcmp 0/1/2/3`, ResourceFork & Classic Media Audit

**Workstream:** `10-utilities-dcmp-media` (Wave 2 — Auditing Existing `Sources/Utilities/`, whose decoders are now in `Sources/ClassicMacFormats/`)
**Date:** 2026-12-25
**Vault Artifacts:**
- Extracted binaries & samples: `~/AfterTalkRE/extracted/10-utilities-dcmp-media/`
- Ghidra project: `~/AfterTalkRE/ghidra_projects/10-utilities-dcmp-media/ws10_dcmp`
- Disassembly & C pseudocode: `~/AfterTalkRE/disassembly/10-utilities-dcmp-media/`
- Empirical Swift verification harness: `~/AfterTalkRE/extracted/10-utilities-dcmp-media/verify_utilities.swift`

---

## 1. Authentic Binaries, Resources & Headers Analyzed

### 1.1 Decompiled 68k System Code Binaries

All four System decompressors (`dcmp 0`, `dcmp 1`, `dcmp 2`, `dcmp 3`) were extracted from System 7.6.1, Mac OS 8.1, and Mac OS 9.2.2 `System` suitcases and verified to be **byte-for-byte identical** across all three OS versions.

| OS / Source | Filename | Resource | Size | Arch | SHA-256 | Key Functions / Offsets |
|---|---|---|---:|---|---|---|
| Sys 7.6.1 / OS 8.1 / OS 9.2.2 | `System` (`zsys/MACS`) | `dcmp 0` | 2,556 B | 68k | `a4becfcc2316ba02813185539efe3f01ab5a16a38b37414190d44a9ae99abdca` | `0x0000` (`BRA.W 0x0C`), `0x000C` (entry), `0x003E` (`readEncodedInt`), `0x0088`/`0x0092`/`0x00BE`–`0x00F4` (memo), `0x00F8`–`0x01F0` (ext cmds `0..6`), `0x01F2` (dispatch), `0x0200`–`0x09FC` (256 × 8B jump table; `0x4B..0xFD` = 179 const words) |
| Sys 7.6.1 / OS 8.1 / OS 9.2.2 | `System` (`zsys/MACS`) | `dcmp 1` | 980 B | 68k | `5e47657bd94f0de24db291de5036ee43bef6e65acb987d652f1bd5993f91f403` | `0x0000` (`BRA.W 0x0C`), `0x000C` (entry), `0x003E` (`readEncodedInt`), `0x0084`/`0x008E`/`0x00BA`–`0x00F0` (memo), `0x00F4`–`0x01EC` (ext cmds `0..6`), `0x01EE`–`0x0214` (dispatch), `0x0280`–`0x03C8` (41 const words `0xD5..0xFD`) |
| Sys 7.6.1 / OS 8.1 / OS 9.2.2 | `System` (`zsys/MACS`) | `dcmp 2` | 1,238 B | 68k | `0f3a74b1e713d7e330cb470741111d44755cab8233d4ebbbf53536c5503c6d76` | `0x0000` (3-offset Type 9 table: `0x0006` init, `0x0020` expand, `0x0012` exit), `0x0020`–`0x00D4` (expand), `0x00D6`–`0x02D5` (256 × 16-bit built-in table), `0x02D6`–`0x04D5` (512 B custom table scratch buffer) |
| Sys 7.6.1 / OS 8.1 / OS 9.2.2 | `System` (`zsys/MACS`) | `dcmp 3` | 7,696 B | 68k | `81f7194398d06406e304bf9bce335f5ed4ddea8b179ef37d4fd1b6b7c1bccf04` | `0x0000` (3-offset Type 9 table: `0x0006`/`0x0020`/`0x0012`), `0x0020` (wrapper), `0x0050` (main loop), `0x0142` (command decode), `0x01B8` (`decodeInt1To63`), `0x0294` (`decodeInt0To2042`), `0x03F8` (`readIntMax` dispatch), `0x055C`–`0x1CA7` (15 `readIntMax*` funcs), `0x1CA8`–`0x1E0F` (bitstream reader) |
| System 7.6.1 | `System` (`zsys/MACS`) | `PTCH 0` | 1,946 B | 68k | Extracted `sys761_PTCH_0.bin` | `0x009C`–`0x030A` (Apple Resource Manager compressed-resource loader: checks `resCompressed` `0x01`, `0xA89F6572`, Type 8/9 headers, `extendedAttributes` bit 0, `workingBufferFrac`/`expansionSize`, and `dcmp` dispatch) |
| Macintosh Quadra ROM | `quadra.rom` (1 MiB) | ROM `clut 4`, `clut 8` | 136 B / 2,056 B | Data | `05ad753fb594e656cf078023ec189e09e2a7655a780de993b75b8c51ed6b09ca` | ROM `clut 8` node `0x72F68` / data `0x72F90`; ROM `clut 4` node `0x737A8` / data `0x737D0`; ROM `clut 2` `0x73890`; ROM `clut 1` `0x738F0` |

### 1.2 Authentic Resource Corpus & Headers Used for Empirical Verification

- **Apple Universal Interfaces 3.4.2:** `Resources.h`, `Quickdraw.h`, `Sound.h`, `TextEdit.h`, `Icons.h`, `Fonts.h`
- **Compressed Resources Tested (live against compiled `Utilities`):**
  - `dcmp 0` (Type 8): 227 resources in System 7.6.1 `Finder` + 27 in `Apple Internet Router 3.0.1 Installer` = **254 real resources**
  - `dcmp 3` (Type 9): 35 in Mac OS 9.2.2 `System` (including `clut 5`, verified byte-for-byte vs uncompressed System 7.6.1 `clut 5`), 1 in Mac OS 8.1 `System` (`WDEF 1`, verified byte-for-byte vs uncompressed System 7.6.1 `WDEF 1`), 13 in Mac OS 8.1 `Drive Setup`, 59 in `Open Transport 1.1.2 Installer` = **108 real resources**
  - `dcmp 2` (Type 9): Authentic synthetic vector constructed directly from `dcmp_2.bin` (`0x0020`–`0x00D4`) & `PTCH 0`
- **Classic Media Tested (live against compiled `Utilities`):**
  - `PICT`: **155 real resources** (55 v1, 100 v2 including 56 Extended v2, 2 `DirectBitsRect` 16-bit `packType=3`, 1 `dcmp 3`-compressed `PICT 11`) across System 7.6.1/8.1/9.2.2 `System`, `Finder`, `Scrapbook File`, `Installing Mac OS 8.1`
  - `snd `: **41 real resources** (39 sampled: Format 1 & Format 2, `stdSH` & `extSH`, 8-bit/16-bit, mono/stereo; 2 square-wave `Simple Beep`) across System 7.6.1/8.1/9.2.2 `System`, `Scrapbook File`, `Appearance Extension`
  - `TEXT`+`styl`: Authentic SimpleText documents (`About Mac OS 8` 143 runs, `Installing Mac OS 8.1` 117 runs, `Scrapbook File` 10 runs) + authentic Mac OS 8.1 `:System Folder:Fonts:` `FOND` suitcases (`Charcoal`, `Chicago`, `Geneva`, `Monaco`, `New York`, `Times`, `Helvetica`, `Courier`, `Palatino`, `Symbol`)
  - Icons: **385 real icon resources** (`ICN#`, `icl4`, `icl8`, `ics#`, `ics4`, `ics8`) in Mac OS 9.2.2 `System`, plus **159 `icns`** resources in Mac OS 9.2.2 `System Resources`

---

## 2. Compressed Resource Header (`0xA89F6572`) & `dcmp 0/1/2/3` Reverse Engineering

### 2.1 Resource Manager Compressed-Resource Loader (`sys761` `PTCH 0`, `0x009C`–`0x030A`)

Disassembly of Apple's own Resource Manager loader in System 7.6.1 `PTCH 0` establishes the exact wire specification:

1. **Map Attribute Gate (`0x009C`):**
   ```asm
   btst.b  #0, 0x4(a2)    ; check resCompressed (0x01) in resource map ref-list entry attributes
   bne.b   0xaa           ; enter extended/compressed path ONLY when bit 0 == 1
   jmp     orig_ReadRes   ; otherwise read resource verbatim
   ```
2. **Magic & Extended Header Check (`0x00DA`–`0x012A`):**
   - Reads 22 bytes (`4`-byte resource length + `18`-byte extended header) into stack frame `a0`.
   - Checks `cmpi.l #0xA89F6572, 0x4(a0)` (resource byte offset `+0..+3`). If mismatch, falls back to normal uncompressed read.
   - Checks `headerType` at `0x0A(a0)` (hdr `+6`): accepts only `0x08` (Type 8) or `0x09` (Type 9); anything else fails with `-186` (`cantDecompress`, `0xFF46`).
   - Checks **`extendedAttributes` bit 0** at `0x0B(a0)` (hdr `+7`):
     - Bit 0 == `0`: **Uncompressed extended resource** — header is **12 bytes** (`moveq #0x0c, d2`), payload follows immediately without invoking any `dcmp`!
     - Bit 0 == `1`: **Compressed resource** — header is **18 bytes** (`moveq #0x12, d2`).

3. **Exact Byte-Level Layout of Type 8 vs. Type 9 Headers:**

| Offset | Type 8 (`headerType == 8`, `dcmp 0/1`) — Proven by `PTCH 0` | Type 9 (`headerType == 9`, `dcmp 2/3`) — Proven by `PTCH 0` & `dcmp_2.bin` | Current `ResourceDecompression.swift` (Type 9) |
|---:|---|---|---|
| `+0..+3` | Magic `0xA89F6572` | Magic `0xA89F6572` | MATCH (`:43`) |
| `+4..+5` | `headerLength` (`UInt16`, `0x0012` = 18) | `headerLength` (`UInt16`, `0x0012` = 18) | MATCH (`:53`) |
| `+6` | `headerType` = `0x08` | `headerType` = `0x09` | MATCH (`:55`) |
| `+7` | `extendedAttributes` (`UInt8`, bit 0 = compressed) | `extendedAttributes` (`UInt8`, bit 0 = compressed) | **MISMATCH** (`:95`: read as `param1`, bit 0 never checked!) |
| `+8..+11` | `decompressedSize` (`UInt32`) | `decompressedSize` (`UInt32`) | MATCH (`:96`) |
| `+12..+13` | `+12`: `workingBufferFrac` (`UInt8`)<br>`+13`: `expansionSize` (`UInt8`) | `decompressorID` (`Int16`, e.g. `2` or `3`) | MATCH (`:99`) |
| `+14..+15` | `decompressorID` (`Int16`, e.g. `0` or `1`) | `expansionSize` (`UInt16` big-endian, added to `decompressedSize` at `PTCH 0` `0x01E2`) | **MISMATCH** (`:100`: `+14` read as `param2`, `+15` ignored!) |
| `+16` | `reserved` (`UInt16` at `+16..+17`; `PTCH 0` `0x01C4` rejects if `!= 0`) | **`param1` (`UInt8`)** — `dcmp 2` `0x003E`: `move.b 0x10(a3), d0` = `customTableWords - 1` | **MISMATCH** (`:102`: read as `workingBufferFrac`!) |
| `+17` | (low byte of `reserved`) | **`param2` (`UInt8`)** — `dcmp 2` `0x0034`/`0x005E`: `btst #0/#1, 0x11(a3)` (bit 0 = custom table, bit 1 = tagged mode) | **MISMATCH** (`:103`: read as `expansionSize`!) |

> **Impact of Type 9 Header Bug (Empirically Proven):**
> `ResourceDecompression.swift:95-104` swaps all four bytes (`+7`, `+14`, `+16`, `+17`) in Type 9 headers. On an authentic `dcmp 2` resource (`a89f6572 0012 09 01 00000006 0002 0004 01 03`, custom 2-word table `[0xCAFE, 0xBABE]`, tagged mode), AfterTalk reads `param1 = 1` (accidentally from `extendedAttributes = 0x01`), `param2 = 0` (from high byte of `expansionSize = 0x0004` instead of `0x03` at offset `17`), ignores the custom table and tag bits, and outputs garbage `a023003e6008` instead of `cafe1234babe`. **Every real `dcmp 2` resource using tagged mode or a custom table fails completely in AfterTalk.**

4. **Note on Mac OS 8.1 `System` `WDEF 1` Anomaly:**
   In Mac OS 8.1 `System`, `WDEF 1` (1,109 bytes) starts with `a89f6572 0012 09 01 000004f6 0003 03fb 0000` (a genuine `dcmp 3`-compressed copy of System 7.6.1 `WDEF 1`, verified byte-for-byte equal to 1,270-byte uncompressed `sys761 WDEF 1`), yet its map attribute byte is `0x40` (`resSysHeap` without `resCompressed = 0x01`). On real Mac OS 8.1, `PTCH 0` does not decompress `WDEF 1` (which was dead code superseded by Appearance Manager WDEFs). For AfterTalk:
   - `ResourceFork.parse` and `StreamingResourceFork.readResource` should check `(attributes & 0x01) != 0` by default (matching authentic Mac OS `PTCH 0` so uncompressed resources whose payload happens to begin with `0xA89F6572` are not falsely decompressed!), AND `ResourceDecompression.parseHeader` must check `(extendedAttributes & 0x01) != 0` (offset `+7`) to distinguish compressed resources from 12-byte uncompressed extended resources.

### 2.2 `dcmp 0` & `dcmp 1` (`dcmp_0.bin` & `dcmp_1.bin` vs. `ResourceDecompression_System01.swift`)

Full 68k disassembly (`dcmp_0_full_r2.asm`, `dcmp_1_full_r2.asm`) verified every path:
- **Calling Convention (`0x000C`):** Type 8 `dcmp` takes `(src @ +20, dst @ +16, workBuf @ +12, workBufSize @ +8)` via Pascal stack convention.
- **Variable-length integer (`readEncodedInt`, `0x003E`):**
  - `0x00..0x7F` -> unsigned `0..127`
  - `0xFF` -> 4-byte big-endian `Int32`
  - `0x80..0xFE` -> `(first - 0xC0) << 8`, `asl.w #1; asr.w #1` (sign-extend 15-bit), `| second`, `ext.l` -> signed `-16384..+16127`.
  - **Verified 100% bit-exact** across all 256 leading bytes against `ResourceDecompression_System01.swift:60-78`.
- **Constant Tables:**
  - `dcmp 0` (`0x4B..0xFD`, 8-byte jump table starting at `0x0200`): **179 words**, **0 diffs** against `dcmp0ConstTable` (minor doc comment typo on line 18 says "176 entries").
  - `dcmp 1` (`0xD5..0xFD`, starting at `0x0280`): **41 words**, **0 diffs** against `dcmp1ConstTable` (minor doc comment typo on line 49 says "43 entries").
- **Literal / Memo / Recall Opcodes:**
  - `dcmp 0` (2-byte words): `0x00` (ext literal), `0x01..0x0F` (`op*2` literal), `0x10` (ext memo), `0x11..0x1F` (`(op-0x10)*2` memo), `0x20` (`u8 + 0x28`), `0x21` (`u8 + 0x128`), `0x22` (`u16 + 0x28`), `0x23..0x4A` (`op - 0x23`), `0x4B..0xFD` (const), `0xFE` (ext cmd), `0xFF` (EOF). **100% MATCH.**
  - `dcmp 1` (1-byte units): `0x00..0x0F` (`op+1` literal), `0x10..0x1F` (`op-0x0F` memo), `0x20..0xCF` (`op-0x20` recall), `0xD0` (ext literal), `0xD1` (ext memo), `0xD2` (`u8 + 0xB0`), `0xD3` (`u8 + 0x1B0`), `0xD4` (`u16 + 0xB0`), `0xD5..0xFD` (const), `0xFE` (ext cmd), `0xFF` (EOF). **100% MATCH.**
- **Extension Commands `0xFE` (`0x00F8` in `dcmp 0`, `0x00F4` in `dcmp 1`):**
  - `0` (Export table `3F3C seg A9F0 idx`, `count` iterations + 6-byte trailer), `1` (Jump table `6100 off 4EED a5`, `count+1` iterations), `2` (Byte RLE, `count+1`), `3` (Word RLE, `count+1`), `4` (16-bit delta with signed 8-bit deltas, `count+1`), `5` (16-bit delta with varint deltas, `count+1`), `6` (32-bit delta with varint deltas, `count+1`). **All 7 subcommands 100% MATCH.**
- **Empirical Verification:** **254 / 254** real `dcmp 0` resources decompressed with 0 errors and exact size match.

### 2.3 `dcmp 2` (`dcmp_2.bin` vs. `ResourceDecompression_System2.swift`)

Full 68k disassembly (`dcmp_2_full_r2.asm`, `0x0020`–`0x00D4`):
- **Header Entry Table (`0x0000`–`0x0005`):** Three 16-bit offsets: `init = 0x0006`, `expand = 0x0020`, `exit = 0x0012` (invoked in order by `PTCH 0` at `0x029A`–`0x02CE`).
- **Built-in 256-Word Table (`0x00D6`–`0x02D5`):** **256 words**, **0 diffs** against `dcmp2ConstWords`.
- **Custom Table (`0x0034`–`0x0050`):** `btst.b #0, 0x11(a3)` -> copies `(byte[16] + 1) * 2` bytes (`1..256` words) via `_BlockMove` into scratch buffer at `0x02D6`.
- **Untagged (`0x0066`–`0x007E`) & Tagged (`0x0080`–`0x00C6`) Loops + Odd Trailing Byte (`0x005A`/`0x005C`/`0x0078`–`0x007C`):**
  - `numWords = decompressedSize >> 1`, `oddFlag = decompressedSize & 1`.
  - Tagged mode (`btst.b #1, 0x11(a3)`): reads 1 tag byte per 8 words (MSB first: `1` = 1-byte table lookup -> 2 bytes, `0` = 2 literal bytes; fast path for `tag == 0x00` copies 16 literal bytes). Final partial group (`numWords % 8 > 0`) reads 1 tag byte and uses only its top `numWords % 8` bits.
  - If `oddFlag != 0`, copies 1 trailing literal byte directly (never tagged, even if `decompressedSize == 1`).
- **Verdict:** `ResourceDecompression_System2.swift` algorithm is **100% MATCH** with `dcmp_2.bin`, **but completely broken at runtime because `ResourceDecompression.swift:95-104` reads `param1`/`param2` from offsets `7`/`14` instead of `16`/`17`!**

### 2.4 `dcmp 3` (`dcmp_3.bin` vs. `ResourceDecompression_System3.swift`)

Full Ghidra decompilation (`dcmp_3.bin/decompiled.c`, 24 functions) + `r2` entry disassembly (`0x0000`–`0x0142`):
- **Main Loop (`0x0050`–`0x0140`) & Command Decode (`FUN_00000142`):**
  - `streamBlockAllowed` starts at `1`.
  - Calls `FUN_00000294` (`decodeInt0To2042`): if `0` and `streamBlockAllowed != 0`, calls `FUN_000001B8` (`decodeInt1To63`) for literal byte count `1..63`, sets `streamBlockAllowed = (streamBytes > 0x3E)` (i.e. `>= 63`), reads `streamBytes` 8-bit bytes (`FUN_00001D98`).
  - Otherwise: `backrefBytes += 2`; if `streamBlockAllowed == 0`, `backrefBytes += 1`; sets `streamBlockAllowed = 1`; calls `FUN_000003F8(bytesWrittenSoFar, bitReader)` for backref offset; copies `backrefBytes` bytes from `dst - offset` (overlapping copy allowed).
  - **100% MATCH** with `ResourceDecompression_System3.swift:17-83`.
- **`decodeInt0To2042` (`FUN_00000294`) & `decodeInt1To63` (`FUN_000001B8`):** **100% BIT-EXACT MATCH.**
- **`readIntMax` Dispatch (`FUN_000003F8`):** All 14 dispatch thresholds (`0x0A, 0x14, 0x28, 0x50, 0xA0, 0x2A0, 0x3E8, 0xA80, 0x1500, 0x2A00, 0x5400, 0xA800, 0x11170, 0x2A000`) **100% MATCH**.
- **All 15 `readIntMax*` Functions (`FUN_0000055C`–`FUN_00001A3E`):**
  - **14 / 15 are 100% BIT-EXACT MATCH**, confirming BOTH authentic Apple compiler/author bugs in the original binary:
    - `FUN_00000CA0` (`readIntMaxA80`): `param_1 < 0x66D` (`maxValue <= 0x66C` instead of `0x680`) — **AUTHENTIC IN APPLE BINARY!**
    - `FUN_00001A3E` (`readIntMax54000`): `param_1 < 0x200D` (`maxValue <= 0x200C` instead of `0x14080`) — **AUTHENTIC IN APPLE BINARY!**
  - **1 MISMATCH FOUND (`ResourceDecompression_System3.swift:411`):**
    - In authentic `dcmp_3.bin` (`FUN_00000CA0` / `readIntMaxA80`), `else if (param_1 < 0x289)` calls `FUN_00001D42(3, param_2)` (**3 bits**).
    - `ResourceDecompression_System3.swift:411` reads **4 bits** (`else if maxValue <= 0x288 { bits = 4 } // C++ uses 4 bits, not 3`) — an erroneous typo inherited from `resource_dasm`.
    - *Reachability note:* Under `FUN_000003F8`'s dispatch, `readIntMaxA80` is only invoked for `0x3E9 <= maxValue <= 0xA80`, so `maxValue <= 0x288` is unreachable dead code in practice; still, it should be fixed to `bits = 3` to match Apple's binary verbatim.
- **Empirical Verification:** **108 / 108** real `dcmp 3` resources decompressed with 0 failures, exact size match, and **byte-for-byte ground-truth match** on both `macos922 clut 5` (136 B == `sys761 clut 5`) and `macos81 WDEF 1` (1,270 B == `sys761 WDEF 1`).

---

## 3. `ResourceFork.swift` Audit

Verified against *Inside Macintosh: More Macintosh Toolbox* Ch. 1 (Figs. 1-12–1-17), `Resources.h`, `PTCH 0`, and authentic Classic Mac OS resource forks:

- **16-Byte Header & Bounds Validation (`:56-72`, `:204-216`):** Overflow-safe `dataOffset`, `mapOffset`, `dataLength`, `mapLength >= 30`. **MATCH.**
- **Map Offsets & `0xFFFF` Empty Type Count (`:77-105`, `:230-264`, `:366-409`):**
  - `typeListOffset` at `mapOffset + 24`, `nameListOffset` at `mapOffset + 26`, `mapAttributes` at `mapOffset + 22`.
  - `rawTypeCount == 0xFFFF` cleanly returns `[]` (valid empty resource fork); otherwise `typeCount = Int(rawTypeCount) + 1`.
  - `refListStart = mapOffset + typeListOffset + refListOffset` (correctly relative to start of type list, including the 2-byte count field).
  - `resourceCount = Int(rawCount) + 1`. **MATCH.**
- **Name List Pascal Strings (`:118-130`, `:417-427`):** `nameOffset == 0xFFFF` means unnamed; otherwise `mapOffset + nameListOffset + nameOffset` points to 1-byte length + MacRoman string. **MATCH.**
- **24-Bit Data Offset & Attributes (`:112-115`, `:412-415`):** `attributes = UInt8(attrAndOffset >> 24)`, `dataOffset = Int(attrAndOffset & 0x00FFFFFF)`.
- **MISMATCHES FOUND:**
  1. **Ignores `resCompressed` (`0x01`) attribute bit (`ResourceFork.swift:155-160`, `:465-484`):** Both `ResourceFork.parse` and `StreamingResourceFork.readResource` auto-decompress purely on `0xA89F6572` magic without checking `(attributes & 0x01) != 0` (`PTCH 0` `0x009C` checks `btst.b #0, 0x4(a2)` first!). Any uncompressed resource whose data begins with `0xA89F6572` (e.g., an embedded compressed blob or a Resource Manager binary like `sys761 PTCH 0` if aligned) would be erroneously decompressed. Also, `ResourceFork.Resource` (`:41-52`) omits `attributes: UInt8` altogether (unlike `ResourceEntry:295`).
  2. **Silent Decompression Failure vs. Throw Inconsistency:** `ResourceFork.parse` (`:156-159`) silently returns raw compressed bytes if `decompress` returns `nil`, whereas `StreamingResourceFork.readResource` (`:466-483`) throws `decompressionFailed` — reasonable distinction, though callers of `parse` cannot tell whether a returned `Resource` failed decompression or was uncompressed without `attributes`.

---

## 4. Classic Media & Codec Audit

### 4.1 `MacPICTDecoder.swift`

Verified against *Inside Macintosh: Imaging with QuickDraw* Ch. 3–4 & Appendix A, `Quickdraw.h`, and **155 real Classic Mac `PICT` resources** (55 v1, 100 v2 / 56 Ext v2, 2 `DirectBitsRect` 16-bit `packType=3` — **155/155 decoded with 0 failures, 0 blank images**):

- **Header Probing & Alignment (`:515-545`, `:203-210`):** Offset `0` (resource) vs `512` (file), `0x11 0x01` (v1) vs `0x0011 0x02FF` (v2), v2 even-byte word alignment relative to `pictStart`, `OpEndPic` (`0xFF`/`0x00FF`). **MATCH.**
- **Indexed `BitsRect`/`PackBitsRect` (`0x0090`/`0x0091`/`0x0098`/`0x0099`, `:572-708`):**
  - `rowBytes` bit 15 (`0x8000`) distinguishes 46-byte `PixMap` (without `baseAddr`) + `ColorTable` from 1-bit `BitMap`.
  - PackBits thresholds: `rowBytes < 8` unpacked, `8 <= rowBytes <= 250` 1-byte count, `rowBytes > 250` 2-byte count.
  - `ColorTable` `ctFlags & 0x8000` device vs explicit `ColorSpec.value` indexing. **MATCH.**
- **MISMATCHES FOUND:**
  1. **`DirectBitsRect`/`DirectBitsRgn` (`0x009A`/`0x009B`) `packType == 0` (`MacPICTDecoder.swift:771`):**
     - Line 771 reads: `if packType == 0 || packType == 1 || rowBytes < 8` and decodes **uncompressed** raw pixels.
     - Per *Inside Macintosh: Imaging with QuickDraw* Ch. 4 (p. 4-53) & Appendix A (p. A-19): `packType == 0` means **"use default packing"** — when `rowBytes >= 8`, QuickDraw uses **`packType 3`** (16-bit word PackBits) for `pixelSize == 16` and **`packType 4`** (component-planar byte PackBits) for `pixelSize == 32`! Only `packType == 1` (or `rowBytes < 8`) is uncompressed.
  2. **`skipUnknownOpcode` Reserved Length Table (`MacPICTDecoder.swift:994-1003`):**
     - Groups `0x0017..0x0019`, `0x0035..0x0037`, `0x003D..0x003F`, `0x0045..0x0047`, `0x004D..0x004F`, `0x0055..0x0057`, `0x005D..0x005F`, `0x0065..0x0067`, `0x006D..0x006F`, `0x0075..0x0077`, `0x007D..0x007F`, `0x0085..0x0087`, `0x008D..0x008F` as 2-byte-length-prefixed opcodes.
     - Per *Inside Macintosh: Imaging with QuickDraw* Appendix A Table A-2: `0x0017..0x0019`, `0x003D..0x003F`, `0x004D..0x004F`, `0x005D..0x005F`, `0x007D..0x007F`, `0x008D..0x008F` are **0 bytes**; `0x0035..0x0037`, `0x0045..0x0047`, `0x0055..0x0057` are **8 bytes (`Rect`)**; `0x0065..0x0067` are **12 bytes**; `0x006D..0x006F` are **4 bytes**; `0x0075..0x0077` (`Poly`) and `0x0085..0x0087` (`Rgn`) have a 2-byte size **inclusive of the 2-byte size field** (`len - 2`, not `len`). Encountering any of these reserved opcodes desynchronizes the stream!
  3. **Duplicate `VersionOp` (`0x0011`) in v2 (`MacPICTDecoder.swift:293-294`):** Only skips 1 byte when `!isV2`; in v2 a `0x0011` opcode is followed by a 2-byte version word (`0x02FF`).

### 4.2 `MacSoundDecoder.swift`

Verified against *Inside Macintosh: Sound* Ch. 2 & 5, `Sound.h` (lines 766–822), and **41 real Classic Mac `snd ` resources** (39/39 sampled sounds decoded cleanly; 2/2 square-wave `Simple Beep` returned `nil`):

- **Format 1 & Format 2 Framing (`:214-264`):** Exact match to `SndListResource` / `Snd2ListResource`; `dataOffsetFlag = 0x8000`, `soundCmd = 80`, `bufferCmd = 81`.
  - *Minor edge-case mismatch (`:256-263`):* Fallback placing `SoundHeader` immediately after the command table applies to both Format 1 and Format 2, whereas it is a HyperCard Format 2 quirk only (a Format 1 synthesizer-only `snd ` with trailing data could falsely match if byte `+20` happens to be `0x00`/`0xFE`/`0xFF`). Restrict fallback to `format == 2`.
- **`SoundHeader` (`0x00`), `ExtSoundHeader` (`0xFF`), `CmpSoundHeader` (`0xFE`) Offsets (`:280-390`):** Every single field offset verified against `Sound.h:766-820` (`+4` length/numChannels, `+8` UnsignedFixed 16.16 `sampleRate`, `+12` `loopStart`, `+16` `loopEnd`, `+20` `encode`, `+22` `numFrames`, `+26..+35` `AIFFSampleRate` 80-bit extended, `extSH +48` `sampleSize`, `cmpSH +40` `format`, `+56` `compressionID`, `+62` `sampleSize`, `+64` `sampleArea`). **100% MATCH.**
- **Codecs:**
  - `NONE` / `raw ` (8-bit unsigned / 16-bit BE signed), `twos` (16-bit BE / 8-bit signed), `sowt` (16-bit LE signed), `MAC3`, `MAC6`, `ima4` (34-byte packets -> 64 frames, 9-bit BE predictor + 7-bit stepIndex, low-nibble-first), `ulaw` & `alaw` (exact ITU-T G.711 formulas), 80-bit IEEE 754 extended (`parseExtended80`) — **MATCH.**
  - *Minor missing / clamping notes:* `channels` clamped to `max(1, min(Int(lengthOrChannels), 2))` (`:326`, `:369`) drops >2 channels instead of rejecting or supporting them; `fl32`/`fl64`/`in24`/`in32` (Sound Manager 3.3+) and `squareWaveSynth` (`Simple Beep` in System 7.6.1 / 8.1) are not synthesized/decoded.

### 4.3 `MacStyledTextDecoder.swift`

Verified against *Inside Macintosh: Text* Ch. 2 (`StScrpRec` / `ScrpSTElement`), `TextEdit.h` (lines 393–408), `Fonts.h`, authentic SimpleText documents (`About Mac OS 8`, `Installing Mac OS 8.1`, `Scrapbook File`), and authentic Mac OS 8.1 `:System Folder:Fonts:` `FOND` suitcases:

- **`StScrpRec` & 20-Byte `ScrpSTElement` Layout (`:248-296`):** Exact match to `TextEdit.h:393-408`. Correctly ignores uninitialized filler byte at `+11` (empirically observed as `0xA0` in Mac OS 8.1 `Installing Mac OS 8.1`) and slices raw MacRoman byte offsets *before* decoding to Unicode! **100% MATCH.**
- **`MacTextFace` (`:26-59`):** `bold=0x01`, `italic=0x02`, `underline=0x04`, `outline=0x08`, `shadow=0x10`, `condense=0x20`, `extend=0x40`. **MATCH.**
- **MISMATCH FOUND — Mac OS 8/9 Font Family IDs (`MacStyledTextDecoder.swift:360-394`):**
  - Authentic Mac OS 8.1 `:System Folder:Fonts:Charcoal` has **`FOND` ID `1792`** (`0x0700`), NOT `2001`!
  - Authentic System 7.6.1 / Mac OS 8.1 / Mac OS 9.2.2 `System` suitcase stores `Chicago` as **`FOND 16383`** (`0x3FFF`, in addition to `systemFont = 0`) — missing from `fontName(for:)` and `fontCategory(for:)`.
  - IDs `2001..2007` (`Charcoal`, `Sand`, `Techno`, `Textile`, `Hoefler Text`, `Skia`, `Capitals`) do not match Mac OS 8/9's authentic `FOND` IDs (`Charcoal = 1792`; `Chicago = 0` & `16383`; note `24` is `kFontIDMobile` / `Mobile` in `Fonts.h`, formerly Taliesin).

### 4.4 `MacIconParser.swift`

Verified against `Icons.h`, authentic Apple Quadra ROM `clut 4` (`0x737D0`) and `clut 8` (`0x72F90`), 385 icon resources in Mac OS 9.2.2 `System`, and 159 `icns` resources in Mac OS 9.2.2 `System Resources`:

- **1-bit/4-bit/8-bit Geometry & Companion Masks (`:160-495`):** `ics#` (64B), `ICN#` (256B), `ics4` (128B), `icl4` (512B), `ics8` (256B), `icl8` (1024B), `kCustomIconResource = -16455`. **MATCH.**
- **8-bit System Palette (`palette8Bit`, `:541-577`):** Verified against authentic ROM `clut 8` (`quadra.rom` `0x72F90`) across **all 256 entries — 0 diffs! 100% MATCH.**
- **MISMATCH FOUND — 4-bit System Palette (`palette4Bit`, `MacIconParser.swift:517-534`):**
  Diff against authentic Apple ROM `clut 4` (`quadra.rom` `0x737D0`):

| Index | Authentic ROM `clut 4` (16-bit RGB) | ROM 8-bit (`>> 8`) | Current `MacIconParser.palette4Bit` | Status |
|---:|---|---|---|---|
| 0 | `(FFFF, FFFF, FFFF)` | `(255, 255, 255)` | `(255, 255, 255)` | MATCH |
| 1 | `(FC00, F37D, 052F)` | `(252, 243, 5)` | `(252, 243, 5)` | MATCH |
| 2 | `(FFFF, 648A, 028C)` | `(255, 100, 2)` | `(255, 100, 2)` | MATCH |
| 3 | `(DD6B, 08C2, 06A2)` | `(221, 8, 6)` | `(221, 9, 7)` | Minor rounding (`round(v/257)`) |
| 4 | `(F2D7, 0856, 84EC)` | `(242, 8, 132)` | `(242, 8, 132)` | MATCH |
| 5 | `(46E3, 0000, A53E)` | `(70, 0, 165)` | `(71, 0, 165)` | Minor rounding (`round(v/257)`) |
| 6 | `(0000, 0000, D400)` | `(0, 0, 212)` | `(0, 0, 212)` | MATCH |
| 7 | `(0241, AB54, EAFF)` | `(2, 171, 234)` | `(2, 171, 234)` | MATCH |
| **8** | **`(1F21, B793, 1431)`** | **`(31, 183, 20)` (Bright Green)** | **`(0, 100, 0)` (Dark Green)** | **MISMATCH — WRONG & SWAPPED!** |
| **9** | **`(0000, 64AF, 11B0)`** | **`(0, 100, 17)` (Dark Green)** | **`(0, 135, 0)` (Green)** | **MISMATCH — WRONG & SWAPPED!** |
| **10** | **`(5600, 2C9D, 0524)`** | **`(86, 44, 5)` (Brown)** | **`(152, 88, 55)`** | **MISMATCH!** |
| **11** | **`(90D7, 7160, 3A34)`** | **`(144, 113, 58)` (Tan)** | **`(152, 127, 97)`** | **MISMATCH!** |
| **12** | **`(C000, C000, C000)`** | **`(192, 192, 192)` (Light Gray)** | **`(199, 199, 199)`** | **MISMATCH!** |
| 13 | `(8000, 8000, 8000)` | `(128, 128, 128)` | `(128, 128, 128)` | MATCH |
| **14** | **`(4000, 4000, 4000)`** | **`(64, 64, 64)` (Dark Gray)** | **`(79, 79, 79)`** | **MISMATCH!** |
| 15 | `(0000, 0000, 0000)` | `(0, 0, 0)` | `(0, 0, 0)` | MATCH |

- **MISSING Icon Formats (Mac OS 8.5–9.2.2 `Icons.h` & `System Resources`):**
  - `icns` (`kIconFamilyType` — 159 resources in Mac OS 9.2.2 `System Resources`!), `il32`/`l8mk` & `is32`/`s8mk` (32-bit RLE-packed RGB + 8-bit alpha mask), `icm#`/`icm4`/`icm8` (12×16 mini icons), `cicn` (color icon with embedded `PixMap`/`ColorTable`), `ICON` (32×32 1-bit without mask).

### 4.5 `AppleDouble.swift` & `MacRomanCodec.swift`

- **`AppleDouble.swift`:** Magic `0x00051607`, versions `0x00010000`/`0x00020000`, 16-byte filler, entry IDs `2` (Resource Fork) and `9` (FinderInfo), ascending descriptor ID order with FinderInfo data first. **MATCH.**
- **`MacRomanCodec.swift`:** All 128 high bytes (`0x80..0xFF`) verified against Unicode Consortium Mac OS Roman (Mac OS 8.5+, `0xDB = U+20AC` Euro) — **0 diffs! MATCH.** (Note: System 7.6.1 / Mac OS 8.1 pre-Euro mapped `0xDB` to `U+00A4` `¤`, updated to Euro `€` in Mac OS 8.5.)

---

## 5. Comprehensive Diff Table vs. Current AfterTalk `Sources/ClassicMacFormats/`

| Component / Feature | AfterTalk File & Line(s) | Status | Finding & Required Fix |
|---|---|---|---|
| **Type 9 compressed header (`param1`, `param2`, `expansionSize`, `extendedAttributes`)** | `ResourceDecompression.swift:85-115` | **MISMATCH — FIX REQUIRED (CRITICAL)** | Reads `param1` from `+7` (actually `extendedAttributes`), `param2` from `+14` (actually high byte of 16-bit `expansionSize`), `workingBufferFrac` from `+16` (actually `param1`), and `expansionSize` from `+17` (actually `param2`). Breaks **all** `dcmp 2` custom-table / tagged resources! Fix to match `PTCH 0` (`0x0124`, `0x0140`, `0x01E2`) & `dcmp_2.bin` (`0x0034`, `0x003E`, `0x005E`): `+7` = `extendedAttributes` (require bit 0 == 1 for compressed), `+12..+13` = `decompressorID`, `+14..+15` = 16-bit `expansionSize`, `+16` = `param1`, `+17` = `param2`. |
| **Type 8 `extendedAttributes` bit 0 & `reserved == 0` check** | `ResourceDecompression.swift:57-84` | **MISMATCH — FIX REQUIRED** | Does not check `(byte[7] & 0x01) != 0` (if `0`, it is an uncompressed 12-byte extended resource per `PTCH 0` `0x0124`) nor `reserved == 0` at `+16..+17` (`PTCH 0` `0x01C4`). |
| **ResourceFork `resCompressed` (`0x01`) attribute check** | `ResourceFork.swift:41-52`, `155-160`, `465-484` | **MISMATCH — FIX REQUIRED** | `parse` and `StreamingResourceFork.readResource` auto-decompress on `0xA89F6572` magic without checking `(attributes & 0x01) != 0` (`PTCH 0` `0x009C` checks `btst #0, 4(a2)` first!). Also `ResourceFork.Resource` omits `attributes: UInt8`. (Keep an opt-in fallback or check `attr & 1` to avoid false-positive decompression.) |
| **4-bit Mac System Palette (`clut 4`)** | `MacIconParser.swift:517-534` | **MISMATCH — FIX REQUIRED** | 6 major color errors vs. authentic Apple ROM `clut 4` (`quadra.rom` `0x737D0`): indices 8 & 9 swapped/wrong (`(31,183,20)` bright green & `(0,100,17)` dark green vs `(0,100,0)` & `(0,135,0)`), plus indices 10 `(86,44,5)`, 11 `(144,113,58)`, 12 `(192,192,192)`, 14 `(64,64,64)` (and minor hi-byte vs rounded diffs at 3 & 5). |
| **`DirectBitsRect`/`DirectBitsRgn` `packType == 0` handling** | `MacPICTDecoder.swift:771` | **MISMATCH — FIX REQUIRED** | Treats `packType == 0` with `rowBytes >= 8` as uncompressed; per *Inside Macintosh: Imaging with QuickDraw* Ch. 4 & App. A, `packType == 0` selects default packing (`packType 3` for 16-bit, `packType 4` for 32-bit) whenever `rowBytes >= 8`. |
| **PICT v2 `skipUnknownOpcode` reserved lengths** | `MacPICTDecoder.swift:994-1003` | **MISMATCH — FIX REQUIRED** | Treats 0-byte (`0x17..0x19`, `0x3D..0x3F`, `0x4D..0x4F`, `0x5D..0x5F`, `0x7D..0x7F`, `0x8D..0x8F`), 8-byte `Rect` (`0x35..0x37`, `0x45..0x47`, `0x55..0x57`), 12-byte `Arc` (`0x65..0x67`), 4-byte `SameArc` (`0x6D..0x6F`), and self-inclusive `Poly`/`Rgn` (`0x75..0x77`, `0x85..0x87`) reserved opcodes as 2-byte-length-prefixed, risking stream desync. |
| **`dcmp 3` `readIntMaxA80` (`maxValue <= 0x288`)** | `ResourceDecompression_System3.swift:411` | **MISMATCH — FIX REQUIRED (low severity / unreachable)** | Reads `bits = 4` instead of authentic Apple `dcmp 3` (`FUN_00000CA0`) `bits = 3` (`resource_dasm` typo). Unreachable under `FUN_000003F8` dispatch (`maxValue > 0x3E8`), but fix to `bits = 3` for binary fidelity. |
| **`MacStyledTextDecoder` Mac OS 8/9 Font IDs** | `MacStyledTextDecoder.swift:360-394` | **MISMATCH — FIX REQUIRED** | Maps `Charcoal` to `2001` instead of authentic Mac OS 8.1 `FOND` ID `1792`, and omits System suitcase `Chicago` `FOND 16383`. |
| **`MacSoundDecoder` Format 1 headerless fallback** | `MacSoundDecoder.swift:256-263` | **MISMATCH — FIX REQUIRED (minor)** | Allows command-table-end `SoundHeader` fallback for Format 1 as well as Format 2; restrict to `format == 2` so non-sampled Format 1 synthesizer sounds cannot false-match. |
| **`PICT` duplicate `VersionOp` (`0x0011`) in v2** | `MacPICTDecoder.swift:293-294` | **MISMATCH — FIX REQUIRED (minor)** | Skips 0 bytes in v2 instead of 2 bytes (`0x02FF`). |
| **`dcmp 0`/`1` table count comments** | `ResourceDecompression_System01.swift:18, 49` | **MISMATCH (comment only)** | Comments say `176 entries` / `43 entries`; actual tables (matching binary) have **179** and **41** entries. |
| **`icns` / 32-bit `il32`+`l8mk` / `icm#` / `cicn` / `ICON`** | `MacIconParser.swift` | **MISSING** | Mac OS 8.5–9.2.2 `icns` container (159 in `System Resources`), 32-bit RLE+alpha (`il32`/`is32`/`l8mk`/`s8mk`), mini (`icm#`/`icm4`/`icm8`), `cicn`, and `ICON` not yet supported. |
| **`ResourceFork` header, map, `0xFFFF`, Pascal names, offsets** | `ResourceFork.swift:56-154, 204-275, 366-464` | **MATCH** | Exact match to *Inside Macintosh: More Macintosh Toolbox* Ch. 1. |
| **`dcmp 0` & `dcmp 1` algorithms, varints, ext cmds `0..6`, tables** | `ResourceDecompression_System01.swift:19-390` | **MATCH** | 100% verified against `dcmp_0.bin`, `dcmp_1.bin`, and 254 real resources (0 failures). |
| **`dcmp 2` decompression loop & 256-word table** | `ResourceDecompression_System2.swift:18-148` | **MATCH** | 100% verified against `dcmp_2.bin` (0 table diffs; works once Type 9 header parsing is fixed). |
| **`dcmp 3` main loop, bit reader, `decodeInt*`, 14/15 `readIntMax*`** | `ResourceDecompression_System3.swift:17-671` (except `:411`) | **MATCH** | 100% verified against `dcmp_3.bin` (including authentic `0x66C` and `0x200C` Apple quirks) and 108 real resources (byte-exact on `clut 5` & `WDEF 1`). |
| **`MacPICTDecoder` v1/v2 framing, PackBits thresholds, `ColorTable`, `DirectBits` `packType` 1–4** | `MacPICTDecoder.swift:129-938` (except `:293`, `:771`) | **MATCH** | 155/155 real Classic Mac `PICT` resources decoded with 0 failures and 0 blank canvases. |
| **`MacSoundDecoder` `stdSH`/`extSH`/`cmpSH` layouts, 16.16/80-bit rates, MACE/IMA4/G.711** | `MacSoundDecoder.swift:214-966` (except `:256`) | **MATCH** | Exact match to `Sound.h` & 39/39 real sampled `snd ` resources. MACE 3:1 and 6:1 output equals FFmpeg's (`libavcodec/mace.c`): in 3:1, the first code of each byte is in its lowest bits. |
| **`MacStyledTextDecoder` `StScrpRec` / 20-byte `ScrpSTElement` & MacRoman byte slicing** | `MacStyledTextDecoder.swift:248-358` | **MATCH** | Exact match to `TextEdit.h` & authentic SimpleText documents. |
| **`MacIconParser` 1/4/8-bit geometry & 8-bit `clut 8` palette** | `MacIconParser.swift:160-495, 541-577` | **MATCH** | 256/256 `clut 8` entries match `quadra.rom` with 0 diffs; 385/385 OS 9 icons parsed cleanly. |
| **`AppleDouble.swift` & `MacRomanCodec.swift`** | `AppleDouble.swift`, `MacRomanCodec.swift` | **MATCH** | Exact match to AppleDouble v1/v2 & Unicode MacRoman (128/128 high bytes = 0 diffs). |
