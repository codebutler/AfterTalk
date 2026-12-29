# Workstream 04 (`04-ppc-eppc`): Classic Mac OS PPC Toolbox (ADSP), Apple Event Serialization, and Mac OS 9.2.2 `eppc://` (TCP 3031) — Reverse Engineering Analysis

**Workstream:** `04-ppc-eppc` (Priority 1: m68k System 7.6.1 & Mac OS 8.1; Priority 2: PPC Mac OS 9.2.2 `eppc://` TCP 3031)  
**Target AfterTalk Module:** `Sources/PPCToolbox/` (`PPCWire.swift`, `PPCClient.swift`, `PPCResponder.swift`, `AEDesc.swift`, `AEDescCodec.swift`, `AETEDecoder.swift`)  
**Tools Used:** Ghidra 11.3.2 (sandboxed Docker `aftertalk-ghidra:11.3.2`), radare2 (`r2`), `mac_unpack.py`, `hfsutils` (`hmount`/`hls`/`hcopy`)

---

## Executive Summary

Decompiling the authentic System 7.6.1, Mac OS 8.1, and Mac OS 9.2.2 PPC Toolbox (`lpch 31` and `nlib -20987`), High-Level Event Manager (`scod -16463`), Apple Event Manager (`PACK 8`), and CarbonLib (`AEFlattenDesc`/`AEUnflattenDesc`) binaries revealed **14 critical wire-protocol mismatches** between AfterTalk's current `Sources/PPCToolbox/` implementation and genuine Classic Mac OS machines.

Most notably:
1. **Classic `PPCWrite` / `PPCRead` has NO `'PBLK'` 24-byte header and NO `'PEND'` message.** Real Classic Mac OS PPC Toolbox (System 7.6.1, 8.1, and 9.2.2 — over **both** ADSP and TCP 3031!) uses a **12-byte header** (`blockCreator:4B`, `blockType:4B`, `userData:4B`) prepended only to the first write of a logical message, with ADSP EOM / COBS `0x00` delimiting the message end (`!more`). `PPCEnd` simply closes the ADSP/TCP connection.
2. **Classic Apple Events over PPC are NOT `'dle2'` + 136-byte OS X `AEEventRecord`.** Over both ADSP and Mac OS 9.2.2 TCP 3031, `PostHighLevelEvent` sends `blockCreator = eventClass`, `blockType = eventID`, `userData = 0`, and payload = **36-byte `HighLevelEventMsg`** immediately followed by the **Classic wire `'aevt'` body** (`'aevt'`, `0x00010001`, optional attributes, `';;;;'`, parameters — or 0 bytes for empty events).
3. **`IPCListPorts` (`'LPRT'`) returns TWO EOM-delimited messages**, not one: first the concatenated 74-byte `PortInfoRec[]` entries, then a **6-byte `'LRSP'` + `UInt16 BE actualCount`** trailer frame.
4. **Mac OS 9.2.2 `eppc://` (TCP 3031) HMAC-SHA1 has an authentic Apple truncation bug (`0x10` = 16 bytes instead of `0x14` = 20 bytes)** when feeding the inner SHA-1 digest into the outer SHA-1 (`nlib -20987` `FUN_1000c41c @ 0x1000c4a0`: `li r5, 0x10`). This affects **both** `PBKDF2-HMAC-SHA1` key derivation **and** the post-`'SAPT'` chained MAC!
5. **Every Mac OS 9.2.2 COBS-ZPE frame ALWAYS carries a 20-byte trailer** (20 zero bytes before `'SAPT'`, chained 20-byte MAC after `'SAPT'`), and **COBS-ZPE suppresses one trailing zero before the `0x00` delimiter for ALL zero-emitting codes** (`0x01..0xCF`, `0xD3..0xDF`, AND `0xE0..0xFE`).
6. **Mac OS 9.2.2's 12-byte `'PPCT'` handshake is symmetric** (`'PPCT'` + `BE32(minVersion=0)` + `BE32(maxVersion=0)` from **both** client and server); responding with `firstValue = 1, secondValue = 0` is rejected by Mac OS 9.2.2 (`1 <= 0` fails).
7. **Auth errors return `'SREJ'` (codes 1..7), NOT `'UREJ'`.** `'UREJ'` is strictly the application-level `PPCReject(rejectInfo)` callback (`userRejectErr = -912`).

---

## 1. Exact Binaries Analyzed

All binaries were extracted read-only from original media into `~/AfterTalkRE/extracted/04-ppc-eppc/` and analyzed in `~/AfterTalkRE/ghidra_projects/04-ppc-eppc/` and `~/AfterTalkRE/disassembly/04-ppc-eppc/`.

| OS Version | Source Media | Filename / Resource / Fragment | Arch | Size (B) | SHA-256 | Key Functions / Offsets Analyzed |
|---|---|---|---|---:|---|---|
| **System 7.6.1** | `HD10_512_761.hda` | `System` (MacBinary) | m68k+PPC | 5,734,400 | `bdcbf340f10b8369efddc7c67b493aa6b0a8687c6780b4d61744e1acd04e7559` | Container for `lpch 31`, `PACK 8`, `scod -16463`, `ppci -16409`, `STR# -16409` |
| **System 7.6.1** | `HD10_512_761.hda` | `System` -> `lpch` ID `31` | m68k | 254,840 | `28ce0eaf13dc39fae3256611fa885ad5af6154ea9ca7d1a159cf1fbdd9021a6c` | PPC Toolbox code at `0x22000..0x28B18` (`SAPT` `0x25210`, `UREJ` `0x2523c`, `SREQ` `0x2565c`, `LPRT` `0x256e4`, `ACNT` `0x2584c`, `ARSP` `0x258d0`, DES PC-1 `0x27cae`, DES key sched `0x27d3c`) |
| **System 7.6.1** | `HD10_512_761.hda` | `lpch` ID `31` slice (`0x22000..0x28B18`) | m68k | 27,416 | `e795ea201a265ce8d66e2ea6a39b8c880c6c3b4222db4a172fc2a3504b696ebb` | `FUN_000031fe` (`SAPT`), `FUN_0000322a` (`UREJ`), `FUN_00003580` (`SREQ`/`LPRT`), `FUN_000037c6` (`ACNT`/`SAPT`/`SREJ`/`UREJ`), `FUN_00003ab2` (`LRSP`), `FUN_00003fc2` (auth), `FUN_00004144` (`ARSP`), `FUN_0000454a` (`LRSP` tx), `FUN_00004700` (`PPCWrite`), `FUN_0000495a`/`000049d8` (`PPCRead`), `0x5d3c` (DES key sched) |
| **System 7.6.1** | `HD10_512_761.hda` | `System` -> `PACK` ID `8` (`AevtMgr`) | m68k | 23,632 | `064f76bb4fa6d17f8343d49cacb0501dd018b9e2e46f6d2f2883b70458f23ca0` | `FUN_00002d84` (`aevt` parser), `FUN_00002ea2`/`2f58` (`AECreateAppleEvent`), `FUN_00002ff4` (`list`/`reco` 16B header), `FUN_00004bf6` (`targ`->`ssid` reply), `FUN_00004f3c` (`HighLevelEventMsg` wire `aevt` validator) |
| **System 7.6.1** | `HD10_512_761.hda` | `System` -> `scod` ID `-16463` (Process Mgr / EPPC) | m68k | 62,862 | `fd4d4691aa454fdeb3ee26decc3211a54802c9f83eca91bf611c021288a3d937` | `0x7090` (`PostHighLevelEvent` -> `PPCWrite`), `0x8332`/`0x7ffc`/`0x6880` (`PPCRead` 36B `HighLevelEventMsg` + `msgLength`), `FUN_000058be`/`5dd8` (wire `aevt` construction), `FUN_00005d0e` (`rest`/`shut` -> `FNDR`) |
| **System 7.6.1** | `HD10_512_761.hda` | `File Sharing Extension` (`cryp` ID `1`) | m68k | 194,304 (1,606) | `b6fc63eb946d2a756ba6b7872fe01deec7fe421685412dcf04af1fb30eae9758` | `cryp 1` (`47ad1e2d...`): identical FIPS-46 DES PC-1 at `0x53a` |
| **System 7.6.1** | `HD10_512_761.hda` | `Finder Scripting Extension` (`aete` ID `0`) | rsrc | 203,264 (22,688) | `6ddc5336ab33f0ae81fe237cff89f556bbb3e8e524f67017efc1344dce6d85b8` | Verified `'aete'` binary layout (22,688/22,688 B) and Finder Suite `'fndr'`/`'snoz'` |
| **Mac OS 8.1** | `MAC_OS_8-1_RETAIL.ISO` | `System` -> `lpch` ID `31` (slice `0x22000..0x28C18`) | m68k | 255,094 (27,672) | `ac598b392caaa0171a6aa31beca98a6565c938529e306bd8fe5aaf262abbf29f` (`75541dec...`) | Protocol state machine (`0x252fc..0x26dfc`, 6,912 B) has **0 byte diffs** vs System 7.6.1 `lpch 31` (`0x251fe..0x26cfe`)! |
| **Mac OS 8.1** | `MAC_OS_8-1_RETAIL.ISO` | `System` -> `PACK` ID `8` | m68k | 23,632 | `064f76bb4fa6d17f8343d49cacb0501dd018b9e2e46f6d2f2883b70458f23ca0` | Byte-for-byte identical to System 7.6.1 `PACK 8` |
| **Mac OS 9.2.2** | `macos-922-uni.zip` | `System` (MacBinary) | PPC+68k | 14,217,984 | `425ed67229d37e67a644f7ad966b6cb3519c0100a0e7f9b45b9bc5036d081aa6` | Container for `nlib -20987 PPCToolbox`, `ntrb -20987`, `PACK 8 AevtMgr` |
| **Mac OS 9.2.2** | `macos-922-uni.zip` | `System` -> `nlib` ID `-20987` (`PPCToolbox`, PEF `Joy!peff`) | PowerPC | 70,572 | `fcd1255f04adf95febb60030c6cf05e24d9b5f0a633b6df1e73f6228b6f633f8` | Complete native PPC Toolbox (ADSP + TCP 3031): `FUN_1000050c..0990` (DES), `FUN_10001384`/`14d0` (auth), `FUN_100022c8`/`236c`/`e378`/`e4a0` (PBKDF2), `FUN_100029fc`/`2c9c`/`2df0`/`30d4`/`3204` (COBS+HMAC transport), `FUN_10006b54`/`6c20`/`6e7c`/`70ac` (`'PPCT'` TCP 3031), `FUN_10007670..9588` (protocol state machine), `FUN_1000bf9c`/`c10c` (COBS-ZPE), `FUN_1000c2a8..c41c` (HMAC-SHA1), `FUN_1000e0bc..e208` (SHA-1) |
| **Mac OS 9.2.2** | `macos-922-uni.zip` | `System` -> `PACK` ID `8` (`AevtMgr`) | m68k | 32,286 | `cc137f4f52adb2b1ce3366c6de686834c471b011592eb026f37fe10b7785e5b9` | `FUN_00002bd6` (`list`/`reco` 16B header), `FUN_0000589c` area (`HighLevelEventMsg` wire `'aevt'`), `0x7112` (`"ZSYSeppc"`) |
| **Mac OS 9.2.2** | `macos-922-uni.zip` | `CarbonLib` -> PEF fragment 16 (`CarbonLib`) | PowerPC | 1,089,052 | `df0c11d88f94c7f9c918e48cbd580b8f7d47bafc360b2a70035e4a5bdebc68f2` | `AESizeOfFlattenedDesc` (`0x1007a3c8`), `AEFlattenDesc` (`0x1007a3f4`), `FUN_1007a52c` (`'dle1'`), `AEUnflattenDesc` (`0x1007a63c`) |
| **Mac OS 9.2.2** | `macos-922-uni.zip` | `AppleScript` (`aeut` ID `0`) | rsrc | 803,840 (31,646) | `5fbe3f1ce2b999048676a0da34d6e421ee1f2d9ffc63c4ab1e352d7303ed5bd2` | Verified `'aeut'` binary layout (31,646/31,646 B) |

---

## 2. Classic PPC Toolbox over ADSP (System 7.6.1, Mac OS 8.1, & Mac OS 9.2.2 ADSP Path)

All three OS versions share the exact same PPC Toolbox C state machine (System 7.6.1 and Mac OS 8.1 `lpch 31` are 100% byte-identical across the entire 6,912-byte protocol state machine; Mac OS 9.2.2 `nlib -20987` is a direct PowerPC port preserving identical session struct offsets `+0xdd0`, `+0xf42`, `+0xf86`, `+0x1b6`, `+0x44`).

### 2.1 NBP Registration & Listener
- Default NBP type string is `"PPCToolBox"` (from System resource `ppci -16409` offset `+0x0C` Pascal string `\x0aPPCToolBox` and `STR# -16409` index 1).
- Registered as `<MachineName>:PPCToolBox@*` on the ADSP listener socket (`FUN_100055d8` opens ADSP connection listener via `dspCLInit` `csCode=0xfb` and posts two concurrent `dspCLListen` `csCode=0xf9` calls; `FUN_10005bdc` also registers any custom `ppcNBPTypeLocation` port types).
- Inbound ADSP connections are accepted via `dspInit` (`csCode=0xff`, send/recv queues `0x481` = 1,153 B each) + `dspOpen` (`csCode=0xfd`, `ocMode=3` = `ocAccept`). The server then posts `dspRead` (`csCode=0xf6`) for up to `0x122` (290) bytes (`FUN_100084bc`).

### 2.2 Core Record Wire Layouts (Big-Endian, 68k 2-Byte Aligned)
Verified against `PPCToolbox.h`, `AppleTalk.h`, and `BlockMoveData` sizes in `FUN_10007c7c`, `FUN_10008a6c`, `FUN_10009990`, `FUN_10009d84`:
- **`PPCPortRec` (72 bytes / `0x48`)**:
  - `+0x00..0x01`: `nameScript` (`SInt16 BE`)
  - `+0x02..0x23`: `name` (`Str32Field`, 34 bytes: 1B length `0..32` + bytes + pad)
  - `+0x24..0x25`: `portKindSelector` (`SInt16 BE`: `1` = `ppcByCreatorAndType`, `2` = `ppcByString`)
  - `+0x26..0x47`: 34-byte union (`portCreator:4B + portType:4B + 26B` if `1`, or `Str32Field` if `2`)
  - Note: Classic Mac OS `FUN_10009868` only accepts `portKindSelector == 1` or `2`; selectors `3` (`pid`) and `4` (`token`) are macOS `AEServer` extensions.
- **`PortInfoRec` (74 bytes / `0x4A`)** (`FUN_10009d84`):
  - `+0x00`: `filler1` (`0x00`)
  - `+0x01`: `authRequired` (`0x00` if guest allowed, `0x01` if Users & Groups auth required)
  - `+0x02..0x49`: `PPCPortRec` (72 bytes)
- **`LocationNameRec` (104 bytes / `0x68`)** (`FUN_10009990`):
  - `+0x00..0x01`: `locationKindSelector` (`0` = `ppcNoLocation`, `1` = `ppcNBPLocation`, `2` = `ppcNBPTypeLocation`, `3` = `ppcXTIAddrLocation` in Mac OS 9)
  - If `1` (`ppcNBPLocation`): `EntityName` = `objStr` (`Str32Field`, 34B at `+0x02`) + `typeStr` (`Str32Field`, 34B at `+0x24`) + `zoneStr` (`Str32Field`, 34B at `+0x46`)
  - If `3` (`ppcXTIAddrLocation`, Mac OS 9 TCP/IP): `PPCAddrRec` = `Reserved[3]` (`+0x02..0x04` = `0`), `xtiAddrLen` (`+0x05` = `6` for IPv4), `fAddressType` (`+0x06..0x07` = `2` `kINETAddrType` or `42` `kDNSAddrType`), `fAddress` (`+0x08..`: 4B IPv4 or NUL-terminated DNS string)

### 2.3 `IPCListPorts` Wire Protocol (`'LPRT'` -> `PortInfoRec[]` -> `'LRSP'`)
Verified in System 7.6.1 `lpch 31` (`FUN_00003580`, `FUN_00003ab2`, `FUN_0000445a`, `FUN_0000454a`) and Mac OS 9.2.2 `nlib -20987` (`FUN_10007c7c`, `FUN_1000816c`, `FUN_10008200`, `FUN_10008288`, `FUN_10008518`, `FUN_10008d70`, `FUN_10008e80`):

1. **Client -> Server (`'LPRT'`, 114 bytes / `0x72`, ADSP `eom=1`, `flush=1`)**:
   - `+0x00..0x03`: `'LPRT'` (`0x4C505254`)
   - `+0x04..0x05`: `startIndex` (`UInt16 BE`)
   - `+0x06..0x07`: `requestCount` (`UInt16 BE`)
   - `+0x08..0x4F`: `matchPort` (`PPCPortRec`, 72 bytes; wildcard `"\x01="` for name and/or type string; note `FUN_10009ec4` compares with case-sensitive `memcmp`, NOT `lowercased()`)
   - `+0x50..0x71`: 34 bytes padding (server explicitly zeroes byte `+0x50` at `FUN_10008518` before querying Users & Groups for Guest privilege `0x10` to determine `authRequired`!)
2. **Server -> Client, Message 1 (`PortInfoRec[]`, `actualCount * 74` bytes, ADSP `eom=1`)**:
   - Server loops in `FUN_10008d70`, sending up to **7** `PortInfoRec`s (`7 * 74 = 518` bytes) per `dspWrite` with `eom=0` for intermediate chunks and `eom=1` on the final chunk (if `actualCount == 0`, sends a 0-byte `dspWrite` with `eom=1`).
3. **Server -> Client, Message 2 (`'LRSP'`, 6 bytes, ADSP `eom=1`, `flush=1`)**:
   - `+0x00..0x03`: `'LRSP'` (`0x4C525350`)
   - `+0x04..0x05`: `actualCount` (`UInt16 BE`)
   - Client (`FUN_10008200` -> `FUN_10008288`) **mandatory-reads this 6-byte `'LRSP'` message** and returns `networkErr` (`-925`) if the opcode is not `'LRSP'`, then closes the connection (`FUN_100073fc`).

### 2.4 `PPCStart` Handshake (`'SREQ'`, `'ACNT'`, `'ARSP'`, `'SAPT'`, `'SREJ'`, `'UREJ'`)
Verified in System 7.6.1 `lpch 31` (`FUN_000031fe`, `FUN_0000322a`, `FUN_00003580`, `FUN_000037c6`, `FUN_00003fc2`, `FUN_00004144`, `FUN_000041e6`) and Mac OS 9.2.2 `nlib -20987` (`FUN_10007670`, `FUN_100076a4`, `FUN_10007aa4`, `FUN_10007c7c`, `FUN_10007f14`, `FUN_10008518`, `FUN_100087ec`, `FUN_100089ac`, `FUN_10008a6c`):

1. **Client -> Server: `'SREQ'` (290 bytes / `0x122`, `eom=1`, `flush=1`)**:
   - `+0x00..0x03`: `'SREQ'` (`0x53524551`)
   - `+0x04..0x07`: `userData` (`UInt32 BE`, from `PPCStartPBRec.userData`)
   - `+0x08..0x4F`: `srcPortName` (`PPCPortRec`, 72 bytes — client's local port)
   - `+0x50..0x97`: `destPortName` (`PPCPortRec`, 72 bytes — target port on server)
   - `+0x98..0xFF`: `srcLocation` (`LocationNameRec`, 104 bytes — `ppcNBPLocation` on ADSP, `ppcXTIAddrLocation` on Mac OS 9 TCP)
   - `+0x100..0x121`: `userName` (`Str32Field`, 34 bytes — length byte `0` requests Guest access)
2. **Server -> Client (if registered user authentication required): `'ACNT'` (12 bytes / `0x0C`, `eom=1`, `flush=1`)**:
   - `+0x00..0x03`: `'ACNT'` (`0x41434E54`)
   - `+0x04..0x0B`: 8-byte random challenge nonce (`FUN_10001628`)
3. **Client -> Server: `'ARSP'` (12 bytes / `0x0C`, `eom=1`, `flush=1`)**:
   - `+0x00..0x03`: `'ARSP'` (`0x41525350`)
   - `+0x04..0x0B`: 8-byte DES-ECB encrypted challenge
4. **Server -> Client Final Status (8 bytes via `FUN_10007aa4`, `eom=1`, `flush=1`)**:
   - **Session Accepted: `'SAPT'` (8 bytes)**: `+0x00..0x03` = `'SAPT'` (`0x53415054`), `+0x04..0x07` = `0x00000000` (unused buffer slot — **NOT** a `sessionRefNum`! Both client and server allocate their own local `PPCSessRefNum` via `FUN_1000a13c`).
   - **System / Auth Rejection: `'SREJ'` (8 bytes)**: `+0x00..0x03` = `'SREJ'` (`0x5352454A`), `+0x04..0x07` = `UInt32 BE reasonCode`:

| `'SREJ'` Code | Classic Mac OS `OSErr` | Symbol | Trigger Condition (Verified in `FUN_10008518`/`87ec`/`89ac`/`8a6c` & 7.6.1 `FUN_000037c6`) |
|---:|---:|---|---|
| `1` | `-906` (`0xfc76`) | `destPortErr` | Destination port exists but is not network-visible (`networkVisible == false`) |
| `2` | `-906` (`0xfc76`) | `destPortErr` | Destination port does not exist on server |
| `3` | `-911` (`0xfc71`) | `noUserNameErr` | User name unknown in Users & Groups, or Users & Groups / File Sharing not active |
| `4` | `-927` (`0xfc61`) | `authFailErr` | `'ARSP'` 8-byte DES response did not match server's expected ciphertext |
| `5` | `-926` (`0xfc62`) | `noInformErr` | Target port had no pending `PPCInform` request |
| `6` | `-932` (`0xfc5c`) | `guestNotAllowedErr` | Guest access disabled in Users & Groups, **OR** guest attempted over TCP/IP (`eppc://`) |
| `7` | `-912` (`0xfc70`) | `userRejectErr` | User exists in Users & Groups but Program Linking privilege bit (`bit 0` at `+0x66`) is clear |

   - **Application Rejection (`PPCReject`): `'UREJ'` (8 bytes)**: `+0x00..0x03` = `'UREJ'` (`0x5552454A`), `+0x04..0x07` = `UInt32 BE rejectInfo` (application-defined 32-bit value from `PPCRejectPBRec.rejectInfo`). Client maps `'UREJ'` to `userRejectErr` (`-912`) and copies `rejectInfo` into `PPCStartPBRec.rejectInfo`.

### 2.5 Classic ADSP DES Authentication (Zero Key Shift Confirmed)
Verified in System 7.6.1 `lpch 31` (`0x27cae` PC-1 table, `0x27d3c` DES key schedule), Mac OS 8.1 `lpch 31` (`0x27dac`), and Mac OS 9.2.2 `nlib -20987` (`FUN_100005e8`, `FUN_10001384`, `FUN_100014d0`):
- Password is converted to an 8-byte zero-padded MacRoman buffer (up to 8 characters; Pascal length byte stripped).
- **NO 1-bit left shift** is applied to the DES key!
  - System 7.6.1/8.1 `lpch 31 @ 0x27d3c` loads the 8 key bytes directly into `D2`/`D3` with no shift.
  - Mac OS 9.2.2 `FUN_100005e8(key8, sched, mode)` only shifts left when `mode > 1`, and both `FUN_100014d0` (client) and `FUN_10001384` (server) explicitly pass **`mode = 1`**.
  - PC-1 table (`0x1000f9b0` in 9.2.2; `0x27cae` in 7.6.1) verified bit-for-bit against standard FIPS-46 DES (drops bit 0 = LSB parity bit of each byte).
- Encrypts the 8-byte `'ACNT'` challenge in standard DES-ECB mode to produce the 8-byte `'ARSP'` payload.

### 2.6 `PPCWrite` / `PPCRead` Block Framing & `PPCEnd`
Verified in System 7.6.1 `lpch 31` (`FUN_00004700`, `FUN_000047f8`, `FUN_00004870`, `FUN_0000495a`, `FUN_000049d8`, `FUN_00004afa`) and Mac OS 9.2.2 `nlib -20987` (`FUN_10009044`, `FUN_100090f4`, `FUN_1000915c`, `FUN_100091d8`, `FUN_10009304`, `FUN_10009378`, `FUN_1000943c`, `FUN_1000949c`):

- **There is NO `'PBLK'` opcode, NO flags word, and NO length field!**
- Each logical PPC message begins with a **12-byte (`0x0C`) header**, written ONLY when starting a new message (`session->atMessageStart == 1`, initialized to `1` upon `'SAPT'` and reset to `1` after any write with `more == false`):
  - `+0x00..0x03`: `blockCreator` (`OSType`, 4 bytes)
  - `+0x04..0x07`: `blockType` (`OSType`, 4 bytes)
  - `+0x08..0x0B`: `userData` (`UInt32 BE`, 4 bytes)
- **Write flow (`FUN_10009044` -> `FUN_1000915c`)**:
  1. If `atMessageStart == 1`: write the 12-byte header with `eom = flush = (pb->more == 0 && pb->bufferLength == 0)`.
  2. If `pb->bufferLength > 0`: write payload bytes in chunks of up to `0x7FFF` (32,767) bytes; on the final chunk, set `eom = flush = (pb->more == 0)`.
  3. Set `atMessageStart = (pb->more == 0)`. Continuation `PPCWrite` calls while `more == true` send raw payload bytes directly without repeating the 12-byte header.
- **Read flow (`FUN_10009304` -> `FUN_10009378` -> `FUN_1000943c` -> `FUN_1000949c`)**:
  1. If `session->inMessage == 0`: read exactly 12 bytes (`blockCreator`, `blockType`, `userData`) via `dspRead`, populate `pb->blockCreator`, `pb->blockType`, `pb->userData`, and set `inMessage = pb->more = (dspRead.eom == 0)`.
  2. If `inMessage != 0` and `pb->bufferLength > 0`: read up to `min(remaining, 0x7FFF)` bytes into `pb->bufferPtr`, updating `inMessage = pb->more = (dspRead.eom == 0)`.
- **`PPCEnd` (`FUN_10007810` -> `FUN_100073fc` -> `FUN_100028c8`)**:
  - **There is NO `'PEND'` wire message and NO ADSP attention packet `0x0001`!**
  - `PPCEnd` immediately issues `dspClose` (`csCode = 0xfe`, `abort = 1`) on ADSP, or `OTCloseProvider` on TCP 3031 (`FUN_10002864`), tearing down the underlying connection.

---

## 3. Apple Event Binary Serialization & `'aete'` Dictionaries

### 3.1 Classic Mac OS Wire Format over PPC (`PostHighLevelEvent` / `PACK 8` / `scod -16463`)
Verified in System 7.6.1 `scod -16463` (`0x7090` `PPCWrite`, `0x8332`/`0x6880` `PPCRead`, `FUN_000058be`, `FUN_00005dd8`), System 7.6.1/8.1 `PACK 8` (`FUN_00002d84`, `FUN_00002ea2`, `FUN_00004bf6`, `FUN_00004f3c`), and Mac OS 9.2.2 `PACK 8 AevtMgr` (lines 3060–3180, 3690–3722):

When `AESend` sends an Apple Event over **Classic PPC Toolbox (both ADSP and Mac OS 9.2.2 TCP 3031)**, it does **NOT** send `'dle2'` and does **NOT** send the 136-byte (`0x88`) OS X `AEFlattenDesc` header. Instead, the **single logical PPC message** transmitted via `PPCWrite` has:

| Layer | Offset | Size | Field | Value / Notes |
|---|---:|---:|---|---|
| **PPC Block Header** (12B) | `+0x00` | 4 | `blockCreator` | **`eventClass`** (e.g., `'aevt'`, `'fndr'`, `'core'`, `'ascr'`) — **NOT** always `'aevt'`! (`scod -16463 @ 0x70b4`) |
| | `+0x04` | 4 | `blockType` | **`eventID`** (e.g., `'oapp'`, `'rest'`, `'getd'`, `'gdte'`) — **NOT** `'aevt'`! (`scod -16463 @ 0x70be`) |
| | `+0x08` | 4 | `userData` | `0x00000000` (`scod -16463 @ 0x83f0`) |
| **`HighLevelEventMsg`** (36B) | `+0x0C` | 2 | `HighLevelEventMsgHeaderLength` | `0x0024` (36) |
| | `+0x0E` | 2 | `version` | `0x0001` (1) |
| | `+0x10` | 4 | `reserved1` | `0x00000000` |
| | `+0x14` | 2 | `theMsgEvent.what` | `0x0017` (23 = `kHighLevelEvent`) |
| | `+0x16` | 4 | `theMsgEvent.message` | `eventClass` |
| | `+0x1A` | 4 | `theMsgEvent.when` | Ticks (0) |
| | `+0x1E` | 4 | `theMsgEvent.where` | `eventID` |
| | `+0x22` | 2 | `theMsgEvent.modifiers` | `0x0000` |
| | `+0x24` | 4 | `userRefcon` | 32-bit `returnID` correlation tag (`BE32`, echoed in reply `HighLevelEventMsg.userRefcon`! `PACK 8 AevtMgr` line 3092) |
| | `+0x28` | 4 | `postingOptions` | Posting options (e.g. `0x00005000` `receiverIDisTargetID` or `0x00000000`) |
| | `+0x2C` | 4 | `msgLength` | Byte length of the Classic wire `'aevt'` body that follows (`0` allowed if no attrs/params) |
| **Classic Wire `'aevt'` Body** (`msgLength` B) | `+0x30` | 4 | signature | `'aevt'` (`0x61657674`) (`PACK 8` `FUN_00004f3c`, `scod -16463` `FUN_000058be`/`5dd8`) |
| | `+0x34` | 4 | version | `0x00010001` (major `1`, minor `1`) |
| | `+0x38` | var | attributes | Zero or more `[keyword:4B][descType:4B][dataLen:BE32][data][odd-pad]` entries (e.g. `'tran'`/`'long'`/`4`/`transactionID`) |
| | var | 4 | separator | `';;;;'` (`0x3B3B3B3B`) |
| | var | var | parameters | Zero or more `[keyword:4B][descType:4B][dataLen:BE32][data][odd-pad]` entries |

- **Bidirectional Reply Routing (`PACK 8` `FUN_00004bf6`)**: Incoming remote events have target address type `'targ'` (`TargetID`, 252 bytes = `0xfc`, starting with `PPCSessRefNum sessionID`). When creating the `'aevt'`/`'ansr'` reply, `AECreateAppleEvent` converts `'targ'` to `'ssid'` (`typeSessionID`, 4 bytes = `TargetID.sessionID`), sending the reply **back over the exact same bidirectional PPC session** via `PPCWrite` (`blockCreator = 'aevt'`, `blockType = 'ansr'`, echoing `HighLevelEventMsg.userRefcon`).
- **Reply-Gating Attribute Requirement (`PACK 8 AevtMgr` `FUN_000047fe` lines 3186–3225 & `FUN_00005d40` lines 3715–3765 — Live-Verified on Mac OS 9.2.2)**:
  - `AESend` (`FUN_00005d40`) writes **`'timo'` (`keyTimeoutAttr`, `'long'` `Int32 BE` ticks, e.g. `3600` = 60 s)** for `kAEWaitReply`, or **`'repq'` (`keyReplyRequestedAttr`, `'true'`, 0 B)** for `kAEQueueReply`, into the wire `'aevt'` attribute section (before `';;;;'`).
  - `AEProcessAppleEvent` (`FUN_000047fe`) checks for `'timo'`, falling back to `'repq'`; if **neither** attribute is present, it skips `FUN_000051be()` (reply event creation) and sends **zero** `'aevt'`/`'ansr'` reply even though the event itself executes!
  - Likewise, live Mac OS 9.2.2 `'SREQ'` (`nlib -20987` `FUN_10008518`) requires exact `(name, portKindSelector, union)` matching — real Mac OS 9.2.2 advertises High-Level Event ports such as `Finder` with `portKindSelector = 2` (`ppcByString`, `"MACSep01"`), and rejects wildcard `portTypeStr = "="` on `'SREQ'` with `'SREJ'` code `2` (`destPortErr = -906`). Callers MUST resolve the exact `PPCPortRec` via `'LPRT'` on a separate connection first.

### 3.2 CarbonLib / macOS `AEFlattenDesc` (`'dle2'` vs `'dle1'`)
Verified in Mac OS 9.2.2 `CarbonLib` (`AESizeOfFlattenedDesc @ 0x1007a3c8`, `AEFlattenDesc @ 0x1007a3f4`, `FUN_1007a52c @ 0x1007a52c`, `AEUnflattenDesc @ 0x1007a63c`):
- **`'dle2'` (16-byte header)**: `[magic='dle2':4B][flags=0:4B][descType:4B][dataSize:BE32][raw dataHandle bytes]`. Used by Carbon/macOS `AEFlattenDesc`/`AEUnflattenDesc` (and macOS `AEServer`), **NOT** by Classic Mac OS 7.6.1 / 8.1 / 9.2.2 `PostHighLevelEvent` over PPC.
- **`'dle1'` (legacy Carbon flatten)**: Supported for reading in `AEUnflattenDesc` (`FUN_1007a52c`), which converts Classic variable-offset `AEEventRecord` handles (`+0x50` target addr type, `+0x54` target addr len, `+0x58` target addr bytes) into the fixed-header layout.

### 3.3 Container Headers (`'list'`, `'reco'`, `'obj '`), Endianness, & Word Padding
Verified in System 7.6.1 `PACK 8` (`FUN_00002ff4`) and Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_00002bd6`):
- **All multi-byte fields are big-endian.**
- **Word alignment inside containers**: every entry (`[descType:4B][dataLen:BE32][data]` in `'list'`; `[keyword:4B][descType:4B][dataLen:BE32][data]` in `'reco'`/`'obj '`/`'aevt'`) records the **unpadded** `dataLen`, and adds 1 pad byte (`(dataLen + 0x0d) & ~1`) when `dataLen` is odd.
- **Top-level vs nested headers (`FUN_00002bd6` lines 1401–1414)**:
  - Top-level `'list'` and `'reco'` carry a **24-byte header**: `[0x00*8][firstItemOffset=24:BE32]['list'/'reco':4B][itemCount:BE32][0x00*4]`.
  - Nested `'list'` and `'reco'` (and **`'obj '`** at any depth, since `FUN_00002bd6` explicitly checks ONLY `param_5 == 'list' || param_5 == 'reco'`) carry an **8-byte header**: `[itemCount:BE32][0x00*4]`.
  - **AfterTalk's `AEDescCodec.swift` matches this rule 100%!**

### 3.4 `'aete'` / `'aeut'` Dictionary Format & Classic Finder Suite Quirks
- Tested AfterTalk's exact `AETEDecoder` binary parser algorithm (including `align word;` placement after consecutive Pascal string pairs) against two genuine Classic Mac OS binary resources:
  - **System 7.6.1 `Finder Scripting Extension` `'aete' id=0`** (22,688 bytes, 3 suites: `'reqd'`, `'core'`, `'fndr'`): parsed **22,688 / 22,688 bytes** cleanly.
  - **Mac OS 9.2.2 `AppleScript` `'aeut' id=0`** (31,646 bytes, 9 suites): parsed **31,646 / 31,646 bytes** cleanly.
- **Finder `sleep` event ID mismatch**: System 7.6.1 `Finder Scripting Extension`'s `'aete'` defines Finder's `sleep` command as **`'fndr'` / `'snoz'`** (whereas `AERegistry.h` defines `kAESleep = 'slep'`, which AfterTalk hardcodes in `AEDesc.swift:213`). Classic Finder 7.6.1 expects `'snoz'`!

---

## 4. Mac OS 9.2.2 `eppc://` over TCP Port 3031 (`nlib -20987 PPCToolbox`)

Mac OS 9.2.2's `nlib -20987` (`PPCToolbox`) implements TCP/IP Program Linking (`eppc://`) as a direct transport layer underneath the exact same PPC state machine (`FUN_10002c9c` write / `FUN_10003204` read), selected whenever `session->isTCP` (`+0x1164`) is non-zero (triggered by `LocationNameRec.locationKindSelector == 3` `ppcXTIAddrLocation` on client, or incoming connection on Open Transport `"tilisten,tcp"` port `3031` = `0x0BD7` on server in `FUN_10004d7c` / `FUN_100070ac`).

### 4.1 12-Byte `'PPCT'` Handshake (SYMMETRIC!)
Verified in `FUN_10006c20` (client), `FUN_10006e7c` (server), `FUN_10006b54` (validator for both), and `PackedData @ 0x100101a8`:
- Static 12-byte constant at `0x100101a8`:
  ```
  50 50 43 54  00 00 00 00  00 00 00 00
  ('P','P','C','T', minVersion=0, maxVersion=0)
  ```
- **Client sends**: `0x100101a8` (12 raw unframed TCP bytes: `'PPCT'`, `BE32(0)`, `BE32(0)`).
- **Server sends**: **THE EXACT SAME 12 bytes** (`'PPCT'`, `BE32(0)`, `BE32(0)`) immediately upon accepting the TCP connection (`FUN_10006e7c @ LAB_10006f98`).
- **Both sides validate via `FUN_10006b54`**:
  ```c
  // peer = (magic, peerMin, peerMax); local = ('PPCT', myMin=0, myMax=0)
  if (magic == 'PPCT' && peerMin <= myMax && myMin <= peerMax) {
      negotiatedVersion = min(peerMax, myMax); // = 0
      return 0; // success
  }
  return -1; // fail -> close connection with noResponseErr (-915) / localOnlyErr
  ```
- **CRITICAL**: Both client and server exchange `[magic, minVersion, maxVersion]`. Sending `firstValue = 1, secondValue = 0` (as AfterTalk's `EPPCHandshake.serverSelect(version: 0)` does!) fails `peerMin (1) <= myMax (0)` on Mac OS 9.2.2!

### 4.2 COBS-ZPE Framing (`FUN_1000bf9c` Encode / `FUN_1000c10c` Decode)
Every logical PPC message after the 12-byte `'PPCT'` handshake is COBS-ZPE encoded and terminated by a single `0x00` byte.

| Code Byte | Literals (`lit`) | Trailing Zeros (`zeros`) | At End of Frame (followed by `0x00` delimiter) |
|---|---:|---:|---|
| `0x00` | — | — | Frame delimiter (ends current message) |
| `0x01..0xCF` | `code - 1` (`0..206`) | `1` | **Last zero suppressed** (`0` zeros emitted!) |
| `0xD0` | `207` (`0xCF`) | `0` | `0` zeros emitted |
| `0xD1`, `0xD2`, `0xFF` | — | — | **Invalid** (decoder aborts with NULL pointer) |
| `0xD3..0xDF` | `0` | `code & 0x0F` (`3..15`) | **Last zero suppressed** (`(code & 0x0F) - 1` = `2..14` zeros emitted!) |
| `0xE0..0xFE` | `code & 0x1F` (`0..30`) | `2` | **Last zero suppressed** (`1` zero emitted!) |

**CRITICAL VERIFIED RULE (`FUN_1000c10c @ 0x1000c194..0x1000c20c`)**:
- The decoder emits `zeros - 1` zero bytes unconditionally, and emits the **final** zero byte **ONLY IF the next input byte is NOT `0x00`**.
- Therefore, **ALL three zero-emitting code ranges (`0x01..0xCF`, `0xD3..0xDF`, and `0xE0..0xFE`) suppress ONE trailing zero immediately before the `0x00` frame delimiter!**
- Examples verified directly against `FUN_1000bf9c` & `FUN_1000c10c`:
  - Empty payload `b""` -> `01 00`
  - `b"\x00"` -> `e0 00` (`0xE0` = 0 lits + 2 zeros minus 1 at EOF = 1 zero)
  - `b"\x00\x00"` -> `d3 00` (`0xD3` = 3 zeros minus 1 at EOF = 2 zeros)
  - 20 zero bytes -> `df d6 00` (`15 + (6 - 1) = 20` zeros)
  - `'SAPT' + 0x00000000 + 20 zero trailer` (28 bytes) -> `e4 53 41 50 54 df d8 00` (`"SAPT"` + `2` + `15` + `(8 - 1)` = 24 zeros)

### 4.3 Always-Present 20-Byte Trailer & Mac OS 9.2.2 HMAC-SHA1 Truncation Quirk!
Verified in `FUN_100029fc` (send), `FUN_10002c9c` (`dspWrite`), `FUN_10002df0` (receive), `FUN_100022c8` (PBKDF2 PRF), `FUN_1000236c`/`e378`/`e4a0` (PBKDF2), and `FUN_1000c2a8`/`c390`/`c3f8`/`c41c` (HMAC-SHA1):

1. **Every COBS-ZPE frame ALWAYS ends with a 20-byte trailer before `0x00`**:
   - On send (`FUN_100029fc @ 0x10002ac8`): whenever `eom != 0`, Mac OS 9.2.2 **unconditionally** COBS-encodes the 20 bytes at `session + 0x1318` before appending `0x00`. Before `'SAPT'` completes, `session + 0x1318` is **20 zero bytes** (zeroed at session allocation `FUN_100072d8`).
   - On receive (`FUN_10002df0 @ 0x10002e90..0x10002fc0`): Mac OS 9.2.2 **unconditionally** holds back the last 20 decoded bytes of EVERY COBS-ZPE frame in a sliding 20-byte buffer (`session + 0x127c..0x1290`), moving them to `session + 0x1290` at the `0x00` delimiter and excluding them from the payload length returned to the PPC state machine.
   - This applies to **ALL** pre-auth and control frames: `'LPRT'` (114B + 20B zeros), `PortInfoRec[]` (74N B + 20B zeros), `'LRSP'` (6B + 20B zeros), `'SREQ'` (290B + 20B zeros), `'ACNT'` (12B + 20B zeros), `'ARSP'` (12B + 20B zeros), `'SAPT'` (8B + 20B zeros), `'SREJ'` (8B + 20B zeros), `'UREJ'` (8B + 20B zeros).
2. **Activation point of chained HMAC-SHA1**:
   - Server (`FUN_10002c9c @ 0x10002d74`): activates `session->hmacKeyPtr` (`+0x1178`) **after** `'SAPT'` (`state == 0x0b`, `authPerformed != 0`) is queued for send, so `'SAPT'` itself still carries 20 zero bytes; the first message after `'SAPT'` carries the first real chained MAC.
   - Client (`FUN_10007f14 @ 0x10008024`): activates `session->hmacKeyPtr` upon receiving `'SAPT'` (when `isTCP != 0 && authPerformed != 0`).
3. **CRITICAL APPLE BUG — 16-Byte Inner Digest Truncation in `HMAC_Final` (`FUN_1000c41c @ 0x1000c4a0`)**:
   ```asm
   1000c488  addi  r4, r29, 0x40   ; k_opad (64 bytes)
   1000c48c  li    r5, 0x40
   1000c490  bl    0x1000e108      ; SHA1_Update(ctx, k_opad, 64)
   1000c49c  or    r4, r30, r30    ; inner SHA-1 digest (20 bytes)
   1000c4a0  li    r5, 0x10        ; <--- 16 BYTES (0x10), NOT 20 (0x14)!!
   1000c4a4  bl    0x1000e108      ; SHA1_Update(ctx, inner_digest, 16)!!
   1000c4b4  bl    0x1000e208      ; SHA1_Final(out_digest_20B, ctx)
   ```
   - `HMAC_MacOS9(key, msg) = SHA1((key ^ 0x5c*64) || SHA1((key ^ 0x36*64) || msg)[0..<16])` (output is still 20 bytes!).
   - **Used in BOTH**:
     - **PBKDF2 key derivation (`FUN_1000236c` -> `FUN_1000e4a0` -> `FUN_100022c8` -> `FUN_1000c41c`)**: `PBKDF2_HMAC_MacOS9(password_8B_zero_padded, challenge_8B, 1000, 20)`.
     - **Post-`'SAPT'` chained frame MAC (`FUN_10002c9c`/`FUN_10002df0` -> `FUN_1000c41c`)**: `MAC_n = HMAC_MacOS9(sessionKey_20B, messageBytes || MAC_{n-1})`, where `MAC_0 = 20 zero bytes`.
   - On MAC verification failure (`FUN_10002df0 @ 0x10003084`), Mac OS 9.2.2 completes the read with `networkErr` (`-925` = `0xfc63`).
4. **Authentication Rules over TCP 3031**:
   - **DES challenge response**: `DES_ECB_Encrypt(key = derivedKey20[0..<8], block = challenge8)` with `mode = 1` (no key shift).
   - **Guest access**: **Unconditionally rejected** over TCP 3031 (`FUN_100087ec @ 0x100088c8`: checks `session->isTCP != 0` and immediately returns `'SREJ'` code `6` = `guestNotAllowedErr` `-932`).
   - **Cleartext / TLS (`'ASEC'`, v1)**: Does **not** exist in Mac OS 9.2.2 (`minVersion = maxVersion = 0`).
5. **Port Listing & Apple Event Exchange over TCP 3031**:
   - **`IPCListPorts`**: Identical 2-response flow as ADSP: `'LPRT'` (114B + 20B zeros) -> `PortInfoRec[]` (74N B + 20B zeros) -> `'LRSP'` + `UInt16 BE actualCount` (6B + 20B zeros).
   - **`PPCWrite` / `PPCRead` (Apple Events)**: Identical payload to ADSP — **12-byte PPC block header (`eventClass`, `eventID`, `userData=0`) + 36-byte `HighLevelEventMsg` + Classic wire `'aevt'` body**, followed by the 20-byte chained `HMAC_MacOS9` and COBS-ZPE `0x00` delimiter!

---

## 5. Diff Table vs Current AfterTalk `Sources/PPCToolbox/`

| # | Protocol Feature | Authentic Classic Mac OS (7.6.1 / 8.1 / 9.2.2) | Current AfterTalk (`Sources/PPCToolbox/`) | Status |
|---:|---|---|---|---|
| 1 | **NBP Entity Type** | `"PPCToolBox"` (`ppci -16409`, `STR# -16409`) | `PPCWire.swift:32` (`nbpType = "PPCToolBox"`) | **MATCH** |
| 2 | **`PPCPortRec` (72B), `PortInfoRec` (74B), `LocationNameRec` (104B)** | Exact 68k 2-byte aligned sizes (`0x48`, `0x4A`, `0x68`), `Str32Field` (34B) | `PPCWire.swift:175–385` (Note: `LocationNameRec` lacks `ppcXTIAddrLocation = 3` helper for TCP 3031; `PPCPortRec.matches` is case-insensitive vs Classic `memcmp`) | **MATCH** (minor TCP `srcLocation` & case note) |
| 3 | **`'LPRT'` Request (114B)** | `'LPRT'` + `startIndex:BE16` + `reqCount:BE16` + `PPCPortRec` (72B) + 34B pad | `PPCWire.swift:625–634` (`0x72` = 114B) | **MATCH** |
| 4 | **`IPCListPorts` Response Framing** | **TWO** EOM messages: (1) `PortInfoRec[]` (`74*N` B, 0B if empty), then (2) **6-byte `'LRSP'` + `UInt16 BE actualCount`** (`FUN_10008d70`/`8e80`/`8288`) | `PPCWire.swift:766–791`, `PPCClient.swift:387–399`, `PPCResponder.swift:380–384`: sends/expects only 1 message with NO `'LRSP'` + count! | **MISMATCH — FIX REQUIRED** |
| 5 | **`'SREQ'` Request (290B)** | `'SREQ'` + `userData:4B` + `srcPort:72B` + `dstPort:72B` + `srcLoc:104B` + `userName:34B` (`0x122` B). On TCP 3031, `srcLoc` uses `kind=3` (`ppcXTIAddrLocation`) | `PPCWire.swift:636–649` matches 290B layout; `PPCClient.swift:735` sends `kind=1` (`ppcNBPLocation`) on TCP instead of `kind=3` | **MATCH** (advisory: support `kind=3` on TCP) |
| 6 | **`'ACNT'` / `'ARSP'` (12B) & Classic DES Key** | 4B opcode + 8B nonce/ciphertext; standard FIPS-46 DES-ECB with **NO 1-bit key shift** (`mode=1`, zero-padded 8B MacRoman password) | `PPCWire.swift:651–660`, `1121–1136` (zero-padded 8B key, no shift) | **MATCH** |
| 7 | **`'SAPT'` (8B), `'SREJ'` (8B), `'UREJ'` (8B) Semantics & Error Codes** | `'SAPT'` + `BE32(0)` (no wire `sessionRefNum`). **All** system/auth errors use `'SREJ'` (`1,2`=`-906`, `3`=`-911`, `4`=`-927`, `5`=`-926`, `6`=`-932`, `7`=`-912`). `'UREJ'` is ONLY app `PPCReject(rejectInfo)` (`-912`). | `PPCWire.swift:89–92, 114–121, 662–673`, `PPCResponder.swift:395–425`: Responder sends `'UREJ'` (3/4) for auth failures instead of `'SREJ'` (3/4/6/7), sends non-zero `refNum` in `'SAPT'`, and error descriptions misclassify `'UREJ'` as auth error | **MISMATCH — FIX REQUIRED** |
| 8 | **`PPCWrite` / `PPCRead` Block Framing (ADSP & TCP 3031)** | **12-byte header** (`blockCreator:4B`, `blockType:4B`, `userData:4B`) ONLY on first chunk of message; ADSP EOM / COBS `0x00` = `!more`; NO `'PBLK'`, NO flags, NO length field (`FUN_10009044`/`9304`) | `PPCWire.swift:56, 471–545`, `PPCClient.swift:158–178`, `PPCResponder.swift:447–478`: uses invented **24-byte `'PBLK'` header** (`'PBLK' + creator + type + userData + flags + length`)! | **MISMATCH — FIX REQUIRED** |
| 9 | **`PPCEnd` Termination** | Closes ADSP (`dspClose` `csCode=0xfe`, `abort=1`) or TCP (`OTCloseProvider`) directly; **NO `'PEND'` wire frame** and NO ADSP attention `0x0001` (`FUN_100073fc`/`28c8`) | `PPCWire.swift:58, 66, 675–677`, `PPCClient.swift:283–289`: sends invented 8-byte `'PEND'` frame | **MISMATCH — FIX REQUIRED** |
| 10 | **Apple Event Wire Format over PPC (ADSP & Mac OS 9 TCP 3031)** | `PPCWrite` with `blockCreator = eventClass`, `blockType = eventID`, `userData = 0`, payload = **36-byte `HighLevelEventMsg`** (`userRefcon = returnID`) + **Classic wire `'aevt'` body** (`'aevt'`, `0x00010001`, attrs, `';;;;'`, params — or 0B if empty) | `PPCClient.swift:196–205, 774`, `PPCResponder.swift:456–470`: sends **`'dle2'` + 136-byte OS X `AEFlattenDesc` `'aevt'`**, omits `HighLevelEventMsg`, hardcodes `blockCreator='aevt', blockType='aevt'`, and `AEDescCodec.swift` has no Classic wire `'aevt'` codec! | **MISMATCH — FIX REQUIRED** |
| 11 | **Carbon `'dle2'` & Container Headers (`'list'`/`'reco'`/`'obj '`)** | `'dle2'` = 16B header + `dataHandle`; top-level `'list'`/`'reco'` = 24B header; nested `'list'`/`'reco'` & all `'obj '` = 8B header; odd-length container payloads word-padded (`PACK 8` `FUN_00002bd6`, `CarbonLib` `0x1007a3f4`) | `AEDescCodec.swift:98–655` matches Carbon `'dle2'` and container rules (missing Classic wire `'aevt'` without 136B header and `'dle1'` unflatten) | **MATCH** (for `'dle2'` / containers; **MISSING** Classic wire `'aevt'`) |
| 12 | **`'aete'` / `'aeut'` Binary Codec** | Exact `AEUserTermTypes.r` layout & `align word;` rules verified 100% byte-exact on 7.6.1 Finder `'aete'` (22,688B) and 9.2.2 AppleScript `'aeut'` (31,646B) | `AETEDecoder.swift:294–693` | **MATCH** |
| 13 | **Classic Finder `sleep` Event ID** | System 7.6.1 Finder `'aete'` defines `sleep` as **`'fndr'` / `'snoz'`** (while `AERegistry.h` has `kAESleep = 'slep'`) | `AEDesc.swift:213` hardcodes `eventSleep = "slep"` | **MISMATCH — FIX REQUIRED** (for System 7.6.1 Finder) |
| 14 | **Mac OS 9.2.2 `eppc://` 12-Byte `'PPCT'` Handshake** | **Symmetric**: BOTH client and server send `'PPCT' + BE32(min=0) + BE32(max=0)`; validated as `peerMin <= myMax && myMin <= peerMax` (`FUN_10006b54`) | `PPCWire.swift:804–806` (`serverSelect` sends `firstValue=1, secondValue=version`), `PPCClient.swift:802–814` (only checks `secondValue != 0xFFFFFFFF`, never validates `firstValue <= maxVersion`) | **MISMATCH — FIX REQUIRED** |
| 15 | **Mac OS 9.2.2 COBS-ZPE End-of-Frame Zero Suppression** | **ALL** zero-emitting codes (`0x01..0xCF`, `0xD3..0xDF`, AND `0xE0..0xFE`) suppress **1** trailing zero immediately before the `0x00` delimiter; empty payload encodes as `01 00` (`FUN_1000bf9c`/`c10c`) | `PPCWire.swift:851–955`: only suppresses trailing zero on `0x01..0xCF`; **does NOT suppress** on `0xD3..0xDF` or `0xE0..0xFE` (off-by-1 corruption on every frame ending in `>= 2` zeros, including EVERY pre-auth frame!); encodes empty payload as `00` | **MISMATCH — FIX REQUIRED** |
| 16 | **Mac OS 9.2.2 Always-Present 20-Byte COBS Frame Trailer** | **EVERY** COBS-ZPE frame (`'LPRT'`, `PortInfoRec[]`, `'LRSP'`, `'SREQ'`, `'ACNT'`, `'ARSP'`, `'SAPT'`, `'SREJ'`, `'UREJ'`, and post-`'SAPT'` data) ends with 20 trailer bytes (20 zeros before `'SAPT'`, chained MAC after `'SAPT'`) (`FUN_100029fc`/`2df0`) | `PPCClient.swift:718–767, 816–842`: `authenticated: false` sends/strips **0** trailer bytes instead of 20 zero bytes! Breaks `'LPRT'`, `PortInfoRec[]` (`% 74 != 0`), `'SREQ'`, `'ACNT'`, `'ARSP'`, `'SAPT'`! | **MISMATCH — FIX REQUIRED** |
| 17 | **Mac OS 9.2.2 HMAC-SHA1 16-Byte Inner Digest Bug (PBKDF2 & Chained MAC)** | `FUN_1000c41c @ 0x1000c4a0` (`li r5, 0x10`): feeds only **16 bytes** of the inner SHA-1 digest into the outer SHA-1 for **BOTH** `PBKDF2(pw8, salt8, 1000, 20)` AND post-`'SAPT'` chained MAC! | `PPCWire.swift:1066–1085, 1138–1167`: uses standard RFC 2104 20-byte inner digest (`hmacSHA1`), which will fail both `'ARSP'` auth and chained MAC against real Mac OS 9.2.2! | **MISMATCH — FIX REQUIRED** |
| 18 | **Mac OS 9.2.2 TCP 3031 Guest Access Policy** | Guest unconditionally rejected over TCP 3031 with `'SREJ'` code `6` (`guestNotAllowedErr = -932`, `FUN_100087ec @ 0x100088c8`) | `PPCClient.swift:745–746` allows attempting guest over `eppc://` (server returns `'SREJ' 6`); no `EPPCResponder` for TCP 3031 exists | **MISSING** (TCP 3031 responder / guest-disallowed note) |
| 19 | **`HighLevelEventMsg` (36B) Struct Codec** | `headerLen=36`, `version=1`, `reserved1=0`, `EventRecord(what=23, message=eventClass, when, where=eventID, modifiers)`, `userRefcon`, `postingOptions`, `msgLength` | `PPCWire.swift:387–467` matches struct layout 100%, **but is never called** by `PPCClient.swift` or `PPCResponder.swift`! | **MISSING** (unused dead code — must be wired into `PPCClient`/`PPCResponder`) |

---

## 6. Standard Additions Clipboard Commands Verification

Verified against macOS `StandardAdditions.osax/Contents/Resources/StandardAdditions.sdef`, Universal Interfaces 3.4.2 `AERegistry.h`, Mac OS 9.2.2 `AppleScript.bin`, and System 7.6.1 `Finder_Scripting_Extension.bin`:

- **Suite vs. Event Codes:** Although the Clipboard Commands dictionary suite carries suite code `'syso'`, the actual Apple Event class and event IDs dispatched by AppleScript (inherited from Jon Pugh's *Jon's Commands* OSAX, licensed into Standard Additions starting in Mac OS 8.5) are:
  - **`the clipboard`**: event class **`'Jons'`** (`0x4A6F6E73`), event ID **`'gClp'`** (`0x67436C70`), optional parameter **`'rtyp'`** (`typeType`, e.g. `'TEXT'`, `'PICT'`).
  - **`set the clipboard to`**: event class **`'Jons'`**, event ID **`'pClp'`** (`0x70436C70`), direct object **`'----'`** (`'TEXT'`, `'PICT'`, etc.).
  - **`clipboard info`**: event class **`'Jons'`**, event ID **`'iClp'`** (`0x69436C70`), optional parameter **`'for '`** (`typeType`), returning a `'list'` of `[typeType, typeLongInteger]` pairs.
- **Disambiguation (`'gcli'` / `'pcli'`):**
  - `'gcli'` is `typeClassInfo` (`AERegistry.h:530`, `AppleScript.bin @ 0xb7c2c`, returned by `'core'`/`'qobj'`), **not** a clipboard event.
  - `'pcli'` is `pClipboard` (`AERegistry.h:452`, `AppleScript.bin @ 0xb7e4a`, `Finder_Scripting_Extension.bin @ 0x22b9`), the Core/Finder application `clipboard` **property** accessed via `'core'`/`'getd'` and `'core'`/`'setd'` (used as a System 7.5–8.1 fallback when `'Jons'` returns `errAEEventNotHandled = -1708`).

---

## 7. Vault Artifacts Produced

- **Extracted binaries & resources:** `~/AfterTalkRE/extracted/04-ppc-eppc/` (`sys761/`, `macos81/`, `macos922/`)
- **Ghidra projects:** `~/AfterTalkRE/ghidra_projects/04-ppc-eppc/` (`ppc922`, `ppc761`, `aemgr761`, `scod761`, `aemgr922`, `carbon922`)
- **Decompilations, disassemblies, dumps, & scripts:** `~/AfterTalkRE/disassembly/04-ppc-eppc/`
  - `nlib_-20987_PPCToolbox.pef/{decompiled.c,callbacks_decompiled.c,disassembly.asm,packed_data_dump.txt}`
  - `lpch_31_ppc_slice.bin/{decompiled.c,disassembly.asm}`
  - `PACK_8.bin/decompiled.c`, `PACK_8_AevtMgr.bin/decompiled.c`, `scod_-16463.bin/decompiled.c`
  - `CarbonLib_CarbonLib.pef/flatten_decompiled.c`
- **Canonical report:** `~/AfterTalkRE/analysis/04-ppc-eppc.md`
