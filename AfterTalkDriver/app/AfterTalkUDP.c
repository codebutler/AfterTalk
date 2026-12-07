/* AfterTalk UDP - Classic 68K App using Open Transport via glue libraries
 * Polls Gestalt ('ATUP') for SharedQueues - can start before or after driver.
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
#include <Errors.h>
#include <OSUtils.h>
#include <Devices.h>
#include <stdio.h>

/* From SIOUXGlobals.h - not in standard include path */
extern Boolean SIOUXQuitting;

#include "SharedQueues.h"
#include "vlog.h"

static struct SharedQueues *gQueues = NULL;
static EndpointRef gEndpoint = NULL;
static Boolean gRunning = true;
static unsigned long gLastGestaltCheck = 0;
static InetHost gLocalIP = 0;
static short gDriverRefNum = 0;
static unsigned long gLastDriverOpenAttempt = 0;

/* Format IP address as string */
static void FormatIP(InetHost ip, char *buf) {
	sprintf(buf, "%d.%d.%d.%d",
		(int)((ip >> 24) & 0xFF),
		(int)((ip >> 16) & 0xFF),
		(int)((ip >> 8) & 0xFF),
		(int)(ip & 0xFF));
}

static void EnsureDriverOpen(void) {
	OSErr err;

	if (gDriverRefNum != 0) return;
	if (TickCount() - gLastDriverOpenAttempt < 120) return;
	gLastDriverOpenAttempt = TickCount();

	VLogC("APP: OpenDriver .ATUDP attempt");
	err = OpenDriver("\p.ATUDP", &gDriverRefNum);
	if (err != noErr) {
		VLogStr("APP: OpenDriver .ATUDP err="); VLogHexVal((unsigned long)err); VLogNL();
	} else {
		VLogStr("APP: OpenDriver .ATUDP ok ref="); VLogHexVal((unsigned long)gDriverRefNum); VLogNL();
	}
}

static void KickDriver(void) {
	CntrlParam pb;
	OSErr err;
	unsigned char *p;
	short i;

	if (gDriverRefNum == 0) return;

	p = (unsigned char *)&pb;
	for (i = 0; i < (short)sizeof(pb); i++) {
		p[i] = 0;
	}
	pb.ioCompletion = NULL;
	pb.ioNamePtr = NULL;
	pb.ioVRefNum = 0;
	pb.ioCRefNum = gDriverRefNum;
	pb.csCode = kATUDPKick;
	pb.csParam[0] = 0;
	pb.csParam[1] = 0;

	err = PBControlSync((ParmBlkPtr)&pb);
	if (err != noErr) {
		VLogStr("APP: kick PBControlSync err="); VLogHexVal((unsigned long)err); VLogNL();
	}
}

/* Clear any pending T_UDERR indication on the UDP endpoint so future sends/receives succeed */
static void DrainUDPError(void) {
	if (!gEndpoint) return;
	if (OTLook(gEndpoint) == T_UDERR) {
		(void)OTRcvUDErr(gEndpoint, NULL);
	}
}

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

	InitGraf(&qd.thePort);
	InitFonts();
	InitWindows();
	InitMenus();
	TEInit();
	InitDialogs(NULL);
	InitCursor();

	SIOUXSettings.asktosaveonclose = false;
	VLogInit();

	printf("AfterTalk UDP starting...\n");

	err = InitUDP();
	if (err != noErr) {
		printf("InitUDP failed: %ld\n", (long)err);
		return;
	}
	printf("UDP endpoint ready on port %d\n", kUDPPort);

	err = Gestalt(kGestaltATUP, &gestaltResponse);
	if (err == noErr && gestaltResponse != 0) {
		gQueues = (struct SharedQueues *)gestaltResponse;
		if (gQueues->magic == kGestaltATUP) {
			printf("Found SharedQueues from driver at 0x%lx\n", (long)gQueues);
		} else {
			printf("SharedQueues magic mismatch\n");
			gQueues = NULL;
		}
	} else {
		printf("Driver not found yet (Gestalt err %ld) - will keep checking\n", (long)err);
	}

	printf("Press Cmd-Q to quit\n");

	/* Main loop — 1-tick sleep keeps AFP latency low (~16ms) instead of 500ms */
	while (gRunning) {
		if (WaitNextEvent(everyEvent, &event, 1, NULL)) {
			SIOUXHandleOneEvent(&event);
		}

		if (SIOUXQuitting) {
			gRunning = false;
		}

		if (gQueues != NULL && gQueues->magic != kGestaltATUP) {
			/* Driver shut down cleanly */
			printf("Driver shut down; detaching from SharedQueues.\n");
			gQueues = NULL;
			gDriverRefNum = 0;
		}

		if (gQueues == NULL) {
			now = TickCount();
			if (now - gLastGestaltCheck > 120) {
				gLastGestaltCheck = now;
				err = Gestalt(kGestaltATUP, &gestaltResponse);
				if (err == noErr && gestaltResponse != 0) {
					gQueues = (struct SharedQueues *)gestaltResponse;
					if (gQueues->magic == kGestaltATUP) {
						printf("Found SharedQueues from driver at 0x%lx\n", (long)gQueues);
					} else {
						gQueues = NULL;
					}
				}
			}
		}

		if (gEndpoint != NULL && gQueues != NULL && gQueues->magic == kGestaltATUP) {
			EnsureDriverOpen();
			ProcessOutgoing();
			ProcessIncoming();
		}
	}

	printf("Shutting down...\n");
	CleanupUDP();
	/* NOTE: Do NOT call CloseDriver(gDriverRefNum) here!
	 * .ATUDP is a shared system RAM driver owned by the ATLK extension;
	 * closing it from the companion app would disable AppleTalk packet polling. */
	gDriverRefNum = 0;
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
	if (err != noErr || gEndpoint == NULL) {
		printf("OTOpenEndpoint failed: %ld\n", (long)err);
		CloseOpenTransport();
		return (err != noErr) ? err : -1;
	}

	OTInitInetAddress(&addr, kUDPPort, 0);
	bindReq.addr.len = sizeof(addr);
	bindReq.addr.maxlen = sizeof(addr);
	bindReq.addr.buf = (UInt8 *)&addr;
	bindReq.qlen = 0;
	bindRet.addr.len = 0;
	bindRet.addr.maxlen = sizeof(addr);
	bindRet.addr.buf = (UInt8 *)&addr;
	bindRet.qlen = 0;

	err = OTBind(gEndpoint, &bindReq, &bindRet);
	if (err != noErr) {
		printf("OTBind to port %d failed: %ld\n", kUDPPort, (long)err);
		OTCloseProvider(gEndpoint);
		gEndpoint = NULL;
		CloseOpenTransport();
		return err;
	}

	{
		InetInterfaceInfo ifInfo;
		err = OTInetGetInterfaceInfo(&ifInfo, kDefaultInetInterface);
		if (err == noErr) {
			char ipBuf[20];
			gLocalIP = ifInfo.fAddress;
			FormatIP(gLocalIP, ipBuf);
			printf("Local IP: %s\n", ipBuf);
		}
	}

	err = OTSetNonBlocking(gEndpoint);
	if (err != noErr) {
		printf("OTSetNonBlocking failed: %ld (continuing anyway)\n", (long)err);
	}

	{
		TOptMgmt optReq, optRet;
		TOption *opt;
		unsigned char optBuf[64];
		unsigned char optRetBuf[64];

		opt = (TOption *)optBuf;
		opt->len = kOTFourByteOptionSize;
		opt->level = INET_IP;
		opt->name = IP_BROADCAST;
		*(UInt32 *)opt->value = 1;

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
	OSStatus err;
	short slot;
	short pktLen;

	if (!gQueues || !gEndpoint || gQueues->magic != kGestaltATUP) return;

	slot = gQueues->outTail;
	if (slot < 0 || slot >= kMaxPackets) {
		slot = 0;
		gQueues->outTail = 0;
	}

	while (gQueues->outQueue[slot].length != 0) {
		pktLen = gQueues->outQueue[slot].length;
		if (pktLen >= kMinPacketSize && pktLen <= kMaxPacketSize) {
			OTInitInetAddress(&destAddr, kUDPPort, 0xFFFFFFFFUL);

			udata.addr.len = sizeof(destAddr);
			udata.addr.maxlen = sizeof(destAddr);
			udata.addr.buf = (UInt8 *)&destAddr;
			udata.opt.len = 0;
			udata.opt.maxlen = 0;
			udata.opt.buf = NULL;
			udata.udata.len = (size_t)pktLen;
			udata.udata.maxlen = (size_t)pktLen;
			udata.udata.buf = gQueues->outQueue[slot].data;

			err = OTSndUData(gEndpoint, &udata);
			if (err == kOTLookErr) {
				/* Clear T_UDERR (e.g. ICMP Port Unreachable) and retry once */
				DrainUDPError();
				(void)OTSndUData(gEndpoint, &udata);
			}
		}

		gQueues->outQueue[slot].length = 0;  /* Mark consumed */
		slot = (short)((slot + 1) % kMaxPackets);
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
	unsigned char discardBuf[256];
	char ipBuf[20];
	InetHost srcIP;
	short totalLen;
	Boolean truncated;
	short maxPerTick = 8;

	if (!gQueues || !gEndpoint || gQueues->magic != kGestaltATUP) return;

	while (maxPerTick-- > 0) {
		result = OTLook(gEndpoint);
		if (result == T_UDERR) {
			(void)OTRcvUDErr(gEndpoint, NULL);
			continue;
		}
		if (result != T_DATA) {
			return;
		}

		totalLen = 0;
		truncated = false;

		do {
			udata.addr.len = 0;
			udata.addr.maxlen = sizeof(srcAddr);
			udata.addr.buf = (UInt8 *)&srcAddr;
			udata.opt.len = 0;
			udata.opt.maxlen = 0;
			udata.opt.buf = NULL;
			udata.udata.len = 0;
			if (!truncated && totalLen < kMaxPacketSize) {
				udata.udata.maxlen = (size_t)(kMaxPacketSize - totalLen);
				udata.udata.buf = buffer + totalLen;
			} else {
				/* Drain remainder of oversized datagram so it cannot corrupt the next packet */
				truncated = true;
				udata.udata.maxlen = sizeof(discardBuf);
				udata.udata.buf = discardBuf;
			}

			flags = 0;
			result = OTRcvUData(gEndpoint, &udata, &flags);
			if (result == kOTLookErr) {
				DrainUDPError();
				return;
			}
			if (result != noErr) {
				if (totalLen == 0) return;
				break;
			}

			if (!truncated) {
				totalLen = (short)(totalLen + (short)udata.udata.len);
				if ((flags & T_MORE) && totalLen >= kMaxPacketSize) {
					truncated = true;
				}
			}
		} while (flags & T_MORE);

		/* Drop oversized or runt packets */
		if (truncated || totalLen < kMinPacketSize || totalLen > kMaxPacketSize) {
			continue;
		}

		srcIP = srcAddr.fHost;
		if (gLocalIP != 0 && srcIP == gLocalIP) {
			continue;
		}

		slot = gQueues->inHead;
		if (slot < 0 || slot >= kMaxPackets) {
			slot = 0;
			gQueues->inHead = 0;
		}
		if (gQueues->inQueue[slot].length != 0) {
			FormatIP(srcIP, ipBuf);
			printf("RX: queue full (runCount=%ld, inTail=%d), dropping %d byte packet from %s\n",
			       (long)gQueues->driverRunCount, (int)gQueues->inTail, (int)totalLen, ipBuf);
			continue;
		}

		BlockMoveData(buffer, gQueues->inQueue[slot].data, totalLen);
		/* Publish length last so driver never observes partially written packet data */
		gQueues->inQueue[slot].length = totalLen;
		gQueues->inHead = (short)((slot + 1) % kMaxPackets);
		KickDriver();
	}
}
