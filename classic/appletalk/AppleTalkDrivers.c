// AppleTalkDrivers.c
// See AppleTalkDrivers.h for what this is and where its numbers come from.

#include "AppleTalkDrivers.h"

#include <stddef.h>

// Command codes for the drivers' Control call (Networking, pp. 3-46 and 6-54 to 6-55).
enum {
    kNBPLookupName = 251,
    kNBPKill = 254,
    kATPSendRequest = 255,
    kATPReleaseTCB = 256,
    kATPKillSendRequest = 258,
};

// Bit 5 of the control information makes a transaction exactly-once (Networking, p. 6-13).
enum { kATPExactlyOnce = 1 << 5 };

// The drivers read these offsets, so a compiler that lays the blocks out differently must not build this.
_Static_assert(offsetof(ATPBlock, ioResult) == 16, "ATP ioResult");
_Static_assert(offsetof(ATPBlock, userBytes) == 18, "ATP userData");
_Static_assert(offsetof(ATPBlock, csCode) == 26, "ATP csCode");
_Static_assert(offsetof(ATPBlock, address) == 30, "ATP addrBlock");
_Static_assert(offsetof(ATPBlock, request) == 36, "ATP reqPointer");
_Static_assert(offsetof(ATPBlock, response) == 40, "ATP bdsPointer");
_Static_assert(offsetof(ATPBlock, bufferCount) == 44, "ATP numOfBuffs");
_Static_assert(offsetof(ATPBlock, releaseTime) == 50, "ATP TRelTime");
_Static_assert(sizeof(ATPBuffer) == 12, "BDS entry");
_Static_assert(offsetof(ATPBuffer, dataSize) == 6, "BDS data size");
_Static_assert(offsetof(NBPBlock, entity) == 30, "NBP entityPtr");
_Static_assert(offsetof(NBPBlock, results) == 34, "NBP retBuffPtr");
_Static_assert(offsetof(NBPBlock, resultCount) == 42, "NBP numGotten");
_Static_assert(sizeof(ATAddress) == 4, "AddrBlock");

static short gMPP, gATP;

static void Clear(void *memory, long size) {
    char *byte = memory;
    while (size-- > 0) *byte++ = 0;
}

OSErr ATOpenDrivers(void) {
    // OpenDriver on an open driver only returns its number (Networking, p. 3-7).
    OSErr error = OpenDriver("\p.MPP", &gMPP);
    if (error == noErr) error = OpenDriver("\p.ATP", &gATP);
    return error;
}

static OSErr StartNBP(NBPBlock *block, short code) {
    block->ioRefNum = gMPP;
    block->csCode = code;
    return PBControlAsync((ParmBlkPtr)block);
}

static OSErr StartATP(ATPBlock *block, short code) {
    block->ioRefNum = gATP;
    block->csCode = code;
    return PBControlAsync((ParmBlkPtr)block);
}

static Ptr AppendString(Ptr to, ConstStringPtr string) {
    short length = string[0] > 32 ? 32 : string[0];
    *to++ = length;
    BlockMove((Ptr)string + 1, to, length);
    return to + length;
}

void ATMakeEntity(Ptr entity, ConstStringPtr object, ConstStringPtr type, ConstStringPtr zone) {
    // Three strings of up to 32 characters without gaps (Networking, p. 3-13).
    AppendString(AppendString(AppendString(entity, object), type), zone);
}

OSErr ATLookupStart(NBPBlock *block, Ptr entity, Ptr results, short resultsSize, short maxResults) {
    Clear(block, sizeof *block);
    block->interval = 8;  // About a second
    block->count = 3;
    block->entity = entity;
    block->results = results;
    block->resultsSize = resultsSize;
    block->maxResults = maxResults;
    return StartNBP(block, kNBPLookupName);
}

OSErr ATLookupKill(NBPBlock *block) {
    NBPBlock kill;
    Clear(&kill, sizeof kill);
    // `nKillQEl`, the block of the call to end, has the offset of `interval`.
    *(Ptr *)&kill.interval = (Ptr)block;
    kill.ioRefNum = gMPP;
    kill.csCode = kNBPKill;
    return PBControlSync((ParmBlkPtr)&kill);
}

Boolean ATLookupResult(const NBPBlock *block, short index, ATAddress *address, Str32 object) {
    // Tuples follow each other without gaps, so one may start at an odd address, where a 68000 can only
    // read bytes: network 2, node 1, socket 1, enumerator 1, then the three strings (p. 3-47).
    const unsigned char *next = (const unsigned char *)block->results;
    const unsigned char *end = next + block->resultsSize;
    short at, part;

    if (index < 0 || index >= block->resultCount) return false;
    for (at = 0; at <= index; at++) {
        const unsigned char *tuple = next;
        const unsigned char *name;
        if (end - tuple < 5) return false;
        next += 5;
        name = next;
        for (part = 0; part < 3; part++) {
            if (next >= end || *next > 32 || end - next <= *next) return false;
            next += 1 + *next;
        }
        if (at == index) {
            address->network = (unsigned short)(tuple[0] << 8 | tuple[1]);
            address->node = tuple[2];
            address->socket = tuple[3];
            BlockMove((Ptr)name, (Ptr)object, 1 + name[0]);
        }
    }
    return true;
}

OSErr ATPSend(ATPBlock *block, ATAddress to, long userBytes, Ptr request, short requestLength,
              ATPBuffer *response, short bufferCount, Boolean exactlyOnce, short timeout, short retries) {
    Clear(block, sizeof *block);
    block->userBytes = userBytes;
    block->flags = exactlyOnce ? kATPExactlyOnce : 0;
    block->address = to;
    block->requestLength = requestLength;
    block->request = request;
    block->response = response;
    block->bufferCount = bufferCount;
    block->timeout = timeout;
    block->retries = retries;
    return StartATP(block, kATPSendRequest);
}

OSErr ATPKill(ATPBlock *block) {
    ATPBlock kill;
    OSErr error;
    Clear(&kill, sizeof kill);
    // `aKillQEl`, the block of the call to end, has the offset of `bufferCount`.
    *(Ptr *)&kill.bufferCount = (Ptr)block;
    kill.ioRefNum = gATP;
    kill.csCode = kATPKillSendRequest;
    error = PBControlSync((ParmBlkPtr)&kill);
    if (error != noErr && block->ioResult == kCallRunning) {
        // Older drivers only know RelTCB, which finds the call by address and number.
        Clear(&kill, sizeof kill);
        kill.address = block->address;
        *(short *)&kill.responseCount = block->transactionID;  // `transID`, offset 46
        kill.ioRefNum = gATP;
        kill.csCode = kATPReleaseTCB;
        error = PBControlSync((ParmBlkPtr)&kill);
    }
    return error;
}
