/* ClassicShare UDP - atlk.c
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

asm void __Startup__(void) {
	bra.s doWrite
	bra.s doControl
	dc.w 0 // Filler
	dc.w 8 // Offset to version information
	dc.w 0x0004 // major / minor version
	dc.w 0x8000
	dc.w 0
	dc.b "\p1.0" // short version
	dc.b "\pClassicShare UDP" // long version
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

#include <Gestalt.h>

#include "atlk.h"
#include "driver.h"
#include "vlog.h"

/* Gestalt selector for SharedQueues pointer */
#define kGestaltCSUP 'CSUP'

/* Gestalt callback - returns pointer to SharedQueues via GetSetMyPointer */
static pascal OSErr GestaltCSUP(OSType selector, long *response) {
	struct mycontext *myctx;
	#pragma unused(selector)

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (myctx && myctx->queues && myctx->queues->magic == kGestaltCSUP) {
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
asm void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype);

/* Read must be defined before CallLAPReadDispatch which references it */
asm void Read(void) {
	bra.s @RdPkt
	bra.s @RdRest
@RdPkt:
	movem.l d2/a0-a3, -(a7)
	move.l d3, d0
	move.l a3, a0
	move.l d3, -(a7)
	jsr ReadPacket
	move.l d0, d1
	move.l #0, d3
	move.l (a7)+, d0
	movem.l (a7)+, d2/a0-a3
	add.l d0, a3
	tst.l d3
	rts
@RdRest:
	movem.l d2/a0-a3, -(a7)
	move.l d3, d0
	move.l a3, a0
	move.l d3, -(a7)
	jsr ReadRest
	move.l d0, d3
	move.l (a7)+, d0
	sub.l d3, d0
	movem.l (a7)+, d2/a0-a3
	add.l d0, a3
	move.l #0, d0
	tst.l d0
	rts
}

asm void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype) {
	fralloc +
	lea Read, a4
	move.l mppvars, a2
	move.l buffer, a3
	move.l #0xFFFF0000, d2
	move.b laptype, d2
	move.l length, d1
	moveq #1, d0 // LRdDispatch
	move.l 0xB18, a1 // LAPMgrPtr
	frfree
	jsr 2(a1)
	rts
}

#pragma parameter __D0 ReadPacket(__A0, __D0)
unsigned long ReadPacket(Ptr buffer, unsigned long len) {
	struct mycontext *myctx;
	unsigned long ret;
	unsigned long bytesleft;
	unsigned char *src;

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	bytesleft = myctx->recvlen - myctx->recvoff;
	ret = len > bytesleft ? bytesleft : len;
	src = (unsigned char *)(myctx->recvbuf + myctx->recvoff);
	BlockMove(src, buffer, ret);
	myctx->recvoff += ret;

	VLogStr("ATLK ReadPkt: req="); VLogHexVal(len);
	VLogStr(" ret="); VLogHexVal(ret);
	VLogStr(" data=");
	if (ret >= 1) { VLogHexVal(src[0]); VLogStr(" "); }
	if (ret >= 2) { VLogHexVal(src[1]); VLogStr(" "); }
	if (ret >= 3) { VLogHexVal(src[2]); VLogStr(" "); }
	if (ret >= 4) { VLogHexVal(src[3]); VLogStr(" "); }
	if (ret >= 5) { VLogHexVal(src[4]); VLogStr(" "); }
	if (ret >= 6) { VLogHexVal(src[5]); VLogStr(" "); }
	if (ret >= 7) { VLogHexVal(src[6]); VLogStr(" "); }
	if (ret >= 8) { VLogHexVal(src[7]); }
	VLogNL();

	return myctx->recvlen - myctx->recvoff;
}

#pragma parameter __D0 ReadRest(__A0, __D0)
long ReadRest(Ptr buffer, unsigned long len) {
	struct mycontext *myctx;
	long ret = 0;
	long bytesleft;
	unsigned char *src;

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (len) {
		bytesleft = myctx->recvlen - myctx->recvoff;
		ret = len > bytesleft ? bytesleft : len;
		src = (unsigned char *)(myctx->recvbuf + myctx->recvoff);
		BlockMove(src, buffer, ret);
		myctx->recvoff += ret;

		VLogStr("ATLK ReadRest: req="); VLogHexVal(len);
		VLogStr(" ret="); VLogHexVal(ret);
		VLogStr(" data=");
		if (ret >= 1) { VLogHexVal(src[0]); VLogStr(" "); }
		if (ret >= 2) { VLogHexVal(src[1]); VLogStr(" "); }
		if (ret >= 3) { VLogHexVal(src[2]); VLogStr(" "); }
		if (ret >= 4) { VLogHexVal(src[3]); VLogStr(" "); }
		if (ret >= 5) { VLogHexVal(src[4]); VLogStr(" "); }
		if (ret >= 6) { VLogHexVal(src[5]); VLogStr(" "); }
		if (ret >= 7) { VLogHexVal(src[6]); VLogStr(" "); }
		if (ret >= 8) { VLogHexVal(src[7]); }
		VLogNL();

		if (ret < len) {
			ret = len - ret;
		} else {
			ret = ret - bytesleft;
		}
	}
	return ret;
}

/* ATLKDispatchPacket - Called by DRVR to dispatch received packets
 * This runs in ATLK's code space, so LAP Manager callbacks work correctly.
 *
 * Packet format (from Swift client):
 *   Bytes 0-3:   Header (status, cmd, lapType, destNode)
 *   Bytes 4-8:   RHA (destNode, srcNode, lapType, lenHi, lenLo)
 *   Bytes 9-10:  DDP length word
 *   Byte 11:     destSocket
 *   Byte 12:     srcSocket
 *   Byte 13:     ddpType (1=RTMP, 2=NBP, 3=ATP, 4=AEP, 6=ZIP)
 *   Bytes 14+:   Payload (ATP header if ddpType=3)
 *
 * ATP control byte (byte 14 when ddpType=3):
 *   0x40 = TReq (transaction request)
 *   0x80 = TResp (transaction response)
 *   0x60 = TReq + XO (exactly-once request)
 *   0xC0 = TRel (transaction release)
 */
void ATLKDispatchPacket(struct mycontext *ctx, Ptr packet, short len) {
	unsigned char destSocket, srcSocket, ddpType, atpControl;
	unsigned char lapType;
	unsigned short rhaLen, ddpLen;
	unsigned short actualLen;

	if (packet[1] == kProtData && packet[0] == 0 && ctx->recvbuf != NULL && len < 1024) {
		/* Extract key fields for logging */
		lapType = (unsigned char)packet[kHeaderLen + 2];
		rhaLen = ((unsigned char)packet[kHeaderLen + 3] << 8) | (unsigned char)packet[kHeaderLen + 4];
		ddpLen = ((unsigned char)packet[kHeaderLen + 5] << 8) | (unsigned char)packet[kHeaderLen + 6];
		destSocket = (unsigned char)packet[11];
		srcSocket = (unsigned char)packet[12];
		ddpType = (unsigned char)packet[13];

		/* Log incoming packet on single line */
		VLogStr("ATLK RX: len="); VLogHexVal(len);
		VLogStr(" lap="); VLogHexVal(lapType);
		VLogStr(" port="); VLogHexVal((unsigned char)ctx->lapPort);
		if ((unsigned char)ctx->lapPort != lapType) { VLogStr(" [lapMismatch]"); }
		VLogStr(" rhaLen="); VLogHexVal(rhaLen);
		VLogStr(" ddpLen="); VLogHexVal(ddpLen);
		VLogStr(" dst="); VLogHexVal(destSocket);
		VLogStr(" src="); VLogHexVal(srcSocket);
		VLogStr(" type="); VLogHexVal(ddpType);

		/* If ATP packet (type 3), log control byte, TID, and user bytes */
		if (ddpType == 3 && len > 17) {
			atpControl = (unsigned char)packet[14];
			VLogStr(" atp="); VLogHexVal(atpControl);
			VLogStr(" tid="); VLogHexVal(((unsigned char)packet[16] << 8) | (unsigned char)packet[17]);
			if ((atpControl & 0xC0) == 0x40) {
				VLogStr(" TReq");
			} else if ((atpControl & 0xC0) == 0x80) {
				VLogStr(" TResp");
			} else if ((atpControl & 0xC0) == 0xC0) {
				VLogStr(" TRel");
			}
			/* Log user bytes (bytes 18-21) - contains ASP header in response */
			if (len > 21) {
				VLogStr(" ub=");
				VLogHexVal((unsigned char)packet[18]); VLogStr(" ");
				VLogHexVal((unsigned char)packet[19]); VLogStr(" ");
				VLogHexVal((unsigned char)packet[20]); VLogStr(" ");
				VLogHexVal((unsigned char)packet[21]);
			}
		}
		VLogNL();

		ctx->recvlen = len;
		BlockMoveData(packet, ctx->recvbuf, len);
		/* Skip header (4) + RHA (5) + DDP length field (2) = 11 */
		ctx->recvoff = kHeaderLen + 5 + 2;
		actualLen = (unsigned short)(len - ctx->recvoff);

		if (ctx->mppvars != NULL) {
			BlockMoveData(ctx->recvbuf + kHeaderLen, ctx->mppvars + 1, 5);
			GetSetMyPointer((Ptr)ctx, 1);
			VLogStr("ATLK: >>LRdDispatch sock="); VLogHexVal(destSocket); VLogNL();
			CallLAPReadDispatch(ctx->mppvars, ctx->mppvars + 6,
				len - ctx->recvoff, ctx->recvbuf[kHeaderLen + 2]);
			VLogStr("ATLK: <<LRdDispatch sock="); VLogHexVal(destSocket); VLogNL();
		} else {
			VLogC("ATLK RX: ERROR mppvars NULL!");
		}
	}
}

/* MyWrite - Send packet via shared queue to CFM app
 *
 * Called by the Mac's AppleTalk stack when it wants to send a packet.
 * We capture mppvars here so we can use it later in ATLKDispatchPacket.
 *
 * WDS (Write Data Structure) format:
 *   wds[0]: RHA (5 bytes) + DDP header (3 bytes: dst, src, type)
 *   wds[1..n]: DDP payload segments
 *   Terminated by wds[n].length == 0
 */
#pragma parameter MyWrite(__D2, __A1, __A0)
pascal void MyWrite(long destaddr, Ptr wdsptr, Ptr mppvars) {
	wdsEntry *wds = (wdsEntry *)wdsptr;
	struct mycontext *myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	struct SharedQueues *queues;
	short slot;
	short len = 0;
	short ddpLen;
	char i;
	unsigned char destSocket, srcSocket, ddpType;
	unsigned char atpCtl;
	unsigned short tid;
	unsigned char *p;

	if (!myctx) return;
	myctx->mppvars = mppvars;

	/* Log outgoing packet on single line */
	if (wds[0].length >= 8) {
		/* WDS[0] contains: RHA (5 bytes) + destSocket, srcSocket, ddpType */
		destSocket = (unsigned char)wds[0].ptr[5];
		srcSocket = (unsigned char)wds[0].ptr[6];
		ddpType = (unsigned char)wds[0].ptr[7];

		VLogStr("ATLK TX: node="); VLogHexVal((unsigned char)destaddr);
		VLogStr(" dst="); VLogHexVal(destSocket);
		VLogStr(" src="); VLogHexVal(srcSocket);
		VLogStr(" type="); VLogHexVal(ddpType);

		/* If ATP, log control byte, TID, and user bytes from payload */
		if (ddpType == 3 && wds[1].length >= 8) {
			atpCtl = (unsigned char)wds[1].ptr[0];
			tid = ((unsigned char)wds[1].ptr[2] << 8) | (unsigned char)wds[1].ptr[3];
			VLogStr(" atp="); VLogHexVal(atpCtl);
			VLogStr(" tid="); VLogHexVal(tid);
			if ((atpCtl & 0xC0) == 0x40) {
				VLogStr(" TReq");
			} else if ((atpCtl & 0xC0) == 0x80) {
				VLogStr(" TResp");
			} else if ((atpCtl & 0xC0) == 0xC0) {
				VLogStr(" TRel");
			}
			/* Log user bytes (bytes 4-7) - contains ASP header */
			VLogStr(" ub=");
			VLogHexVal((unsigned char)wds[1].ptr[4]); VLogStr(" ");
			VLogHexVal((unsigned char)wds[1].ptr[5]); VLogStr(" ");
			VLogHexVal((unsigned char)wds[1].ptr[6]); VLogStr(" ");
			VLogHexVal((unsigned char)wds[1].ptr[7]);
		} else if (ddpType == 3 && wds[1].length >= 4) {
			atpCtl = (unsigned char)wds[1].ptr[0];
			tid = ((unsigned char)wds[1].ptr[2] << 8) | (unsigned char)wds[1].ptr[3];
			VLogStr(" atp="); VLogHexVal(atpCtl);
			VLogStr(" tid="); VLogHexVal(tid);
		}
		/* For non-ATP, log first 8 bytes of wds[1] payload */
		else if (wds[1].length >= 8) {
			p = (unsigned char *)wds[1].ptr;
			VLogStr(" payload=");
			VLogHexVal(p[0]); VLogStr(" ");
			VLogHexVal(p[1]); VLogStr(" ");
			VLogHexVal(p[2]); VLogStr(" ");
			VLogHexVal(p[3]); VLogStr(" ");
			VLogHexVal(p[4]); VLogStr(" ");
			VLogHexVal(p[5]); VLogStr(" ");
			VLogHexVal(p[6]); VLogStr(" ");
			VLogHexVal(p[7]);
		}
		VLogNL();
	}

	queues = myctx->queues;
	if (!queues) {
		VLogC("ATLK TX: ERROR queues NULL!");
		return;
	}

	/* Find next slot in outQueue */
	slot = queues->outHead;
	if (queues->outQueue[slot].length != 0) {
		VLogC("ATLK TX: ERROR queue full!");
		return;
	}

	/* Build packet: 4-byte header + 5-byte RHA + DDP with length */
	queues->outQueue[slot].data[0] = 0;           /* status */
	queues->outQueue[slot].data[1] = kProtData;   /* command */
	queues->outQueue[slot].data[2] = wds[0].ptr[2];  /* LAP type from RHA */
	queues->outQueue[slot].data[3] = (unsigned char)destaddr;    /* dest node */
	len = 4;

	/* Copy RHA from first 5 bytes of wds[0] */
	if (wds[0].length >= 5) {
		BlockMoveData(wds[0].ptr, queues->outQueue[slot].data + len, 5);
		len += 5;
	}

	/* Calculate total DDP length: rest of wds[0] + all other WDS entries + 2 for length field */
	ddpLen = 2;
	if (wds[0].length > 5) {
		ddpLen += wds[0].length - 5;  /* Remaining bytes in wds[0] after RHA */
	}
	for (i = 1; wds[i].length; i++) {
		ddpLen += wds[i].length;
	}

	/* Write DDP length field (big-endian) */
	queues->outQueue[slot].data[len] = (ddpLen >> 8) & 0xFF;
	queues->outQueue[slot].data[len + 1] = ddpLen & 0xFF;
	len += 2;

	/* Copy remaining bytes from wds[0] (after RHA: dst, src, type) */
	if (wds[0].length > 5) {
		BlockMoveData(wds[0].ptr + 5, queues->outQueue[slot].data + len, wds[0].length - 5);
		len += wds[0].length - 5;
	}

	/* Copy remaining WDS entries (DDP payload) */
	for (i = 1; wds[i].length; i++) {
		BlockMoveData(wds[i].ptr, queues->outQueue[slot].data + len, wds[i].length);
		len += wds[i].length;
	}

	queues->outQueue[slot].length = len;  /* Mark slot as ready */
	queues->outHead = (slot + 1) % kMaxPackets;
}

#pragma parameter __D0 MyControl(__D0, __D1, __D2, __A1, __A0)
short MyControl(short cmd, long ctx, long port, char *buffer, char *pbuff) {
	struct AInfo *info;
	struct mycontext *myctx;
	OSErr err;
	short tmpshort;

	switch (cmd) {
	case AInstall:
		VLogC("ATLK: AInstall starting");

		myctx = (struct mycontext *)NewPtrSysClear(sizeof(struct mycontext));
		if (!myctx) return memFullErr;

		myctx->recvbuf = NewPtrSys(1024);
		if (!myctx->recvbuf) {
			DisposePtr((Ptr)myctx);
			return memFullErr;
		}

		/* Allocate SharedQueues in system heap */
		myctx->queues = (struct SharedQueues *)NewPtrSysClear(sizeof(struct SharedQueues));
		if (!myctx->queues) {
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return memFullErr;
		}
		myctx->queues->magic = kGestaltCSUP;

		/* Set dispatch function pointer - DRVR calls this to dispatch packets */
		myctx->dispatchPacket = ATLKDispatchPacket;

		/* Store context pointer BEFORE registering Gestalt (callback needs it) */
		GetSetMyPointer((Ptr)myctx, 1);

		/* Register Gestalt selector - callback uses GetSetMyPointer to find queues */
		err = NewGestalt(kGestaltCSUP, GestaltCSUP);
		if (err != noErr && err != gestaltDupSelectorErr) {
			/* gestaltDupSelectorErr is OK - means we already registered */
			DisposePtr((Ptr)myctx->queues);
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			GetSetMyPointer(NULL, 1);
			return err;
		}

		/* Record the port/LAP type assigned by LAP Manager */
		myctx->lapPort = (unsigned long)port;
		VLogStr("ATLK: AInstall port="); VLogHexVal((unsigned char)myctx->lapPort); VLogNL();

		/* Register LAP handler */
		LAPWriteInsert(ctx, port);

		/* Install RAM driver - it will find SharedQueues via Gestalt */
		err = InstallRAMDriver("\p.CSUDP", &myctx->drvrRefNum, 0);
		if (err != noErr) {
			DisposePtr((Ptr)myctx->queues);
			DisposePtr(myctx->recvbuf);
			DisposePtr((Ptr)myctx);
			return err;
		}

		/* Open driver to start accRun timer */
		myctx->pb[0].pb.ioCompletion = NULL;
		myctx->pb[0].pb.ioNamePtr = (Ptr)"\p.CSUDP";
		myctx->pb[0].ctx = myctx;
		err = PBOpenSync((ParamBlockRec *)&myctx->pb[0].pb);
		if (err != noErr) {
			VLogC("ATLK: PBOpenSync failed!");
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
			if (myctx->drvrRefNum) {
				myctx->pb[0].pb.ioCRefNum = myctx->drvrRefNum;
				myctx->pb[0].pb.ioCompletion = NULL;
				PBCloseSync((ParamBlockRec *)&myctx->pb[0].pb);
				RemoveRAMDriver(myctx->drvrRefNum, 0);
			}
			GetSetMyPointer(NULL, 1);
			LAPWriteRemove(port);
			/* Clean up SharedQueues */
			if (myctx->queues) {
				myctx->queues->magic = 0;  /* Invalidate before dispose */
				DisposePtr((Ptr)myctx->queues);
			}
			DisposePtr(myctx->recvbuf);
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
