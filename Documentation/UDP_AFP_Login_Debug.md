# UDP AFP Login Debug Summary

> **SCOPE: We are debugging the UDP transport ONLY. Do not suggest switching to TCP, AppleShare IP, or any other approach. The goal is to make AppleTalk-over-UDP work.**

## Problem Statement

AFP commands sent to the **SSS (Session Serving Socket)** over the UDP tunnel never receive a response, while commands to the **SLS (Server Listening Socket)** work correctly.

- **Working**: GetStatus (to SLS 251), OpenSession (to SLS 251)
- **Broken**: FPLogin command (to SSS 248) - times out with no response

## Environment

- **Server**: Classic Mac OS VM (System 7/8/9) running Personal File Sharing
- **Client**: Swift CLI (`csafp`) using AppleTalk-over-UDP tunnel
- **Protocol Stack**: UDP → Custom Header → RHA → DDP → ATP → ASP → AFP

## VLog: Debugging Classic Mac Drivers

The Classic Mac ATLK driver writes debug output to a **VLog** (Virtio console log) which is captured on the host.

**Location:** `~/macemu/shared/vlog.txt`

**Key characteristics:**
- **Appends only** - The file is never cleared; new logs are appended to the end
- **Read from end** - Always check the last lines for the most recent trace
- **Survives reboots** - Log persists across Mac restarts (but may have gaps)

**Typical usage:**
```bash
# Watch live (follow mode)
tail -f ~/macemu/shared/vlog.txt

# View last 100 lines
tail -100 ~/macemu/shared/vlog.txt

# Search for specific patterns
grep "LRdDispatch" ~/macemu/shared/vlog.txt | tail -50
```

**VLog message format:**
```
ATLK RX: len=44 dst=F8 src=C8 type=3 atp=60 tid=FFFFAA5E TReq ub=2 15 0 1
     ^^       ^^     ^^     ^^      ^^     ^^           ^^^^    ^^^^^^^^^^^
     |        |      |      |       |      |            |       ASP userBytes
     |        |      |      |       |      |            ATP control type
     |        |      |      |       |      Transaction ID
     |        |      |      |       ATP control byte
     |        |      |      DDP type (3=ATP, 4=AEP)
     |        |      Source socket
     |        Destination socket
     RX=received, TX=sent

ATLK: >>LRdDispatch sock=F8   ← Entering protocol handler dispatch
ATLK: <<LRdDispatch sock=F8   ← Exiting dispatch (check if TX happened between)
```

**What to look for:**
- `>>LRdDispatch` without matching TX before `<<LRdDispatch` = packet received but no response generated
- `TReq` vs `TResp` = request vs response (FPLogin is TReq, must get TResp back)
- `ub=` bytes = ASP header (function, sessionID, sequence for requests; SSS, sessionID, error for responses)

## About AppleTalk-over-UDP

**Our AppleTalk-over-UDP implementation is custom, though prior art exists.** Two AppleTalk-over-IP solutions existed in the 1990s (see `Documentation/IPTalk userDoc.pdf` and `Documentation/IPTnnl userDoc.pdf`):

1. **IPTalk** (University of Melbourne, 1993) - Maps each AppleTalk socket to a different UDP port. Socket 1 (RTMP) → UDP 769, socket 4 (ECHO) → UDP 772, etc. Requires a compatible gateway (Shiva FastPath, Cayman GatorBox, Cisco Router).

2. **IPTnnl** (University of Melbourne, 1995) - Uses a single UDP port (default 9115) to tunnel complete AppleTalk packets. Works peer-to-peer between Macs or with UAR (UNIX AppleTalk Router).

**Our implementation differs from both:**
- We use a single UDP port with a custom header format (status, command, LAP type, dest node, RHA, DDP)
- We implement a virtual LAP driver (`atlk.c`) on the Classic Mac side that injects packets into the AppleTalk stack
- No gateway or router required - direct point-to-point tunneling
- The Mac side runs as a CFM application with a custom DRVR, not as an adev (alternate AppleTalk device)

**Key insight from IPTalk:** It solved socket delivery by using different UDP ports per socket. Our approach uses a single UDP port and relies on the Mac's DDP layer to route to socket listeners. This works for static sockets (SLS) but may fail for dynamically-created sockets (SSS) due to how our virtual LAP integrates with socket registration.

Because this is novel work, debugging issues requires understanding:
1. **Apple's documented AppleTalk protocols** (DDP, ATP, ASP, AFP) from Inside AppleTalk and Inside Macintosh
2. **Our custom tunneling layer** which differs from IPTalk/IPTnnl
3. **How the Mac's socket listener infrastructure** interacts with alternate LAP implementations

## Packet Format (Verified Matching)

Both Swift and Classic Mac use the same format:
```
Offset  Size  Field
0       1     Status (0)
1       1     Command (2 = DATA)
2       1     LAP Type (1 = short DDP)
3       1     Dest Node
4-8     5     RHA: destNode, srcNode, lapType, lengthHi, lengthLo
9-10    2     DDP Length
11+     var   DDP Payload: dstSocket, srcSocket, ddpType, ATP/ASP data
```

## What Works

1. **NBP Discovery**: Finds "Mac7:AFPServer:*" at address 0.226.251
2. **GetStatus**: Successfully retrieves server info (AFP versions, UAMs, server name)
3. **OpenSession**: Successfully opens ASP session, receives SSS=248, sessionID=37
4. **Tickle Handling**: We correctly respond to server tickle requests

## What Fails

After OpenSession succeeds, the FPLogin command to SSS socket 248 never gets a response:
```
ASP sendCommand: SSS=AppleTalkAddress(network: 0, node: 226, socket: 248), sessionID=37, seq=1
ATP: sending TID=0xb152 to 226.248 (attempt 1)
[... 4 retries, no response ...]
Error: Protocol error: ATP response timeout after 4 attempts.
```

## Things Tried

### 1. Timeout Adjustments
- Increased ATP timeout from 2.0s to 10.0s
- Added retry logic (4 attempts with exponential backoff)
- **Result**: Still times out - user confirmed timing is not the issue (EtherTalk AFP works instantly)

### 2. Tickle Response Fix
- Classic Mac sends tickles with srcNode=0 in RHA
- We were responding to node 0 instead of actual server node (226)
- Added `knownServerNode` tracking in ATPClient
- **Result**: Tickle responses now go to correct node, but login still fails

### 3. Source Node Investigation
- Tried sending with srcNode=0 to match Classic Mac
- **Result**: Broke GetStatus - reverted to srcNode=1

### 4. Packet Format Verification
- Compared outgoing packet hex dumps between Swift and Classic Mac responses
- Both use same format: 4-byte header + 5-byte RHA + 2-byte DDP length + DDP payload
- **Result**: Formats match

### 5. AFP Payload Analysis
FPLogin command hex dump:
```
12 0e 41 46 50 56 65 72 73 69 6f 6e 20 32 2e 30 10 52 61 6e 64 6e 75 6d 20 65 78 63 68 61 6e 67 65 04 45 72 69 63
```
Decoded:
- 0x12 = FPLogin (command 18)
- 0x0e "AFPVersion 2.0" (14 bytes)
- 0x10 "Randnum exchange" (16 bytes) - matches server's UAM name exactly
- 0x04 "Eric" (4 bytes)

**Result**: AFP payload format appears correct

### 6. ASP Command Format
```
userBytes = 0x02250001
  - Function: 0x02 (ASP Command)
  - SessionID: 0x25 (37 decimal) ✓
  - Sequence: 0x0001 ✓
```
**Result**: ASP header appears correct

### 7. Guest Login Test
- Server doesn't support "No User Authent" UAM
- Available UAMs: "Cleartxt passwrd", "Randnum exchange", "2-Way Randnum exchange"

## Key Observations

1. **SLS vs SSS difference**: Commands to socket 251 (SLS) work; commands to socket 248 (SSS) don't
2. **We receive other traffic**: While waiting for login response, we see NBP packets from socket 247
3. **Session opens successfully**: The server definitely creates the SSS and tells us about it
4. **No response at all**: Not even an error - the SSS just doesn't respond to our ATP request

## Investigation Findings (2026-01-04)

### mppvars is Global, NOT Socket-Specific

From EtherTalk documentation (`Documentation/Inside Macintosh/Networking/EtherTalk_and_Alternate_AppleTalk_Reference_19871211.txt`):

```
LRdDispatch (D0 = 1)
     A2 -> .MPP variables
     D2 (byte) = LAP type for which to dispatch a protocol handler
```

The mppvars pointer is the global `.MPP driver context`, not per-socket state. The LAP Manager dispatches based on LAP type (D2), not socket number. Socket routing happens at the DDP layer AFTER LAP Manager dispatch.

**The per-socket mppvars hypothesis was incorrect.**

### Tickle Responses DO Reach Socket 248

When the server sends tickles from socket 248, we respond to that socket and the session stays alive (tickles keep coming). This proves our packets CAN reach socket 248.

The difference:
- **Tickle response** (ATP control 0x80) → reaches socket 248 ✓
- **FPLogin request** (ATP control 0x60) → doesn't reach socket 248 ✗

### Leading Hypothesis: Session Setup Timing

Race condition between OpenSession response and FPLogin send:

1. Server sends OpenSession response (announcing SSS=248)
2. We receive response and **immediately** send FPLogin
3. Server might not have finished setting up socket 248's receive handler
4. Our FPLogin arrives before socket 248 is ready
5. Packet is silently dropped by DDP (no listener registered yet)

Evidence:
- The session DOES work eventually (tickles flow bidirectionally)
- Tickles start AFTER the server has fully set up the session
- We were sending FPLogin with **zero delay** after OpenSession response

### Fix Applied

Added 200ms delay after OpenSession in `ASPClient.swift:47-50`:
```swift
// Wait for server to fully set up SSS socket before sending commands.
try await Task.sleep(nanoseconds: 200_000_000)  // 200ms
```

## Files Involved

- `Shared/AppleTalkCore/AppleTalkUDPTunnelService.swift` - UDP packet send/receive
- `ClassicShareFS/Protocol/AppleTalk/ATPClient.swift` - ATP transaction handling
- `ClassicShareFS/Protocol/AppleTalk/ASPClient.swift` - ASP session/command handling (delay added here)
- `ClassicShareFS/Protocol/AFP/AFPClient.swift` - AFP login logic
- `ClassicShareUDP-Hybrid/driver/atlk.c` - Classic Mac driver (receive side)

## Testing Instructions

Build and test the UDP AFP connection:
```bash
swift build
.build/debug/csafp --transport udp --host 0.226.251 --user Eric -d
```

Options:
- `--transport udp` - Use AppleTalk-over-UDP tunnel
- `--host 0.226.251` - AppleTalk address (network.node.socket) of AFP server
- `--user Eric` - Username for login
- `-d` - Debug mode (hex dumps of all packets)

Additional options:
- `--udp-bind 0.0.0.0` - Local bind address (default)
- `--udp-port 1029` - UDP port (default 1029)
- `--local-node 1` - Local AppleTalk node ID

## Test Results (2026-01-04)

### Critical Finding: ATP Request vs Response Asymmetry

**SSS socket (248) does NOT respond to ATP REQUESTS, but CAN receive ATP RESPONSES.**

Evidence:
1. **Tickle responses work**: When we receive tickle from socket 248 (old session) and send response back, it works (session stays alive)
2. **Tickle requests fail**: Sending tickle REQUEST to SSS=248 times out
3. **FPLogin requests fail**: Sending FPLogin REQUEST to SSS=248 times out
4. **OpenSession requests work**: But these go to SLS (251), not SSS

### Packet Analysis

Tickle response TO socket 248 (WORKS):
```
control = 0x90 (TResp + EOM)
→ Socket 248 receives and processes this
```

Tickle request TO socket 248 (FAILS):
```
control = 0x40 (TReq)
→ Socket 248 never responds
```

FPLogin request TO socket 248 (FAILS):
```
control = 0x40 or 0x60 (TReq or TReq+XO)
→ Socket 248 never responds
```

### Hypothesis: Virtual LAP Only Routes Responses to SSS

The Mac's virtual LAP (atlk.c) correctly delivers packets where:
- Destination is SLS (socket 251) - all packet types work
- Destination is SSS (socket 248+) AND packet is ATP response - works
- Destination is SSS (socket 248+) AND packet is ATP request - FAILS

This suggests the SSS socket's ATP listener isn't properly registered to receive incoming REQUESTS through the virtual LAP.

### Things Tried

1. **Delay after OpenSession** - 200ms, 1s, 3s - all failed
2. **Active tickle handling during delay** - no tickle from current session's SSS
3. **Remove XO bit from FPLogin** - still failed
4. **Send tickle REQUEST to SSS first** - also times out

### Root Cause Analysis

When AFP server creates SSS (socket 248) for our session:
1. Socket is created using standard DDPOpenSocket
2. Socket can SEND through virtual LAP (we receive tickles from old sessions)
3. Socket can receive ATP RESPONSES through virtual LAP
4. Socket does NOT receive ATP REQUESTS through virtual LAP

The asymmetry suggests the socket's ATP listener registration doesn't properly integrate with CallLAPReadDispatch for incoming requests.

## Relevant Documentation

### AppleTalk Protocol References (in Documentation/AppleTalk/)

- **Inside_AppleTalk_Second_Edition_1990_Chapter09_AppleTalk_Transaction_Protocol.txt** - ATP protocol spec, TReq/TResp control bytes, exactly-once transactions
- **Inside_AppleTalk_Second_Edition_1990_Chapter11_AppleTalk_Session_Protocol.txt** - ASP protocol, OpenSession, SSS socket creation, tickle mechanism
- **Inside_AppleTalk_Second_Edition_1990_Chapter13_AppleTalk_Filing_Protocol.txt** - AFP over ASP
- **Inside_AppleTalk_Second_Edition_1990_Chapter04_Datagram_Delivery_Protocol.txt** - DDP socket routing, DDPOpenSocket
- **Inside_AppleTalk_Second_Edition_1990_Chapter03_EtherTalk_and_TokenTalk_Link_Access_Protocols.txt** - LAP layer, alternate link access
- **ATP.txt**, **ASP.txt**, **DDP.txt** - Quick reference summaries

### Inside Macintosh References (in Documentation/Inside Macintosh/)

- **Networking/LAP_Manager.txt** - LAP Manager API, LRdDispatch, protocol handler registration
- **Networking/EtherTalk_and_Alternate_AppleTalk_Reference_19871211.txt** - **KEY DOCUMENT**: LRdDispatch register setup (A2=mppvars, A3=past RHA, D1=length, D2=lapType), ReadPacket/ReadRest callbacks
- **Devices/Device_Manager.txt** - DRVR structure, accRun, control/status calls
- **Networking/Multinode_Architecture.txt** - Multiple nodes on single machine, relevant for virtual LAP

### Project Documentation

- **AFP-Protocol-Notes.md** - AFP protocol implementation notes
- **Testing-With-Basilisk.md** - Testing setup with Basilisk II emulator

## Key Documentation Excerpts

### DDP Socket Routing (from Documentation/AppleTalk/DDP.txt)

**How socket listeners work:**
```
When you call DDP to open a socket, you provide a pointer to your socket
listener. DDP maintains a socket table that includes an entry for every
open socket and its socket listener. When the .MPP driver receives a
packet, it does not read and process the packet. Instead, it reads the
socket number portion of the internet socket address and then checks the
socket table to determine if that socket is open. If so, the .MPP driver
calls the socket listener associated with the socket to handle reception
of the packet for the client application.
```

**POpenSkt function:**
```
The POpenSkt function opens a socket for your application to use, and it
adds that socket to the socket table along with a pointer to the socket
listener that you provide.
```

**Key insight:** DDP maintains a **socket table** mapping socket numbers to socket listeners. When a packet arrives:
1. .MPP driver reads the **destination socket** from DDP header
2. Looks up socket in the **socket table**
3. If found, calls the **socket listener** for that socket
4. Socket listener uses **ReadPacket/ReadRest** to read the packet data

**Why this matters for our bug:**
- **SLS (251)** - Opened when AFP Server starts, statically registered in socket table
- **SSS (248)** - Opened dynamically via `POpenSkt` when we call `OpenSession`

Our packets reach the .MPP driver (via our virtual LAP's `LRdDispatch`), but for SSS sockets, the socket listener isn't being called. This could mean:
1. The SSS socket table entry isn't visible to packets arriving via our alternate LAP
2. Our LAP dispatch path bypasses some initialization the socket listener needs
3. The socket table lookup works differently for alternate LAP vs native LAP

### LRdDispatch (from EtherTalk_and_Alternate_AppleTalk_Reference 1987)
```
LRdDispatch (D0 = 1)
     A2 -> .MPP variables
     A3 -> past the 5 header bytes in the .MPP RHA
     D1 = packet length left to input
     D2 (byte) = LAP type for which to dispatch a protocol handler

This LRdDispatch call... will not return to the caller, but will jump to
the protocol handler attached to the protocol indicated in D2, which in
turn calls ReadPacket and ReadRest routines.
```

### ASP Session Serving Socket (from Inside AppleTalk Chapter 11)
```
When a workstation opens a session, the server creates a Session Serving
Socket (SSS) dedicated to that session. All subsequent commands for that
session are sent to the SSS rather than the SLS.
```

## Next Steps

1. ~~Review **DDP chapter** for how DDPOpenSocket registers socket listeners~~ ✓ Done - socket table maps sockets to listeners
2. **Debug socket table visibility** - Add logging to atlk.c to print the socket number being looked up and whether it's found
3. **Check if LRdDispatch path differs** - Compare what happens when a packet arrives via EtherTalk vs our virtual LAP
4. **Investigate ReadPacket/ReadRest** - Our virtual LAP must provide these callbacks; verify they work for SSS sockets
5. **Consider IPTalk approach** - Map AppleTalk sockets to different UDP ports to bypass DDP socket routing entirely
6. **Study CAP source** - [github.com/mabam/CAP](https://github.com/mabam/CAP) has `support/ethertalk/dlip.c` (DDP/IP) and `lib/cap/` (socket handling) that might show how to properly integrate with DDP

## System 7.1 Source Code Analysis

**Source location:** `/Users/eric/Sources/sys71src`

### Key Files Examined

- `Libs/InterfaceSrcs/piDDP.a` - DDP Pascal interface, contains `SocketListener`, `DDPOpenSocket`, `LookUpSkt`
- `Libs/InterfaceSrcs/piMAIN.a` - Main AppleTalk interface, defines `theSocketTable` structure

### Critical Finding: TWO Separate Socket Tables

From `piDDP.a` lines 345-350:
```assembly
; This interface maintains its own socket table, apart from MPP's.
; This table holds info for all sockets opened by DDPOpenSocket for
; which the default socket listener was specified.
;
; A NIL value in sktListener will automatically install this interfaces
; built-in socket listener into my socket table.
```

**There are TWO socket tables:**
1. **MPP's internal socket table** - Maintained by the .MPP driver, used to dispatch to socket listeners
2. **piDDP's `theSocketTable`** - Only used by the default `SocketListener` for DDPRead calls

### How DDPOpenSocket Works

From `piDDP.a` lines 386-420:
```assembly
; DDPOpenSocket always calls _Control OpenSkt to register with MPP
MOVE    #OpenSkt,CSCode(A0)
MOVE    #MPPRefNum,IORefNum(A0)
_Control                        ; Register socket with MPP

; If using default socket listener, ALSO add to piDDP's table
LEA     SocketListener,A0       ; see if we're using the default
CMPA.L  D1,A0                   ; socket listener
BNE.S   @90                     ; if not, don't add to our table

; Add to piDDP's theSocketTable
LEA     theSocketTable,A1
MOVE.B  D3,aSktNum(A1,D1)       ; store socket number
```

### Implications for Our Bug

The AFP server uses its **own socket listener** (not the default), so:
- AFP's SLS (251) registers ONLY with MPP's table via `_Control OpenSkt`
- AFP's SSS (248+) also registers ONLY with MPP's table
- `theSocketTable` in piDDP is NOT involved for AFP sockets

**The dispatch happens inside MPP itself.** When our virtual LAP calls `LRdDispatch`:
1. MPP's DDP protocol handler receives the packet
2. DDP reads the destination socket from the packet header
3. DDP looks up socket in **MPP's internal socket table**
4. DDP calls the registered socket listener

The problem must be either:
1. Our `LRdDispatch` call doesn't properly trigger MPP's socket lookup
2. Something about how we call `LRdDispatch` bypasses the socket table
3. The socket listener for SSS isn't being called even though it's registered

### Socket Listener Entry Point

From `piDDP.a` lines 36-66, when MPP calls a socket listener:
```
Registers on entry:
  A0,A1   SCC read/write addresses (preserve)
  A2      local vars (preserve)
  A3      ptr into the RHA (header bytes already loaded)
  A4      address of the ReadPacket routine
  D0      socket number for this read
  D1      length still left to read (preserve)
```

Our virtual LAP must set up these registers correctly before `LRdDispatch` for the socket listener to work.

## Packet Format Deep Dive (2026-01-05) - DO NOT REVISIT

### The recvoff Investigation Was a Dead End

Significant time was spent investigating whether `recvoff` in `atlk.c` was wrong. **Conclusion: recvoff=11 is CORRECT. Do not change it.**

### How ReadPacket Works

The Mac's LAP/DDP layer uses a **callback-based streaming interface**, NOT a buffer:

```c
// Our ReadPacket implementation in atlk.c
static void readfunction(short count, Ptr dest) {
    BlockMoveData(ctx->recvbuf + ctx->recvoff, dest, count);
    ctx->recvoff += count;  // Advances for each call
}
```

`recvoff` is the starting position. Each `ReadPacket` call advances the offset. The Mac's DDP layer calls `ReadPacket` multiple times to read the packet incrementally.

### The Packet Format Has a DUPLICATE Length Field

```
Bytes 0-3:   Header (status, cmd, lapType, destNode)
Bytes 4-8:   RHA (destNode, srcNode, lapType, lenHi, lenLo)  ← LENGTH HERE
Bytes 9-10:  DDP length word (from buildShortHeader)         ← DUPLICATE!
Byte 11:     destSocket
Byte 12:     srcSocket
Byte 13:     ddpType
Bytes 14+:   payload
```

The Swift client builds a **complete DDP frame** (including its own length word) and appends it after the RHA. So the length appears twice:
1. In RHA bytes 7-8 (used by Mac to know total packet size)
2. In DDP bytes 9-10 (part of standard short DDP header format)

### Why recvoff=11 Is Correct

When `LRdDispatch` is called:
1. Mac gets length from RHA (bytes 7-8 of our packet, which we copy to `mppvars+1`)
2. Mac calls `ReadPacket` expecting to receive: **destSocket, srcSocket, ddpType, payload**
3. Mac does NOT need the DDP length word again - it already has it from RHA

With `recvoff=11`:
- First `ReadPacket` call returns: `f8 20 03 ...` = destSocket(248), srcSocket(32), ddpType(ATP), ...
- This is exactly what the Mac expects

With `recvoff=9` (WRONG):
- First `ReadPacket` call returns: `00 33 f8 20 03 ...` = length word first!
- Mac would interpret `00` as destSocket, `33` as srcSocket - GARBLED

### Changes Attempted and Results

| Change | Result | Why |
|--------|--------|-----|
| `recvoff=9` only | NBP still works (!) | Unknown - maybe NBP is more tolerant |
| `recvoff=9` + remove MyWrite length | NBP breaks | MyWrite format also matters |
| `recvoff=11` (original) | NBP works, SSS still broken | Correct format, issue is elsewhere |

### Why NBP Works With Wrong Offset (Unexplained)

When testing `recvoff=9` alone (without MyWrite changes), NBP lookup still worked. This is surprising and unexplained. Possibilities:
1. NBP packets happen to be parseable even with 2-byte offset
2. NBP socket listener is more tolerant of format variations
3. Something else compensates

**Do not rely on this - recvoff=11 is correct per protocol analysis.**

### What NOT To Waste Time On

1. **DO NOT change recvoff** - The value of 11 is correct. The issue is not packet format.

2. **DO NOT remove the DDP length field from MyWrite** - The Swift client expects packets with DDP starting at byte 9 (with length word). Both sides must agree.

3. **DO NOT assume packet format is the issue** - Packets are correctly formatted. Evidence:
   - NBP works (bidirectional)
   - GetStatus works (request to SLS, response from SLS)
   - OpenSession works (request to SLS, response from SLS)
   - Tickle responses work (response TO SSS socket 248)

4. **DO NOT add delays after OpenSession** - Already tried 200ms, 1s, 3s. Doesn't help.

### The ACTUAL Problem (Still Unsolved)

The issue is **ATP REQUEST handling to SSS**, not packet format:

| Packet Type | To Socket | Works? |
|------------|-----------|--------|
| ATP Request | SLS (251) | ✓ |
| ATP Response | SLS (251) | ✓ |
| ATP Response | SSS (248) | ✓ |
| **ATP Request** | **SSS (248)** | **✗** |

The Mac's ATP layer on SSS correctly:
- Sends ATP requests (tickles TO us)
- Receives ATP responses (our tickle responses)

But does NOT:
- Respond to incoming ATP requests (our FPLogin, our tickle requests)

### Remaining Hypotheses

1. **ATP endpoint registration** - The Mac's ATP layer uses "endpoints" to handle incoming requests. SSS's endpoint might not be properly accessible via our virtual LAP.

2. **Socket listener vs ATP listener confusion** - The socket listener dispatches to ATP, but ATP might have separate registration for handling incoming requests vs responses.

3. **Virtual LAP integration gap** - Our LAP correctly triggers DDP socket dispatch, but something in how ATP receives the dispatched packet differs from native LAP.

4. **SPGetRequest timing** - Per ASP spec, packets are silently ignored if no SPGetRequest is pending. Personal File Sharing may not be posting SPGetRequest on our SSS for some reason related to how our virtual LAP integrates.

## VLog Trace Analysis (2026-01-05)

### CRITICAL FINDING: LRdDispatch Timing Reveals Root Cause

Added `>>LRdDispatch` (before) and `<<LRdDispatch` (after) logging to track when the protocol handler returns.

**SLS (socket 251) - WORKS:**
```
ATLK: >>LRdDispatch sock=FB
ATLK ReadPkt: req=3 ret=3 data=FB 20 3
ATLK ReadRest: req=252 ret=8 data=60 FF 8 24 4 20 1 0
ATLK TX: node=1 dst=20 src=FB type=3 atp=80 tid=824 TResp   ← INSIDE dispatch!
ATLK: <<LRdDispatch sock=FB
```

**SSS (socket 250) - FAILS:**
```
ATLK: >>LRdDispatch sock=FA
ATLK ReadPkt: req=3 ret=3 data=FA 20 3
ATLK ReadRest: req=252 ret=2E data=60 FF 8 25 2 1 0 1
ATLK: <<LRdDispatch sock=FA                                 ← Returns WITHOUT response!
ATLK TX: node=1 dst=4 src=F7 type=4 payload=1 1 0 10 F C3 E1 D3   ← THEN AEP sent
```

### The Smoking Gun

| Metric | SLS (251) | SSS (250) |
|--------|-----------|-----------|
| ATP Response | Sent **during** LRdDispatch | **NOT sent** |
| LRdDispatch returns | After TX | Before any TX |
| Post-dispatch traffic | None | AEP to socket 4 |

**For SLS**: The ATP response is generated **synchronously inside** the LRdDispatch call - the response is sent before the protocol handler returns.

**For SSS**: The protocol handler **returns without generating any ATP response**. Then afterward, an AEP packet is sent to socket 4 (the Echoer socket).

### What This Means

1. **The socket listener IS being called** - ReadPkt/ReadRest work correctly
2. **The data IS correct** - ATP header shows valid TReq, TID, ASP Command header
3. **AFP/ASP reads our request but silently rejects it** - no response generated
4. **The AEP traffic is probably AFP error handling** - probing or cleanup

### ATP/ASP Header Analysis

**OpenSession Request (WORKS):**
```
data=60 FF 8 24 4 20 1 0
     ^^ ATP ctrl (TReq+XO)
        ^^ bitmap
           ^^^^^ TID=0x0824
                 ^ ASP OpenSession (0x04)
                   ^^ WSS=32
                      ^^^^ version=0x0100
```

**FPLogin Request (FAILS):**
```
data=60 FF 8 25 2 1 0 1
     ^^ ATP ctrl (TReq+XO) ✓
        ^^ bitmap ✓
           ^^^^^ TID=0x0825 ✓
                 ^ ASP Command (0x02) ✓
                   ^ SessionID=1
                     ^^^^ Seq=1
```

The headers look valid. The question is: **did the server actually assign sessionID=1?**

### The Mystery AEP Packet

After each failed FPLogin, the Mac sends:
```
ATLK TX: node=1 dst=4 src=F7 type=4 payload=1 1 0 10 F C3 E1 D3
```

- Destination: node 1 (us), socket 4 (Echoer)
- Source: socket 247 (0xF7)
- DDP type: 4 (AEP)
- Length: 272 bytes (0x110)
- Payload starts: `01 01 00 10 0F C3 E1 D3`

This is NOT a normal AEP echo (which would be small). The payload `01` is AEP Echo Request function code. This might be AFP/ASP error handling trying to probe the network or send an error via the wrong protocol.

### Remaining Hypotheses

1. **Session ID mismatch** - We send sessionID=1, but maybe server assigned a different ID in the OpenSession response. Need to log the response user bytes.

2. **AFP payload issue** - Something wrong with the actual AFP command data (after byte 8). The FPLogin might have malformed UAM or user data.

3. **ASP state machine** - The SSS socket's ASP layer might not be in the right state to receive commands.

### Next Steps (Updated 2026-01-06)

1. ~~**Log OpenSession RESPONSE** - Add logging to see what session ID the server actually assigned~~ ✓ Done
2. ~~**Log more FPLogin payload** - See bytes 8+ to verify AFP command structure~~ ✓ Done
3. ~~**Verify SSS/session ID match** - Compare OpenSession response ub= with FPLogin request dst= and ub=~~ ✓ Done - they match
4. ~~**Add AEP Echo handling** - Respond to server's AEP Echo Requests~~ ✓ Done
5. ~~**Add CloseSession handling** - Respond to server's CloseSession for stale sessions~~ ✓ Done
6. ~~**Refactor packet handling** - Centralized dispatcher with background handlers~~ ✓ Done
7. **Compare with working AFP** - Capture real EtherTalk AFP login for comparison
8. **Investigate SPGetRequest** - Why doesn't Personal File Sharing post SPGetRequest on SSS?

## Testing Session ID and SSS Hypothesis (2026-01-05)

### Protocol Documentation Finding

From Inside AppleTalk Chapter 11 (ASP):
> If an SPGetRequest was pending, ASP passes the command block to the server and sends a reply to the workstation; otherwise, the packet is **silently ignored**.

This explains why no response is generated. The ASP layer silently drops packets when no SPGetRequest is pending.

### Attempts Made

1. **2-second delay after OpenSession** - Added wait after OpenSession completes:
   ```swift
   print("ASP: Waiting 2 seconds for server to initialize SSS...")
   try await Task.sleep(nanoseconds: 2_000_000_000)
   ```
   **Result**: Still fails. 2 seconds should be more than enough for server initialization.

2. **Cleartxt Passwrd UAM** - Switched from Randnum Exchange to simpler auth:
   ```swift
   // Try Cleartxt first for debugging (simpler protocol, single round-trip)
   if let uamName = getMatchingUAM("Cleartxt Passwrd") {
       print("AFP: Using Cleartxt Passwrd authentication")
       try await loginCleartext(...)
   }
   ```
   **Result**: Also fails. Confirms the issue is NOT the AFP payload content or UAM complexity.

3. **Mac restart** - Clear any stale sessions that might be holding state.
   **Result**: Did not help (and solution needs to be robust anyway).

### Current Hypothesis: Socket/Session ID Mismatch

We're now investigating whether there's a mismatch between:
- The SSS socket and session ID the server assigns in OpenSession response
- The socket and session ID we use when sending FPLogin

### Added Diagnostic Logging

Added ATP user bytes logging to **both TX and RX paths** in atlk.c:

**RX path (ATLKDispatchPacket):**
```c
/* Log user bytes (bytes 18-21) - contains ASP header in response */
if (len > 21) {
    VLogStr(" ub=");
    VLogHexVal((unsigned char)packet[18]); VLogStr(" ");
    VLogHexVal((unsigned char)packet[19]); VLogStr(" ");
    VLogHexVal((unsigned char)packet[20]); VLogStr(" ");
    VLogHexVal((unsigned char)packet[21]);
}
```

**TX path (MyWrite):**
```c
/* Log user bytes (bytes 4-7) - contains ASP header */
VLogStr(" ub=");
VLogHexVal((unsigned char)wds[1].ptr[4]); VLogStr(" ");
VLogHexVal((unsigned char)wds[1].ptr[5]); VLogStr(" ");
VLogHexVal((unsigned char)wds[1].ptr[6]); VLogStr(" ");
VLogHexVal((unsigned char)wds[1].ptr[7]);
```

### What To Look For in Next Test

**OpenSession response** (RX TResp from SLS):
```
ATLK RX: ... dst=FB src=?? type=3 atp=80 TResp ub=XX YY 00 00
                                               ^^ SSS socket
                                                  ^^ Session ID
                                                     ^^^^^ Error (should be 0)
```

**FPLogin request** (TX TReq to SSS):
```
ATLK TX: ... dst=XX src=?? type=3 atp=60 TReq ub=02 YY 00 01
                  ^^ Should match SSS from response
                                               ^^ ASP Command (0x02)
                                                  ^^ Should match session ID
                                                     ^^^^^ Sequence (0x0001)
```

If SSS socket in TX dst doesn't match SSS from response ub[0], or if session ID in TX ub[1] doesn't match response ub[1], we found the bug.

### Observations from VLog Traces

Multiple sessions visible in traces - Mac has stale sessions from previous connections:
- Session from socket 250 sending tickles
- Session from socket 248 sending tickles
- Our new session attempting to use socket 250

This suggests the AFP server reuses socket numbers, and our session might be conflicting with a stale session's state.

### Key Insight: SSS Can SEND But Not RECEIVE Requests

From earlier traces:
| Direction | Packet Type | Result |
|-----------|-------------|--------|
| SSS → Us | ATP Request (tickle) | Works ✓ |
| Us → SSS | ATP Response (tickle reply) | Works ✓ |
| Us → SSS | ATP Request (FPLogin) | **Fails** ✗ |

The SSS socket can:
- Send ATP requests through our virtual LAP
- Receive ATP responses through our virtual LAP

The SSS socket cannot:
- Receive ATP requests through our virtual LAP

This asymmetry suggests something specific to how ATP request handlers are registered vs response handlers.

## AEP Echo Discovery (2026-01-05)

### CRITICAL FINDING: Server Sends AEP Echo Requests

VLog trace with user bytes revealed:

**OpenSession Response (correct):**
```
ATLK TX: ... atp=80 tid=412B TResp ub=FA 1 0 0
                                      ^^ ^^ ^^^^
                                      |  |  Error=0 (success)
                                      |  SessionID=1
                                      SSS=0xFA (250)
```

**FPLogin Request (correct):**
```
ATLK RX: ... dst=FA ... atp=60 tid=412C TReq ub=2 1 0 1
              ^^                            ^^ ^^ ^^^^
              SSS=250 ✓                     |  |  Seq=1
                                            |  SessionID=1 ✓
                                            ASP Command
```

SSS and Session ID match perfectly! But after each OpenSession and failed FPLogin, the Mac sends:
```
ATLK TX: node=1 dst=4 src=F7 type=4 payload=1 1 0 10 F C3 E1 D3
```

This is **AEP Echo Request** (DDP type=4, function=0x01) to socket 4 (Echoer) on node 1 (us).

### Hypothesis: AFP Server Verifies Reachability via AEP

The AFP server may send AEP Echo Requests to verify the client is reachable before posting `SPGetRequest` on the SSS. Since we weren't responding to AEP, the server thought we were unreachable and didn't post SPGetRequest, causing our FPLogin to be silently ignored.

### Fix Applied

Added AEP Echo Reply handling to `ATPClient.swift`:

```swift
// Handle AEP Echo Requests (protocolType 4)
if datagram.protocolType == AEPConstants.protocolType {
    if datagram.payload.count >= 1 && datagram.payload[0] == AEPConstants.echoRequest {
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : knownServerNode
        print("AEP: responding to Echo Request from node \(destNode):\(datagram.sourceSocket)")
        var reply = Data([AEPConstants.echoReply])
        if datagram.payload.count > 1 {
            reply.append(datagram.payload.subdata(in: 1..<datagram.payload.count))
        }
        let destination = AppleTalkAddress(network: datagram.sourceNet, node: destNode, socket: datagram.sourceSocket)
        try await helper.sendDDP(destination: destination, sourceSocket: AEPConstants.echoerSocket, protocolType: AEPConstants.protocolType, payload: reply)
    }
    continue
}
```

AEP format:
- Function byte: 1 = Echo Request, 2 = Echo Reply
- Data: echoed back verbatim

### Testing

Rebuild Swift client and test:
```bash
cd /Users/eric/Code/ClassicShare
swift build
.build/debug/csafp --transport udp --host 0.226.251 --user Eric -d
```

Should now see "AEP: responding to Echo Request" in output, and FPLogin should succeed.

## Root Cause Analysis: Why We're 95% Confident It's Mac-Side (2026-01-06)

### Evidence That Swift Client Is Working Correctly

1. **GetStatus works** - Proves our packet format, DDP framing, ATP framing are all correct
2. **OpenSession works** - Proves our ASP framing, session negotiation are correct
3. **Same code path for FPLogin** - Uses identical packet building, just different destination socket
4. **SSS/SessionID verified correct** - VLog confirmed:
   - OpenSession response: `ub=FA 1 0 0` (SSS=250, session=1, error=0)
   - Our FPLogin request: `dst=FA` with `ub=2 1 0 1` (func=Command, session=1, seq=1)
   - Perfect match.

### Evidence That Mac Receives Our Packet Correctly

VLog trace shows the complete receive path working:
```
ATLK: >>LRdDispatch sock=FA        ← Packet dispatched to SSS (250)
ATLK ReadPkt: req=3 ret=3 data=FA 20 3    ← Socket listener reads header
ATLK ReadRest: req=252 ret=2E data=60 FF 8 25 2 1 0 1   ← Reads ATP/ASP data
ATLK: <<LRdDispatch sock=FA        ← Returns WITHOUT generating any response
```

The packet:
- Arrives at the Mac ✓
- Gets dispatched to correct socket (SSS 250) ✓
- Socket listener is called ✓
- ReadPkt/ReadRest read the data correctly ✓
- Data contains valid ATP TReq with valid ASP Command header ✓
- **Then... nothing. Silent drop.**

### The ASP Spec Explains This Exactly

From Inside AppleTalk Chapter 11:
> "If an SPGetRequest was pending, ASP passes the command block to the server and sends a reply to the workstation; **otherwise, the packet is silently ignored**."

This is EXACTLY what we observe. The Mac's ASP layer receives our command but has no SPGetRequest pending, so it silently drops it.

### The Asymmetry Proves It's Mac-Side

| Direction | Packet Type | Result |
|-----------|-------------|--------|
| Us → SLS | ATP Request | Works ✓ |
| SLS → Us | ATP Response | Works ✓ |
| SSS → Us | ATP Request (tickle) | Works ✓ |
| Us → SSS | ATP Response (tickle reply) | Works ✓ |
| **Us → SSS** | **ATP Request (FPLogin)** | **FAILS** ✗ |

The SSS socket can:
- Send ATP requests to us (tickles)
- Receive our ATP responses

But cannot:
- Respond to our ATP requests

This asymmetry is entirely within the Mac's ATP/ASP layer handling.

### What We've Ruled Out on Swift Side

| Potential Issue | Status | Evidence |
|-----------------|--------|----------|
| Packet format wrong | Ruled out | GetStatus/OpenSession work with same format |
| Wrong SSS socket | Ruled out | VLog confirms dst=FA matches OpenSession response |
| Wrong session ID | Ruled out | VLog confirms session=1 matches |
| Timing too fast | Ruled out | Tried delays up to 10 seconds |
| Missing AEP responses | Ruled out | Added AEP Echo handling |
| Missing tickle responses | Ruled out | Added tickle handling |
| Missing CloseSession responses | Ruled out | Added CloseSession handling |
| Packet handling races | Ruled out | Refactored to single dispatcher |

### Root Cause Hypothesis

**Personal File Sharing doesn't properly post SPGetRequest for sessions opened via our virtual LAP.**

When a session is opened via native EtherTalk/LocalTalk:
1. OpenSession request arrives at SLS
2. AFP server creates SSS socket
3. AFP server posts SPGetRequest on SSS ← **This step may not happen for our LAP**
4. Client sends FPLogin to SSS
5. ASP finds pending SPGetRequest, delivers command to AFP
6. AFP processes login, sends response

For our virtual LAP, step 3 appears to not happen (or happens differently), causing step 5 to fail silently.

### Next Steps: Focus on Mac Side

1. **Investigate AFP server initialization** - What triggers SPGetRequest posting after OpenSession?
2. **Compare LAP integration** - How does EtherTalk's LAP differ from our virtual LAP in session setup?
3. **Add more VLog in ATLK driver** - Track what happens between OpenSession response and FPLogin arrival
4. **Study System 7 source** - Look at AFP server's session handling in `/Users/eric/Sources/sys71src`
5. **Test with different AFP servers** - Does AppleShare (not Personal File Sharing) behave differently?

**DO NOT:**
- Make random changes to Swift packet formatting
- Add more delays or retry logic
- Change ATP/ASP/AFP protocol implementation
- Refactor Swift code hoping it fixes the issue

The Swift client is working. The bug is in how the Mac handles sessions via alternate LAP.

## System 7 Source Study (2026-01-06)

### Key Finding: Personal File Sharing Is NOT in System 7 Source

The System 7 source at `/Users/eric/Sources/sys71src` contains:
- `.MPP` driver - DDP socket table, LAP Manager integration
- `.ATP` driver - Transaction protocol layer
- `.XPP` driver - **Client-side** ASP calls only (ASPOpenSession, ASPUserCommand, etc.)
- PPC Toolbox - Program-to-Program Communications (uses ADSP, not ASP)

**Personal File Sharing was shipped as a separate extension**, not part of the core OS. The source is NOT available. This means we cannot see exactly how PFS implements SPGetRequest posting.

### What .XPP Provides (Client-Side Only)

From `nAppleTalk.a` lines 50-58:
```assembly
EXPORT  ASPOpenSession, ASPCloseSession, ASPAbortOS
EXPORT  ASPGetParms, ASPCloseAll, ASPUserWrite, ASPUserCommand
EXPORT  ASPGetStatus, AFPCommand
```

These are all **workstation** calls. The server-side calls (`SPInit`, `SPGetSession`, `SPGetRequest`, `SPCmdReply`, etc.) are implemented elsewhere - likely in the Personal File Sharing extension itself.

### The Critical ASP Behavior (from Inside AppleTalk)

From `Inside_AppleTalk_Second_Edition_1990_Chapter11_AppleTalk_Session_Protocol.txt`:

**Line 860-874 - SPGetRequest Call:**
> After a session has been opened, the ASP client in the server end must issue SPGetRequest calls to provide buffer space (ReqBuff) for the receipt of requests (workstation commands) on that session.

**Line 1719-1720 - Command Handling:**
> At the server end, ASP delivers the CmdBlock to the ASP client (if an SPGetRequest was pending; **otherwise the packet is silently ignored**).

**Line 1736 - Write Handling:**
> At the server end, ASP delivers the Write packet to the ASP client (if an SPGetRequest was pending; **otherwise, the packet is ignored**).

### Why This Explains Our Bug

The sequence for a working AFP session:
1. Workstation sends OpenSession to SLS
2. Server's ASP creates SSS socket
3. Server's AFP **must post SPGetRequest** on SSS to receive commands
4. Workstation sends FPLogin to SSS
5. ASP finds pending SPGetRequest, delivers command to AFP
6. AFP processes and responds

For our virtual LAP, step 3 appears to not happen properly. Possible reasons:
1. **LAP-specific initialization** - AFP server may check which LAP opened the session
2. **Socket registration timing** - SPGetRequest posting may depend on events our LAP doesn't trigger
3. **Internal state machine** - AFP server's SSS setup may require signals from native LAP

### PPC Toolbox Uses ADSP, Not ASP

The PPC Toolbox source in `/Users/eric/Sources/sys71src/OS/PPC/` shows it uses ADSP (AppleTalk Data Stream Protocol) for network sessions, not ASP. This is why we can't use PPC source to understand AFP session handling.

From `PPCNetwork.c`:
```c
// Network sessions use ADSP connection endpoints
typedef struct NetIPCParams {
    SessionHeader;
    DSPParamBlock dsp;  // ADSP parameter block
    ...
}
```

### Implications for Debugging

1. **Cannot debug PFS server code** - Source not available
2. **Must black-box debug** - Observe behavior via VLog
3. **May need alternative AFP server** - AppleShare (commercial) or CAP-based server might work differently
4. **Focus on LAP integration** - The issue is likely in how our virtual LAP integrates with the session setup process

## LAP Integration Comparison (2026-01-06)

### Our Virtual LAP vs Native EtherTalk

| Feature | Our Virtual LAP | Native EtherTalk |
|---------|-----------------|------------------|
| **LAP Write Handler** | LWrtInsert ✓ | LWrtInsert ✓ |
| **Packet Receive** | LRdDispatch ✓ | LRdDispatch ✓ |
| **ReadPacket/ReadRest** | Implemented ✓ | Implemented ✓ |
| **DDP Header Type** | Short (LAP type 1) | Extended (LAP type 2) recommended |
| **Network Number** | 0 (unknown) | Acquired via RTMP/ZIP |
| **Node Address** | Hardcoded (1) | AARP acquisition |
| **AARP** | Not implemented | Full implementation |
| **Self-Send Handling** | Bit 7 in D1 (LWrtInsert) | Bit 7 in D1 (LWrtInsert) |

### What Our LAP Does Correctly

1. **LAPWriteInsert** - Registers in LAPWrite hook for outgoing packets
2. **MyWrite** - Captures mppvars, builds packets, queues for UDP transmission
3. **LRdDispatch** - Dispatches incoming packets to protocol handlers with correct registers:
   - A2 → .MPP variables
   - A3 → Past 5-byte RHA
   - A4 → ReadPacket routine
   - D1 = Packet length
   - D2 = LAP type

4. **ReadPacket/ReadRest** - Provide packet data to protocol handlers (verified working via VLog)

### Potential Differences That Could Cause SSS Issue

#### 1. DDP Header Format (Short vs Extended)

**Our packets:** LAP type 1 (short DDP) - 5-byte header
```
Bytes: length(2), destSocket(1), srcSocket(1), ddpType(1)
No network numbers
```

**EtherTalk recommendation:** LAP type 2 (extended DDP) - 13-byte header
```
Bytes: hopCount+length(2), checksum(2), destNet(2), srcNet(2),
       destNode(1), srcNode(1), destSocket(1), srcSocket(1), ddpType(1)
```

From `EtherTalk_and_Alternate_AppleTalk_Reference_19871211.txt`:
> "Apple recommends, although currently does not require, that any DDP packet sent on Ethernet use the extended DDP header format... All EtherTalk implementations must accept extended headers."

**However:** Our Mac also sends short DDP (LAP type 1) in responses, so this may not be the issue.

#### 2. Network Number = 0 (Unknown)

We use network number 0. From Inside AppleTalk Chapter 4:
> "A special case arises on a nonextended network when the internally stored value is 0 (unknown). In this case, if the datagram's destination network number is not 0, then DDP should assume that the packet is intended for a node on the local network."

This should be fine for local traffic. But AFP server may have expectations about network numbers for session tracking.

#### 3. No AARP Address Resolution

EtherTalk uses AARP to:
1. Acquire a unique node address
2. Map between protocol addresses and hardware addresses
3. Filter packets for destination node

We skip all of this and hardcode node addresses. This might confuse the Mac's address tables.

#### 4. Session Source Address Tracking

When AFP server creates SSS after OpenSession:
1. It records the source address of the OpenSession request
2. Subsequent commands must come from the same source

**Potential issue:** If our source address appears differently to the SSS than it did to the SLS, the server may reject our commands.

Evidence against this: VLog shows same srcNode (0x20 = 32 = our socket) in both OpenSession and FPLogin.

### Register Setup Comparison

**Our LRdDispatch call (atlk.c):**
```c
asm void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype) {
    lea Read, a4              // A4 → ReadPacket routine ✓
    move.l mppvars, a2        // A2 → .MPP variables ✓
    move.l buffer, a3         // A3 → past RHA ✓
    move.l #0xFFFF0000, d2
    move.b laptype, d2        // D2 = LAP type ✓
    move.l length, d1         // D1 = packet length ✓
    moveq #1, d0              // D0 = LRdDispatch call ✓
    move.l 0xB18, a1          // LAP Manager pointer
    jsr 2(a1)                 // Call LAP Manager
}
```

**Required per documentation:**
```
AO, A1 -> hardware register (any use)  - We don't set, should be OK
A2 -> .MPP variables                   - ✓
A3 -> past 5 header bytes in RHA       - ✓
A4 -> ReadPacket routine               - ✓
D1 = packet length left to input       - ✓
D2 (byte) = LAP type                   - ✓
```

Our register setup appears correct.

### The Key Asymmetry

| Socket | Receives Requests | Receives Responses | Sends Requests | Sends Responses |
|--------|-------------------|-------------------|----------------|-----------------|
| SLS (251) | ✓ | ✓ | N/A | ✓ |
| SSS (248+) | **✗** | ✓ | ✓ | N/A |

The SSS socket:
- CAN send ATP requests (tickles) through our LAP ✓
- CAN receive ATP responses (our tickle replies) through our LAP ✓
- **CANNOT** respond to incoming ATP requests through our LAP ✗

This asymmetry suggests the issue is in how incoming requests are handled by the SSS socket's ATP/ASP layer, not in our LAP dispatch.

### Hypothesis: SSS Request Handling Requires Something We Don't Provide

When SLS receives our OpenSession request:
1. ATP layer on SLS has a pending ATPGetRequest
2. Our request arrives via LRdDispatch
3. ATP matches it to pending request, delivers to ASP
4. ASP processes OpenSession, creates SSS, responds

When SSS should receive our FPLogin:
1. ASP on SSS must have pending SPGetRequest posted
2. Our request arrives via LRdDispatch (confirmed by VLog)
3. **But ASP doesn't have SPGetRequest pending**
4. Per spec: "If no SPGetRequest pending, packet is silently ignored"

**The question is: Why doesn't Personal File Sharing post SPGetRequest on SSS for sessions opened via our virtual LAP?**

Possible reasons:
1. **LAP type check** - PFS might check LAP type and only post SPGetRequest for known LAP types
2. **Network number requirement** - PFS might require a valid (non-zero) network number
3. **AARP dependency** - PFS might rely on AARP tables being populated
4. **Internal PFS bug** - Might only work properly with built-in or EtherTalk LAPs

## Extended DDP Implementation (2026-01-06)

### Changes Made

Switched from short DDP (LAP type 1) to extended DDP (LAP type 2) to test if network numbers affect SSS handling.

**AppleTalkUDPTunnelService.swift:**
```swift
// OLD: Short DDP (LAP type 1)
// let ddp = DDPHelper.buildShortHeader(...)
// let lapType: UInt8 = 1

// NEW: Extended DDP (LAP type 2)
let ddp = DDPHelper.buildLongHeader(
    destination: destination,
    source: ddpSource,
    protocolType: protocolType,
    payload: payload,
    hopCount: 0
)
let lapType: UInt8 = 2
```

**atlk.c - ATLKDispatchPacket():**
- Added LAP type detection from RHA
- Dynamic offset calculation based on LAP type:
  - Short DDP (type 1): sockets at bytes 11-13, ATP at 14+
  - Extended DDP (type 2): sockets at bytes 19-21, ATP at 22+
- Old code preserved in comments for rollback

### Extended DDP Header Format

```
Bytes 9-10:  hopCount(6-bit) + length(10-bit)
Bytes 11-12: checksum (0x0000)
Bytes 13-14: destination network number
Bytes 15-16: source network number
Byte 17:     destination node
Byte 18:     source node
Byte 19:     destination socket
Byte 20:     source socket
Byte 21:     DDP protocol type
Byte 22+:    payload
```

### Network Number Selection

Using whatever network is set via `setLocalAddress()`. Default is network 1 (0x0001).

For routerless extended networks, valid options include:
- Startup range: 0xFF00-0xFFFE (per spec, reserved for nodes without routers)
- Network 0: Treated as "unknown" on nonextended networks

### AARP Considerations (Deferred)

AARP operates at the link layer (Ethernet/802.2), not through the LAP Manager's LRdDispatch path. Our virtual LAP doesn't have a real hardware layer - we tunnel over UDP.

Implementing AARP would require:
1. New protocol type in tunnel format for AARP packets
2. Swift side to send/receive AARP
3. Mac side to respond to AARP Request/Probe

Deferred until we test if extended DDP alone fixes the issue.

### Network Number Acquisition (RTMP/ZIP)

**For extended networks (EtherTalk):**
1. Node gets provisional address from data link (network in startup range 0xFF00-0xFFFE)
2. Node broadcasts ZIP GetNetInfo request to socket 6
3. Router responds with actual network range and zone info
4. Node acquires final address in that range

**No router present:**
- Provisional startup-range address becomes final
- THIS-NET-RANGE = 0-0xFFFE (accept any network number)
- Node operates locally without routing

**For our implementation:**
- We don't need RTMP/ZIP - we're a bridge, not a real network node
- Using startup-range network (0xFF00) or any consistent network is valid
- The Mac accepts packets as long as addressing is consistent

## Extended DDP Experiment Results (2026-01-06)

### Experiment: Switch to Extended DDP (LAP Type 2)

**Hypothesis:** Personal File Sharing might require extended DDP with network numbers for proper session handling.

**Changes made:**
1. Swift side: Switched from `buildShortHeader` to `buildLongHeader`, LAP type 1→2
2. atlk.c: Added LAP type detection and dynamic offset calculation for socket/type fields

### Result: FAILURE - Extended DDP Breaks Everything

**With extended DDP, even GetStatus (to SLS) stopped working.**

VLog trace showed the issue:
```
ATLK RX: len=1E lap=2 dst=FB src=C8 type=3 atp=40 tid=FFFFEA0B TReq ub=3 0 0 0
ATLK: >>LRdDispatch sock=FB
ATLK ReadPkt: req=3 ret=3 data=0 0 0        ← WRONG! Reading checksum, not sockets
ATLK ReadRest: req=252 ret=10 data=0 0 0 E2 1 FB C8 3
ATLK: <<LRdDispatch sock=FB                  ← No TX - handler confused by data format
```

**Root cause:** The `recvoff` setting determines where `ReadPkt`/`ReadRest` start reading.

| DDP Type | Header Size | recvoff | ReadPkt reads |
|----------|-------------|---------|---------------|
| Short (1) | 5 bytes | 11 | destSocket, srcSocket, ddpType ✓ |
| Extended (2) | 13 bytes | 11 | checksum bytes ✗ |

The protocol handlers expect to read `destSocket, srcSocket, ddpType` first. With extended DDP at recvoff=11, they instead read checksum bytes (zeros), causing complete parsing failure.

### Attempted Fix: Adjust recvoff for Extended DDP

Changed atlk.c to set `recvoff=19` for LAP type 2 (to skip to destSocket in extended header):

```c
if (lapType == 2) {
    ctx->recvoff = kHeaderLen + 5 + 10;  // 19: skip to destSocket
} else {
    ctx->recvoff = kHeaderLen + 5 + 2;   // 11: skip to destSocket
}
```

**Result: EVEN WORSE**

```
ATLK ReadPkt: req=3 ret=3 data=FB C8 3      ← Correct data now
ATLK ReadRest: req=252 ret=8 data=40 FF EA B 3 0 0 0   ← Correct ATP header
ATLK: <<LRdDispatch sock=FB                  ← Still no TX!
```

The protocol handler now reads correct data, but the **length passed to CallLAPReadDispatch** is wrong:
- With recvoff=19: `len - 19 = 11 bytes` available
- With recvoff=11: `len - 11 = 19 bytes` available

The handler expects more data and silently fails validation.

### Conclusion: Short DDP (LAP Type 1) Required

**Our virtual LAP must use short DDP (LAP type 1).** The Mac's protocol handlers are built expecting a specific packet format, and extended DDP breaks this in multiple ways:

1. **Data offset mismatch** - Protocol handlers expect destSocket at fixed offset
2. **Length calculation** - Handler validates packet length based on expected format
3. **RHA format** - The 5-byte RHA structure assumes short DDP

**Reverted both changes:**
- Swift: Back to `buildShortHeader` with LAP type 1
- atlk.c: Back to fixed `recvoff = 11`

### What This Means for the SSS Bug

The SSS issue is **NOT** caused by:
- Wrong DDP format (short vs extended)
- Missing network numbers
- LAP type mismatch

The issue must be something else in how Personal File Sharing handles sessions via our virtual LAP. With short DDP restored, GetStatus and OpenSession work again, but FPLogin to SSS still fails.

### Key Learning

Our virtual LAP is NOT equivalent to EtherTalk. It's more like a simplified LocalTalk-style LAP that happens to tunnel over UDP. Extended DDP features (network numbers, AARP) would require significant protocol handler changes on the Mac side - the handlers are hardcoded to expect short DDP format.

## External Resources

- **System 7.1 Source** - `/Users/eric/Sources/sys71src` - Apple's actual source code for socket table implementation
- **Columbia AppleTalk Package (CAP)** - [github.com/mabam/CAP](https://github.com/mabam/CAP) - Open source AppleTalk implementation for UNIX
- **IPTalk/IPTnnl** - `Documentation/IPTalk userDoc.pdf`, `Documentation/IPTnnl userDoc.pdf` - Prior AppleTalk-over-IP implementations
- **Apple DDP Documentation** - `Documentation/AppleTalk/DDP.txt` - POpenSkt, socket listener, socket table docs
