# ATPGetRequest Instrumentation Plan (Mac-side)

> Purpose: Detect whether the server is actually posting **SPGetRequest** (which maps to ATPGetRequest on the responder side). This is not visible on the wire; it must be observed inside the Classic Mac AppleTalk stack.

## Why this matters
Inside AppleTalk states that ASP **ignores Command/Write requests** if no SPGetRequest is pending. We already see the FPLogin command reach the SSS and be dispatched, yet no response is produced. So the next step is to prove whether the server posted the pending request at all.

## Approach (high level)
Hook the **.ATP driver** control entry (or .XPP if desired) and log whenever **ATPGetRequest** is issued. Log the socket number and buffer size from the ATP parameter block.

### What we expect to see
- **If no ATPGetRequest is posted** on SSS after OpenSession: the server is not waiting for commands, so ASP ignores them.
- **If ATPGetRequest is posted** on SSS: then delivery is failing between DDP/ATP and the server’s pending request (likely LAP/port context issue).

## Implementation sketch
1) **Locate the .ATP driver** by name and open it to get a refnum.
2) **Patch its Control entry** (or intercept `_Control`) and look for:
   - `csCode == tATPGetRequest`
3) **Read fields** from the ATP parameter block:
   - `atpSocket` (responding socket)
   - `atpReqCount` (buffer size)
   - possibly address and userBytes
4) **Log via VLog**:
   ```
   ATPGetRequest posted: sock=F9 reqCount=0240
   ```

### Notes
- This is **server-side only** instrumentation. It does not touch Swift or the UDP transport.
- The hook can be temporary (INIT or DRVR) and removed once behavior is understood.
- If you prefer higher-level visibility, you can hook **.XPP** calls instead, but .ATP is simpler for detecting GetRequest activity.

## Success criteria
- We can definitively answer: “Is the server posting SPGetRequest/ATPGetRequest on the SSS?”

