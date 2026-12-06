/* AfterTalk UDP - SharedQueues.h
 * Single source of truth for shared memory structures between driver and app.
 * Driver registers this pointer via Gestalt selector 'ATUP'.
 */

#ifndef __SHAREDQUEUES__
#define __SHAREDQUEUES__

#define kMaxPackets 16
/* 4-byte header + 5-byte RHA + 2-byte DDP length + max 599-byte long DDP = 610 bytes;
 * 640 bytes provides safe headroom for all valid AppleTalk/DDP frames. */
#define kMaxPacketSize 640
#define kUDPPort 1029

/* Minimum valid frame length: 4-byte header + 5-byte RHA + 2-byte len + 3-byte DDP header */
#define kMinPacketSize 14

/* Gestalt selector for SharedQueues pointer (unified across driver and app) */
#define kGestaltATUP 'ATUP'

/* Driver control code to notify/kick processing */
#define kATUDPKick 0x4154  /* 'AT' */

/* Protocol command */
#define kProtData 2

/* Header is 4 bytes: status, command, laptype, destnode */
#define kHeaderLen 4

struct PacketEntry {
	volatile short length;  /* 0 = empty slot; written last by producer, cleared last by consumer */
	unsigned char data[kMaxPacketSize];
};

struct SharedQueues {
	volatile long magic;            /* kGestaltATUP ('ATUP') while active, 0 on shutdown */
	volatile short outHead;         /* Driver writes here */
	volatile short outTail;         /* App reads from here */
	volatile short inHead;          /* App writes here */
	volatile short inTail;          /* Driver reads from here */
	volatile long driverRunCount;   /* Incremented each time driver accRun executes */
	struct PacketEntry outQueue[kMaxPackets];  /* Driver -> App (send) */
	struct PacketEntry inQueue[kMaxPackets];   /* App -> Driver (receive) */
};

#endif /* __SHAREDQUEUES__ */
