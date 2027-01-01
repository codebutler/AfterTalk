// AppleTalkDrivers.h
// The few calls to the classic Mac's AppleTalk drivers that AfterTalk's own Mac programs need.
//
// The free headers that come with Retro68 have none of these, and Apple's own headers may not be passed
// on, so this file was written from the numbers and offsets in Apple's published documentation:
// - Inside Macintosh: Networking, Chapter 3 "Name-Binding Protocol (NBP)", Assembly-Language Summary,
//   pp. 3-46 to 3-48 (docs/specs/appletalk/NBP.txt)
// - Inside Macintosh: Networking, Chapter 6 "AppleTalk Transaction Protocol (ATP)", Assembly-Language
//   Summary, pp. 6-54 to 6-58 (docs/specs/appletalk/ATP.txt)
//
// Every call is started without a completion routine and runs in the background. The program looks at
// `ioResult` in its event loop, so none of our code ever runs at interrupt time. While a call runs, its
// parameter block and buffers belong to the driver: they must not move or be freed, and the program must
// end every call before it quits.

#ifndef AFTERTALK_APPLETALK_DRIVERS_H
#define AFTERTALK_APPLETALK_DRIVERS_H

#include <Multiverse.h>

// `ioResult` of a call that is still running (Networking, p. 3-31).
enum { kCallRunning = 1 };

// Result codes (Networking, pp. 3-48 and 6-58).
enum {
    kNBPBufferOverflow = -1024,
    kATPRequestFailed = -1096,  // No answer after all repeats
    kATPControlBlockNotFound = -1102,
    kATPRequestAborted = -1105,
};

// An address on an AppleTalk internet. As big as a long, and passed to the drivers as one.
typedef struct {
    unsigned short network;
    unsigned char node;
    unsigned char socket;
} ATAddress;

enum {
    kATPMaxData = 578,    // Bytes in one packet (`atpMaxData`)
    kATPMaxPackets = 8,   // Packets in one response (`atpMaxNum`)
};

// One entry of the buffer data structure, which tells .ATP where to put a packet of the response.
typedef struct {
    short bufferSize;    // 0
    Ptr buffer;          // 2
    short dataSize;      // 6: set by the driver
    long userBytes;      // 8: set by the driver
} ATPBuffer;

// Parameter block of SendRequest, KillSendReq and RelTCB. The first 24 bytes are the same for every driver.
typedef struct {
    Ptr qLink;               // 0
    short qType;             // 4
    short ioTrap;            // 6
    Ptr ioCmdAddr;           // 8
    ProcPtr ioCompletion;    // 12
    volatile short ioResult; // 16
    long userBytes;          // 18: sent in the header of the request
    short transactionID;     // 22
    short ioRefNum;          // 24
    short csCode;            // 26
    unsigned char bitmap;    // 28
    unsigned char flags;     // 29
    ATAddress address;       // 30
    short requestLength;     // 34
    Ptr request;             // 36
    ATPBuffer *response;     // 40
    unsigned char bufferCount;   // 44
    unsigned char timeout;       // 45: seconds between two repeats
    unsigned char responseCount; // 46: set by the driver
    unsigned char retries;       // 47: goes down with each repeat
    short reserved;              // 48
    unsigned char releaseTime;   // 50
    unsigned char filler;
} ATPBlock;

// Parameter block of LookupName and KillNBP.
typedef struct {
    Ptr qLink;               // 0
    short qType;             // 4
    short ioTrap;            // 6
    Ptr ioCmdAddr;           // 8
    ProcPtr ioCompletion;    // 12
    volatile short ioResult; // 16
    Ptr ioNamePtr;           // 18
    short ioVRefNum;         // 22
    short ioRefNum;          // 24
    short csCode;            // 26
    unsigned char interval;  // 28: time between two repeats, in units of 8 ticks
    unsigned char count;     // 29
    Ptr entity;              // 30: object, type and zone as three packed Pascal strings
    Ptr results;             // 34
    short resultsSize;       // 38
    short maxResults;        // 40
    short resultCount;       // 42: set by the driver
} NBPBlock;

// Opens .MPP and .ATP, or finds them open already. They stay open: other programs use them too.
OSErr ATOpenDrivers(void);

// Starts looking for names. `entity` and `results` must stay where they are until the call ends.
OSErr ATLookupStart(NBPBlock *block, Ptr entity, Ptr results, short resultsSize, short maxResults);
OSErr ATLookupKill(NBPBlock *block);
// Writes a name to look for into `entity`, which needs up to 99 bytes. `=` finds any object, `*` is this zone.
void ATMakeEntity(Ptr entity, ConstStringPtr object, ConstStringPtr type, ConstStringPtr zone);
// Reads the result with this index, from 0. Returns false if there are fewer, or if it does not fit.
Boolean ATLookupResult(const NBPBlock *block, short index, ATAddress *address, Str32 object);

// Starts a request. With `exactlyOnce`, the other side answers repeats without handling them again.
OSErr ATPSend(ATPBlock *block, ATAddress to, long userBytes, Ptr request, short requestLength,
              ATPBuffer *response, short bufferCount, Boolean exactlyOnce, short timeout, short retries);
// Ends a running request. It then has the result kATPRequestAborted.
OSErr ATPKill(ATPBlock *block);

#endif
