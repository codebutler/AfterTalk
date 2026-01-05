/* ClassicShare UDP - drvr.c
 * RAM driver that polls SharedQueues for incoming packets.
 * Based on AVPN 0.4.9.1, simplified to remove MacTCP/auth/DNS.
 * Build as code resource type 'DRVR' ID 48
 */

#include <Memory.h>
#include <Devices.h>
#include <Errors.h>
#include <Gestalt.h>
#include "atlk.h"

short AdevDrvOpen(IOParamPtr p, DCtlPtr d);
short AdevDrvControl(CntrlParamPtr p, DCtlPtr d);
short AdevDrvClose(IOParamPtr p, DCtlPtr d);

/* Local copies of dispatch functions - DRVR is a separate code resource
 * and cannot link to functions in ATLK. Each code resource needs its own
 * copy of GetSetMyPointer because it stores data inside the code itself. */

asm Ptr GetSetMyPointer(Ptr mypointer, char set);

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

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	bytesleft = myctx->recvlen - myctx->recvoff;
	ret = len > bytesleft ? bytesleft : len;
	BlockMove(myctx->recvbuf + myctx->recvoff, buffer, ret);
	myctx->recvoff += ret;

	return myctx->recvlen - myctx->recvoff;
}

#pragma parameter __D0 ReadRest(__A0, __D0)
long ReadRest(Ptr buffer, unsigned long len) {
	struct mycontext *myctx;
	long ret = 0;
	long bytesleft;

	myctx = (struct mycontext *)GetSetMyPointer(NULL, 0);
	if (len) {
		bytesleft = myctx->recvlen - myctx->recvoff;
		ret = len > bytesleft ? bytesleft : len;
		BlockMove(myctx->recvbuf + myctx->recvoff, buffer, ret);
		myctx->recvoff += ret;

		if (ret < len) {
			ret = len - ret;
		} else {
			ret = ret - bytesleft;
		}
	}
	return ret;
}

short AdevDrvOpen(IOParamPtr p, DCtlPtr d) {
	MyUDPPB *mypb = (MyUDPPB*)p;

	d->dCtlFlags |= dNeedLockMask | dRAMBasedMask | dOpenedMask;
	d->dCtlStorage = (Handle)mypb->ctx;

	d->dCtlDelay = 1;
	d->dCtlFlags |= dNeedTimeMask;

	return noErr;
}

short AdevDrvControl(CntrlParamPtr p, DCtlPtr d) {
	struct mycontext *ctx = (struct mycontext *)d->dCtlStorage;
	struct SharedQueues *queues;
	long gestaltResult;
	short slot;
	Ptr packet;
	short len;

	switch(p->csCode) {
	case accRun:
		/* Try to find shared queues if not yet found */
		if (!ctx->queues) {
			if (Gestalt('CSUP', &gestaltResult) == noErr) {
				queues = (struct SharedQueues *)gestaltResult;
				if (queues && queues->magic == 'CSUP') {
					ctx->queues = queues;
				}
			}
		}

		queues = ctx->queues;
		if (!queues) {
			/* CFM app not running yet, try again later */
			d->dCtlDelay = 60;  /* 1 second */
			return noErr;
		}

		/* Set context pointer so ReadPacket/ReadRest can find it */
		GetSetMyPointer((Ptr)ctx, 1);

		/* Poll inQueue for received packets */
		slot = queues->inTail;
		while (queues->inQueue[slot].length != 0) {
			packet = (Ptr)queues->inQueue[slot].data;
			len = queues->inQueue[slot].length;

			/* Dispatch to AppleTalk if it's a data packet */
			if (packet[1] == kProtData && packet[0] == 0) {
				/* Copy to receive buffer */
				ctx->recvlen = len;
				BlockMoveData(packet, ctx->recvbuf, len);

				/* Skip 4-byte header + 5 bytes for RHA (dest, src, type, len, len) */
				ctx->recvoff = kHeaderLen + 5;

				/* Copy LAP header to mppvars+1 (dest, src, type, len, len) */
				BlockMoveData(ctx->recvbuf + kHeaderLen, ctx->mppvars + 1, 5);

				/* Dispatch: LAP type is at offset kHeaderLen+2 in packet */
				CallLAPReadDispatch(ctx->mppvars, ctx->mppvars + 6,
					len - ctx->recvoff, ctx->recvbuf[kHeaderLen + 2]);
			}

			queues->inQueue[slot].length = 0;  /* Mark consumed */
			slot = (slot + 1) % kMaxPackets;
		}
		queues->inTail = slot;

		d->dCtlDelay = 1;  /* Poll frequently */
		return noErr;

	default:
		return paramErr;
	}
}

short AdevDrvClose(IOParamPtr p, DCtlPtr d) {
	d->dCtlFlags &= ~dNeedTimeMask;
	return noErr;
}

short main(IOParamPtr p, DCtlPtr d, short cmd) {
	switch(cmd) {
	case 0: return AdevDrvOpen(p, d);
	case 1: return paramErr;
	case 2: return AdevDrvControl((CntrlParamPtr)p, d);
	case 3: return statusErr;
	case 4: return AdevDrvClose(p, d);
	}

	return noErr;
}
