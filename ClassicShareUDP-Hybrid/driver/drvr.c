/* ClassicShare UDP - drvr.c
 * RAM driver that polls SharedQueues for incoming packets.
 * Calls into ATLK via function pointer for LAP dispatch.
 * Build as code resource type 'DRVR' ID 48
 */

#include <Memory.h>
#include <Devices.h>
#include <Errors.h>
#include "atlk.h"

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

		/* Poll inQueue for received packets */
		for (slot = 0; slot < 16; slot++) {
			if (queues->inQueue[slot].length != 0) {
				/* Call into ATLK for dispatch - this is the key change!
				 * All LAP Manager interaction happens in ATLK's code space.
				 */
				if (ctx->dispatchPacket) {
					ctx->dispatchPacket(ctx,
						(Ptr)queues->inQueue[slot].data,
						queues->inQueue[slot].length);
				}

				queues->inQueue[slot].length = 0;  /* Clear slot */
			}
		}
		queues->inTail = queues->inHead;

		d->dCtlDelay = 1;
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
