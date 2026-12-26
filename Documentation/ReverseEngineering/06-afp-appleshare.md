# Workstream 06 (`06-afp-appleshare`) — Classic Mac OS AppleShare Client & Server Reverse Engineering Report

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering Campaign (Priority 1)  
**Scope:** UAM Negotiation & Crypto, Attention Flags & `FPGetSrvrMsg` (`#93`), `FPChangePassword` (`#91`), AFP 2.1/2.2 Server Quirks, Desktop DB, MacRoman Case-Folding, and Diff vs AfterTalk (`Libraries/AFPProtocol/`, `Libraries/AFPServer/`, `Libraries/AFPSession/`)  
**Vault Paths:**
- Extracted binaries/resources: `~/AfterTalkRE/extracted/06-afp-appleshare/`
- Ghidra project: `~/AfterTalkRE/ghidra_projects/06-afp-appleshare/afp_re.gpr`
- Disassembly / C pseudocode / symbols: `~/AfterTalkRE/disassembly/06-afp-appleshare/`

---

## 1. Exact Binaries Analyzed

All binaries were extracted read-only from `/Volumes/mediaz/Retro Mac/AppleShare Complete Archive/AnthologyCompanion_0.iso` and `AppleShareAnthology_0.iso`, unpacked via `mac_unpack.py`, and decompiled sequentially in Ghidra 11.3.2 (`PowerPC:BE:64:VLE-32addr` for PEF; `68000:BE:32:mac` + `SeedMac68k.py` for 68k resources).

| Component / Version | Filename & Resource / Fragment ID | Arch / Format | Size (Bytes) | Fragment SHA-256 | Key Symbols / Offsets Analyzed |
|---|---|---|---:|---|---|
| **AppleShare Client 3.7.4** | `AppleShare` (`RDEV/afpt`) → `DRVR 41` (`.AFPTranslator`) | 68k | 46,222 | `f8dba3c09883ac3153c5ae856b43fdfc5d5f63c076c4474a8d70f8a1b3d8d1bd` | `FUN_00000bf2` (Attention/`FPGetSrvrMsg`), `FUN_00000d4e` |
| **AppleShare Client 3.8.8** | `AppleShare` (`RDEV/afpt`) → `cfrg 0` (`AppleShareClientAPI`) | PPC PEF | 108,306 | `ec4e8d19a07810a84cc250871895e65466bcbeb88676fb507815a39540c99597` | `AFPLogin` (`100007a8`), `AFPChangePassword` (`100009b0`), `AFPCanChangePassword` (`10000cd8`), `AFPHasUserAccessMethod` (`10000d38`), `AFPGetBestAccessMethod` (`10000ebc`) |
| **AppleShare Client 3.8.8** | `AppleShare` → `mDog 128` (`AppleShareCFM`) | PPC PEF | 53,044 | `debbbe74f656180d6f4ccba565060c7129505703f79eef76773350445209b77b` | `TSession::DoReadPacket` (`10000c10`), `TSession::DoSendAttnReply` (`10003724`), `TSession::GetFreeAttnXPortPB` (`10007498`), `TSessMgr::OpenSession` (`1000861c`), `GetStatus` (`10008e60`) |
| **AppleShare Client 3.8.8** | `AppleShare` → `DRVR 41` (`.AFPTranslator`) | 68k | 56,218 | `651e590048e1b388874a0abb414628a9c04430700fc850d42af606dd2f7f0892` | `FUN_00000cde` (Attention callback & `FPGetSrvrMsg`), `FUN_0000103e` (8-state Attention UI dispatch), `FUN_0000282e` (`0x3001` Server Notify) |
| **AppleShare Client 3.8.8 & 3.9.4** | `AppleShare` → `uamc -4096` (`DHXUAM`) *(byte-identical in 3.8.8 & 3.9.4)* | 68k | 132,174 | `89133473ac4a745b2cc7260cda3dd622189bb637b0f7b349d958f86a7854fbc8` | `FUN_000002e8` (main dispatch), `FUN_000007e2` (DHX Login), `FUN_00000ba2` (DHX `FPChangePassword`), `FUN_00000f58` (`VerifyReply`), `FUN_00001064` (`AppendNonce`), `FUN_00001158` (`AppendMa`), `FUN_00001490` (`GenerateKey`), `FUN_0000168c`/`000016d4` (CAST-128 CBC) |
| **AppleShare Client 3.8.8** | `AppleShare` → `PACK -4096` (`ApShare`) | 68k | 65,696 | `a8dd5b6686c9aa1d79d327c7e68557d46054c5aaa0d9769ece4f2f24e68d777b` | `FUN_00000c62` (pwd error `-5041/-5042/-5045`), `FUN_00006a5e` (UAM mask), UAM string tables `0x403f`/`0x4051` |
| **AppleShare Client 3.8.8** | `AppleShare` → `FSMT 1801` (`ApShare Mounter`) | 68k | 15,872 | `7b9f13340c10710fb7ded738dddd5572efd11f51d4e022cdad39a78a45e92f00` | `FUN_00000340`, `FUN_00003392`, UAM tables `0x1e73..0x1eaf` |
| **AppleShare Client 3.8.8** | `AppleShare` → `ascd 43` (`VMUIPatch`) & `EXFS -15072` (`ApShare ExFS`) | 68k | 51,944 / 42,032 | `4584e105831a7eb0...` / `6d1cc6380e93cda0...` | `FUN_00004936` (UAM capability flags), pwd-change string table `0x2c45`/`0x2c57` |
| **AppleShare Client 3.9.4** | `AppleShare` (`RDEV/afpt`) → `cfrg 0` (`AppleShareClientAPI`) | PPC PEF | 108,638 | `180614010d13dbee27713b35bb5942f4984bef93ed732a518f1e8088a53b400f` | Identical API/UAM exports & identical `uamc -4096` (`DHXUAM`) to 3.8.8 |
| **DHX UAM Standalone (ASIP 6.2 CD)** | `DHX UAM` (`uams/DHXU`) → `uamc 0` *(full C++ MacsBug symbols!)* | 68k | 117,109 | `bfe245ef339802797bb21d49f5d1674b60a895d3063714f62315f1b54f2c5187` | `main` (`0x2e8`), `DHXOpen` (`0x390`), `DHXLogin` (`0xa78`), `VerifyReply` (`0x1104`), `GetSig` (`0x11ae`), `AppendNonce` (`0x1252`), `AppendMa` (`0x1362`), `GenerateKey` (`0x1734`), `CAST_cbc_encrypt` (`0xb618`) |
| **AppleShare 3.0.3 Server** | `File Server Extension` (`INIT/hhge`) → `GNRL 1024`, `CODE 3` | 68k | 13,214 | `5e8140dc308d2a5304b2465533098982841035ad6c6edad75d0d09c9497cc84e` | `GNRL 1024` (`FPGetSrvrInfo` template), `STR 1024/1025` |
| **AppleShare 4.0.2 Server** | `File Server Extension` (`INIT/hhge`) → `CODE 3`, `CODE 10`, `CODE 16` | 68k | 15,692 / 7,374 / 5,912 | `83612dcff5a6718220e22f89ff005dd65a051508bff6844f3d5ee4acaed0cbd6` | `CODE 16` `FUN_00000a12` (`(secs+30)/60` rounding), `CODE 3` `FUN_00003690` |
| **AppleShare IP 5.0.3 Server** | `AppleShare IP Web & File` (`INIT/ipwf`) | PPC PEF | 1,494,614 | `059987138fd7e4052e91bbb724bec4480bcffaa98d37d3e14da5bcd4880b7497` | `ChangePassword` (`1006d158`), `GetSrvrMsg` (`1006f394`), `Login` (`1006fadc`) |
| **AppleShare IP 6.2.0 Server** | `AppleShare IP Web & File` (`INIT/ipwf`) → `cfrg[0]` | PPC PEF | 1,930,136 | `055f47cdc5813dadbeb05e281e6655d59178c1e370c15db0b1ab7e75a859ba37` | `SetupGetStatus` (`1006ff9c`), `Login` (`1007f708`), `LoginCont` (`1007fbac`), `ChangePassword` (`1007a9e8`/`10103fe4`), `GetSrvrMsg` (`1007ed58`), `WantsGreeting` (`100fe354`), `OpenDT` (`100805f0`), `GetIcon` (`1007e958`), `GetIconInfo` (`1007eb14`), `AddIcon` (`10079a28`), `GetAPPL` (`1007d6fc`), `GetComment` (`1007dce4`), `ServerControlTimer` (`10136cfc`–`101378a8`), `FastRelString` (`1018da44`, table `s1[0x2904c]`), `__sinit_FPBase_cp` (`1018db2c`) |
| **AppleShare IP 6.2.0 Server UAMs** | `CleartxtUAM`, `RandnumUAM`, `TwoWayRandnumUAM` (`asru/asda`) | PPC PEF | 2,312 / 5,293 / 5,250 | `4cf81e76...` / `58be4b70...` / `3cfbd100...` | `RandnumUAM` key schedule `FUN_10000114(..., 1)`, `TwoWayRandnumUAM` key schedule `FUN_100004ec(..., 2)` (32-bit `<< 1`), DES encrypt/decrypt |
| **AppleShare IP 6.3.3 Server** | `AppleShare IP Web & File` (`INIT/ipwf`) → `cfrg[0]` (`ASFSMain`) | PPC PEF | 2,018,998 | `a2c1943a6786569ea83f2aa4027f760ba0b3b8344208f27347b13a833e4f8e56` | `SetupGetStatus` (`10071ac0` — adds `"AFP2.3"`), `ChangePassword` (`1007d014`), `GetSrvrMsg` (`10081614`), `Login` (`100825c4`) |

---

## 2. UAM Negotiation & Cryptography

### 2.1 Client UAM Selection Order & Matching
- **`AppleShareClientAPI` 3.8.8/3.9.4 (`AFPGetBestAccessMethod @ 10000ebc`, `AFPHasUserAccessMethod @ 10000d38`)**:
  - Client UAM preference order (highest to lowest):
    1. `"DHCAST128"` (method ID `7`, capability bit `0x80` in `PACK -4096 :: FUN_00006a5e` & `ascd 43 :: FUN_00004936`)
    2. `"2-Way Randnum exchange"` (method ID `6`, bit `0x40`)
    3. `"Randnum exchange"` (method ID `3`, bit `0x08`)
    4. `"Cleartxt passwrd"` (method ID `2`, bit `0x04`)
    5. `"No User Authent"` (method ID `1`, bit `0x02`)
  - Matching uses Classic Mac OS `EqualString(serverUAM, targetUAM, caseSens=0, diacSens=0)`.
- **Server UAM matching (`ASIP 5.0.3 @ 1006fadc`, `ASIP 6.2.0 @ 1007f708`, `ASIP 6.3.3 @ 100825c4`)**:
  - Server uppercases ASCII `0x61..0x7A` (`a..z`) in-place on both `afpVersion` and `uamName`, then compares via `FPName::operator==` (`FastRelString`).
  - **ASIP 5.0.3** only accepts the 4 built-in UAMs (`No User Authent`, `Cleartxt passwrd`, `Randnum exchange`, `2-Way Randnum exchange`).
  - **ASIP 6.2.0 & 6.3.3** add a fallback passthrough branch in `Login__10AFPRequest` that forwards any unrecognized UAM's even-aligned `UserAuthInfo` bytes verbatim to `FPSession::AFPLogin` → AppleShare IP Registry (`OAMAuthenticateObject`) for pluggable UAM modules (such as DHCAST128).
  - For both `Randnum exchange` and `2-Way Randnum exchange`, ASIP replies to Stage 1 with `kFPAuthContinue (-5001)` and a **hardcoded `ID = 0x0001`** (`AddReplyByte2(1)`) followed by the 8-byte challenge.

### 2.2 Cleartext, Randnum, and 2-Way Randnum (`<< 1`)
- **Cleartext (`CleartxtUAM.pef`, `ASIP 6.2.0 @ 1007f708`)**:
  - `FPLogin`: `[0x12] | pstr(version) | pstr(uam) | pstr(user) | [even pad] | password[8]`.
  - Password is NUL-padded (`0x00`) to exactly 8 bytes.
- **Randnum (`RandnumUAM.pef`, `FUN_10000114`)**:
  - Key schedule called with `param_3 = 1` → **unshifted** 8-byte password key passed directly into DES PC-1.
  - Stage 1 reply: `ID(2) | serverRand(8)` with `-5001`.
  - Stage 2 (`FPLoginCont 0x13`): `[0x13, 0x00] | ID(2) | DES_ECB(key, serverRand)[8]`.
- **2-Way Randnum (`TwoWayRandnumUAM.pef`, `FUN_100004ec`)**:
  - Key schedule called with `param_3 = 2`:
    ```c
    uint32_t w0 = key_words[0];  // bytes[0..3] big-endian
    uint32_t w1 = key_words[1];  // bytes[4..7] big-endian
    if (param_3 > 1) {
        w0 = w0 << 1;
        w1 = w1 << 1;
    }
    ```
  - **Bitwise Equivalence Proof**: Although `TwoWayRandnumUAM` shifts each 32-bit big-endian word left by 1 (carrying bit 7 of `byte[i+1]` into bit 0 of `byte[i]`), DES PC-1 (`DAT_10000fa4`) discards bit 0 (the parity LSB) of every byte. Therefore, 32-bit word `<< 1` and AfterTalk's per-byte `keyBytes[i] << 1` produce the **exact same 56-bit DES key** for all inputs.
  - Stage 2 (`FPLoginCont 0x13`): `[0x13, 0x00] | ID(2) | DES_ECB(key<<1, serverRand)[8] | clientRand[8]`.
  - Stage 2 reply: `0` (`kFPNoErr`) + `DES_ECB(key<<1, clientRand)[8]`.

### 2.3 DHCAST128 (`uamc 0` & `AppleShare Client 3.8.8/3.9.4 uamc -4096`)
Verified directly from both `DHX UAM` (`uamc 0`, full C++ MacsBug symbols) and `AppleShare Client 3.8.8/3.9.4` (`uamc -4096`, `DHXUAM`):
- **Constants** (`uamc 0 @ 0x1a0f6` / `uamc -4096 @ 0x1dd0c`):
  - **128-bit prime `p`**: `BA 28 73 DF B0 60 57 D4 3F 20 24 74 4C EE E7 5B` (16 bytes BE)
  - **Generator `g`**: `0x07` (1 byte immediately following `p`)
  - **Client-to-Server CBC IV (`c2sIV`)**: `"LWallace"` (`4C 57 61 6C 6C 61 63 65`, `@ 0x19eea` / `0x1daba`)
  - **Server-to-Client CBC IV (`s2cIV`)**: `"CJalbert"` (`43 4A 61 6C 62 65 72 74`, `@ 0x19edc` / `0x1daac`)
- **Key Generation & Shared Secret**:
  - Private exponent `Ra` generated via Crypto++ `X917RNG` (seeded with `DES_EDE_Encryption`).
  - `Ma = g^Ra mod p`, big-endian left-zero-padded to 16 bytes (`AppendMa @ 0x1362` / `FUN_00001158`).
  - `K = Mb^Ra mod p`, big-endian left-zero-padded to 16 bytes (`GenerateKey @ 0x1734` / `FUN_00001490`). Used **directly** as the 16-byte CAST-128 key (**no MD5 hash**).
- **Stage 1 (`FPLogin 0x12`, `FUN_000007e2`)**:
  - Wire: `[0x12] | pstr(afpVersion) | pstr("DHCAST128") | pstr(userName) | [pad 0x00 to even offset] | Ma[16]`.
  - Expects `kFPAuthContinue (-5001)` with **exact 50-byte (`0x32`) reply**:
    - `[0..1]`: `ID` (BE16)
    - `[2..17]`: `Mb` (16B BE)
    - `[18..49]`: `CAST128-CBC(K, IV="CJalbert", serverNonce[16] || zeroPad[16])` (32B)
  - **CRITICAL FINDING — `VerifyReply` (`uamc 0 @ 0x1104`, `uamc -4096 @ 0x0f58`)**:
    - Decrypts `reply[18..49]` with `CAST128-CBC(K, IV="CJalbert")`.
    - Explicitly zeroes a 16-byte scratch buffer (`bzero(param_4, 16)`) and compares `decrypted[16..31]` against **16 zero bytes (`0x00 * 16`)**!
    - Although `GetSig` extracts the server's 16-byte signature during `DHXOpen`, `VerifyReply` intentionally overwrites it with zeros before comparison. If any byte in `decrypted[16..31]` is non-zero, the client aborts with `kFPUserNotAuth (-5023 / 0xffffec61)`.
    - **AfterTalk Gap**: `DHXAuth.swift:380-411` extracts `serverNonce = decrypted[0..<16]` and **never checks `decrypted[16..<32]` == 16 zero bytes**.
- **Stage 2 (`FPLoginCont 0x13`, `FUN_000007e2`)**:
  - Increments `serverNonce` by `+1` as a 128-bit big-endian integer (`AppendNonce @ 0x1252` / `FUN_00001064`).
  - Plaintext (`0x50` = 80 bytes): `(serverNonce + 1)[16] || password[64]` (zero-padded to 64 bytes).
  - Encrypts in-place with `CAST128-CBC(K, IV="LWallace")` (`FUN_0000168c`).
  - Wire (`0x54` = 84 bytes): `[0x13, 0x00] | ID[2] | ciphertext[80]`.

---

## 3. Attention Flags & `FPGetSrvrMsg` (`#93`)

### 3.1 16-bit Attention Flag Masks & Server Notifications
Verified across `AppleShare Client 3.7.4/3.8.8` (`DRVR 41 :: FUN_00000cde`, `FUN_0000103e`, `FUN_0000282e`) and `ASIP 6.2.0` (`ServerControlTimer::SendMessage @ 10137460`):

| Bit(s) / Value | Mask | Meaning | Client Behavior (`DRVR 41` 3.8.8) | Server Emission (`ASIP 6.2.0`) |
|---|---|---|---|---|
| Bit 15 | `0x8000` | Server Shutdown (`kShutDown`) | Countdown if `1..4094`; immediate dead (`flags \|= 0x40`) if `0`; cancel if `0x0FFF` | `minutes \| 0x8000` (types `1`, `4`) |
| Bit 14 | `0x4000` | Server Crash (`kServerCrash`) | State `8` (unexpected server crash alert) | Sent on unrecoverable abort |
| Bit 13 | `0x2000` | Server Message (`kServerMessage`) | Fetches `FPGetSrvrMsg` unless `flags & 0x40` (dead) or fetch already in-flight (`flags & 1`) | OR'd when `serverMsg` non-empty; standalone `0x2000` for type `5` |
| Bit 12 | `0x1000` | User Disconnect / Don't Reconnect (`kDisconnect`) | With `0x8000`: sets latched bit `flags \|= 0x10` (disconnect mode); at `min==0` sets `flags \|= 0x08` (don't auto-reconnect) | `minutes \| 0x9000` for types `2`/`3` **only when `minutes != 0x0FFF`** |
| Upper nibble `0x3` | `0x3001` | AFP 2.2+ Server Notification (`kSupportsSrvrNotify`) | If `afpVersion > 3` (`AFP2.2+`), `flags2 & 8`, and `code & 1`: calls `FUN_0000282e` → cache invalidation! | Emitted on volume/dir change notification |
| `0x0000` | `0x0000` | Session terminated / zero code | 3.8.8 sets `flags \|= 0x40` and triggers State `8` (3.7.4 did not set `0x40`) | — |
| Bits 11..0 = `0x0FFF` | `0x0FFF` | Shutdown / Disconnect Cancelled (`4095`) | Clears `flags & ~0x10`; uses **prior latched bit `0x10`** (NOT wire bit 12!) to choose State `4` (shutdown cancelled) vs State `7` (disconnect cancelled); skips custom message | **`ShutOffTimer` sends `0x8FFF` (or `0xAFFF`), NEVER `0x9FFF`**, even when cancelling a `0x9xxx` user disconnect! |
| Bits 11..0 = `0..4094` | `0x0FFF` | Countdown minutes (`0x0000..0x0FFE`) | `0` → immediate (`flags \|= 0x40`, skips `FPGetSrvrMsg` in 3.8.8!); `1..4094` → warning | Validated `0 <= minutes <= 0x0FFE` (`4094`) |

### 3.2 CRITICAL DSI Transport Finding — Client MUST Reply to `DSIAttention`!
In `AppleShare Client 3.8.8` (`mDog 128 AppleShareCFM`, `TSession::DoReadHeader` → `TSession::DoSendAttnReply @ 10003724` & `TSession::DoReadPacket @ 10000c10`):
- When the client receives a server-initiated DSI request (`header[0] == 0x00`):
  - `cmd == 1` (`DSICloseSession`): immediately sends a 16-byte **`DSICloseSession` Reply** (`DoSendCloseReply`, `flags=1, cmd=1, reqID=serverReqID`).
  - `cmd == 5` (`DSITickle`): no reply (one-way).
  - **`cmd == 8` (`DSIAttention`)**: **IMMEDIATELY calls `DoSendAttnReply(this, serverReqID)`**, transmitting a **16-byte DSI Reply packet**:
    - `[0] = 0x01` (`DSIFlagReply`)
    - `[1] = 0x08` (`DSIAttention`)
    - `[2..3] = serverRequestID` (echoed BE16)
    - `[4..15] = 0x00` (12 zero bytes: `errorCode=0, totalDataLength=0, reserved=0`)
    - Then reads the 2-byte attention code payload and invokes the `.AFPTranslator` callback!
  - Any other server-initiated DSI request (`flags == 0`, `cmd not in {1, 5, 8}`): calls `DoSendDisconnect`.
- **AfterTalk Mismatch (`Libraries/AFPProtocol/DSI/DSISession.swift:435-487`)**: AfterTalk treats `DSIAttention` as one-way and **never sends the 16-byte DSI Reply**, nor does it reply to server-initiated `DSICloseSession` (`cmd == 1`), nor does it check `header.isRequest` before dispatching `.attention`.

### 3.3 Client `FPGetSrvrMsg` (`0x26`) Polling & State Machine (`DRVR 41`)
- **Event-driven (zero polling timer)**: `DRVR 41` only issues `FPGetSrvrMsg` when triggered by a `0x2000` attention (or initial login greeting).
- **In-flight coalescing**: Sets `session->flags |= 0x01` while `FPGetSrvrMsg` is outstanding; concurrent `0x2000` attentions arriving during an in-flight fetch are dropped until completion (`0xe1c`) clears bit 0.
- **Dead-server guard (3.8.8 fix over 3.7.4)**: If `(code & 0x8000) && (code & 0x0FFF) == 0`, 3.8.8 sets `flags |= 0x40` and **skips issuing `FPGetSrvrMsg`** even if `0x2000` is set (preventing deadlock against a server that has already stopped processing commands).
- **Wire Request (6 bytes, hardcoded in both 3.7.4 and 3.8.8)**:
  - `[0..1] = 0x2600` (`FPGetSrvrMsg`, pad `0x00`)
  - `[2..3] = MessageType` (`0` = login greeting on first fetch in 3.8.8 when `flags & 4 == 0`, `1` = server message thereafter)
  - `[4..5] = 0x0001` (`MessageBitmap = bit 0` MacRoman — **never requests UTF-8 bit 1**!)
  - Reply buffer size: `0x0104` (260 bytes = 4-byte header + 1-byte length + up to 255-byte Pascal string).
- **Server-side `FPGetSrvrMsg` (`ASIP 5.0.3 @ 1006f394`, `ASIP 6.2.0 @ 1007ed58`, `ASIP 6.3.3 @ 10081614`)**:
  - Rejects `(bitmap & 0xFFFE) != 0` with `kFPBitmapErr (-5004)` (no UTF-8 bit 1 support in AFP 2.x).
  - Rejects `msgType >= 2` with `kFPParamErr (-5019)`.
  - Writes `msgType(BE16) | bitmap(BE16)`.
  - **Quirk**: ASIP does **not** check `bitmap & 1` before writing the Pascal string — even if `bitmap == 0`, it writes the message (or `0x00` if empty).
  - For `msgType == 0`: **ASIP 6.2.0/6.3.3** calls `FPSession::WantsGreeting() @ 100fe354`; if "display greeting once" is configured and `user.previousLoginDate > greetingModDate`, returns `0x00` (empty string).
  - For `msgType == 1`: returns server message Pascal string (or `0x00` if empty) and clears the pending-message flag (`ResetServerMsgPending`).

### 3.4 Exact Server Shutdown Countdown Cadence (`ASIP 6.2.0 ServerControlTimer`)
Decompiled directly from `ServerControlTimer::TimerProc @ 10137064`, `UpdateTimer @ 10137270`, `SetTimer @ 10136f18`, and `EndProcedure @ 101378a8`:
1. Immediately calls `SendMessage(minutes)` when countdown starts (and at each step).
2. Next announcement schedule (tick interval = `(minutes - nextMinutes) * 3600` ticks, where `0x0E10 = 3600` ticks = 60 seconds):
   - **`minutes >= 61`**: steps down to the **previous multiple of 60 minutes** (e.g., `135 → 120 → 60`).
   - **`11 <= minutes <= 60`**: steps down to the **previous multiple of 10 minutes** (e.g., `60 → 50 → 40 → 30 → 20 → 10`).
   - **`6 <= minutes <= 10`**: next = **`5` minutes**.
   - **`3 <= minutes <= 5`**: next = **`2` minutes**. **At `minutes <= 5`, sets global login-refusal flag (`*allowLogins = 0`) for Shutdown (`type 1`) and Sleep (`type 4`)** so new clients receive `kFPServerGoingDown (-5027)` while existing sessions drain!
   - **`minutes == 2`**: next = **`1` minute**.
   - **`minutes == 1`**: next = **`0` minutes**.
   - **`minutes == 0`**: sends final `0x8000` / `0xA000` (or `0x9000` / `0xB000`) attention, waits up to `3 × 15` ticks while draining pending messages, then invokes `EndProcedure()` to close sessions / halt server.
3. **Classic AppleShare 4.0.2 rounding (`CODE 16 :: FUN_00000a12`)**: Converts remaining seconds to minutes via `(secondsLeft + 30) / 60` (nearest-minute rounding, NOT integer truncation).

---

## 4. `FPChangePassword` (Command `36 / 0x24`) — Exact Wire Formats (`#91`)

Verified from `ASIP 5.0.3` (`1006d158`), `ASIP 6.2.0` (`1007a9e8`, `10103fe4`), `ASIP 6.3.3` (`1007d014`), `AppleShare Client 3.8.8/3.9.4` (`AppleShareClientAPI @ 100009b0`, `PACK -4096 @ 0x403f/0x4051`, `ascd 43 @ 0x2c45/0x2c57`, `uamc -4096 :: FUN_00000ba2 @ 0x0ba2`), and `RandnumUAM.pef`.

### 4.1 Common Wire Header (All UAMs)
```
Offset  Size   Field
0       1      CommandCode = 0x24 (36, FPChangePassword)
1       1      Pad = 0x00
2       1+U    UAM (Pascal string, MacRoman)
...     0..1   Pad byte (0x00) to even offset from start of command
...     1+N    UserName (Pascal string, MacRoman; server enforces 1 <= N <= 31, else -5019 kFPParamErr)
...     0..1   Pad byte (0x00) to even offset from start of command
...     var    UserAuthInfo (UAM-specific payload below)
```
*Note on AFP version requirement*: ASIP checks `afpVersion >= 1` (`AFPVersion 2.0+`); AFP 1.1 returns `kFPCallNotSupported (-5024)`.

### 4.2 Per-UAM `UserAuthInfo` & Flow

| UAM | Round Trips | Request `UserAuthInfo` Wire Layout | Reply | Notes / Binary Proof |
|---|---|---|---|---|
| **`Cleartxt passwrd`** | 1 | `oldPassword[8]` (MacRoman, NUL-padded to 8B) \|\| `newPassword[8]` (MacRoman, NUL-padded to 8B) — **16 bytes total** | Empty (`kFPNoErr` or error) | `ASIP 6.2.0 @ 1007a9e8` & `10103fe4`: passes `(authInfo, authInfo+8)` (8B + 8B) to `OAMChangeObjectKey` |
| **`Randnum exchange`** | 1 | `DES_ECB(key=newPwd[8], data=oldPwd[8])` (8B) \|\| `DES_ECB(key=oldPwd[8], data=newPwd[8])` (8B) — **16 bytes total** *(both keys **UNSHIFTED**!)* | Empty (`kFPNoErr` or error) | `ASIP 6.2.0 @ 1007a9e8`, `RandnumUAM.pef` (`FUN_10000114(..., 1)`, both encrypt `FUN_100004d4` & decrypt `FUN_10000514`). Server decrypts block 2 with stored `oldPwd` → recovers `newPwd`, then decrypts block 1 with `newPwd` and verifies equality with stored `oldPwd`. |
| **`2-Way Randnum exchange`** | **N/A — FORBIDDEN** | **DO NOT SEND `"2-Way Randnum exchange"`!** | **`kFPBadUAM (-5002)`** | `ASIP 5.0.3/6.2.0/6.3.3` (`1006d158`/`1007a9e8`/`1007d014`) explicitly accept **only** `"Cleartxt passwrd"` and `"Randnum exchange"` and throw `-5002` for `"2-Way Randnum exchange"`. Client 3.8.8 (`PACK -4096 @ 0x403f`, `ascd 43 @ 0x2c45`, `proc 128 @ 0x6b3`) falls back to `"Randnum Exchange"` (unshifted DES!). |
| **`DHCAST128`** | **2 (both use cmd `0x24`!)** | **RT 1 (Key Exchange, 18B)**: `ID = 0x0000` (BE16) \|\| `Ma = 7^Ra mod p` (16B BE, left-zero-padded)<br>**RT 2 (Password Change, 146B)**: `ID` (BE16 echoed from RT 1 reply) \|\| `CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] \|\| newPassword[64] \|\| oldPassword[64])` (144B ciphertext!) | **RT 1**: `kFPAuthContinue (-5001)` + **exact 50B (`0x32`)**: `ID[2] \|\| Mb[16] \|\| CAST128-CBC(K, IV="CJalbert", serverNonce[16] \|\| 0x00[16])`<br>**RT 2**: `kFPNoErr (0)` or AFP error | **CRITICAL (`uamc -4096 :: FUN_00000ba2 @ 0x0ba2`, `0x0d40..0x0d66`)**:<br>1. **Both round trips use command `0x24` (`FPChangePassword`)**, NOT `FPLoginCont`!<br>2. RT 1 header uses `ID = 0x0000` before `Ma[16]`.<br>3. Client strictly requires RT 1 `replyLen == 50` (`0x32`) and `VerifyReply` (`decrypted[16..31] == 0x00*16`), else aborts with `-5023`.<br>4. **ORDER IS `newPassword[64]` FIRST, THEN `oldPassword[64]`** (opposite of Cleartext!), both NUL-padded to 64 bytes (`0x40`), total plaintext `16 + 64 + 64 = 144` (`0x90`) bytes! |

### 4.3 Verified `FPChangePassword` Error Codes (`ASIP 6.2.0 __sinit_FPBase_cp @ 1018db2c` & `ChangePassword__6FPUser @ 10103fe4`)

| AFP Error Code | Hex | Symbol | Trigger Condition (Verified in Binary) |
|---:|---|---|---|
| `-5000` | `0xEC78` | `kFPAccessDenied` | OAM `-0x72be` (`OAMErrPasswordChangeDisabled` — user disallowed from changing password) |
| `-5001` | `0xEC77` | `kFPAuthContinue` | DHCAST128 Round-Trip 1 reply (`ID[2] \| Mb[16] \| enc[32]`) |
| `-5002` | `0xEC76` | `kFPBadUAM` | Unsupported UAM (including `"2-Way Randnum exchange"` on ASIP 5.0.3–6.3.3) |
| `-5019` | `0xEC65` | `kFPParamErr` | `userName.len == 0` or `> 31`, or malformed/wrong-length payload |
| `-5023` | `0xEC61` | `kFPUserNotAuth` | OAM `-0x72b0` (wrong old password / invalid user), or DHCAST128 `VerifyReply` failure |
| `-5024` | `0xEC60` | `kFPCallNotSupported` | Negotiated AFP version `< 2.0` (`AFPVersion 1.1`) or server disabled password change |
| `-5040` | `0xEC50` | `kFPPwdSameErr` | OAM `-0x72bc` (new password identical to old password) |
| `-5041` | `0xEC4F` | `kFPPwdTooShortErr` | OAM `-0x72bd` (new password shorter than server minimum length) |
| `-5042` | `0xEC4E` | `kFPPwdExpiredErr` | Returned by `FPLogin`/`FPLoginCont`; client (`PACK -4096 @ 0x0c62`) enters forced password-change flow |
| `-5045` | `0xEC4B` | `kFPPwdNeedsChangeErr` | Returned by `FPLogin`/`FPLoginCont`; client (`PACK -4096 @ 0x0c62`) enters forced password-change flow |

---

## 5. AFP 2.1 / 2.2 Server Quirks, Desktop DB & MacRoman Case-Folding

### 5.1 `FPLogin` Version Strings (`ASIP 5.0.3 / 6.2.0 / 6.3.3`)
- **ASIP 5.0.3 & 6.2.0 (`1006fadc` / `1007f708`)** accept **only** 4 exact version strings (case-insensitive ASCII):
  - `"AFP2.2"` (len 6 → internal v3)
  - `"AFPVersion 2.1"` (len 14 → internal v2)
  - `"AFPVersion 2.0"` (len 14 → internal v1)
  - `"AFPVersion 1.1"` (len 14 → internal v0)
- **ASIP 6.3.3 (`100825c4`)** adds a 5th string: `"AFP2.3"` (len 6 → internal v4).
- **Note**: None of ASIP 5.0.3–6.3.3 accept `"AFP2.0"`, `"AFP2.1"`, or `"AFPVersion 2.2"` (they return `kFPBadVersNum -5003`).

### 5.2 `FPGetSrvrInfo` Flags & Offset Layout (`ASIP 6.2.0 @ 1006ff9c`, `6.3.3 @ 10071ac0`)
- Base `ServerFlags` = **`0x805B`** (`-0x7fa5`): `SuperClient (0x8000) | SrvrNotify (0x0040) | SrvrSig (0x0010) | SrvrMsg (0x0008) | ChgPwd (0x0002) | CopyFile (0x0001)`.
- Adds `0x0004` (`DontAllowSavePwd`) → `0x805F` if disabled in prefs; adds `0x0020` (`SupportsTCP`) → `0x807B`/`0x807F` when TCP is active.
- **Positional optional offset slots**: Right after `serverName(pstr) + evenPad`, ASIP **always** reserves the 2-byte `signatureOffset` (`local_48`) followed by the 2-byte `networkAddressesOffset` (`local_44`).

### 5.3 Desktop DB Quirks (`ASIP 6.2.0`)
- `FPOpenDT` (`100805f0`): Validates `volID` and returns `DTRefNum = volID`.
- `FPGetIcon` (`1007e958`): Rejects `(short)length < 0` (i.e. `length > 32767`) with `kFPParamErr (-5019)`, and clamps `length` to `GetMaxReplySize()`.
- `FPGetIconInfo` (`1007eb14`): Rejects `(short)index < 1` with `kFPItemNotFound (-5012)`. Wire reply: `tag(4) | fileType(4) | iconType(1) | pad(1) | size(2)`.
- `FPAddIcon` (`10079a28`):
  - Enforces **`size <= 1024` (`0x400`)** → else `kFPParamErr (-5019)`.
  - Enforces **`size >= 1`** → else `kFPIconTypeErr (-5030)`.
  - Enforces `size == dataSize` → else `kFPParamErr (-5019)`.
- `FPGetAPPL` (`1007d6fc`): Rejects `(short)index < 0` with `kFPItemNotFound (-5012)`; handles `index == 0` (first/most-recent APPL) distinctly from `index >= 1` (indexed enumeration).
- `FPGetComment` (`1007dce4`) / `FPAddComment` (`100792b8`): Checks `PathType` is `1` (short) or `2` (long), else `kFPParamErr (-5019)`; enforces read/write node access rights.

### 5.4 MacRoman Case-Folding & Normalization (`ASIP 6.2.0 FastRelString @ 1018da44`, Table `s1[0x2904c]`)
Extracted directly from the 512-byte (`256 × UInt16`) collation table in `ASIP 6.2.0` (`s1[0x2904c..0x2924c]`):
1. **ASCII `0x41..0x5A` (`A-Z`) ↔ `0x61..0x7A` (`a-z`)** (26 pairs).
2. **Exact 13 Inside AppleTalk Table D-2 extended pairs**:
   - `0x80 ('Ä') ↔ 0x8A ('ä')`, `0x81 ('Å') ↔ 0x8C ('å')`, `0x82 ('Ç') ↔ 0x8D ('ç')`, `0x83 ('É') ↔ 0x8E ('é')`, `0x84 ('Ñ') ↔ 0x96 ('ñ')`, `0x85 ('Ö') ↔ 0x9A ('ö')`, `0x86 ('Ü') ↔ 0x9F ('ü')`, `0x88 ('à') ↔ 0xCB ('À')`, `0x8B ('ã') ↔ 0xCC ('Ã')`, `0x9B ('õ') ↔ 0xCD ('Õ')`, `0xAE ('Æ') ↔ 0xBE ('æ')`, `0xAF ('Ø') ↔ 0xBF ('ø')`, `0xCE ('Œ') ↔ 0xCF ('œ')`.
3. **Classic Mac OS HFS Edge Case — Non-Breaking Space (`0xCA`)**:
   - **`0xCA` (`\u00A0` MacRoman NBSP) folds EQUAL to `0x20` (`' '` ASCII space)** (`key = 0x2000`)!
4. **System 6/7 Extended Accented Pairs DO NOT Fold**:
   - The 16 accented pairs added after Macintosh 128K (`á/Á 0x87/0xE7`, `â/Â 0x89/0xE5`, `è/È 0x8F/0xE9`, `ê/Ê 0x90/0xE6`, `ë/Ë 0x91/0xE8`, `í/Í 0x92/0xEA`, `ì/Ì 0x93/0xED`, `î/Î 0x94/0xEB`, `ï/Ï 0x95/0xEC`, `ó/Ó 0x97/0xEE`, `ò/Ò 0x98/0xF1`, `ô/Ô 0x99/0xEF`, `ú/Ú 0x9C/0xF2`, `ù/Ù 0x9D/0xF4`, `û/Û 0x9E/0xF3`, `ÿ/Ÿ 0xD8/0xD9`) have **distinct collation keys** and are treated as **different characters** in Classic Mac OS HFS / AFP 2.x!

### 5.5 `FPOpenVol` (`0x18`), `FPGetVolParms` (`0x11`) & AppleShare 3.7.4/3.8.8 `FSMT 1801` Volume Icon Bug
Decompiled directly from `AppleShare Client 3.7.4` (`PACK -4096`, `FSMT 1801`, `EXFS -15072`), `AppleShare Client 3.8.8` (`FSMT 1801`, `EXFS -15072`), and `ASIP 6.2.0` (`SetupGetStatus @ 1006ff9c`, `OpenVol @ 10080d48`, `GetVolParms @ 1007f654`, `AddVolParam @ 10078050`):
1. **AppleShare 3.7.4/3.8.8 Chooser Bus Error (Error Type 1) when `FPGetSrvrInfo.volumeIconOffset == 0` on `AFP2.2`**:
   - `PACK -4096 @ 0x00000db8`: reads `volumeIconOffset = *(uint16*)(getSrvrInfo + 6)`; if `0`, stores `NULL (0x00000000)` in `(0x24, A4)`.
   - `PACK -4096 @ 0x000039c0`: loads `A2 = *(A4 + 0x24)` (`iconPtr`) before invoking `FSMT 1801` selector `0x17` (`0x0388`, `MountVolume`).
   - `FSMT 1801` (`3.7.4 @ 0x000003ce..0x00000512`, `3.8.8 @ 0x000004b0..0x000005f8`): sends `FPOpenVol(bitmap = 0x01FF)` and parses the reply (`0..1` bitmap, `2..3` attributes, `4..5` signature `== 0x0002`, `6..17` dates, `18..19` volID, `20..27` bytesFree/bytesTotal, `28..29` `nameOffset` relative to byte `2`, `30..` Pascal volume name).
   - `FSMT 1801` (`3.7.4 @ 0x0000051a..0x0000054c`, `3.8.8 @ 0x00000600..0x0000062a` & `0x000006a6`): if negotiated AFP version `>= 4` (`"AFP2.2"`), builds `FPGetVolParms(0x0600)` (and on `3.8.8`, `FPGetVolParms(0x0800)`) using a **register typo `lea (-0x2a, A2), A1`** (intended `A6`, stack frame!) followed by `move.w #0x1100, (A1)+`.
   - When `volumeIconOffset == 0`, `A2 == 0x00000000` → `A1 == 0xFFFFFFD6` → **immediate 68040 Bus Error (Error Type 1)**!
   - Authentic Apple servers (`ASIP 6.2.0` `SetupGetStatus @ 1006ff9c`) **always** emit a 256-byte `ICN#` volume icon immediately after the UAM list (`volumeIconOffset >= 0x2a`, before `serverSignature` and `networkAddresses`), so `(-0x2a, A2)` lands safely inside the client's already-parsed `FPGetSrvrInfo` RAM buffer.
2. **`ASIP 6.2.0` `AddVolParam__10AFPRequest @ 10078050` (`FPOpenVol` / `FPGetVolParms`)**:
   - Rejects `bitmap == 0` or `(bitmap & 0xF000) != 0` with `kFPBitmapErr (-5004)`.
   - Rejects AFP 2.2 bits `(bitmap & 0x0E00) != 0` (`ExtBytesFree 0x0200`, `ExtBytesTotal 0x0400`, `BlockSize 0x0800`) on sessions `< AFP2.2` with `kFPBitmapErr (-5004)`.
   - Reserves a 2-byte `nameOffset` placeholder at bit 8 (`0x0100`), writes 8-byte `ExtBytesFree` (`0x0200`), 8-byte `ExtBytesTotal` (`0x0400`), and 4-byte `BlockSize` (`0x0800`), then patches `nameOffset = replyEnd - 2` (relative to byte 2, after the bitmap) before appending the Pascal volume name.

---

## 6. Diff Table vs Current AfterTalk Codebase

Paths relative to ``.

| # | Protocol Area / Feature | Classic Mac OS Binary Truth | Current AfterTalk Location | Status | Action Required |
|---|---|---|---|---|---|
| 1 | **DSI Attention Reply (`#93`)** | `AppleShareCFM` (`mDog 128`, `10003724`) **sends 16-byte DSI Reply** (`flags=1, cmd=8, reqID=serverReqID, err=0, len=0, res=0`) immediately on receiving `DSIAttention` (and `DoSendCloseReply` for server-initiated `DSICloseSession` `cmd=1`). | `Libraries/AFPProtocol/DSI/DSISession.swift:435-487` | **MISMATCH — FIX REQUIRED** | Send 16-byte DSI Reply for `DSIAttention` (and `DSICloseSession`), and verify `header.isRequest` before dispatching `.attention`. |
| 2 | **DHCAST128 `VerifyReply` Zero-Check** | `DHX UAM` (`uamc 0 @ 0x1104`, `uamc -4096 @ 0x0f58`) verifies decrypted bytes `16..31` of Stage 1 reply are **16 zero bytes**, failing with `-5023` otherwise. | `Libraries/AFPProtocol/Authentication/DHXAuth.swift:380-411` | **MISMATCH — FIX REQUIRED** | Verify `decrypted[16..<32]` are all `0x00` (constant-time) after decrypting Stage 1 reply; fail if non-zero. |
| 3 | **DHCAST128 Server UAM** | `ASIP 6.2/6.3` supports pluggable UAM passthrough (`1007f708`); `AppleShare Client 3.8.8/3.9.4` prefers `DHCAST128` first (`10000ebc`). | `Libraries/AFPServer/AFPServerConfig.swift:273-286`, `AFPSessionHandler+Commands.swift:267-339` | **MISSING** | Add server-side `DHCAST128` UAM to `AFPServer` (prime `p`, gen `7`, `IV="CJalbert"`/`"LWallace"`, 16-byte zero pad in reply, raw key `K`). |
| 4 | **`FPChangePassword` (`#91`) — Client & Server (All UAMs)** | Cleartext (`old[8]\|new[8]`), Randnum (`DES(new,old)\|DES(old,new)` unshifted), 2-Way **must fall back to Randnum / server rejects 2-Way with `-5002`**, DHCAST128 **2-round-trip `0x24`** (`RT1: ID=0\|Ma[16]`; `RT2: ID\|CAST128-CBC(K,"LWallace",(nonce+1)[16]\|newPwd[64]\|oldPwd[64])`). | `Libraries/AFPProtocol/AFP/AFPCommands.swift:28`, `Libraries/AFPServer/AFPSessionHandler.swift:318-323`, `AFPServerCore.swift:576-578` | **MISSING** | Implement client & server `FPChangePassword` (`0x24`) for Cleartext, Randnum (with 2-Way fallback), and DHCAST128 (note **`newPwd` before `oldPwd`**!), plus restricted post-login expired-password state (`-5041/-5042/-5045`). |
| 5 | **Server Shutdown Countdown Cadence (`#93`)** | `ASIP 6.2.0` (`ServerControlTimer::TimerProc @ 10137064`): hourly >60m → every 10m (`60..10`) → `5m` (blocks new logins!) → `2m` → `1m` → `0m` (drain pause → close). Rounds `(secs+30)/60`. | `Libraries/AFPServer/AFPServerCore.swift:124, 446-520` | **MISMATCH — FIX REQUIRED** | Replace single-shot attention & `seconds/60` truncation with authentic multi-step countdown timer (`60m/10m/5m/2m/1m/0m`), block new logins at `<=5m`, and send final `0m` attention before closing. |
| 6 | **Shutdown Cancellation & Targeted User Disconnect (`#93`)** | `ASIP 6.2.0` (`10136cfc`, `10137460`): sends `0x9xxx`/`0xBxxx` for targeted user disconnect; sends **`0x8FFF`/`0xAFFF`** (bit 12 clear!) to cancel either shutdown or disconnect; client (`DRVR 41 @ 0x103e`) uses latched disconnect state. | `Libraries/AFPServer/AFPServerCore.swift:117-119, 419-430`, `Libraries/AFPProtocol/AFP/AFPServerMessage.swift:120-165` | **MISSING / MISMATCH** | Wire `cancelShutdown()` (`0x8FFF`) and targeted user disconnect (`0x9xxx`) in `AFPServerCore`; track latched disconnect state on client cancel; filter `sendServerMessage` to `isLoggedIn` sessions. |
| 7 | **Client Attention Dead-Server Guard & `0x3001` Server Notify (`#93`)** | `DRVR 41` 3.8.8 (`0x0cde`, `0x282e`): skips `FPGetSrvrMsg` when `(code & 0x8000) && (code & 0x0FFF) == 0`; dispatches `0x3001` as AFP 2.2+ Server Notification. | `Libraries/AFPProtocol/AFP/AFPClient.swift:319-388`, `DSIResponseParser.swift:134` | **MISMATCH — FIX REQUIRED** | Skip `FPGetSrvrMsg` on immediate `0`-minute shutdown (`0x8000`/`0xA000`/`0x9000`/`0xB000` with `minutes==0`); recognize `0x3001` Server Notify; guard `isShutdownCancelled` in `DSIResponseParser.swift:134` with `contains(.serverShutdown)`. |
| 8 | **`FPGetSrvrInfo` Positional Offset Parsing & Server Flags** | `ASIP 6.2/6.3` (`1006ff9c`): reserves positional `signatureOffset` and `networkAddressesOffset` slots; flags `0x805B`–`0x807F`. | `Libraries/AFPProtocol/AFP/AFPTypes.swift:127-135, 197-198`, `Libraries/AFPServer/AFPServerCore.swift:577-615` | **MISMATCH — FIX REQUIRED** | Fix `AFPServerCore` bug where `supportsServerSignature` can be advertised with `includeTCPMeta == false` (no signature bytes written); parse positional offset slots and `utf8ServerName`/`directoryNames` in `AFPTypes.swift`. |
| 9 | **MacRoman Case-Folding (`FastRelString`)** | `ASIP 6.2.0` (`s1[0x2904c]`): ASCII `A-Z`↔`a-z` + 13 Table D-2 pairs + **`0xCA` (NBSP) ↔ `0x20` (Space)**; System 6/7 accented letters (`0xE5..0xF4`, `0xD8/0xD9`) do NOT fold. | `Libraries/AFPServer/AFPSessionHandler.swift:452`, `AFPSessionHandler+Commands.swift:203-233, 355-358`, `AFPServerVolume.swift:218, 616-625`, `AFPDesktopDatabase.swift:141, 153` | **MISMATCH — FIX REQUIRED** | Use authentic MacRoman `FastRelString` folding (Table D-2 + `0xCA == 0x20`) for volume names, usernames, `AFPPathname` root/lookup, `pathToNodeID` keys, and Desktop DB `APPL` names (instead of case-sensitive `==` or Unicode `.lowercased()`). |
| 10 | **Desktop DB Limits & Client Coverage** | `ASIP 6.2.0`: `FPAddIcon` enforces `1 <= size <= 1024` (`0x400`); `FPGetIcon` rejects signed negative `length > 32767`; `FPGetIconInfo` rejects `index < 1`; `FPGetAPPL` rejects `index < 0`. | `Libraries/AFPServer/AFPDesktopDatabase.swift:16, 127`, `AFPSessionHandler+Commands.swift:518-707`, `Libraries/AFPProtocol/AFP/AFPClient.swift:1354-1444` | **MISMATCH / PARTIAL** | Enforce `size <= 1024` (`0x400`) & `size >= 1` (`iconTypeErr`) in server `FPAddIcon`, reject `length > 32767` in `FPGetIcon`; add missing client Desktop DB calls (`FPGetAPPL`, `FPGetComment`, `FPAddIcon`, `FPAddAPPL`, `FPAddComment`). |
| 11 | **UAM Negotiation & 2-Way Randnum Shift** | Client prefers `DHCAST128 > 2-Way > Randnum > Cleartext > Guest`; 2-Way shifts DES key left by 1 bit (32-bit `<< 1` ≡ per-byte `<< 1` under DES PC-1); DHCAST128 uses `p`, `g=7`, `"LWallace"`/`"CJalbert"`, raw 16B `K`, BE128 `nonce+1`. | `Libraries/AFPProtocol/AFP/AFPVersionNegotiator.swift:83-138`, `PasswordKeyPreparer.swift:29-55`, `DHXAuth.swift:23-105` | **MATCH** | Confirmed byte-for-byte compatible with Classic Mac OS clients & ASIP servers. |
| 12 | **ASP Attention (`SPFunction = 8`) & `FPGetSrvrMsg` Framing** | ASP `SPFunction=8` carries 16-bit attention in ATP `userBytes[2..3]`, replies with empty ATP `TResp` (`EOM=1, seq=0, userBytes=0`). `FPGetSrvrMsg` (`0x26`) 6-byte request + `type(2)\|bitmap(2)\|pstr` reply. | `Libraries/AFPProtocol/AppleTalk/BackgroundPacketHandlers.swift:183-240`, `ASPServer.swift:1188-1219`, `AFPCommands.swift:361-379`, `AFPSessionHandler+Commands.swift:448-464` | **MATCH** | Note minor ASIP quirk: ASIP still appends `0x00` Pascal string even when `bitmap == 0`, whereas AfterTalk omits it (spec-compliant per AFP 2.1 p. 14). |
| 13 | **Server Login Throttle & Version Check** | `ASIP 6.2.0` accepts `"AFP2.2"`, `"AFPVersion 2.1"`, `"AFPVersion 2.0"`, `"AFPVersion 1.1"` (`"AFP2.3"` in 6.3.3); resets failure counter on login. | `Libraries/AFPServer/AFPSessionHandler+Commands.swift:136, 247-249`, `DSIServer.swift:622` | **MISMATCH — FIX REQUIRED** | Populate per-client IP/endpoint key for DSI login throttle (currently `nil` → all TCP clients share bucket `0`!) and reset `loginFailures = 0` upon successful login. |
| 14 | **`FPGetSrvrInfo` Volume Icon (`AppleShare 3.7.4/3.8.8` `FSMT 1801` Bus Error)** | `ASIP 6.2.0` (`SetupGetStatus @ 1006ff9c`) always includes a 256B `ICN#` (`volumeIconOffset >= 0x2a`); `AppleShare 3.7.4/3.8.8` `FSMT 1801 @ 0x0544/0x062a` executes `lea (-0x2a, A2), A1` where `A2 = iconPtr` (NULL → Bus Error Type 1 at `0xFFFFFFD6` on `AFP2.2` if `volumeIconOffset == 0`). | `Libraries/AFPServer/AFPServerCore.swift` (`buildServerInfo`) | **FIXED** | Always emit a 256-byte `ICN#` volume icon after UAMs (`volumeIconOffset >= 0x2a`, before signature & network addresses) and chunk multi-packet `ASPGetStatus` replies. |
| 15 | **`FPOpenVol` / `FPGetVolParms` AFP 2.2 Bits (`0x0200`/`0x0400`/`0x0800`) & `nameOffset`** | `ASIP 6.2.0` (`AddVolParam @ 10078050`) supports 64-bit `ExtBytesFree` (`0x0200`) + `ExtBytesTotal` (`0x0400`) + `BlockSize` (`0x0800`) on AFP 2.2+, validates bitmap (`kFPBitmapErr -5004`), and patches `nameOffset` after bits 9..11. | `Libraries/AFPServer/AFPSessionHandler.swift` (`buildVolumeParamsResponse`) | **FIXED** | Implement `0x0200`/`0x0400`, defer `nameOffset` patching past `0x0800`, and enforce `kFPBitmapErr` validation. |
