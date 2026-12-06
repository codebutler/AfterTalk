/* AfterTalk UDP - atlk.h
 * Hybrid architecture: driver communicates with companion app via shared queues.
 * Based on AVPN 0.4.9.1, simplified for broadcast UDP without auth.
 */

#ifndef __ATLK_H__
#define __ATLK_H__

#include <MacTCP.h>
#include <OSUtils.h>
#include <Retrace.h>
#include <Errors.h>
#include "SharedQueues.h"

struct mycontext;

struct MyUDPPB {
	UDPiopb pb;
	struct mycontext *ctx;
};
typedef struct MyUDPPB MyUDPPB;

struct mycontext {
	/* AppleTalk state */
	unsigned char assignedaddr;
	Ptr recvbuf;
	unsigned short recvlen;
	unsigned short recvoff;
	Ptr mppvars;
	unsigned long lapPort; /* Port/LAP type passed by LAP Manager at install */

	/* RAM driver */
	short drvrRefNum;

	/* For compatibility with driver.c InstallRAMDriver */
	MyUDPPB pb[1];

	/* Hybrid architecture: pointer to shared queues (registered via Gestalt 'ATUP') */
	struct SharedQueues *queues;

	/* Function pointer for LAP dispatch - called by DRVR, implemented in ATLK */
	void (*dispatchPacket)(struct mycontext *ctx, Ptr packet, short len);

	/* Re-entrancy guard for draining inbound queue */
	volatile unsigned char drainActive;

	/* Cached QEMU virtio console MMIO register (initialized once at non-interrupt time) */
	volatile char *vlogReg;

	/* VBL task if used */
	VBLTask vbl;
	unsigned char vblInstalled;
};

#endif /* __ATLK_H__ */
