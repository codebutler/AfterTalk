/* ClassicShare UDP - Classic 68K App using OT via glue libraries
 * Polls Gestalt for SharedQueues - can start before or after driver
 * Build with CodeWarrior as 68K application.
 * Link against OpenTransport.o, OpenTransportApp.o, OpenTptInet.o, SIOUX.68K.Lib, MathLib68K
 */

#include <OpenTransport.h>
#include <OpenTptInternet.h>
#include <Gestalt.h>
#include <Memory.h>
#include <Events.h>
#include <QuickDraw.h>
#include <Fonts.h>
#include <Windows.h>
#include <Menus.h>
#include <TextEdit.h>
#include <Dialogs.h>
#include <SIOUX.h>
#include <stdio.h>

/* From SIOUXGlobals.h - not in standard include path */
extern Boolean SIOUXQuitting;

#include "SharedQueues.h"

static struct SharedQueues *gQueues = NULL;
static EndpointRef gEndpoint = NULL;
static Boolean gRunning = true;
static unsigned long gLastGestaltCheck = 0;

/* Forward declarations */
OSStatus InitUDP(void);
void CleanupUDP(void);
void ProcessOutgoing(void);
void ProcessIncoming(void);

void main(void) {
	EventRecord event;
	OSStatus err;
	long gestaltResponse;
	unsigned long now;

	/* Initialize Toolbox - required for WaitNextEvent */
	InitGraf(&qd.thePort);
	InitFonts();
	InitWindows();
	InitMenus();
	TEInit();
	InitDialogs(NULL);
	InitCursor();

	/* Configure SIOUX - don't ask to save on quit */
	SIOUXSettings.asktosaveonclose = false;

	printf("ClassicShare UDP starting...\n");

	/* Initialize Open Transport and UDP first */
	err = InitUDP();
	if (err != noErr) {
		printf("InitUDP failed: %ld\n", (long)err);
		return;
	}
	printf("UDP endpoint ready on port %d\n", kUDPPort);

	/* Try initial Gestalt lookup */
	err = Gestalt(kGestaltCSUP, &gestaltResponse);
	if (err == noErr && gestaltResponse != 0) {
		gQueues = (struct SharedQueues *)gestaltResponse;
		if (gQueues->magic == kGestaltCSUP) {
			printf("Found SharedQueues from driver at 0x%lx\n", (long)gQueues);
		} else {
			printf("SharedQueues magic mismatch\n");
			gQueues = NULL;
		}
	} else {
		printf("Driver not found yet (Gestalt err %ld) - will keep checking\n", (long)err);
	}

	printf("Press Cmd-Q to quit\n");

	/* Main loop */
	while (gRunning) {
		/* Handle system events */
		if (WaitNextEvent(everyEvent, &event, 30, NULL)) {
			/* Let SIOUX handle all events (including Quit menu) */
			SIOUXHandleOneEvent(&event);
		}

		/* Check if SIOUX wants to quit (user selected Quit from menu) */
		if (SIOUXQuitting) {
			gRunning = false;
		}

		/* If no queues yet, poll Gestalt periodically (every ~2 seconds) */
		if (gQueues == NULL) {
			now = TickCount();
			if (now - gLastGestaltCheck > 120) {  /* 120 ticks = 2 sec */
				gLastGestaltCheck = now;
				err = Gestalt(kGestaltCSUP, &gestaltResponse);
				if (err == noErr && gestaltResponse != 0) {
					gQueues = (struct SharedQueues *)gestaltResponse;
					if (gQueues->magic == kGestaltCSUP) {
						printf("Found SharedQueues from driver at 0x%lx\n", (long)gQueues);
					} else {
						gQueues = NULL;
					}
				}
			}
		}

		/* Process packets if we have both endpoint and queues */
		if (gEndpoint != NULL && gQueues != NULL) {
			ProcessOutgoing();
			ProcessIncoming();
		}
	}

	printf("Shutting down...\n");
	CleanupUDP();
}

OSStatus InitUDP(void) {
	OSStatus err;
	TEndpointInfo info;
	InetAddress addr;
	TBind bindReq, bindRet;

	err = InitOpenTransport();
	if (err != noErr) {
		printf("InitOpenTransport failed: %ld\n", (long)err);
		return err;
	}

	gEndpoint = OTOpenEndpoint(OTCreateConfiguration("udp"), 0, &info, &err);
	if (err != noErr) {
		printf("OTOpenEndpoint failed: %ld\n", (long)err);
		CloseOpenTransport();
		return err;
	}
	if (gEndpoint == NULL) {
		printf("OTOpenEndpoint returned NULL\n");
		CloseOpenTransport();
		return -1;
	}

	/* Bind to port 1029 */
	OTInitInetAddress(&addr, kUDPPort, 0);
	bindReq.addr.len = sizeof(addr);
	bindReq.addr.maxlen = sizeof(addr);
	bindReq.addr.buf = (UInt8*)&addr;
	bindReq.qlen = 0;
	bindRet.addr.len = 0;
	bindRet.addr.maxlen = sizeof(addr);
	bindRet.addr.buf = (UInt8*)&addr;
	bindRet.qlen = 0;

	err = OTBind(gEndpoint, &bindReq, &bindRet);
	if (err != noErr) {
		printf("OTBind to port %d failed: %ld\n", kUDPPort, (long)err);
		OTCloseProvider(gEndpoint);
		CloseOpenTransport();
		return err;
	}

	/* Set non-blocking mode */
	err = OTSetNonBlocking(gEndpoint);
	if (err != noErr) {
		printf("OTSetNonBlocking failed: %ld (continuing anyway)\n", (long)err);
	}

	/* Enable broadcast */
	{
		TOptMgmt optReq, optRet;
		TOption *opt;
		unsigned char optBuf[64];
		unsigned char optRetBuf[64];

		opt = (TOption*)optBuf;
		opt->len = kOTFourByteOptionSize;
		opt->level = INET_IP;
		opt->name = IP_BROADCAST;
		*(UInt32*)opt->value = 1;

		optReq.opt.buf = optBuf;
		optReq.opt.len = opt->len;
		optReq.opt.maxlen = sizeof(optBuf);
		optReq.flags = T_NEGOTIATE;

		optRet.opt.buf = optRetBuf;
		optRet.opt.len = 0;
		optRet.opt.maxlen = sizeof(optRetBuf);
		optRet.flags = 0;

		err = OTOptionManagement(gEndpoint, &optReq, &optRet);
		if (err != noErr) {
			printf("OTOptionManagement (broadcast) failed: %ld (continuing anyway)\n", (long)err);
		}
	}

	return noErr;
}

void CleanupUDP(void) {
	if (gEndpoint) {
		OTCloseProvider(gEndpoint);
		gEndpoint = NULL;
	}
	CloseOpenTransport();
}

void ProcessOutgoing(void) {
	InetAddress destAddr;
	TUnitData udata;
	short slot;

	if (!gQueues || !gEndpoint) return;

	slot = gQueues->outTail;
	while (gQueues->outQueue[slot].length != 0) {
		printf("TX: %d bytes from slot %d\n", gQueues->outQueue[slot].length, slot);

		/* Send to broadcast address on port 1029 */
		OTInitInetAddress(&destAddr, kUDPPort, 0xFFFFFFFF);

		udata.addr.len = sizeof(destAddr);
		udata.addr.maxlen = sizeof(destAddr);
		udata.addr.buf = (UInt8*)&destAddr;
		udata.opt.len = 0;
		udata.opt.maxlen = 0;
		udata.opt.buf = NULL;
		udata.udata.len = gQueues->outQueue[slot].length;
		udata.udata.maxlen = gQueues->outQueue[slot].length;
		udata.udata.buf = gQueues->outQueue[slot].data;

		OTSndUData(gEndpoint, &udata);  /* Ignore errors, fire-and-forget */

		gQueues->outQueue[slot].length = 0;  /* Mark consumed */
		slot = (slot + 1) % kMaxPackets;
	}
	gQueues->outTail = slot;
}

void ProcessIncoming(void) {
	InetAddress srcAddr;
	TUnitData udata;
	OTFlags flags = 0;
	OTResult result;
	short slot;
	unsigned char buffer[kMaxPacketSize];

	if (!gQueues || !gEndpoint) return;

	/* Check if data available before trying to receive */
	result = OTLook(gEndpoint);
	if (result != T_DATA && result != T_UDERR) return;

	/* Try to receive a packet */
	udata.addr.len = 0;
	udata.addr.maxlen = sizeof(srcAddr);
	udata.addr.buf = (UInt8*)&srcAddr;
	udata.opt.len = 0;
	udata.opt.maxlen = 0;
	udata.opt.buf = NULL;
	udata.udata.len = 0;
	udata.udata.maxlen = sizeof(buffer);
	udata.udata.buf = buffer;

	result = OTRcvUData(gEndpoint, &udata, &flags);
	if (result != noErr) return;

	/* Find next slot in inQueue */
	slot = gQueues->inHead;
	if (gQueues->inQueue[slot].length != 0) {
		printf("RX: queue full (runCount=%ld, inTail=%d), dropping %d byte packet\n",
		       gQueues->driverRunCount, gQueues->inTail, (int)udata.udata.len);
		return;
	}

	/* Copy packet to queue */
	BlockMoveData(buffer, gQueues->inQueue[slot].data, udata.udata.len);
	gQueues->inQueue[slot].length = udata.udata.len;
	gQueues->inHead = (slot + 1) % kMaxPackets;

	printf("RX: %d bytes to slot %d\n", (int)udata.udata.len, slot);
}
