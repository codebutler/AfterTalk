# Workstream 08 (`08-archives-media`) — Classic Mac OS Archives & Disk Images Reverse Engineering Report

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering Campaign (Priority 1)  
**Scope:** StuffIt Classic (`SIT!`/`rLau`) & StuffIt 5 (`StuffIt (c)1997-...`), MacBinary I/II/III, BinHex 4.0, Disk Copy 4.2 (`DC42`), and Disk Copy 6.3.2 (`NDIF`/`bcem`/HFS/APM)  
**Target Codebase Audited (Read-Only):** `Sources/ClassicMacArchives/` (`StuffItArchive.swift`, `StuffItDecompressor.swift`, `HFSDiskImage.swift`, `MacBinary.swift`, `BinHex4.swift`, `ClassicMacFile.swift`)  
**Vault Artifacts:**
- Extracted binaries/resources: `~/AfterTalkRE/extracted/08-archives-media/`
- Ghidra projects: `~/AfterTalkRE/ghidra_projects/08-archives-media/` (`dc42`, `dc632_codecs`, `dc632`, `dc632_hdi`, `sit55`, `sit7`)
- Disassembly / C pseudocode / markers: `~/AfterTalkRE/disassembly/08-archives-media/`

---

## 1. Analyzed Classic Mac OS Binaries & Provenance

All binaries were extracted read-only from authentic Apple and Aladdin Systems Classic Mac OS distribution media under our collection of original disks and analyzed in Ghidra 11.3.2 (`aftertalk-ghidra:11.3.2`, `--network=none`).

| Software & Version (`vers` ID 1) | Binary / Fragment / Resource | Arch / Format | Size (Bytes) | SHA-256 | Key Functions / Symbols Analyzed |
|---|---|---|---:|---|---|
| **Apple Disk Copy 4.2** (`4.2, © 1988-1991 Apple`) | `CODE` ID `1` (`CODE_1.bin`) | 68000 BE (`mac`) | 13,684 | `a22b8d1f1f5566d4bd7f76c1f494c19da4754b5a480c257d5ee198c34f31b191` | `FUN_00000566` (read disk + checksums), `FUN_00000668` (format/encoding sizes), `FUN_000008ea` (load DC42), `FUN_00000d12` (write DC42), `FUN_00001c5c` (ROR-1 checksum), `FUN_00001d82` (drive sector count table `@0x1de6`) |
| **Apple Disk Copy 4.2** | Full Resource Fork | Classic Mac Rsrc | 24,385 | `bae1366fa081f0c530b64632685fe7cfa8be88b773051eeb2f736c7a0ed04d02` | `CODE` 0–3, `vers` 1, `STR#` 128–129 |
| **Apple Disk Copy 6.3.2** (`6.3.2, © 1994-98 Apple`) | `DiskCopy.PPC` (`Disk_Copy_6.3.2.pef`, data fork) | PowerPC PEF (`Joy!peff`) | 425,740 | `0535fe8afe25d428890b1386367e19f5beace7be99e580a6758ecae622c37460` | `FUN_1003ecf4` (NDIF image check), `FUN_1003fab0` (`bcem` dumper), `FUN_10040114` (`bcm#` segmented images), `FUN_100511e0` (`bcem` writer + FS sigs), `FUN_100528d4` (format/type/creator mapping), `FUN_1005700c` (`bcem` validator) |
| **Apple Disk Copy 6.3.2** | `DRVR` ID `0` (`.HDI`, `DRVR_0_.HDI.bin`) | 68000 BE (`mac`) | 37,096 | `3b4ff23b32cc8797c20be37983653b5e8a3788c1050de040988bbce3e2aca2dc` | `FUN_00000782` (I/O state machine & chunk dispatch), `FUN_00004d74` (`bcem` v2→v12 converter), `FUN_00006cde` (`hdi1` codec loader `0x80..0x83`), `FUN_0000708c` (`bcem` block lookup) |
| **Apple Disk Copy 6.3.2** | `hdi2` ID `128` (`hdi2_128.pef`, PEF @ +32) | PowerPC PEF (`Joy!peff`) | 3,856 | `5d1610d0f9e76d7a2e54431b01b8300245705c5e7e640a5c34cce605e6793daa` | `entry`, `FUN_100001a8` (KenCode `0x80` main loop), `FUN_100000cc` (token decode), `FUN_10000598` (literal run), `FUN_10000724` (match len), `FUN_100009bc`/`FUN_10000bac` (adaptive offset) |
| **Apple Disk Copy 6.3.2** | `hdi2` ID `129` (`hdi2_129.pef`) & `hdi1` ID `129` (`hdi1_129.bin`) | PPC PEF / 68000 BE | 672 / 322 | `94862a6be95727046b2164cc3a05ec8df76549634adef3926f097ceb019cb71e` / `671edb5494ecdd0d3f3e4e68af105f21bda015d0ff33ab4b58da4a8ba63226fc` | Chunk `0x81` DART 16-bit word RLE (`0x28F0` word block limit) |
| **Apple Disk Copy 6.3.2** | `hdi2` ID `130` (`hdi2_130.pef`, PEF @ +32) | PowerPC PEF (`Joy!peff`) | 3,280 | `b350d5cef39bfbe1d11fa14f01d738983f82c6ef58ea0f67800ba64bd4c5a340` | `entry`, `FUN_100001e0`..`FUN_10000670` (Chunk `0x82` DART LZHUF, 4096B ring buffer zero-initialized) |
| **Apple Disk Copy 6.3.2** | `hdi2` ID `131` (`hdi2_131.pef`, PEF @ +32) | PowerPC PEF (`Joy!peff`) | 1,120 | `f46208ea82c69cc38568bb51dc17c1912cd0976577a8ab768f568fba9a18881e` | `entry`, `FUN_100000f4` (Chunk `0x83` Apple Data Compression / ADC) |
| **Apple Disk Copy 6.3.2** | `hdi5` ID `32` & `hdi6` ID `32` | Binary Resource Tables | 182 / 380 | — | Filesystem signature table (`'BD'`, `'H+'`, `0xD2D7`, etc.) & File Type/Creator image registry |
| **StuffIt Expander 5.5** (`5.5, © 1990-99 Aladdin Systems`) | `UnStuffEnginePPC` (`pef_0_UnStuffEnginePPC.pef`, `cfrg` 0 offset 0) | PowerPC PEF (`Joy!peff`) | 248,014 | `3f72716ecb2e8b85cfc4be87682edead6e67e640f26b8c3618095cb040265403` | `FUN_1000a970` (fork unpack + Finder metadata), `FUN_1000ce6c` (Classic 112B entry), `FUN_1000d334`/`FUN_1000dc44` (StuffIt 5 entry write/read), `FUN_1000ef30` (header sizing), `FUN_1000f8c0` (archive header), `FUN_10010e38` (CRC-16-IBM), `FUN_10012154` (method dispatch), `FUN_10012820` (RLE90), `FUN_10014f00` (LZW-14), `FUN_10015a94` (Method 5 LZHUF), `FUN_10013024`/`FUN_10013e3c`/`FUN_100140cc`/`FUN_100143a0` (Method 13), `FUN_1002b21c`..`FUN_1002edb0` (Method 15 Arsenic) |
| **StuffIt Expander 5.5** | `HQXEnginePPC` (`pef_3_HQXEnginePPC.pef`, `cfrg` 0 offset 337648) | PowerPC PEF (`Joy!peff`) | 43,468 | `a3338e6ae1bed75ffd0173710a3ff05d5758e26c08c58c3792511e255364adf7` | BinHex 4.0 alphabet & decoder (`@0x10009e64`) |
| **StuffIt Deluxe 7.0** (`7.0, © 1990-2002 Aladdin Systems`) | `StuffIt Plug-Ins/sit` (`sit.pef`) | PowerPC PEF (`Joy!peff`) | 611,810 | `dbc7eff6c3ede1760fc2a2ac6d8b737ffb70933d6846f588b6647d21b3dc30ee` | C++ RTTI (`algorithm::crc::crc<16, 32773, 1, 0, 0, 0>`, `algorithm::crc::crc<32, 79764919, 1, 0, 4294967295, 4294967295>`, `FUN_10042ae0` CRC-16-IBM table, `FUN_10000360`/`FUN_10005150` `SITD`/`SIT5` format descriptors) |
| **StuffIt Deluxe 7.0** | `StuffIt Plug-Ins/binhex` (`binhex.pef`) | PowerPC PEF (`Joy!peff`) | 141,322 | `c7f2d70442ad9da289e0582d69c8e266a6faa5c9273f85c62fe7922082a4b219` | `FUN_10007110` (CRC-16-CCITT `0x1021`), `FUN_10012130` (BinHex classifier), `FUN_10013d00` (RLE90 decode), `FUN_10013db0` (6-bit decode), `FUN_10014490`/`FUN_10014c70`/`FUN_10015460` (BinHex encode) |
| **StuffIt Deluxe 7.0** | `StuffIt Plug-Ins/macbin` (`macbin.pef`) | PowerPC PEF (`Joy!peff`) | 120,997 | `c4809c2a1f3e6a14121fd3fc4e5e5eaf62639f21dbe6fd5e6289dfce7f703289` | `FUN_10007a80` (CRC-16-CCITT `0x1021`), `FUN_1000add0`/`FUN_1000cc60` (128-byte block alignment & comment offsets), RTTI `algorithm::crc::crc<16, 4129, 0, 1, 0, 0>` |

*Cross-verification samples (read-only):* `DiskCopy65b11.sit` (StuffIt 5, Method 13 data + resource forks), `Stuffit Deluxe 7.sit` (StuffIt 5, folder nesting + Method 15 Arsenic data + resource forks + Method 0 stored forks).

---

## 2. StuffIt Engine (5.5 & 7.0), MacBinary & BinHex 4.0 Findings

### 2.1 StuffIt Classic (`SIT!`/`rLau`, 1.5–4.x)
Verified in `UnStuffEnginePPC.pef` (`FUN_1000f8c0`, `FUN_1000ce6c`, `FUN_1000ef30`):
- **22-byte Archive Header (`FUN_1000f8c0`):** `0..3` primary signature (`"SIT!"`, `"ST46"`, `"ST50"`, `"ST60"`, `"ST65"`, `"STin"`, `"STi2"`–`"STi4"`), `4..5` `UInt16 BE` top-level entry count, `6..9` `UInt32 BE` total archive length, `10..13` `"rLau"`, `14` format version (`1` or `2`). Archive comments/browser info may also live in Classic Mac resource fork (`'SitC'` ID 0, `'styl'` ID 0, `'BrwW'` ID 0).
- **112-byte (`0x70`) Entry Header (`FUN_1000ce6c`):**
  - **Bytes `0..1` (`rsrcMethod`, `dataMethod`):**
    - Low 4 bits (`& 0x0F`): compression method ID (`0..15`).
    - **Encryption bits (`FUN_1000ce6c`):** **BOTH bit 4 (`0x10`, StuffIt 1.5–4.x standard encryption) AND bit 7 (`0x80`, StuffIt 3+ extended encryption)** mark an entry encrypted (`((*p & 0x10) || (*p & 0x80) || (p[1] & 0x10) || (p[1] & 0x80))`).
    - **Bit 6 (`0x40`):** extended/second-pass flag (used when extra per-fork metadata is present).
    - **Folder markers (`*param_1`):** `0x20` (`32`) = Start Folder, `0x21` (`33`) = End Folder, **`0x30` (`48`) = Encrypted Start Folder**, **`0x31` (`49`) = Encrypted End Folder**.
  - **Bytes `2..65`:** Byte `2` is Pascal filename length (`< 0x20`, i.e., `1..31` for Classic HFS). Bytes `34..65` (`0x22..0x41`) carry StuffIt Deluxe 2+/3+ extended metadata when present:
    - `+0x22..+0x23`: CRC-16-IBM over `header[2..<34]` (`0x20` bytes).
    - `+0x24..+0x25`: Bit 15 (`0x8000`) = file locked (`HSetFLock`); low 12 bits `== 0x986` indicates valid `FXInfo` stored at `+0x26..+0x31`.
    - `+0x3E..+0x41`: `FInfo.fdLocation` (4 bytes `v, h`).
  - **Bytes `66..111`:** `fdType` (`66..69`), `fdCreator` (`70..73`), `fdFlags` (`74..75`), `crDate` (`76..79`), `mdDate` (`80..83`), `rsrcUncompLen` (`84..87`), `dataUncompLen` (`88..91`), `rsrcCompLen` (`92..95`), `dataCompLen` (`96..99`), `rsrcCRC` (`100..101`), `dataCRC` (`102..103`), encryption metadata (`104..109`), `headerCRC` (`110..111`, CRC-16-IBM over `0..<110`).
  - **Fork order:** Compressed resource fork immediately precedes compressed data fork starting at `entryOffset + 112`.

### 2.2 StuffIt 5 (`"StuffIt (c)1997-..."`)
Verified in `UnStuffEnginePPC.pef` (`FUN_1000f8c0`, `FUN_1000d334`, `FUN_1000dc44`, `FUN_1000ef30`) and cross-checked byte-for-byte on `DiskCopy65b11.sit` and `Stuffit Deluxe 7.sit`:
- **Archive Header (`FUN_1000f8c0`, minimum 100 bytes):**
  - `0..79`: 80-byte copyright banner (`"StuffIt (c)1997-"` + 4 ASCII digits + Aladdin URL/notice).
  - `80..81`: Reserved/flags (`0x1A00`).
  - `82`: Archive format version (`5`).
  - `83`: Archive header flags:
    - `0x10`: 14-byte (`0x0E`) extra header at offset `100..113` (present in standard StuffIt 5/7 archives, placing first entry at `114 = 0x72`).
    - `0x20`: Archive comment block (`2B len1 + 2B len2 + bytes`).
    - `0x40`: Extended table (`2B count + count * 20B`).
    - `0x80`: Archive-level passphrase/encryption block (`1B len + bytes`).
  - `84..87`: `totalArchiveSize` (`UInt32 BE`).
  - `88..91`: `headerSize` / root offset (`UInt32 BE`).
  - `92..93`: `rootItemCount` (`UInt16 BE`).
  - `94..97`: `firstEntryOffset` (`UInt32 BE`).
  - `98..99`: **Archive Header CRC-16-IBM** over bytes `0..<firstEntryOffset` with bytes `98..99` zeroed.
- **Entry Primary Header (`0xA5A5A5A5`, `FUN_1000d334` / `FUN_1000dc44`):**
  - `0..3`: `0xA5A5A5A5` magic.
  - `4`: **OS/Entry Version byte (`version`):** `1` = Classic Mac OS (HFS), `2` = DOS/Windows, `3` = Unix/POSIX, `4` = Win32.
  - `5`: `0x00` (must be 0).
  - `6..7`: `headerSize` (`UInt16 BE`, total size of primary header including `dataPassInfo`, filename, and optional comment).
  - `8..9`: 16-bit flags (`+9` bit 6 `0x40` = directory, bit 5 `0x20` = encrypted, bit 4 `0x10` = text/`'TEXT'` hint; `+8` bit 0 `0x01` = raw/non-UTF-8 MacRoman filename, bit 3 `0x08` = has entry comment).
  - `10..13`: `creationDate` (Mac 1904 epoch; UTC for `version == 2 || 3`, local time for `version == 1`).
  - `14..17`: `modificationDate`.
  - `18..21`: `prevOffset` (`UInt32 BE`).
  - `22..25`: `nextOffset` (`UInt32 BE`).
  - `26..29`: `parentOffset` (`UInt32 BE`).
  - `30..31`: `nameSize` (`UInt16 BE`).
  - `32..33`: **Primary Header CRC-16-IBM** over `0..<headerSize` with bytes `32..33` zeroed.
  - **Fields `34..47` for FILES (`flags & 0x40 == 0`):**
    - `34..37`: `dataUncompLen` (`UInt32 BE`)
    - `38..41`: `dataCompLen` (`UInt32 BE`)
    - `42..43`: `dataCRC` (`UInt16 BE`, CRC-16-IBM; `0` for Arsenic Method 15)
    - `44`: **`dataPassInfoLen`** (`UInt8`) — if non-zero, `dataPassInfoLen` bytes appear at offset `48` **immediately BEFORE the filename**!
    - `45`: reserved (`UInt8`)
    - `46`: `dataMethod` (`UInt8`)
    - `47`: `dataPassLen` (`UInt8`, encryption verifier/password field)
  - **Fields `34..47` for FOLDERS (`flags & 0x40 != 0`):**
    - **`34..37` (`+0x22`):** **`firstChildOffset`** (`UInt32 BE`), OR `0xFFFFFFFF` for an EndFolder sentinel!
    - **`38..41` (`+0x26`):** `uncompressedFolderSize` (`UInt32 BE`, sum of contents — NOT `firstChildOffset`!)
    - **`42..45` (`+0x2A`):** `compressedFolderSize` (`UInt32 BE`)
    - **`46..47` (`+0x2E`):** `itemCount` (`UInt16 BE`)
  - **Variable tail inside `headerSize` (`48..<headerSize`):** `[dataPassInfoLen bytes (files only)]` → `[nameSize bytes filename]` → `[optional comment: 2B len1 + 2B len2 + len1 + len2 bytes]`.
- **Entry Secondary Header (immediately at `cursor + headerSize`, `FUN_1000d334` / `FUN_1000ef30`):**
  - **Base length depends on `version` (byte `+4`) — NOT omitted unless EndFolder (`0xFFFFFFFF`):**
    - **`version == 1` (Classic Mac OS): `36` bytes (`0x24`)**:
      - `+0..+1`: `flags2` (`UInt16 BE`; bit 0 `0x01` = has resource fork)
      - `+2..+3`: **Secondary Header CRC-16-IBM** over entire secondary header (including optional resource fork descriptor) with bytes `+2..+3` zeroed
      - `+4..+19` (16B): `FInfo` (`fdType`, `fdCreator`, `fdFlags`, `fdLocation`, `fdFldr`)
      - `+20..+35` (16B): `FXInfo` (16 bytes extended Finder info)
      - **If file AND `(flags2 & 0x01) != 0` (+14 + `rsrcPassInfoLen` bytes at `+36`):**
        - `+36..+39` (`+0`): `rsrcUncompLen` (`UInt32 BE`)
        - `+40..+43` (`+4`): `rsrcCompLen` (`UInt32 BE`)
        - `+44..+45` (`+8`): `rsrcCRC` (`UInt16 BE`)
        - `+46` (`+10`): **`rsrcPassInfoLen`** (`UInt8`, number of extra bytes appended at `+50`)
        - `+47` (`+11`): reserved (`UInt8`)
        - `+48` (`+12`): `rsrcMethod` (`UInt8`)
        - `+49` (`+13`): `rsrcPassLen` (`UInt8`)
        - `+50..<(50 + rsrcPassInfoLen)`: extra encryption info bytes
    - **`version == 2` (DOS/Windows): `4` bytes (`0x04`)**
    - **`version == 3` (Unix/POSIX): `32` bytes (`0x20`)**
    - **`version == 4` (Win32): `14` bytes (`0x0E`)**

### 2.3 CRC Algorithms (Verified via StuffIt 7 RTTI & StuffIt 5.5 Code)
- **StuffIt Header & Fork CRC (`sit.pef` `@0x1008dc4a`, `FUN_10042ae0`; `UnStuffEnginePPC.pef` `FUN_10010e38`):** `algorithm::crc::crc<16, 32773, 1, 0, 0, 0>` — **CRC-16-IBM / ARC** (poly `0x8005` reflected `0xA001`, init `0x0000`, XorOut `0x0000`).
- **Arsenic (Method 15) Stream CRC (`sit.pef` `@0x1008a570`; `UnStuffEnginePPC.pef` `CRC32OutputStream`):** `algorithm::crc::crc<32, 79764919, 1, 0, 4294967295, 4294967295>` — **IEEE 802.3 CRC-32** (poly `0x04C11DB7` reflected `0xEDB88320`, init `0xFFFFFFFF`, XorOut `0xFFFFFFFF`).
- **MacBinary II/III & BinHex 4.0 CRC (`macbin.pef` `@0x100195d8`, `FUN_10007a80`; `binhex.pef` `@0x1001d980`, `FUN_10007110`):** `algorithm::crc::crc<16, 4129, 0, 1, 0, 0>` — **CRC-16-CCITT / XMODEM** (poly `0x1021`, unreflected MSB-first, init `0x0000`, XorOut `0x0000`).

### 2.4 StuffIt Compression Methods (`0, 1, 2, 3, 5, 13, 14, 15`)
Dispatched in `UnStuffEnginePPC.pef` (`FUN_10012154`, 16-entry method table masked with `& 0x0F`):
- **Method 0 (Stored):** Direct uncompressed copy.
- **Method 1 (RLE90, `FUN_10012820`):** Identical to BinHex 4.0 `0x90`-escaped RLE (`0x90 0x00` → literal `0x90`; `0x90 N` → `N - 1` additional copies of `lastByte`).
- **Method 2 (LZW 14-bit, `FUN_10014f00` / `FUN_100150e4`):** LSB-first Unix `compress` `-b 14` block mode (`clearCode = 256`, starts 9 bits, grows to 14 bits where `maxCode = 0x4000`, 8-code block alignment on bit-width increase or clear).
- **Method 3 (Static Huffman):** MSB-first pre-order binary tree (`1` + 8-bit leaf, `0` + left/right).
- **Method 5 (LZAH / LZHUF, `FUN_10015330` / `FUN_100157ec` / `FUN_10015a94`):** Haruhiko Okumura's adaptive Huffman + 4096-byte LZSS ring buffer (`0x13A` = 314 symbols, `0x273` = 627 tree nodes, frequency rebuild threshold `0x8000`, ring buffer initialized to **`0x20` ASCII spaces** at cursor `0xFC4 = 4036`).
- **Method 13 (LZSS + Huffman — `FUN_100143a0`, `FUN_1001436c`, `FUN_100140cc`, `FUN_10013e3c`, `FUN_10013024`, `FUN_100134c8`):**
  - **Leading `meta` byte (`FUN_100143a0`):**
    - **Preset index:** **High nibble `meta >> 4`** (`0` = dynamic tables; `> 0` = built-in static preset table at `0x1003D11C + preset * 0x12`).
    - **Single-table flag (only when `meta >> 4 == 0`):** **Bit 3 (`meta & 0x08`)** — when set, `secondCode` is a copy of `firstCode`; when clear, two separate 321-symbol tables are read.
    - **Offset alphabet size (when `meta >> 4 == 0`):** **Low 3 bits `(meta & 0x07) + 10`** (`10..17` symbols → up to 64 KB sliding window).
  - **Built-in 37-symbol Meta Huffman Table (`FUN_100140cc` / `FUN_1001436c`):** Loaded from static ROM table at `0x10038548` (37 entries × 8B `(codeBits, bitLen)`). It is **NOT** read from the compressed bitstream.
  - **Dynamic Code-Length Table Decoder (`FUN_10013e3c`, LSB-first):** Decodes `symbolCount` (`321` for literal/length, `(meta & 7) + 10` for offsets) code lengths using the fixed 37-symbol meta table:
    - `0..30` (`< 0x1F`): code length = **`sym + 1`** (`1..31` bits)
    - `31` (`0x1F`): unused symbol (`0xFF`, no code)
    - `32` (`0x20`): **`lastLen + 1`**
    - `33` (`0x21`): **`lastLen - 1`**
    - `34` (`0x22`): repeat `lastLen` **`1 + readBits(1)`** times (`1..2`)
    - `35` (`0x23`): repeat `lastLen` **`3 + readBits(3)`** times (`3..10`)
    - `36` (`0x24`): repeat `lastLen` **`11 + readBits(6)`** times (`11..74`)
  - **Literal/Length Alphabet (`321` symbols = `0x141`, `FUN_10013024` / `FUN_100134c8`):**
    - `0..255`: literal byte (resets active table to `firstCode`)
    - **`256..317` (`0x100..0x13D`):** match length **`sym - 253`** (`3..64`)
    - **`318` (`0x13E`):** match length **`readBits(10) + 65`** (`65..1088`)
    - **`319` (`0x13F`):** match length **`readBits(15) + 65`** (`65..32832`)
    - **`320` (`0x140`):** **End-of-stream marker**
    - After a match, switches active literal/length table to `secondCode` (`_DAT_1003d1cc + 0x4000`).
  - **Offset Alphabet (`10..17` symbols, `FUN_10013024`):**
    - `offSym == 0`: `distance = 1`
    - `offSym >= 1`: `extraBits = offSym - 1`, **`distance = ((1 << (offSym - 1)) | readBits(offSym - 1)) + 1`**
- **Method 15 (Arsenic — `FUN_1002b21c`..`FUN_1002edb0`):**
  - 26-bit MSB-first range arithmetic coder (`ONE = 1 << 25`, `HALF = 1 << 24`), `blockBits` in `9..24` (`FUN_1002b3c0`).
  - Adaptive models (`FUN_1002e690`, `FUN_1002e950`): `initialModel(2, lim=256, inc=1)`, `selectorModel(11, lim=1024, inc=8)`, 7 MTF bucket models `(2/8, 4/4, 8/4, 16/4, 32/2, 64/2, 128/1, all lim=1024)`.
  - **Critical range-coder rule (`FUN_1002b9d4`):**
    ```c
    code -= renormFactor * symLow;
    if (symHigh < totalFreq)
        range = renormFactor * (symHigh - symLow);
    else
        range -= renormFactor * symLow;   // last symbol absorbs division remainder!
    ```
    Empirically verified on `Stuffit Deluxe 7.sit` entry 2 (`StuffIt Deluxe 7 sn`): omitting the `else` branch causes immediate arithmetic desynchronization (`tidx=262904 >= n=25`), whereas applying `FUN_1002b9d4` decompresses both data fork (`87 B`, CRC-32 `0xF90449D7`) and resource fork (`332 B`, CRC-32 `0xB723E7D3`) cleanly.
  - Zero-run decoding (`FUN_1002edb0`), O(n) inverse BWT, 256-entry randomization table, RLE4 post-pass, trailing 32-bit IEEE 802.3 CRC. Open question: whether the RLE4 state starts afresh in each block, as in bzip2, or is kept, as AfterTalk does. It matters only when a run of equal bytes crosses the end of a block. None of the 26 block ends in 16 real disk images from 4 archives has one, so they decode either way.

### 2.5 Fork Unpacking, Finder Metadata, MacBinary & BinHex Quirks
- **StuffIt Unpacking (`FUN_1000a970`):** Unpacks Resource Fork first, verifies CRC-16-IBM, then Data Fork, verifies CRC-16-IBM. Restores `FInfo` + `FXInfo`, masks `fdFlags` with `0xFEFE` (clearing `fInited`/`fOnDesk`), applies `HSetFLock` if locked (`0x800000`), restores Desktop DB comments (`PBDTSetCommentSync`), and converts UTC timestamps from DOS/Unix (`version == 2 || 3`) to local time via `ReadLocation` (`FUN_10006eac`).
- **MacBinary (`macbin.pef` `FUN_10007a80`, `FUN_1000add0`, `FUN_1000cc60`):** Uses `CRC-16-CCITT` (`0x1021`, init `0`) over `0..<124`, 128-byte block alignment (`FUN_1000ddf0(..., 0x80)`) for secondary header, data fork, and resource fork, with Get Info comment at `128 + aligned(sec) + aligned(data) + aligned(rsrc)`. Matches `MacBinary.swift`.
- **BinHex 4.0 (`binhex.pef` `FUN_10007110`, `FUN_10012130`, `FUN_10013d00`, `FUN_10013db0`, `FUN_10014490`):**
  - Uses exact RFC 1741 64-character alphabet and `CRC-16-CCITT` (`0x1021`, init `0`).
  - **Whitespace tolerance (`FUN_10013db0`):** StuffIt 7 ignores **all bytes `<= 0x20`** (`0x00..0x20`) between 6-bit characters; `BinHex4.swift:127` only ignores `CR`, `LF`, `SP`, `TAB`.
  - **Line endings & RLE threshold (`FUN_10014490`):** StuffIt 7 emits Classic Mac `CR` (`0x0D`) line endings at 64 chars and RLE-encodes runs of `>= 3` bytes (`BinHex4.swift` emits `LF` `0x0A` and encodes runs `>= 4` — valid RFC 1741, minor Classic Mac aesthetic difference).
  - **Preamble-less detection (`FUN_10012130`):** Classifier also recognizes raw `:`-delimited 64-char lines even if the `(This file must be converted with BinHex` preamble was stripped.

---

## 3. Disk Copy 4.2 & Disk Copy 6.3.2 (NDIF / `bcem` / HFS / APM) Findings

### 3.1 Disk Copy 4.2 (`CODE_1.bin` — 68000)
Verified directly in `Disk Copy 4.2` `CODE` ID `1`:
- **84-byte (`0x54`) Header (`A5 - 0x78` through `A5 - 0x25`, read at `FUN_000008ea`, written at `FUN_00000d12`):**
  - `+0x00..+0x3F` (64B): Pascal disk name (`len` `1..63` capped at `0x3F` in `FUN_00000668`).
  - `+0x40..+0x43` (4B, `A5-0x38`): `dataSize` (`UInt32 BE`).
  - `+0x44..+0x47` (4B, `A5-0x34`): `tagSize` (`UInt32 BE`).
  - `+0x48..+0x4B` (4B, `A5-0x30`): `dataChecksum` (`UInt32 BE`).
  - `+0x4C..+0x4F` (4B, `A5-0x2C`): `tagChecksum` (`UInt32 BE`).
  - `+0x50` (1B, `A5-0x28`): **`diskEncoding`** (`0..3`, strictly checked `0 <= val <= 3` in `FUN_000008ea`; sector count table at `CODE_1 @ 0x1de6` = `(800, 1600, 1440, 2880)`):
    - `0x00`: 400K GCR (`dataSize = 0x64000` = 409,600 B, `tagSize = 0x2580` = 9,600 B = 800 × 12)
    - `0x01`: 800K GCR (`dataSize = 0xC8000` = 819,200 B, `tagSize = 0x4B00` = 19,200 B = 1600 × 12)
    - `0x02`: 720K MFM (`dataSize = 0xB4000` = 737,280 B, `tagSize = 0`)
    - `0x03`: 1440K MFM (`dataSize = 0x168000` = 1,474,560 B, `tagSize = 0`)
  - `+0x51` (1B, `A5-0x27`): **`formatByte`** (`0x02` = Mac 400K, `0x12` = Lisa 400K, `0x22` = Mac 800K/MFM, `0x24` `'$'` = Apple IIgs 800K ProDOS detected in `FUN_00000668` / `FUN_00001e32`).
  - `+0x52..+0x53` (2B, `A5-0x26..0x25`): `private` magic word `0x0100` — historically, `A5 - 0x26` is Disk Copy 4.2's own `imageLoaded` boolean (`1`) and `A5 - 0x25` is `0`, written verbatim when `FUN_00000d12` dumps `0x54` bytes from `A5 - 0x78`!
  - File Type / Creator written by `FUN_00000d12`: `'dImg'` (`0x64496D67`) / `'dCpy'` (`0x64437079`).
- **Exact Checksum Algorithm (`FUN_00001c5c`, 68k assembly):**
  ```asm
  moveq #0,D1          ; sum = 0
  moveq #0,D2          ; zero-extend 16-bit words
  loop:
  move.w (A0)+,D2      ; D2 = next big-endian UInt16
  add.l  D2,D1         ; sum = (sum + D2) mod 2^32
  ror.l  #1,D1         ; sum = (sum >> 1) | (sum << 31)
  subq.l #2,D0         ; count -= 2
  bne.b  loop
  ```
- **CRITICAL TAG CHECKSUM QUIRK (`FUN_00000566` & `FUN_000008ea`):**
  - `dataChecksum` (`+0x48`) is computed over `(dataPtr, dataSize)`.
  - **`tagChecksum` (`+0x4C`) is computed over `(tagPtr + 12, tagSize - 12)`** — skipping the first 12 bytes (sector 0's tag)!

### 3.2 Disk Copy 6.3.2 — NDIF (`bcem`), Codecs (`hdi2` 128–131), and HFS/APM
Verified in `DRVR_0_.HDI.bin` (`FUN_00000782`, `FUN_00004d74`, `FUN_00006cde`, `FUN_0000708c`), `Disk_Copy_6.3.2.pef` (`FUN_1003ecf4`, `FUN_1003fab0`, `FUN_10040114`, `FUN_100511e0`, `FUN_100528d4`, `FUN_1005700c`), `hdi2_128..131.pef`, `hdi5_32.bin`, and `hdi6_32.bin`:
- **NDIF `'bcem'` Resource (ID `128`, or multiple `'bcem'` in multi-partition images; segmented images also have `'bcm#'` ID `128` + `'dseg'` segments):**
  - **Accepted versions (`FUN_00004d74`, `FUN_1005700c`):**
    - **`v2` (`0x0002`):** 88-byte (`0x58`) header, `numChunks` at `+0x54`, **8-byte** chunk entries at `+0x58` `(startBlock24<<8|type, dataOffset)` where `chunkLen = next.dataOffset - cur.dataOffset`. Upgraded in-place to v12 by `.HDI`.
    - **`v10` (`0x000A`), `v11` (`0x000B`), `v12` (`0x000C`):** 128-byte (`0x80`) header:
      - `+0x00` (2B): `version` (`10`, `11`, or `12`)
      - `+0x02` (2B): `backingStore` / flags
      - `+0x04..+0x43` (64B): Pascal volume name
      - `+0x44` (4B): `totalBlocks` (512-byte sectors, max `0x3FFFFF`)
      - `+0x48` (4B): `chunkSize` (max sectors per compressed chunk)
      - `+0x4C` (4B): **`dataForkOffset`** (base byte offset added to every chunk's `dataOffset` — verified in `DRVR_0_.HDI.bin` `FUN_00000782` & `Disk_Copy_6.3.2.pef` `FUN_1005700c`!)
      - `+0x50` (4B): `dataChecksum` (or `0` for read-write `'dimg'`)
      - `+0x54` (4B): segmented flag (v12: non-zero → `'bcm#'` ID `128`, up to `128` segments with 16-byte UUID)
      - `+0x58..+0x7B` (36B): extended / 7 × 4B reserved dwords (`+0x60..+0x7B`)
      - `+0x7C` (4B): `numChunks` (must be `>= 2` including `0xFF` terminator)
      - `+0x80..`: **12-byte** chunk entries: `[0..3] = (startBlock24 << 8) | chunkType`, `[4..7] = dataOffset` (relative to `bcem + 0x4C`), `[8..11] = dataLength`. Block count = `(nextEntry[0] >> 8) - startBlock24`.
- **NDIF Chunk Types (`DRVR_0_.HDI.bin` `FUN_00000782` / `FUN_00006cde`, `Disk_Copy_6.3.2.pef` `FUN_1005700c`, `hdi2_128..131.pef`):**
  - `0x00`: **Zero-fill** (`dataLength == 0`)
  - `0x02`: **Uncompressed raw** (`dataLength == blockCount * 512`)
  - `0x80`: **KenCode (`hdi2_128.pef`):** MSB-first LZSS with `0x2800` (10,240B) default window, unary 0..10 match-length prefix code (`FUN_10000724`), variable-length literal-run code (`FUN_10000598`, max 63; non-63 literal run forces next token to be a match with length +3 instead of +2), and position-adaptive back-reference offset (`FUN_10000bac` / `FUN_100009bc`).
  - `0x81`: **DART 16-bit Word RLE (`hdi1_129.bin` / `hdi2_129.pef`):** Signed 16-bit BE control word (`< 0`: repeat next 16-bit word `-count` times; `> 0`: copy `count` literal 16-bit words; max `0x28F0` words = 20,960 B).
  - `0x82`: **DART LZHUF (`hdi2_130.pef`):** Haruhiko Okumura's LZHUF (`0x13A` = 314 symbols, `0x273` = 627 nodes, `0x8000` rescale), 4096-byte ring buffer initialized to **`0x00`** (unlike StuffIt Method 5's `0x20`!).
  - `0x83`: **Apple Data Compression / ADC (`hdi2_131.pef` `FUN_100000f4`, requires `bcem` version `>= 11`):**
    - `ctrl & 0x80`: literal run `(ctrl & 0x7F) + 1` (1..128 bytes)
    - `ctrl & 0x40 == 0`: 2-byte match, len `(ctrl >> 2) + 3` (3..18), offset `(u16_be & 0x3FF) + 1` (1..1024)
    - `ctrl & 0x40 != 0`: 3-byte match, len `(ctrl & 0x3F) + 4` (4..67), offset `u16_be + 1` (1..65536)
  - `0xFF`: **End-of-table terminator** (`startBlock24 == totalBlocks`, `dataLength == 0`).
- **Disk Copy 6.3.2 Image File Types & Filesystem Signatures (`hdi5_32.bin`, `hdi6_32.bin`, `FUN_100511e0`, `FUN_100528d4`):**
  - Filesystem signatures (`hdi5_32.bin` & `FUN_100511e0`): `'BD'` (`0x4244`) = Mac OS HFS, `'H+'` (`0x482B`) = Mac OS HFS+, `0xD2D7` = Mac OS MFS.
  - Authentic File Types (`hdi6_32.bin`): **`'dimg'`** (NDIF Read/Write, lowercase `i`!), **`'rohd'`** (NDIF Read-Only/Compressed, creator `'ddsk'`), **`'hdro'`** (legacy NDIF Read-Only), **`'hdc '`** (legacy NDIF Compressed), **`'hdcm'`** (Disk Copy 6.x SMI/compressed), **`'dImg'`** (Disk Copy 4.2, creator `'dCpy'`), **`'hdrv'`** / **`'DDim'`** (raw images), **`'DMdf'`/`'DMd1'`..`'DMd7'`** (DART), **`'APPL'`/`'oneb'`** & **`'APPL'`/`'sImg'`** (Self-Mounting Images `.smi`).

---

## 4. Diff Table vs Current AfterTalk `Sources/ClassicMacArchives/`

| # | Component / Wire Feature | AfterTalk File & Line(s) | Status | Binary Ground Truth vs AfterTalk Implementation |
|---|---|---|---|---|
| 1 | **StuffIt 5 secondary header size (`version == 1` vs `3`)** | `StuffItArchive.swift:591` | **MISMATCH — FIX REQUIRED** | `StuffItArchive.swift` uses `(version == 1) ? 32 : 36`. `UnStuffEnginePPC.pef` (`FUN_1000d334`, `FUN_1000ef30`) & real `.sit` files prove **`version == 1` (Mac) is `36` bytes (`0x24`)**, **`version == 3` (Unix) is `32` (`0x20`)**, `version == 2` (DOS) is `4`, `version == 4` is `14`. Off-by-4 breaks EVERY real StuffIt 5 Mac file! |
| 2 | **StuffIt 5 folder `firstChildOffset` field offset** | `StuffItArchive.swift:625` | **MISMATCH — FIX REQUIRED** | `StuffItArchive.swift` reads `firstChildOffset` at `cursor + 38`. `FUN_1000d334` & `Stuffit Deluxe 7.sit` prove **`firstChildOffset` is at `cursor + 34` (`+0x22`)**, while `+38` is `uncompressedFolderSize`. Currently skips ALL StuffIt 5 subdirectories! |
| 3 | **StuffIt 5 `rsrcPassInfoLen` & `dataPassInfoLen` offsets** | `StuffItArchive.swift:571, 603-604` | **MISMATCH — FIX REQUIRED** | `StuffItArchive.swift:603` adds `data.byte(at: secPos + 13)` (`rsrcPassLen`) to `secPos`; `FUN_1000d334` appends **`secPos + 10`** (`rsrcPassInfoLen`) bytes! Also in primary header, files with non-zero **`cursor + 44` (`dataPassInfoLen`)** place those bytes at `cursor + 48` BEFORE the filename (not skipped at L571). |
| 4 | **StuffIt 5 archive & secondary header CRC-16-IBM** | `StuffItArchive.swift:505, 588` | **MISSING** | `FUN_1000f8c0` verifies archive header CRC at offset `98..99` (over `0..<firstEntryOffset`, bytes `98..99` zeroed) and `FUN_1000d334` writes secondary header CRC at `sec + 2..3`. Neither is verified in `StuffItArchive.swift`. |
| 5 | **StuffIt 5 primary header CRC & entry magic** | `StuffItArchive.swift:542-558` | **MATCH** | `0xA5A5A5A5` magic, `headerSize` at `+6`, CRC-16-IBM at `+32..+33` zeroed over `0..<headerSize`, `flags` `0x40`/`0x20` at `+9`, EndFolder `0xFFFFFFFF` at `+34`. |
| 6 | **StuffIt Classic encrypted bit (`0x10`) & encrypted folders (`48`/`49`)** | `StuffItArchive.swift:369-374, 408` | **MISMATCH — FIX REQUIRED** | `StuffItArchive.swift` only checks bit 7 (`0x80`) for encryption and `32`/`33` for folders. `FUN_1000ce6c` checks **both bit 4 (`0x10`) AND bit 7 (`0x80`)** for encryption, and **`48` (`0x30`) / `49` (`0x31`)** for encrypted start/end folders! |
| 7 | **StuffIt Classic 22B header, 112B entry layout, CRC-16-IBM, fork order** | `StuffItArchive.swift:331-453` | **MATCH** | Matches `FUN_1000f8c0` & `FUN_1000ce6c` (signatures `SIT!`/`rLau`, `0..110` header CRC, resource fork before data fork, Type/Creator/flags/dates/lengths). *(Optional `MISSING`: extended `FXInfo` at `+0x26..+0x31` when `(+0x24 & 0xFFF) == 0x986`, lock bit `+0x24 & 0x8000`.)* `fdLocation` at `+0x3E` is read when the CRC at `+0x22` matches. |
| 8 | **Method 13 `meta` byte decoding** | `StuffItDecompressor.swift:436-455` | **MISMATCH — FIX REQUIRED** | `StuffItDecompressor.swift` reads `tableMode = meta & 0x0F`, `useSingleTable = (meta & 0x80) != 0`, and hardcoded 51 offset symbols. `FUN_100143a0` proves **`tableMode = meta >> 4`**, **`useSingleTable = (meta & 0x08) != 0`**, and **`offsetSymbolCount = (meta & 0x07) + 10`** (`10..17`). |
| 9 | **Method 13 37-symbol meta Huffman table** | `StuffItDecompressor.swift:511-521` | **MISMATCH — FIX REQUIRED** | `readMethod13MetaCode` reads 37 × 4 bits from the bitstream. `FUN_100140cc`/`FUN_1001436c` prove the 37-symbol meta table is a **fixed built-in table** (`0x10038548`), NOT transmitted in the stream! |
| 10 | **Method 13 dynamic code-length RLE (`0..36`)** | `StuffItDecompressor.swift:527-557` | **MISMATCH — FIX REQUIRED** | `StuffItDecompressor.swift` uses DEFLATE-like `0..16`, `31`=0-run, `32`=0-run, `33`=repeat. `FUN_10013e3c` proves **`0..30` → `sym+1`**, **`31` → unused**, **`32` → `last+1`**, **`33` → `last-1`**, **`34` → repeat `1+1b`**, **`35` → repeat `3+3b`**, **`36` → repeat `11+6b`**. |
| 11 | **Method 13 literal/length & EOF alphabet** | `StuffItDecompressor.swift:445-478` | **MISMATCH — FIX REQUIRED** | `StuffItDecompressor.swift` uses 326 symbols (`256`=EOF, `257..317`=len `sym-254`, `318..325` 8-entry table). `FUN_10013024` proves **321 symbols (`0x141`)**: `0..255` literals, **`256..317` = len `sym-253` (`3..64`)**, **`318` = `10b+65`**, **`319` = `15b+65`**, **`320` (`0x140`) = EOF**. |
| 12 | **Method 13 offset decoding & static presets** | `StuffItDecompressor.swift:481-490, 560-575` | **MISMATCH — FIX REQUIRED** | `StuffItDecompressor.swift` uses 51-symbol DEFLATE extra-bit offsets & synthetic preset tables. `FUN_10013024` proves **`0 → 1`; `s >= 1 → ((1 << (s-1)) | readBits(s-1)) + 1`**, and `FUN_100143a0` loads Aladdin's static preset tables (`0x1003D11C + preset*0x12`). |
| 13 | **Method 15 (Arsenic) range coder last-symbol remainder** | `StuffItDecompressor.swift:667-669` | **MISMATCH — FIX REQUIRED** | `StuffItDecompressor.swift` always sets `range = renormFactor * symFreq`. `FUN_1002b9d4` proves when **`cumulative + symFreq == totalFrequency`**, **`range -= renormFactor * cumulative`**! Empirically verified: breaks real StuffIt 5 Arsenic forks without this fix, passes 100% with it. |
| 14 | **Method 15 (Arsenic) models, `As` header, zero-RLE, BWT, rand table, RLE4, CRC-32** | `StuffItDecompressor.swift:577-999` | **MATCH** | All model parameters (`FUN_1002e690`/`FUN_1002e950`), `blockBits 9..24` (`FUN_1002b3c0`), bijective base-2 zero-RLE (`FUN_1002edb0`), LF-mapping BWT, RLE4, and IEEE 802.3 CRC-32 match `UnStuffEnginePPC.pef`. |
| 15 | **Methods 0, 1 (RLE90), 2 (LZW-14), 3 (Static Huffman)** | `StuffItDecompressor.swift:127-357` | **MATCH** | Verified against `FUN_10012820` (RLE90) and `FUN_10014f00` (14-bit LSB LZW with clear code `256` and 8-code block alignment). |
| 16 | **Method 5 (LZAH / LZHUF)** | `StuffItDecompressor.swift:114` | **MISSING** | Explicitly rejected (`unsupportedCompressionMethod`). `FUN_10015a94` documents full Okumura LZHUF with `0x20`-initialized 4096B ring buffer if legacy StuffIt 2.x support is desired. |
| 17 | **CRC-16-CCITT, CRC-16-IBM, CRC-32 IEEE 802.3** | `ClassicMacFile.swift:379-468` | **MATCH** | 100% confirmed by StuffIt 7 RTTI (`crc<16,4129,0,1,0,0>`, `crc<16,32773,1,0,0,0>`, `crc<32,79764919,1,0,4294967295,4294967295>`). |
| 18 | **MacBinary I/II/III header, CRC-16-CCITT, 128B alignment, comments** | `MacBinary.swift:82-442` | **MATCH** | Confirmed against `macbin.pef` (`FUN_10007a80`, `FUN_1000add0`, `FUN_1000cc60`). |
| 19 | **BinHex 4.0 alphabet, RLE90, Layer-1 framing, CRC-16-CCITT** | `BinHex4.swift:41-417` | **MATCH** *(minor tolerance note)* | Core protocol matches `binhex.pef` (`FUN_10007110`, `FUN_10013d00`, `FUN_10014490`). Minor note: `binhex.pef` (`FUN_10013db0`) ignores all bytes `<= 0x20` between 6-bit chars (vs `BinHex4.swift:127` `0x0D/0x0A/0x20/0x09`) and emits CR `0x0D` line breaks. |
| 20 | **Disk Copy 4.2 84B header & ROR-1 data checksum** | `HFSDiskImage.swift:357-382`, `ClassicMacFile.swift:481-491` | **MATCH** | `FUN_00001c5c` (`ADD.L` + `ROR.L #1` over big-endian 16-bit words), `+0` Pascal name, `+64` `dataSize`, `+72` `dataChecksum`, `+82` `0x0100` match 100%. |
| 21 | **Disk Copy 4.2 tag checksum (`tagPtr + 12, tagSize - 12`) & encoding/format validation** | `HFSDiskImage.swift:357-382` | **MISSING** | `HFSDiskImage.swift` ignores `tagSize` (`+68`), `tagChecksum` (`+76`, which MUST skip the first 12 tag bytes per `FUN_00000566`/`FUN_000008ea`), `diskEncoding` (`+80`: `0..3`), and `formatByte` (`+81`: `0x02`/`0x12`/`0x22`/`0x24`). |
| 22 | **Disk Copy 6.x NDIF (`bcem` v2/v10/v11/v12 + chunks `0x00`/`0x02`/`0x80`–`0x83`/`0xFF`)** | `HFSDiskImage.swift:18-32, 348-411` | **MISSING** | `HFSDiskImage.swift` supports Raw HFS, DC42, and uncompressed APM only — no NDIF `bcem` resource parser (`0x4C` base offset, v2 8B vs v10–12 12B chunks) or KenCode (`0x80`) / DART RLE (`0x81`) / DART LZHUF (`0x82`) / ADC (`0x83`) decompression. Note: `unwrapVolumeData` also drops the resource fork when unwrapping MacBinary (`.img.bin`/`.smi.bin`) at L393, which would be required for NDIF `bcem` images. |
| 23 | **Disk Copy 6.x File Type registry (`'dimg'`, `'hdro'`, `'hdc '`, `'hdcm'`, `'hdrv'`, `'DDim'`)** | `ClassicMacFile.swift:127` | **MISMATCH — FIX REQUIRED** | `ClassicMacFile.swift:127` lists `case "dImg", "ROhd", "rohd", "UDIF", "ndif"`. `Disk_Copy_6.3.2.pef` (`hdi6_32.bin`, `FUN_1003ecf4`, `FUN_100528d4`) shows authentic Disk Copy 6 types are **`"dimg"`** (NDIF R/W, lowercase `i`), **`"rohd"`**, **`"hdro"`** (NOT `"ROhd"`), **`"hdc "`**, **`"hdcm"`**, **`"hdrv"`**, **`"DDim"`**, and `"dImg"` (DC42). |
| 24 | **Classic HFS MDB (`'BD'`), APM (`'ER'`/`'PM'`), B-Trees** | `HFSDiskImage.swift:196-782` | **MATCH** | Confirmed `'BD'` (`0x4244`), `'H+'` (`0x482B`), MFS (`0xD2D7`) against `hdi5_32.bin` and `FUN_100511e0`, and APM `'ER'`/`'PM'`/`"Apple_HFS"` layout. |

---

## 5. Priority Fix Recommendations (For Subsequent Implementation PR)

1. **P0 — Fix StuffIt 5 parser (`StuffItArchive.swift`):**
   - Swap `baseSecSize`: `version == 1 → 36`, `version == 3 → 32`, `version == 2 → 4`, `version == 4 → 14`.
   - Fix directory `firstChildOffset` from `cursor + 38` to `cursor + 34`.
   - Advance past `dataPassInfoLen` (`cursor + 44`) before reading filename at `cursor + 48`, and use `secPos + 10` (`rsrcPassInfoLen`) instead of `secPos + 13` for resource fork extra bytes.
   - Verify StuffIt 5 archive header CRC (`98..99`) and secondary header CRC (`sec + 2..3`).
2. **P0 — Fix Method 15 Arsenic range coder (`StuffItDecompressor.swift:669`):**
   - Add the `FUN_1002b9d4` last-symbol remainder rule: `if cumulative + symFreq == total { range &-= renormFactor &* cumulative } else { range = renormFactor &* symFreq }`.
3. **P0 — Rewrite Method 13 (`StuffItDecompressor.swift:424-575`) to match `UnStuffEnginePPC.pef`:**
   - Parse `meta >> 4` (preset), `meta & 0x08` (single table), `(meta & 0x07) + 10` (offset count); use the fixed 37-symbol meta table (`0x10038548`); fix dynamic RLE symbols `0..36`, 321-symbol literal/length/EOF (`320`) alphabet, offset `((1 << (s-1)) | extra) + 1`, and Aladdin static preset tables.
4. **P1 — Fix StuffIt Classic encryption & folder flags (`StuffItArchive.swift:369-374, 408`):**
   - Treat both bit 4 (`0x10`) and bit 7 (`0x80`) as encrypted, and handle encrypted folders `48` (`0x30`) and `49` (`0x31`).
5. **P1 — Fix Disk Copy File Type registry (`ClassicMacFile.swift:127`) & add DC42 tag checksum (`tagPtr + 12, tagSize - 12`) + NDIF `bcem` (`0x00`/`0x02`/`0x80`/`0x81`/`0x82`/`0x83`/`0xFF`) support (`HFSDiskImage.swift`).**
