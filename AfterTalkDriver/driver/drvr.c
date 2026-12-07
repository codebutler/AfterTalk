/* AfterTalk UDP - drvr.c
 * RAM driver that polls SharedQueues for incoming packets.
 * Calls into ATLK via function pointer for LAP dispatch.
 * Build as code resource type 'DRVR' ID 48
 */

#include <Memory.h>
#include <Devices.h>
#include <Errors.h>
#include <OSUtils.h>
#include "atlk.h"
#include "vlog.h"

static void DrainIncoming(struct mycontext *ctx);
short AdevDrvOpen(IOParamPtr p, DCtlPtr d);
short AdevDrvControl(CntrlParamPtr p, DCtlPtr d);
short AdevDrvClose(IOParamPtr p, DCtlPtr d);

static void DrainIncoming(struct mycontext *ctx) {
	struct SharedQueues *queues;
	short slot;
	short pktLen;

	if (!ctx || ctx->drainActive) return;
	queues = ctx->queues;
	if (!queues || queues->magic != kGestaltATUP) return;

	slot = queues->inTail;
	if (slot < 0 || slot >= kMaxPackets) {
		queues->inTail = 0;
		return;
	}

	/* Process ONE packet per invocation so AFP's event loop gets CPU time between packets. */
	pktLen = queues->inQueue[slot].length;
	if (pktLen == 0) {
		return;
	}

	ctx->drainActive = 1;

	VLogStr("ATLK DRVR: drain slot="); VLogDecVal((unsigned long)slot);
	VLogStr(" len="); VLogDecVal((unsigned long)pktLen); VLogNL();

	if (pktLen >= kMinPacketSize && pktLen <= kMaxPacketSize) {
		if (ctx->dispatchPacket) {
			ctx->dispatchPacket(ctx,
				(Ptr)queues->inQueue[slot].data,
				pktLen);
		} else {
			VLogC("ATLK DRVR: dispatchPacket NULL, dropping");
		}
	} else {
		VLogC("ATLK DRVR: invalid packet length, dropping");
	}

	/* Release slot after dispatch completes */
	queues->inQueue[slot].length = 0;
	queues->inTail = (short)((slot + 1) % kMaxPackets);

	VLogStr("ATLK DRVR: drain done tail="); VLogDecVal((unsigned long)queues->inTail); VLogNL();

	ctx->drainActive = 0;
}

short AdevDrvOpen(IOParamPtr p, DCtlPtr d) {
	MyUDPPB *mypb = (MyUDPPB *)p;

	/* CRITICAL: Subsequent OpenDriver("\p.ATUDP") calls from the companion app pass
	 * a plain IOParam (NOT MyUDPPB). Never overwrite an already-initialized dCtlStorage! */
	if (d->dCtlStorage != NULL) {
		return noErr;
	}

	d->dCtlFlags |= dNeedLockMask | dRAMBasedMask | dOpenedMask;
	d->dCtlStorage = (Handle)mypb->ctx;

	d->dCtlDelay = 1;
	d->dCtlFlags |= dNeedTimeMask;

	return noErr;
}

short AdevDrvControl(CntrlParamPtr p, DCtlPtr d) {
	struct mycontext *ctx = (struct mycontext *)d->dCtlStorage;
	struct SharedQueues *queues;

	switch (p->csCode) {
	case accRun:
		if (!ctx) {
			d->dCtlDelay = 60;
			return noErr;
		}

		queues = ctx->queues;
		if (!queues || queues->magic != kGestaltATUP) {
			d->dCtlDelay = 60;
			return noErr;
		}

		/* Mark that driver has run - app can check this */
		queues->driverRunCount++;

		/* Check for incoming packets and dispatch one */
		if (queues->inTail >= 0 && queues->inTail < kMaxPackets &&
		    queues->inQueue[queues->inTail].length != 0) {
			DrainIncoming(ctx);
		}

		d->dCtlDelay = 1;
		return noErr;

	case kATUDPKick:
		if (!ctx) return noErr;
		queues = ctx->queues;
		if (!queues || queues->magic != kGestaltATUP) return noErr;

		VLogStr("ATLK DRVR: kick head="); VLogDecVal((unsigned long)queues->inHead);
		VLogStr(" tail="); VLogDecVal((unsigned long)queues->inTail);
		VLogNL();

		DrainIncoming(ctx);
		return noErr;

	default:
		return paramErr;
	}
}

short AdevDrvClose(IOParamPtr p, DCtlPtr d) {
	#pragma unused(p)
	d->dCtlFlags &= ~dNeedTimeMask;
	d->dCtlStorage = NULL;
	return noErr;
}

short main(IOParamPtr p, DCtlPtr d, short cmd) {
	switch (cmd) {
	case 0: return AdevDrvOpen(p, d);
	case 1: return paramErr;
	case 2: return AdevDrvControl((CntrlParamPtr)p, d);
	case 3: return statusErr;
	case 4: return AdevDrvClose(p, d);
	}

	return noErr;
}
