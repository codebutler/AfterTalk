/* ClassicShare UDP - drvr.c
 * RAM driver that polls SharedQueues for incoming packets.
 * Build as code resource type 'DRVR' ID 48
 */

#include <Memory.h>
#include <Devices.h>
#include <Errors.h>
#include "atlk.h"

/* Local copy of GetSetMyPointer - DRVR is a separate code resource */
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

/* Forward declarations */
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
	link a6, #0
	movem.l d2/a2-a4, -(sp)     /* Save only regs we clobber */

	lea Read, a4
	move.l 8(a6), a2            /* mppvars */
	move.l 12(a6), a3           /* buffer */
	move.l #0xFFFF0000, d2
	move.b 19(a6), d2           /* laptype (low byte of 4th param) */
	move.l 16(a6), d1           /* length */
	moveq #1, d0
	move.l 0xB18, a1

	jsr 2(a1)

	movem.l (sp)+, d2/a2-a4     /* Restore regs */
	unlk a6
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
	short slot;
	Ptr packet;
	short len;

	switch(p->csCode) {
	case accRun:
		if (!ctx) {
			d->dCtlDelay = 60;
			return noErr;
		}

		queues = ctx->queues;
		if (!queues) {
			d->dCtlDelay = 60;
			return noErr;
		}

		/* Mark that driver has run - app can check this */
		queues->driverRunCount++;

		/* Set context pointer so ReadPacket/ReadRest can find it */
		GetSetMyPointer((Ptr)ctx, 1);

		/* Poll inQueue for received packets */
		for (slot = 0; slot < 16; slot++) {
			if (queues->inQueue[slot].length != 0) {
				packet = (Ptr)queues->inQueue[slot].data;
				len = queues->inQueue[slot].length;

				/* Dispatch to AppleTalk */
				if (packet[1] == kProtData && packet[0] == 0 && ctx->recvbuf != NULL && len < 1024) {
					ctx->recvlen = len;
					BlockMoveData(packet, ctx->recvbuf, len);
					ctx->recvoff = kHeaderLen + 5;

					if (ctx->mppvars != NULL) {
						BlockMoveData(ctx->recvbuf + kHeaderLen, ctx->mppvars + 1, 5);

						CallLAPReadDispatch(ctx->mppvars, ctx->mppvars + 6,
							len - ctx->recvoff, ctx->recvbuf[kHeaderLen + 2]);
					}
				}

				queues->inQueue[slot].length = 0;  /* Clear slot */
			}
		}
		queues->inTail = queues->inHead;

		d->dCtlDelay = 1;
		return noErr;

		/* Original while loop - disabled */
		slot = queues->inTail;
		while (queues->inQueue[slot].length != 0) {
			packet = (Ptr)queues->inQueue[slot].data;
			len = queues->inQueue[slot].length;

			/* Dispatch to AppleTalk if it's a data packet */
			if (packet[1] == kProtData && packet[0] == 0 && ctx->mppvars != NULL) {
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
