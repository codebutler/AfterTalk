/* AfterTalk UDP - atlk.c
 * ATLK handler using shared memory queues.
 * Based on AVPN 0.4.9.1, simplified for broadcast UDP.
 * Build as code resource type 'atlk' ID 2
 */

void __Startup__(void);
short MyControl(short cmd, long ctx, long port, char *buffer, char *pbuff);
asm void LAPWriteInsert(long ctx, long port);
asm void LAPWriteRemove(long port);
asm Ptr GetSetMyPointer(Ptr mypointer, char set);
pascal void MyWrite(long destaddr, Ptr wds, Ptr mppvars);

#define AInstall 1
#define AShutdown 2
#define AGetInfo 3
#define AAddNode 9
#define ADelNode 10
#define AGetNodeRef 11

#define kMaxWDSEntries 64

asm void __Startup__(void) {
	bra.s doWrite
	bra.s doControl
	dc.w 0 // Filler
	dc.w 8 // Offset to version information
	dc.w 0x0004 // major / minor version
	dc.w 0x8000
	dc.w 0
	dc.b "\p1.0" // short version
	dc.b "\pAfterTalk UDP" // long version
myContext:
	dc.l 0

doWrite:
	tst.b d0 // See if this is an ENQ
	bne @doneWrite
	movem.l a0/a1/a2/d2, -(a7)
	move.l a2, a0
	jsr MyWrite
	movem.l (a7)+, a0/a1/a2/d2
@doneWrite:
	moveq #0, d0
	jmp (a0)

doControl:
	movem.l a0-a2/d1-d4, -(a7)
	move.l d4, d2
	jsr MyControl
	movem.l (a7)+, a0-a2/d1-d4
	rts
}

#pragma parameter LAPWriteInsert(__D1, __D0)
asm void LAPWriteInsert(long ctx, long port)
{
	fralloc +
	move.l d0, d4
	move.b #0, d1
	moveq #2, d0 // LAPWrite insert
	moveq #0, d2
	lea __Startup__, A0
	move.l 0xB18, A1 // LAPMgrPtr
	jsr 2(a1)
	frfree
	rts
}

#pragma parameter LAPWriteRemove(__D0)
asm void LAPWriteRemove(long port)
{
	fralloc +
	move.l d0, d4
	moveq #3, d0 // LAPWrite remove
	move.l 0xB18, A1
	jsr 2(A1)
	frfree
	rts
}

#pragma parameter __A0 GetSetMyPointer(__A0, __D0)
asm Ptr GetSetMyPointer(Ptr mypointer, char set)
{
	fralloc +
	cmp #0, d0
	bne setpointer
	lea pointerdata, a0
	move.l (a0), a0
	bra @exit
setpointer:
	lea pointerdata, a1
	move.l a0, (a1)
@exit:
	frfree
	rts

pointerdata:
	dc.l 0
}

/* Interrupt masking helpers for 68k supervisor-mode driver critical sections */
#pragma parameter __D0 DisableInterrupts
static asm unsigned short DisableInterrupts(void) {
	move.w sr, d0
	ori.w #0x0700, sr
	rts
}

#pragma parameter RestoreInterrupts(__D0)
static asm void RestoreInterrupts(unsigned short oldSR) {
	move.w d0, sr
	rts
}

#include <Gestalt.h>

#include "atlk.h"
#include "driver.h"
#include "vlog.h"

/* Gestalt callback - returns pointer to SharedQueues via GetSetMyPointer */
static pascal OSErr GestaltATUP(OSType selector, long *response) {
	struct mycontext *myctx;
	#pragma unused(selector)

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (myctx && myctx->queues && myctx->queues->magic == kGestaltATUP) {
		*response = (long)myctx->queues;
	} else {
		*response = 0;
	}
	return noErr;
}

struct AInfo {
	short version;
	short size;
	long speed;
	char bandwidth;
	char pad1;
	char pad2;
	char pad3;
	char flags;
	char laplen;
	char linkaddr[6];
	short maxnodes;
};

unsigned long ReadPacket(Ptr buffer, unsigned long len);
long ReadRest(Ptr buffer, unsigned long len);
asm void Read(void);
asm short CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype);

/* Read must be defined before CallLAPReadDispatch which references it.
 *
 * LAP Manager socket listener contract (Inside Macintosh: Networking):
 *   Input:  A3 = destination buffer (may be NULL on ReadRest to skip bytes)
 *           D3.W = unsigned 16-bit byte count to read (upper 16 bits undefined!)
 *   Output: A3 = advanced by actual bytes copied (unchanged if A3 == NULL)
 *           D1.W = remaining unread bytes (ReadPacket)
 *           D3.W = 0 (ReadPacket), or signed shortfall/excess (ReadRest)
 *           CCRs = reflect D3.W (Z=1 on exact/ok, N=1 on truncated, >0 on shortfall)
 */
asm void Read(void) {
	bra.s @RdPkt
	bra.s @RdRest
@RdPkt:
	movem.l d2/a0-a2, -(a7)
	moveq #0, d0
	move.w d3, d0              // Zero-extend 16-bit D3.W into D0.L
	move.l a3, a0
	jsr ReadPacket             // Returns D0 = (bytesLeft << 16) | actualCopied
	move.l d0, d1
	swap d1
	andi.l #0x0000FFFF, d1     // D1 = bytes remaining
	andi.l #0x0000FFFF, d0     // D0 = actual bytes copied
	cmpa.l #0, a3
	beq.s @RdPktNoAdv
	add.l d0, a3               // Advance A3 by actual bytes copied
@RdPktNoAdv:
	moveq #0, d3               // D3 = 0, sets Z flag
	movem.l (a7)+, d2/a0-a2
	tst.w d3
	rts
@RdRest:
	movem.l d2/a0-a2, -(a7)
	moveq #0, d0
	move.w d3, d0              // Zero-extend 16-bit D3.W into D0.L
	move.l d0, -(a7)           // Save requested length on stack
	move.l a3, a0
	jsr ReadRest               // Returns signed shortfall (>0) / exact (0) / excess (<0)
	move.l d0, d3              // D3 = ReadRest result
	move.l (a7)+, d0           // D0 = requested length
	tst.w d3
	ble.s @RdRestFull          // If D3 <= 0, full requested count was copied
	sub.w d3, d0               // Shortfall: actual copied = req - shortfall
@RdRestFull:
	andi.l #0x0000FFFF, d0
	cmpa.l #0, a3
	beq.s @RdRestNoAdv
	add.l d0, a3               // Advance A3 by actual bytes copied
@RdRestNoAdv:
	movem.l (a7)+, d2/a0-a2
	tst.w d3                   // Set CCRs from D3.W as required by LAP Manager
	rts
}

/* Save and restore all callee-saved registers (D2-D3/A2-A4) across LAP Manager dispatch */
asm short CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype) {
	fralloc +
	movem.l d2-d3/a2-a4, -(a7)
	lea Read, a4
	move.l mppvars, a2
	move.l buffer, a3
	move.l #0xFFFF0000, d2
	move.b laptype, d2
	move.l length, d1
	moveq #1, d0 // LRdDispatch
	move.l 0xB18, a1 // LAPMgrPtr
	jsr 2(a1)
	movem.l (a7)+, d2-d3/a2-a4
	frfree
	// D0 contains result from LAP Manager
	rts
}

/* Returns packed (bytesLeft << 16) | actualCopied */
#pragma parameter __D0 ReadPacket(__A0, __D0)
unsigned long ReadPacket(Ptr buffer, unsigned long len) {
	struct mycontext *myctx;
	unsigned long ret;
	unsigned long bytesleft;
	unsigned long remaining;
	unsigned char *src;

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (!myctx || !myctx->recvbuf || myctx->recvoff > myctx->recvlen) {
		return 0;
	}

	bytesleft = (unsigned long)(myctx->recvlen - myctx->recvoff);
	ret = len > bytesleft ? bytesleft : len;
	src = (unsigned char *)(myctx->recvbuf + myctx->recvoff);
	if (ret > 0 && buffer != NULL) {
		BlockMoveData(src, buffer, (Size)ret);
	}
	myctx->recvoff = (unsigned short)(myctx->recvoff + ret);

	VLogStr("ATLK ReadPkt: req="); VLogDecVal(len);
	VLogStr(" ret="); VLogDecVal(ret); VLogNL();

	remaining = (unsigned long)(myctx->recvlen - myctx->recvoff);
	if (remaining > 0xFFFFUL) remaining = 0xFFFFUL;
	return (remaining << 16) | (ret & 0xFFFFUL);
}

#pragma parameter __D0 ReadRest(__A0, __D0)
long ReadRest(Ptr buffer, unsigned long len) {
	struct mycontext *myctx;
	long result = 0;
	unsigned long bytesleft;
	unsigned long copied;
	unsigned char *src;

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (!myctx || !myctx->recvbuf || myctx->recvoff > myctx->recvlen) {
		return (long)len;
	}

	bytesleft = (unsigned long)(myctx->recvlen - myctx->recvoff);
	if (len > 0) {
		copied = len > bytesleft ? bytesleft : len;
		src = (unsigned char *)(myctx->recvbuf + myctx->recvoff);
		if (copied > 0 && buffer != NULL) {
			BlockMoveData(src, buffer, (Size)copied);
		}
		myctx->recvoff = (unsigned short)(myctx->recvoff + copied);

		VLogStr("ATLK ReadRest: req="); VLogDecVal(len);
		VLogStr(" ret="); VLogDecVal(copied); VLogNL();

		if (copied < len) {
			/* Positive shortfall: buffer was larger than remaining packet */
			result = (long)(len - copied);
		} else {
			/* Zero if exact, negative if packet had excess bytes beyond len */
			result = (long)copied - (long)bytesleft;
		}
	} else {
		/* len == 0: discard remainder, return negative count if bytes remained */
		result = -(long)bytesleft;
	}
	myctx->recvoff = myctx->recvlen;
	return result;
}

/* ATLKDispatchPacket - Called by DRVR to dispatch received packets
 * Runs in ATLK's code space so LAP Manager callbacks work correctly.
 */
void ATLKDispatchPacket(struct mycontext *ctx, Ptr packet, short len) {
	unsigned char destSocket, srcSocket, ddpType;
	unsigned char lapType;
	unsigned short rhaLen, ddpLen;
	unsigned short payloadLen;

	if (!ctx || !packet || !ctx->recvbuf) return;
	if (len < kMinPacketSize || len > 1024) return;
	if ((unsigned char)packet[0] != 0 || (unsigned char)packet[1] != kProtData) return;

	lapType = (unsigned char)packet[kHeaderLen + 2];
	rhaLen = (unsigned short)(((unsigned char)packet[kHeaderLen + 3] << 8) |
	                          (unsigned char)packet[kHeaderLen + 4]);
	ddpLen = (unsigned short)(((unsigned char)packet[kHeaderLen + 5] << 8) |
	                          (unsigned char)packet[kHeaderLen + 6]);
	destSocket = (unsigned char)packet[11];
	srcSocket = (unsigned char)packet[12];
	ddpType = (unsigned char)packet[13];

	VLogStr("ATLK RX: len="); VLogDecVal((unsigned long)len);
	VLogStr(" lap="); VLogHexVal(lapType);
	VLogStr(" rhaLen="); VLogDecVal(rhaLen);
	VLogStr(" ddpLen="); VLogDecVal(ddpLen);
	VLogStr(" dst="); VLogHexVal(destSocket);
	VLogStr(" src="); VLogHexVal(srcSocket);
	VLogStr(" type="); VLogHexVal(ddpType);
	VLogNL();

	ctx->recvlen = (unsigned short)len;
	BlockMoveData(packet, ctx->recvbuf, len);
	/* recvoff = 11 skips 4-byte header + 5-byte RHA + 2-byte DDP length word */
	ctx->recvoff = kHeaderLen + 5 + 2;
	payloadLen = (unsigned short)(ctx->recvlen - ctx->recvoff);

	if (ctx->mppvars != NULL) {
		short dispatchResult;
		BlockMoveData(ctx->recvbuf + kHeaderLen, ctx->mppvars + 1, 5);
		GetSetMyPointer((Ptr)ctx, 1);
		dispatchResult = CallLAPReadDispatch(ctx->mppvars, ctx->mppvars + 6,
			(unsigned long)payloadLen, (unsigned char)ctx->recvbuf[kHeaderLen + 2]);
		VLogStr("ATLK: <<LRdDispatch sock="); VLogHexVal(destSocket);
		VLogStr(" result="); VLogHexVal((unsigned short)dispatchResult);
		VLogNL();
	} else {
		VLogC("ATLK RX: ERROR mppvars NULL!");
	}
}

/* MyWrite - Send packet via shared queue to companion UDP app */
#pragma parameter MyWrite(__D2, __A1, __A0)
pascal void MyWrite(long destaddr, Ptr wdsptr, Ptr mppvars) {
	wdsEntry *wds = (wdsEntry *)wdsptr;
	struct mycontext *myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	struct SharedQueues *queues;
	unsigned short savedSR;
	short slot;
	unsigned short len;
	unsigned short ddpLen;
	unsigned short segLen;
	unsigned short i;

	if (!myctx || !wds || !wds[0].ptr || wds[0].length < 5) return;
	myctx->mppvars = mppvars;

	queues = myctx->queues;
	if (!queues || queues->magic != kGestaltATUP) {
		VLogC("ATLK TX: ERROR queues NULL or inactive!");
		return;
	}

	/* Compute total DDP length and validate total frame size BEFORE touching the queue */
	ddpLen = 2;
	if (wds[0].length > 5) {
		ddpLen = (unsigned short)(ddpLen + (unsigned short)(wds[0].length - 5));
	}
	for (i = 1; i < kMaxWDSEntries && wds[i].length != 0; i++) {
		segLen = (unsigned short)wds[i].length;
		if (!wds[i].ptr || segLen > kMaxPacketSize || ddpLen > (unsigned short)(kMaxPacketSize - segLen)) {
			VLogC("ATLK TX: ERROR packet too large or invalid WDS!");
			return;
		}
		ddpLen = (unsigned short)(ddpLen + segLen);
	}
	/* Total serialized bytes: 4-byte header + 5-byte RHA + ddpLen */
	if (ddpLen > (unsigned short)(kMaxPacketSize - 9)) {
		VLogC("ATLK TX: ERROR frame exceeds kMaxPacketSize!");
		return;
	}

	/* Mask interrupts while claiming and populating outQueue[slot] */
	savedSR = DisableInterrupts();

	slot = queues->outHead;
	if (slot < 0 || slot >= kMaxPackets) {
		slot = 0;
		queues->outHead = 0;
	}
	if (queues->outQueue[slot].length != 0) {
		RestoreInterrupts(savedSR);
		VLogC("ATLK TX: ERROR queue full!");
		return;
	}

	/* Build packet: 4-byte header + 5-byte RHA + 2-byte DDP length + DDP payload */
	queues->outQueue[slot].data[0] = 0;
	queues->outQueue[slot].data[1] = kProtData;
	queues->outQueue[slot].data[2] = (unsigned char)wds[0].ptr[2];
	queues->outQueue[slot].data[3] = (unsigned char)destaddr;
	len = 4;

	BlockMoveData(wds[0].ptr, queues->outQueue[slot].data + len, 5);
	len = (unsigned short)(len + 5);

	queues->outQueue[slot].data[len] = (unsigned char)((ddpLen >> 8) & 0xFF);
	queues->outQueue[slot].data[len + 1] = (unsigned char)(ddpLen & 0xFF);
	len = (unsigned short)(len + 2);

	if (wds[0].length > 5) {
		segLen = (unsigned short)(wds[0].length - 5);
		BlockMoveData(wds[0].ptr + 5, queues->outQueue[slot].data + len, (Size)segLen);
		len = (unsigned short)(len + segLen);
	}

	for (i = 1; i < kMaxWDSEntries && wds[i].length != 0; i++) {
		segLen = (unsigned short)wds[i].length;
		BlockMoveData(wds[i].ptr, queues->outQueue[slot].data + len, (Size)segLen);
		len = (unsigned short)(len + segLen);
	}

	/* Publish slot length last and advance outHead */
	queues->outQueue[slot].length = (short)len;
	queues->outHead = (short)((slot + 1) % kMaxPackets);

	RestoreInterrupts(savedSR);
}

#pragma parameter __D0 MyControl(__D0, __D1, __D2, __A1, __A0)
short MyControl(short cmd, long ctx, long port, char *buffer, char *pbuff) {
	struct AInfo *info;
	struct mycontext *myctx;
	OSErr err;
	SelectorFunctionUPP oldProc = NULL;

	switch (cmd) {
	case AInstall:
		/* Cache QEMU virtio debug register once at non-interrupt install time */
		VLogInit();
		VLogC("ATLK: AInstall starting");

		myctx = (struct mycontext *)NewPtrSysClear(sizeof(struct mycontext));
		if (!myctx) return memFullErr;

		myctx->recvbuf = NewPtrSys(1024);
		if (!myctx->recvbuf) {
			DisposePtr((Ptr)myctx);
			return memFullErr;
		}

		myctx->queues = (struct SharedQueues *)NewPtrSysClear(sizeof(struct SharedQueues));
		if (!myctx->queues) {
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return memFullErr;
		}
		myctx->queues->magic = kGestaltATUP;
		myctx->dispatchPacket = ATLKDispatchPacket;

		/* Store context pointer BEFORE registering Gestalt (callback needs it) */
		GetSetMyPointer((Ptr)myctx, 1);

		/* Register or replace Gestalt selector so reloads always point to current code */
		err = NewGestalt(kGestaltATUP, GestaltATUP);
		if (err == gestaltDupSelectorErr) {
			err = ReplaceGestalt(kGestaltATUP, GestaltATUP, &oldProc);
		}
		if (err != noErr) {
			myctx->queues->magic = 0;
			GetSetMyPointer(NULL, 1);
			DisposePtr((Ptr)myctx->queues);
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return err;
		}

		myctx->lapPort = (unsigned long)port;
		LAPWriteInsert(ctx, port);

		err = InstallRAMDriver("\p.ATUDP", &myctx->drvrRefNum, 0);
		if (err != noErr) {
			LAPWriteRemove(port);
			myctx->queues->magic = 0;
			GetSetMyPointer(NULL, 1);
			DisposePtr((Ptr)myctx->queues);
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return err;
		}

		myctx->pb[0].pb.ioCompletion = NULL;
		myctx->pb[0].pb.ioNamePtr = (Ptr)"\p.ATUDP";
		myctx->pb[0].ctx = myctx;
		err = PBOpenSync((ParamBlockRec *)&myctx->pb[0].pb);
		if (err != noErr) {
			VLogC("ATLK: PBOpenSync failed!");
			RemoveRAMDriver(myctx->drvrRefNum, 0);
			LAPWriteRemove(port);
			myctx->queues->magic = 0;
			GetSetMyPointer(NULL, 1);
			DisposePtr((Ptr)myctx->queues);
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return err;
		}

		VLogC("ATLK: AInstall complete");
		return noErr;

	case AShutdown:
		myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
		if (myctx) {
			/* Stop producers/consumers first before releasing memory */
			if (myctx->queues) {
				myctx->queues->magic = 0;
			}
			if (myctx->vblInstalled) {
				VRemove((QElemPtr)&myctx->vbl);
				myctx->vblInstalled = 0;
			}
			LAPWriteRemove(port);
			if (myctx->drvrRefNum) {
				myctx->pb[0].pb.ioCRefNum = myctx->drvrRefNum;
				myctx->pb[0].pb.ioCompletion = NULL;
				PBCloseSync((ParamBlockRec *)&myctx->pb[0].pb);
				RemoveRAMDriver(myctx->drvrRefNum, 0);
				myctx->drvrRefNum = 0;
			}
			GetSetMyPointer(NULL, 1);
			/* Note: SharedQueues magic is 0 so any external reader sees shutdown;
			 * we do not free SharedQueues while a companion app may hold its pointer,
			 * or we dispose recvbuf/myctx safely once callbacks are unregistered. */
			if (myctx->queues) {
				DisposePtr((Ptr)myctx->queues);
				myctx->queues = NULL;
			}
			if (myctx->recvbuf) {
				DisposePtr(myctx->recvbuf);
				myctx->recvbuf = NULL;
			}
			DisposePtr((Ptr)myctx);
		}
		return noErr;

	case AGetInfo:
		info = (struct AInfo *)buffer;
		info->version = 3;  /* Must be 3 */
		info->size = sizeof(struct AInfo);
		info->speed = 9600;
		info->bandwidth = 0;
		info->pad1 = 0;
		info->pad2 = 0;
		info->pad3 = 0;
		info->flags = 0;
		info->laplen = 1;
		info->maxnodes = 1;
		return noErr;

	case AAddNode:
		myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
		if (myctx) {
			myctx->assignedaddr = (unsigned char)(*(long *)(pbuff + 0x1C));
		}
		return noErr;

	case ADelNode:
		return noErr;

	case AGetNodeRef:
		*(short *)(pbuff + 0x2A) = 0xFFFF;
		return noErr;

	default:
		return controlErr;
	}
}
