/* AfterTalk UDP - SharedQueues.h
 * Shared memory structure between driver and CFM app.
 * Driver finds this via Gestalt selector 'ATUP'.
 */

#ifndef __SHAREDQUEUES__
#define __SHAREDQUEUES__

#define kMaxPackets 16
#define kMaxPacketSize 600
#define kUDPPort 1029

/* Gestalt selector for SharedQueues pointer */
#define kGestaltATUP 'ATUP'

/* Driver control code to notify/kick processing */
#define kATUDPKick 0x4154  /* 'AT' */

/* Protocol command */
#define kProtData 2

/* Header is 4 bytes: status, command, laptype, destnode */
#define kHeaderLen 4

struct PacketEntry {
	short length;           /* 0 = empty slot */
	unsigned char data[kMaxPacketSize];
};

struct SharedQueues {
	long magic;             /* 'ATUP' to verify valid */
	short outHead;          /* Driver writes here */
	short outTail;          /* App reads from here */
	short inHead;           /* App writes here */
	short inTail;           /* Driver reads from here */
	long driverRunCount;    /* Incremented each time driver accRun executes */
	struct PacketEntry outQueue[kMaxPackets];  /* Driver -> App (send) */
	struct PacketEntry inQueue[kMaxPackets];   /* App -> Driver (receive) */
};

#endif /* __SHAREDQUEUES__ */
