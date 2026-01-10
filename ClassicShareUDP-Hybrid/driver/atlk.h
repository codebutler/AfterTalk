/* ClassicShare UDP - atlk.h
 * Hybrid architecture: driver communicates with CFM app via shared queues.
 * Based on AVPN 0.4.9.1, simplified for broadcast UDP without auth.
 */

#include <MacTCP.h>
#include <OSUtils.h>
#include <Retrace.h>
#include <Errors.h>

/* Shared memory packet queue - allocated by CFM app, found via Gestalt 'CSUP' */
#define kMaxPackets 16
#define kMaxPacketSize 600

/* Driver control code to notify/kick processing */
#define kCSUDPKick 0x4353  /* 'CS' */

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
	long driverRunCount;    /* Incremented each time driver accRun executes */
	struct PacketEntry outQueue[kMaxPackets];  /* Driver -> App (send) */
	struct PacketEntry inQueue[kMaxPackets];   /* App -> Driver (receive) */
};

/* Protocol command */
#define kProtData      2

/* Simplified header is 4 bytes (no DES cookie) */
#define kHeaderLen 4

struct mycontext;

struct MyUDPPB {
	UDPiopb pb;
	struct mycontext *ctx;
};
typedef struct MyUDPPB MyUDPPB;

struct mycontext {
	/* AppleTalk state */
	unsigned char assignedaddr;
	Ptr recvbuf;
	unsigned short recvlen;
	unsigned short recvoff;
	Ptr mppvars;
	unsigned long lapPort; /* Port/LAP type passed by LAP Manager at install */

	/* RAM driver */
	short drvrRefNum;

	/* For compatibility with driver.c InstallRAMDriver */
	MyUDPPB pb[1];

	/* Hybrid architecture: pointer to shared queues (found via Gestalt 'CSUP') */
	struct SharedQueues *queues;

	/* Function pointer for LAP dispatch - called by DRVR, implemented in ATLK */
	void (*dispatchPacket)(struct mycontext *ctx, Ptr packet, short len);

	/* Deferred task for draining inbound queue at task time */
	DeferredTask dt;
	unsigned char dtScheduled;
	unsigned char drainActive;

	/* VBL task for draining at TRUE interrupt time */
	VBLTask vbl;
	unsigned char vblInstalled;
};
