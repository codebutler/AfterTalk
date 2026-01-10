# ClassicShare UDP - Hybrid Architecture

This document explains the architecture of ClassicShare UDP, a virtual AppleTalk network driver that tunnels AppleTalk over UDP/IP.

## Overview

ClassicShare UDP uses a **hybrid architecture** with two components:

1. **Driver** (ADEV/ATLK/DRVR code resources) - Handles AppleTalk via LAP Manager
2. **App** (Classic 68K application) - Handles UDP via Open Transport

They communicate via **shared memory queues** registered through **Gestalt**.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                              SYSTEM HEAP                                     │
│                                                                              │
│  ┌────────────────────────────────────────────────────────────────────────┐ │
│  │ ADEV (adev.c) - "ClassicShare UDP"                                     │ │
│  │ • Appears in Network control panel                                     │ │
│  │ • Entry point that tells system about our ATLK                         │ │
│  └────────────────────────────────────────────────────────────────────────┘ │
│                              │                                               │
│                              ▼                                               │
│  ┌────────────────────────────────────────────────────────────────────────┐ │
│  │ ATLK (atlk.c) - AppleTalk Link Access Protocol handler                 │ │
│  │ • AInstall: Allocates SharedQueues, registers Gestalt, installs DRVR   │ │
│  │ • AShutdown: Cleanup                                                   │ │
│  │ • MyWrite: Called by AppleTalk to send → writes to outQueue            │ │
│  │ • Registers with LAP Manager for packet dispatch                       │ │
│  └────────────────────────────────────────────────────────────────────────┘ │
│                              │                                               │
│                              ▼                                               │
│  ┌────────────────────────────────────────────────────────────────────────┐ │
│  │ DRVR (drvr.c) - RAM Driver ".CSUDP"                                    │ │
│  │ • accRun fires every tick (1/60th second)                              │ │
│  │ • Polls inQueue for received packets                                   │ │
│  │ • Dispatches to AppleTalk via CallLAPReadDispatch()                    │ │
│  └────────────────────────────────────────────────────────────────────────┘ │
│                              │                                               │
│                              ▼                                               │
│  ┌────────────────────────────────────────────────────────────────────────┐ │
│  │ SharedQueues (in system heap, found via Gestalt 'CSUP')                │ │
│  │ ┌─────────────────────────────┐ ┌─────────────────────────────┐        │ │
│  │ │ outQueue[16]                │ │ inQueue[16]                 │        │ │
│  │ │ Driver writes → App reads   │ │ App writes → Driver reads   │        │ │
│  │ │ (AppleTalk → UDP)          │ │ (UDP → AppleTalk)           │        │ │
│  │ └─────────────────────────────┘ └─────────────────────────────┘        │ │
│  └────────────────────────────────────────────────────────────────────────┘ │
│                              ▲                                               │
└──────────────────────────────│───────────────────────────────────────────────┘
                               │ Gestalt('CSUP') returns pointer
                               │
┌──────────────────────────────│───────────────────────────────────────────────┐
│                              │         APPLICATION HEAP                      │
│  ┌───────────────────────────▼────────────────────────────────────────────┐ │
│  │ ClassicShareUDP App                                                    │ │
│  │ • Initializes Open Transport                                           │ │
│  │ • Binds UDP socket to port 1029                                        │ │
│  │ • Polls Gestalt to find SharedQueues                                   │ │
│  │ • Main loop:                                                           │ │
│  │   - Reads outQueue → sends via OTSndUData (broadcast)                  │ │
│  │   - Receives via OTRcvUData → writes to inQueue                        │ │
│  │ • SIOUX console for debug output                                       │ │
│  └────────────────────────────────────────────────────────────────────────┘ │
└──────────────────────────────────────────────────────────────────────────────┘
                               │
                               ▼
                     ┌─────────────────┐
                     │   UDP Network   │
                     │   Port 1029     │
                     │   (broadcast)   │
                     └─────────────────┘
```

---

## Why This Architecture?

### The Problem

We want to use **Open Transport** for UDP networking because:
- MacTCP is old and complex (trap-based API)
- OT is modern, better supported on System 7.5+
- OT has cleaner socket-like API

But Open Transport **cannot be used from driver context**:

| Aspect | Driver (DRVR/ATLK) | Application |
|--------|-------------------|-------------|
| Runs at | Interrupt/deferred task time | Application time |
| Heap | System heap | App heap |
| A5 world | None | Valid |
| Can call | Limited traps | Any trap |
| OT usable? | **NO** | **YES** |

Open Transport requires:
- `InitOpenTransport()` - needs app context
- Valid A5 world for globals
- Event loop for async callbacks
- App heap for allocations

### The Solution

Split the work:
- **Driver**: Handles AppleTalk (LAP Manager designed for interrupt time)
- **App**: Handles Open Transport UDP (requires application context)
- **SharedQueues**: Bridge between them via shared memory

---

## Gestalt IPC Mechanism

### Why Gestalt?

Classic Mac OS has no modern IPC (no pipes, no message queues, no signals). We use **Gestalt** to share a pointer between driver and app.

### Why Driver Registers (Not App)?

**Critical insight**: Gestalt callbacks must reside in **system heap**.

- Driver code resources are loaded into system heap at boot → callback works
- App code lives in application memory → callback would fail with error -5553

Therefore: **Driver allocates SharedQueues and registers Gestalt. App looks it up.**

### Implementation

```c
/* In driver (atlk.c) - runs at AInstall time */
static struct SharedQueues *gSharedQueues = NULL;

static pascal OSErr GestaltCSUP(OSType selector, long *response) {
    if (gSharedQueues && gSharedQueues->magic == 'CSUP') {
        *response = (long)gSharedQueues;
    } else {
        *response = 0;
    }
    return noErr;
}

// In AInstall:
gSharedQueues = (struct SharedQueues *)NewPtrSysClear(sizeof(struct SharedQueues));
gSharedQueues->magic = 'CSUP';
NewGestalt('CSUP', GestaltCSUP);
```

```c
/* In app (ClassicShareUDP.c) - just looks up the pointer */
long response;
err = Gestalt('CSUP', &response);
if (err == noErr && response != 0) {
    gQueues = (struct SharedQueues *)response;
    if (gQueues->magic == 'CSUP') {
        // Found it!
    }
}
```

### Startup Order Flexibility

The app polls Gestalt every 2 seconds if not found initially. This allows:
- Starting app before selecting driver in Network control panel
- Restarting app without restarting Mac

---

## SharedQueues Structure

```c
#define kMaxPackets 16
#define kMaxPacketSize 600
#define kGestaltCSUP 'CSUP'

struct PacketEntry {
    short length;           /* 0 = empty slot */
    unsigned char data[kMaxPacketSize];
};

struct SharedQueues {
    long magic;             /* 'CSUP' to verify valid */
    short outHead;          /* Driver writes here */
    short outTail;          /* App reads from here */
    short inHead;           /* App writes here */
    short inTail;           /* Driver reads from here */
    struct PacketEntry outQueue[kMaxPackets];  /* Driver -> App (send) */
    struct PacketEntry inQueue[kMaxPackets];   /* App -> Driver (receive) */
};
```

### Ring Buffer Semantics

- **outQueue** (driver → app): Driver writes at `outHead`, app reads from `outTail`
- **inQueue** (app → driver): App writes at `inHead`, driver reads from `inTail`
- Slot with `length == 0` is empty
- Both queues are fixed-size (16 slots × 600 bytes)

### Overflow Behavior

If queue is full, packets are **silently dropped**. No crash, no memory growth.

---

## Component Details

### ADEV (adev.c)

- **Type**: Code resource `'adev'` ID 2
- **Purpose**: Appears in Network control panel
- **Contains**: Just returns name "ClassicShare UDP" and unique ID

### ATLK (atlk.c)

- **Type**: Code resource `'atlk'` ID 2
- **Purpose**: Main AppleTalk Link Access Protocol implementation

Key functions:
- `AInstall`: Allocates SharedQueues, registers Gestalt, installs DRVR
- `AShutdown`: Cleanup
- `MyWrite`: Called by AppleTalk to send packets → writes to outQueue
- `LAPWriteInsert/Remove`: Registers with LAP Manager

### DRVR (drvr.c)

- **Type**: RAM driver ".CSUDP"
- **Purpose**: Timer-driven polling of inQueue

Key behavior:
- `accRun` fires every tick (set via `dCtlDelay = 1`)
- Polls `inQueue` for received packets
- Dispatches to AppleTalk via `CallLAPReadDispatch()`

### App (ClassicShareUDP.c)

- **Type**: Classic 68K application (NOT CFM)
- **Purpose**: Open Transport UDP networking

Key behavior:
- Initializes OT via glue libraries (OpenTransport.o, etc.)
- Binds UDP endpoint to port 1029
- Polls Gestalt to find SharedQueues
- Main loop: reads outQueue → sends UDP, receives UDP → writes inQueue
- SIOUX console for debug output

---

## Data Flow

### Sending (Mac → Network)

```
AppleTalk calls MyWrite()
    ↓
MyWrite() writes to outQueue[slot]
    ↓
App's main loop polls outQueue
    ↓
App calls OTSndUData() to broadcast
    ↓
UDP packet sent to 255.255.255.255:1029
```

### Receiving (Network → Mac)

```
UDP packet arrives on port 1029
    ↓
App's OTRcvUData() receives it
    ↓
App writes to inQueue[slot]
    ↓
DRVR's accRun polls inQueue
    ↓
DRVR calls CallLAPReadDispatch()
    ↓
AppleTalk processes the packet
```

---

## Why Polling? (accRun timer)

### The Problem

SharedQueues is "dumb memory" - there's no signaling mechanism. When the app writes to inQueue, how does the driver know?

### Why Not Interrupt-Driven?

AVPN (the reference implementation) uses MacTCP which has async completion callbacks. When a UDP packet arrives, MacTCP calls `ReadCompletion()` directly - interrupt-driven.

Our architecture can't do this because:
- Open Transport runs in the app, not the driver
- The app and driver are separate entities with no direct signaling
- Classic Mac OS has no IPC with signaling (no pipes, no signals)

### The Solution

The driver uses `accRun` - a Device Manager timer callback:

```c
d->dCtlFlags |= dNeedTimeMask;
d->dCtlDelay = 1;  // Fire every tick (1/60th second)
```

Every tick, `accRun` checks if there's data in inQueue. This is cheap:
- Just read `queue[slot].length`, compare to 0
- Very low overhead
- Standard pattern in classic Mac OS

---

## CodeWarrior Build

All components built with **CodeWarrior** (not THINK C, not Retro68).

### App Project

Libraries needed:
- `OpenTransport.o` (68K glue)
- `OpenTransportApp.o` (68K glue)
- `OpenTptInet.o` (68K glue)
- `SIOUX.68K.Lib` (console output)
- `MathLib68K` (for printf)

**Important**: The app is **classic 68K** (not CFM), but uses OT via static glue libraries. The glue uses Mixed Mode Manager to call into CFM OT libraries at runtime.

### Driver Project

Use AVPN `.proj` files as template. They have type/creator `MMPR/CWIE` (CodeWarrior format).

Build produces:
- ADEV code resource
- ATLK code resource
- DRVR code resource

Combined into single extension file.

---

## Lessons Learned

### Gestalt Callbacks Must Be in System Heap

Error -5553 (`gestaltLocationErr`) means the callback function is in app memory. Only code resources loaded at boot (ADEV/ATLK/DRVR) can register Gestalt callbacks.

### Open Transport Requires Application Context

OT needs:
- `InitOpenTransport()` from app context
- Valid A5 world
- Event loop (`WaitNextEvent`)

Cannot use OT from driver/INIT/interrupt context.

### CodeWarrior OT Glue Libraries

The `.o` files (OpenTransport.o, etc.) are **glue**, not the actual OT code. They let classic 68K code call into CFM OT libraries via Mixed Mode Manager.

### SIOUX Requires Event Handling

SIOUX console window needs `SIOUXHandleOneEvent()` called in the event loop, otherwise the window freezes (even though the system stays responsive).

### printf Pulls in SANE

Using `printf`/`sprintf` links in floating-point support (SANE), causing link errors for `num2dec`/`dec2str`. Fix: add MathLib68K to project.

### Classic Mac OS Has No Real IPC

No pipes, no message queues, no signals, no shared memory with signaling. The only options are:
- Gestalt (key-value store, no signaling)
- Apple Events (app-to-app only)
- Shared memory with polling (what we use)

---

## File Locations

```
ClassicShareUDP-Hybrid/
├── app/
│   ├── ClassicShareUDP.c    # Main app source
│   └── SharedQueues.h       # Shared structure definitions
├── driver/
│   ├── adev.c               # ADEV entry point
│   ├── atlk.c               # ATLK LAP handler
│   ├── atlk.h               # Context structure
│   ├── drvr.c               # RAM driver
│   └── driver2.2/           # InstallRAMDriver utilities
└── AGENTS.md                # This file
```

---

## Usage

1. Install driver extension in Extensions folder
2. Restart Mac
3. Select "ClassicShare UDP" in Network control panel (triggers AInstall)
4. Run ClassicShareUDP app
5. App finds SharedQueues via Gestalt, starts UDP networking
6. AppleTalk over UDP is operational

**Note**: If app is not running, outQueue fills up (16 packets) then packets are silently dropped. No crash, but AppleTalk won't work.

---

## Current Debugging Status (2026-01-10)

### What Works (Updated 2026-01-10)

| Feature | Status | Notes |
|---------|--------|-------|
| NBP Lookups | ✅ Works | `list-servers` command finds the Mac |
| GetStatus | ✅ Works | Returns server info, AFP version, UAMs |
| OpenSession | ✅ Works | ASP session opens, SSS assigned |
| Tickles | ✅ Works | Server sends keep-alives, we respond |
| FPLogin | ✅ Works | Server returns challenge (2-Way Randnum) |
| FPLoginCont | ⚠️ Auth fails | -5023 user not authenticated (DES encryption issue) |

### Mac Configuration (Verified)

- **User**: "Eric" exists in Users & Groups
- **Password**: "password" (8 chars)
- **File Sharing**: ON, all permissions enabled
- **Guest**: `<Guest>` user exists but server doesn't advertise "No User Authent" UAM
- **Supported UAMs**: Cleartxt passwrd, Randnum exchange, 2-Way Randnum exchange

### FPLogin Issue Details

**Symptom**: FPLogin commands reach the Classic Mac's Session Socket (SSS=250), `LRdDispatch` returns 0 (success), but AFP (Personal File Sharing) never responds.

**What the logs show**:
```
ATLK RX: len=70 ... dst=0xFA src=0xC8 type=0x3 atp=0x70 tid=0x66CD TReq ub=0x2 0x1 0x0 0x1 ASP=Command AFP=Login
ATLK: >>LRdDispatch sock=0xFA
ATLK ReadPkt: req=3 ret=3 data=0xFA 0xC8 0x3
ATLK ReadRest: req=594 ret=56 data=0x70 0xFF 0x66 0xCD 0x2 0x1 0x0 0x1
ATLK: <<LRdDispatch sock=0xFA result=0x0   <-- Dispatch succeeds!
```

But there's NO `ATLK TX:` line after dispatch - AFP doesn't generate a response.

**Key observation**: The server IS alive on the session socket because it sends Tickles:
```
ATLK TX: node=0x1 dst=0xC8 src=0xFA type=0x3 atp=0x40 tid=0x21C TReq ub=0x5 0x1 0x0 0x0
```

### Hypotheses Tested

| Hypothesis | Result |
|------------|--------|
| Deferred task context needed | ❌ Crashed (function pointer invalid in code resource) |
| accRun interrupt context | ⚠️ Packets dispatch OK, no crash, but still no response |
| Wrong user/password | ❌ Mac config verified correct |
| Packet format wrong | ❓ Format looks correct per AFP spec |

### What's Different from GetStatus/OpenSession

| Request | Socket | Handler | Response |
|---------|--------|---------|----------|
| GetStatus | SLS (251) | ASP layer itself | ✅ Yes |
| OpenSession | SLS (251) | ASP layer itself | ✅ Yes |
| FPLogin | SSS (250) | AFP via ASP callback | ❌ No |

**Insight**: GetStatus and OpenSession are handled synchronously by the ASP layer at the SLS. FPLogin goes to the SSS where ASP passes it to AFP's socket listener, but AFP doesn't respond.

### Critical Test Result (2026-01-10)

**AFP works over real Ethernet AppleTalk!**

Test performed:
1. Mac OS 7 VM: Changed AppleTalk from "ClassicShare UDP" to "Ethernet"
2. Mac OS 9 VM: Opened Chooser → AppleShare → Selected "Mac7"
3. Logged in as "Eric" with password "password"
4. **Volume mounted successfully!**

**Conclusion**: Personal File Sharing is configured correctly. The FPLogin failure is specific to our UDP tunnel driver, not the Mac configuration or AFP server.

### What's Different About Our Driver?

Since real AppleTalk works but our tunnel doesn't, the issue must be in how we deliver packets to AFP. Possible causes:

1. **Packet data not fully accessible**: Maybe AFP's socket listener can't read all the data through our ReadPacket/ReadRest implementation

2. **RHA/MPP vars format wrong**: The 5-byte RHA we copy to mppvars+1 might be incorrect

3. **LAP type mismatch**: We use lapType=1, real Ethernet uses lapType=3 (or different)

4. **Timing/context issue**: Even though dispatch returns 0, AFP might need something else to trigger command processing

### Failed Experiments (DO NOT REPEAT)

#### recvoff = 9 (BREAKS EVERYTHING)

**Date**: 2026-01-10
**Hypothesis**: Socket listener needs the DDP length word, so change recvoff from 11 to 9.
**Result**: BROKE GetStatus (list-servers fails). The socket listener does NOT expect the length word.

**Why it fails**: With recvoff=9, ReadPacket returns:
- Byte 0-1: Length word (0x00 0x3D)
- Byte 2: destSocket (0xFA)
- Byte 3: srcSocket (0xC8)

The socket listener interprets byte 0 as destSocket, byte 1 as srcSocket - everything shifts by 2 bytes and parsing fails completely.

**Correct behavior**: recvoff=11 skips the length word. ReadPacket returns:
- Byte 0: destSocket
- Byte 1: srcSocket
- Byte 2: ddpType
- Byte 3+: ATP header and payload

This works for GetStatus and OpenSession. The FPLogin problem is UNRELATED to recvoff.

### What We Know For Certain

1. **Packet format is correct**: GetStatus and OpenSession work, proving our packet assembly and dispatch are correct for those commands.

2. **AFP receives FPLogin**: LRdDispatch returns 0 (success), meaning the socket listener was called.

3. **AFP is alive on SSS**: Server sends Tickles from socket 250, proving AFP's session management is working.

4. **Real AppleTalk works**: Mac OS 9 → Mac7 over Ethernet succeeds with same user/password.

5. **The bug is AFP-specific**: Something about how we deliver packets prevents AFP from processing commands, even though ASP (same socket infrastructure) works fine.

### Current Fix Being Tested (2026-01-10)

**Hypothesis**: Batch draining prevents AFP from processing commands.

**Analysis of AVPN**: AVPN uses MacTCP async I/O. When a UDP packet arrives:
1. MacTCP calls `ReadCompletion()`
2. `ReadCompletion()` dispatches ONE packet via `CallLAPReadDispatch()`
3. Returns from completion routine
4. MacTCP calls `BufRtrnCompletion()` which kicks off next read
5. Next packet arrives → repeat

**Key insight**: AVPN processes **one packet per completion callback**. Between packets, the system runs AFP's event loop, which processes queued commands.

**Our old behavior**: `DrainIncoming()` had a while loop that processed ALL pending packets before returning. AFP's event loop never got CPU time between packets.

**The fix**: Changed `DrainIncoming()` to process only ONE packet, then return. The next packet is handled on the next accRun tick (1/60th second later). This gives AFP time to process the command and send a response.

```c
/* Before: Drain all packets in a loop */
while (queues->inQueue[queues->inTail].length != 0) {
    // dispatch packet
    // advance tail
}

/* After: Drain ONE packet, let accRun handle next one */
if (queues->inQueue[queues->inTail].length == 0) return;
// dispatch single packet
// advance tail
// return - let accRun handle remaining packets
```

**Why this might work**: AFP receives FPLogin, queues it, returns from socket listener. On real AppleTalk, the hardware interrupt returns, AFP's event loop runs, processes queue, sends response. In our old code, we immediately dispatched the next packet (if any) before AFP could run. Now we give AFP 1/60th second between packets to process.

### Failed Experiments (continued)

#### VBL Interrupt-Time Dispatch (CRASHES)

**Date**: 2026-01-10
**Hypothesis**: AFP needs packets dispatched from true interrupt context (VBL runs at interrupt time). The AVPN reference mentions LRdDispatch is called from MacTCP completion routines, which run at interrupt time.

**Implementation**:
- Added `VBLTask` field to `mycontext` struct
- VBL handler at offset 112 from mycontext
- VBL entry assembly wrapper to recover ctx from A0:
  ```asm
  suba.l #112, a0      ; A0 points to VBLTask, subtract offset to get ctx
  move.l a0, -(sp)     ; Push ctx
  jsr VBLDrainTaskImpl
  addq.l #4, sp
  rts
  ```
- Installed VBL on first kick, fires every frame (60 Hz)

**Result**: **Partially worked, then crashed!**

VBL dispatch successfully processed:
- GetStatus (worked)
- OpenSession (worked)
- TRel (release) (worked)
- Tickle (started, then crashed)

**Crash details**:
- MacsBug: "Undefined A-Trap at 26155D96"
- A5 register: `FFFFFF8F` (garbage)
- The crash occurred when VBL dispatch called into ATLK code

**Root cause**: A5 globals are NOT valid at VBL interrupt time. The ATLK code resource uses static globals that require a valid A5 world. When VBL handler (in DRVR) calls `dispatchPacket` (function pointer to ATLK code), the ATLK code tries to access its globals through A5, which is garbage at interrupt time.

**Why AVPN works**: AVPN uses MacTCP completion routines, which run with the application's A5 world set up by the Mixed Mode Manager. Our VBL handler runs at raw interrupt time with no A5 setup.

**Lesson learned**: Cross-code-resource function calls at VBL interrupt time are fundamentally broken if the target code needs globals. The only way to fix this would be to:
1. Move ALL dispatch logic into the DRVR code resource (not feasible)
2. Save/restore A5 in the VBL handler (would need to know the correct A5 value)
3. Use deferred tasks instead of VBL (but we tried that - different problem)

**Key insight**: VBL DID successfully dispatch GetStatus, OpenSession, and TRel before crashing. This proves that interrupt-time dispatch CAN work for some operations. The crash happened during later packet processing when ATLK code needed its globals.

### Remaining Hypotheses

1. **Completion routine expectation**: AFP might expect to be called from an ATP/ASP completion routine context, not directly from LRdDispatch. MacTCP completion routines have special A5 handling that we lack.

2. **Internal queuing**: AFP might queue commands for later processing by a VBL/Time Manager task that never runs because of something our driver does.

3. **Missing setup**: There might be additional state or callbacks AFP expects that real AppleTalk drivers provide but we don't.

4. **A5 world preservation**: We might need to capture and restore the correct A5 value when calling from driver context to ATLK code.

### EtherTalk Capture Analysis (2026-01-10)

**Key finding**: Real EtherTalk AFP over Mac OS 9 → Mac 7 was captured and analyzed.

**Test setup**:
- Mac 7 VM using EtherTalk (real AppleTalk over Ethernet)
- Mac OS 9 VM as client
- Captured on vmenet0 interface (QEMU VM network)

**Successful login flow captured** (2-Way Randnum exchange):
```
1. GetStatus to SLS (254) → Server info response
2. OpenSession → SSS=253 assigned
3. FPLogin: 12 0E "AFPVersion 2.1" 16 "2-Way Randnum exchange" 04 "Eric"
4. Server sends: 8-byte challenge
5. FPLoginCont: encrypted response + client challenge
6. Server sends: encrypted client challenge + success
```

**Swift code bugs found and fixed**:

1. **FPLogin padding byte**: Swift code was sending extra `0x00` byte after command code:
   - Wrong: `12 00 0E "AFPVersion 2.0"...`
   - Correct: `12 0E "AFPVersion 2.0"...`
   - Fix: Changed AFPClient.swift to try "no flags" variant first for AppleTalk

2. **UAM priority**: Changed UAM selection order for AppleTalk transport:
   - Before: Cleartext → Randnum → 2-Way Randnum
   - After: 2-Way Randnum → Randnum → Cleartext
   - Reason: 2-Way Randnum confirmed working from packet capture

**After additional fixes (below)**: Protocol now works! FPLogin gets a response. See "Swift Protocol Bug Fixes" section.

**Capture files** (in `logs/` directory):
- `ethertalk_vmenet0.pcap` - Mac 7 server traffic
- `ethertalk_vmenet1.pcap` - Mac 9 client traffic (successful login)

### Swift Protocol Bug Fixes (2026-01-10)

After careful byte-by-byte comparison with working Mac OS 9 capture, these bugs were found and fixed:

1. **AFP Version String Format**
   - Bug: Code checked for "AFP2.1" but server uses "AFPVersion 2.1"
   - Fix: Updated version negotiation to check both formats
   - Files: `AFPClient.swift`, `AFPTypes.swift`

2. **ATP Control Byte (EOM bit)**
   - Bug: TReq packets had EOM bit set (ctrl=0x70)
   - Mac OS 9: TReq uses ctrl=0x60 (no EOM on requests)
   - Fix: Removed EOM bit from request packets
   - File: `ATPClient.swift:buildRequestPacket()`

3. **ASP Sequence Number**
   - Bug: First command used seq=1 (pre-increment bug)
   - Mac OS 9: First command uses seq=0
   - Fix: Changed to post-increment sequence numbering
   - File: `ASPClient.swift:nextSequence()`

**Current Status (after fixes)**:
- GetStatus: ✅ Works
- OpenSession: ✅ Works
- Tickle: ✅ Works
- FPLogin: ✅ Gets challenge response from server!
- FPLoginCont: ❌ Fails with -5023 (user not authenticated)

The protocol layer now works! FPLogin successfully receives an 8-byte challenge. The remaining issue is the 2-Way Randnum password encryption - either wrong password or DES key derivation difference.

### Next Steps to Investigate

1. **A5 Preservation (Most Promising)**

   Save A5 during AInstall (when ATLK runs in valid context), restore it before calling `dispatchPacket`. This is a standard Classic Mac pattern for calling code that needs globals from interrupt context.

   ```c
   // In atlk.c AInstall:
   ctx->savedA5 = SetCurrentA5();  // Capture valid A5

   // In drvr.c before dispatch:
   long oldA5 = SetA5(ctx->savedA5);
   ctx->dispatchPacket(ctx, packet, len);
   SetA5(oldA5);
   ```

   **Why this might work**: The VBL experiment proved interrupt-time dispatch CAN work (GetStatus, OpenSession, TRel all succeeded). It only crashed when ATLK code tried to access globals through invalid A5. Preserving A5 would fix that.

2. **Inline Dispatch in DRVR**

   Move the LRdDispatch call directly into drvr.c so there's no cross-code-resource function pointer call. DRVR would need mppvars pointer passed via ctx. This avoids A5 issues entirely.

3. **Capture real AppleTalk traffic**: Sniff Ethernet to see exact FPLogin packet format from Mac OS 9

4. **Study AVPN's completion routine context**: Understand what's special about MacTCP completion routine context vs accRun

5. **Add AFP-level debugging**: If possible, add logging inside AFP to see what happens after dispatch

6. **Test with different AFP versions**: Try AFP 1.1 instead of 2.0 to see if format requirements differ

### Files to Reference

- `driver/atlk.c` - `ATLKDispatchPacket()`, `ReadPacket()`, `ReadRest()`
- `driver/drvr.c` - `DrainIncoming()`, `accRun` handler
- `Documentation/AppleTalk/AFP.txt` - AFP command formats
- `Documentation/AppleTalk/ASP.txt` - ASP protocol details
