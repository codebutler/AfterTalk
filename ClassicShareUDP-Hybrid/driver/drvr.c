/* ClassicShare UDP - drvr.c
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
static void ScheduleDrain(struct mycontext *ctx);
static pascal void AdevDeferredTask(void);
short AdevDrvOpen(IOParamPtr p, DCtlPtr d);
short AdevDrvControl(CntrlParamPtr p, DCtlPtr d);
short AdevDrvClose(IOParamPtr p, DCtlPtr d);

static struct mycontext *gDeferredCtx = NULL;
static pascal void (*gDeferredProc)(void) = NULL;

static pascal void AdevDeferredTask(void) {
	struct mycontext *ctx = gDeferredCtx;
	if (!ctx) {
		VLogC("ATLK DRVR: deferred ctx NULL");
		return;
	}
	VLogStr("ATLK DRVR: deferred ctx="); VLogHexVal((unsigned long)ctx);
	VLogStr(" sched="); VLogDecVal(ctx->dtScheduled);
	VLogStr(" active="); VLogDecVal(ctx->drainActive);
	if (ctx->queues) {
		VLogStr(" head="); VLogDecVal(ctx->queues->inHead);
		VLogStr(" tail="); VLogDecVal(ctx->queues->inTail);
		VLogStr(" len="); VLogDecVal(ctx->queues->inQueue[ctx->queues->inTail].length);
	} else {
		VLogStr(" queues=NULL");
	}
	VLogNL();
	ctx->dtScheduled = 0;
	DrainIncoming(ctx);
}

static void ScheduleDrain(struct mycontext *ctx) {
	OSErr err;

	if (!ctx) return;
	if (ctx->dtScheduled) {
		VLogC("ATLK DRVR: schedule skipped (dtScheduled)");
		return;
	}
	if (ctx->drainActive) {
		VLogC("ATLK DRVR: schedule skipped (drainActive)");
		return;
	}

	ctx->dt.qType = dtQType;
	ctx->dt.dtFlags = 0;
	if (!gDeferredProc) {
		gDeferredProc = AdevDeferredTask;
	}
	ctx->dt.dtAddr = gDeferredProc;
	ctx->dt.dtParam = (long)ctx;
	ctx->dt.dtReserved = 0;

	gDeferredCtx = ctx;
	err = DTInstall(&ctx->dt);
	if (err == noErr) {
		ctx->dtScheduled = 1;
		VLogC("ATLK DRVR: scheduled deferred drain");
	} else {
		VLogStr("ATLK DRVR: DTInstall err="); VLogHexVal((unsigned long)err); VLogNL();
	}
}

static void DrainIncoming(struct mycontext *ctx) {
	struct SharedQueues *queues;
	short slot;

	if (!ctx || ctx->drainActive) return;
	queues = ctx->queues;
	if (!queues) return;

	/* CRITICAL: Process only ONE packet per invocation!
	 *
	 * AVPN processes one packet per MacTCP completion routine call.
	 * Between packets, the system can run AFP's event loop, which
	 * processes queued commands and sends responses.
	 *
	 * Our original code drained ALL packets in a while loop. This
	 * prevented AFP from ever getting CPU time between packets.
	 * FPLogin would be queued but never processed because AFP's
	 * event loop never ran.
	 *
	 * Now we process one packet and let accRun handle the next one
	 * on the next timer tick. This gives AFP time to run.
	 */
	if (queues->inQueue[queues->inTail].length == 0) {
		return;
	}

	ctx->drainActive = 1;

	slot = queues->inTail;
	VLogStr("ATLK DRVR: drain slot="); VLogDecVal(slot);
	VLogStr(" len="); VLogDecVal(queues->inQueue[slot].length); VLogNL();

	if (ctx->dispatchPacket) {
		ctx->dispatchPacket(ctx,
			(Ptr)queues->inQueue[slot].data,
			queues->inQueue[slot].length);
	} else {
		VLogC("ATLK DRVR: dispatchPacket NULL, dropping");
	}

	queues->inQueue[slot].length = 0;
	queues->inTail = (slot + 1) % kMaxPackets;

	VLogStr("ATLK DRVR: drain done tail="); VLogDecVal(queues->inTail); VLogNL();

	ctx->drainActive = 0;

	/* Don't schedule more drains - let accRun handle remaining packets
	 * on the next timer tick. This gives AFP time to process. */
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

		/* DISABLED: VBL task now handles packet dispatch at TRUE interrupt time.
		 * accRun runs at "system task time" which is NOT true interrupt context.
		 * VBL runs during vertical blank which IS true interrupt context.
		 * AFP may require true interrupt context for command dispatch.
		 *
		 * Keep accRun enabled but only for driverRunCount increment.
		 */
#if 0
		if (queues->inQueue[queues->inTail].length != 0) {
			VLogC("ATLK DRVR: accRun draining");
			DrainIncoming(ctx);
		}
#endif

		d->dCtlDelay = 1;
		return noErr;

	case kCSUDPKick:
		/* EXPERIMENT: Don't drain on kick. Let accRun handle ALL dispatch.
		 *
		 * The kick comes from application context (app calling PBControl).
		 * accRun runs at interrupt time (Device Manager timer).
		 *
		 * AFP may expect packets to arrive from interrupt context, like
		 * real hardware drivers. AVPN dispatches from MacTCP completion
		 * routines which are also interrupt/callback context.
		 *
		 * By doing nothing here, packets wait in the queue until accRun
		 * fires (every 1/60th second) and processes them at interrupt time.
		 */
		if (!ctx) return noErr;
		queues = ctx->queues;
		if (!queues) return noErr;
		VLogStr("ATLK DRVR: kick ignored, waiting for accRun. head=");
		VLogDecVal(queues->inHead);
		VLogStr(" tail="); VLogDecVal(queues->inTail);
		VLogNL();
		/* Don't drain - let accRun handle it at interrupt time */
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
