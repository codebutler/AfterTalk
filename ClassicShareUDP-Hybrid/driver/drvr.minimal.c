/* ClassicShare UDP - drvr.minimal.c
 * Minimal test version - just sets up context, no packet processing
 */

#include <Memory.h>
#include <Devices.h>
#include <Errors.h>
#include "atlk.h"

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

short AdevDrvOpen(IOParamPtr p, DCtlPtr d) {
	MyUDPPB *mypb = (MyUDPPB*)p;

	d->dCtlFlags |= dNeedLockMask | dRAMBasedMask | dOpenedMask;
	d->dCtlStorage = (Handle)mypb->ctx;

	d->dCtlDelay = 60;
	d->dCtlFlags |= dNeedTimeMask;

	return noErr;
}

short AdevDrvControl(CntrlParamPtr p, DCtlPtr d) {
	struct mycontext *ctx = (struct mycontext *)d->dCtlStorage;

	switch(p->csCode) {
	case accRun:
		if (!ctx || !ctx->queues) {
			d->dCtlDelay = 60;
			return noErr;
		}

		/* Set context for dispatch functions */
		GetSetMyPointer((Ptr)ctx, 1);

		d->dCtlDelay = 60;  /* Poll every second */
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
