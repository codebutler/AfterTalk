/*
 * ClassicShare UDP ATLK - MacTCP-based implementation
 *
 * Uses MacTCP Device Manager API which works via A-line traps.
 * Compatible with both MacTCP and OpenTransport (via OT's MacTCP compatibility layer).
 */

#include <Devices.h>
#include <MacTCP.h>
#include <Memory.h>
#include <Types.h>

/* ATLK control commands */
enum {
    kAInstall = 1,
    kAShutdown = 2,
    kAGetInfo = 3,
    kAGetMCast = 4,
    kASetMCast = 5,
    kADelMCast = 6,
    kAOpen = 7,
    kAClose = 8,
    kAAddNode = 9,
    kADelNode = 10,
    kAGetNodeRef = 11,
    kAGetStats = 12,
    kAResetStats = 13
};

/* AInfo structure for kAGetInfo */
typedef struct {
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
} AInfo;

/* WDS entry for LAP writes */
typedef struct {
    unsigned short length;
    Ptr ptr;
} WdsEntry;

/* Protocol command bytes */
enum {
    kProtENQ = 1,
    kProtData = 2,
    kProtLogoff = 3,
    kProtKeepalive = 4,
    kProtAuth = 5
};

/* Context structure - MacTCP based */
typedef struct {
    Boolean running;
    unsigned char assignedNode;
    short tcpRefNum;           /* MacTCP driver refnum */
    StreamPtr udpStream;       /* UDP stream handle */
    ip_addr busHost;           /* Destination IP (broadcast) */
    unsigned short busPort;    /* Destination port */
    unsigned char *recvbuf;
    unsigned long recvbufSize;
    unsigned long recvlen;
    unsigned long recvoff;
    unsigned char *mppvars;
} ClassicShareUDPAtlkContext;

/* Assembly-provided functions */
void LAPWriteInsert(long ctx, long port);
void LAPWriteRemove(long port);
Ptr GetSetContextPointer(Ptr ctx, char set);
void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype);

/* Forward declarations */
short csudpAtlkControl(short cmd, long ctx, long port, char *buffer, char *pbuff);
void csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars);
unsigned long ReadPacket(Ptr buffer, unsigned long len);
long ReadRest(Ptr buffer, unsigned long len);

static short csudpInitMacTCP(ClassicShareUDPAtlkContext *ctx);
static void csudpShutdownMacTCP(ClassicShareUDPAtlkContext *ctx);

/*
 * ReadPacket - Called by LAP to read packet data
 */
unsigned long ReadPacket(Ptr buffer, unsigned long len) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(0, 0);
    unsigned long bytesLeft, ret;

    if (ctx == 0) {
        return 0;
    }
    bytesLeft = ctx->recvlen - ctx->recvoff;
    ret = len > bytesLeft ? bytesLeft : len;
    BlockMoveData(ctx->recvbuf + ctx->recvoff, buffer, ret);
    ctx->recvoff += ret;
    return ctx->recvlen - ctx->recvoff;
}

/*
 * ReadRest - Called by LAP to read remaining packet data
 */
long ReadRest(Ptr buffer, unsigned long len) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(0, 0);
    long ret = 0;
    unsigned long bytesLeft;

    if (ctx == 0) {
        return 0;
    }
    if (len) {
        bytesLeft = ctx->recvlen - ctx->recvoff;
        ret = len > bytesLeft ? bytesLeft : len;
        BlockMoveData(ctx->recvbuf + ctx->recvoff, buffer, ret);
        ctx->recvoff += ret;
        if (ret < (long)len) {
            ret = len - ret;
        } else {
            ret = ret - bytesLeft;
        }
    }
    return ret;
}

/*
 * Initialize MacTCP - Open driver and create UDP stream
 */
static short csudpInitMacTCP(ClassicShareUDPAtlkContext *ctx) {
    ParamBlockRec pb;
    UDPiopb udpPB;
    OSErr err;

    /* Open MacTCP driver */
    pb.ioParam.ioCompletion = 0;
    pb.ioParam.ioNamePtr = (StringPtr)"\p.IPP";
    pb.ioParam.ioPermssn = fsCurPerm;
    err = PBOpenSync(&pb);
    if (err != noErr) {
        return err;
    }
    ctx->tcpRefNum = pb.ioParam.ioRefNum;

    /* Allocate receive buffer */
    ctx->recvbufSize = 2048;
    ctx->recvbuf = (unsigned char *)NewPtrSysClear(ctx->recvbufSize);
    if (ctx->recvbuf == 0) {
        return memFullErr;
    }

    /* Create UDP stream */
    BlockMoveData(&ctx->recvbufSize, &udpPB, sizeof(udpPB)); /* Clear struct via copy trick */
    udpPB.ioCRefNum = ctx->tcpRefNum;
    udpPB.csCode = UDPCreate;
    udpPB.csParam.create.rcvBuff = (Ptr)ctx->recvbuf;
    udpPB.csParam.create.rcvBuffLen = ctx->recvbufSize;
    udpPB.csParam.create.notifyProc = 0;  /* Synchronous mode */
    udpPB.csParam.create.localPort = 0;   /* System assigns port */
    udpPB.csParam.create.userDataPtr = 0;

    err = PBControlSync((ParmBlkPtr)&udpPB);
    if (err != noErr) {
        DisposePtr((Ptr)ctx->recvbuf);
        ctx->recvbuf = 0;
        return err;
    }
    ctx->udpStream = udpPB.udpStream;

    /* Set destination to broadcast on port 1029 */
    ctx->busHost = 0xFFFFFFFF;  /* 255.255.255.255 */
    ctx->busPort = 1029;

    return noErr;
}

/*
 * Shutdown MacTCP - Release UDP stream
 */
static void csudpShutdownMacTCP(ClassicShareUDPAtlkContext *ctx) {
    UDPiopb udpPB;

    if (ctx->udpStream != 0) {
        udpPB.ioCRefNum = ctx->tcpRefNum;
        udpPB.csCode = UDPRelease;
        udpPB.udpStream = ctx->udpStream;
        PBControlSync((ParmBlkPtr)&udpPB);
        ctx->udpStream = 0;
    }

    if (ctx->recvbuf != 0) {
        DisposePtr((Ptr)ctx->recvbuf);
        ctx->recvbuf = 0;
    }
}

/*
 * csudpAtlkWrite - Send LAP frame over UDP
 * Called from assembly when LAP Manager dispatches a write
 */
void csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(0, 0);
    WdsEntry *wdsEntries = (WdsEntry *)wds;
    unsigned long total = 0;
    unsigned short idx = 0;
    unsigned char *buffer = 0;
    unsigned short headerLen = 12;
    UDPiopb udpPB;
    wdsEntry sendWds[2];

    if (ctx == 0 || !ctx->running || ctx->udpStream == 0) {
        return;
    }
    ctx->mppvars = (unsigned char *)mppvars;

    /* Calculate total payload size */
    for (idx = 0; wdsEntries[idx].length != 0; idx++) {
        total += wdsEntries[idx].length;
    }
    if (total == 0) {
        return;
    }

    /* Allocate buffer for header + payload */
    buffer = (unsigned char *)NewPtrSysClear((Size)(headerLen + total));
    if (buffer == 0) {
        return;
    }

    /* Build packet header */
    *(unsigned short *)buffer = 2;           /* Protocol version */
    buffer[2] = *(unsigned char *)mppvars;   /* Source node */
    buffer[3] = (unsigned char)destaddr;     /* Dest node */
    /* Bytes 4-11: reserved/cookie, left as zeros */

    /* Copy payload from WDS entries */
    {
        unsigned long offset = headerLen;
        for (idx = 0; wdsEntries[idx].length != 0; idx++) {
            BlockMoveData(wdsEntries[idx].ptr, buffer + offset, wdsEntries[idx].length);
            offset += wdsEntries[idx].length;
        }
    }

    /* Set up WDS for MacTCP send */
    sendWds[0].length = headerLen + total;
    sendWds[0].ptr = (Ptr)buffer;
    sendWds[1].length = 0;
    sendWds[1].ptr = 0;

    /* Send via MacTCP */
    udpPB.ioCRefNum = ctx->tcpRefNum;
    udpPB.csCode = UDPWrite;
    udpPB.udpStream = ctx->udpStream;
    udpPB.csParam.send.remoteHost = ctx->busHost;
    udpPB.csParam.send.remotePort = ctx->busPort;
    udpPB.csParam.send.wdsPtr = (Ptr)sendWds;
    udpPB.csParam.send.checkSum = 1;
    udpPB.csParam.send.sendLength = 0;
    udpPB.csParam.send.userDataPtr = 0;

    PBControlSync((ParmBlkPtr)&udpPB);

    DisposePtr((Ptr)buffer);
}

/*
 * csudpAtlkControl - Handle ATLK control commands
 * Called from assembly when LAP Manager dispatches a control call
 */
short csudpAtlkControl(short cmd, long ctx_param, long port, char *buffer, char *pbuff) {
    ClassicShareUDPAtlkContext *ctx;
    (void)ctx_param;

    switch (cmd) {
    case kAInstall:
        ctx = (ClassicShareUDPAtlkContext *)NewPtrSysClear(sizeof(ClassicShareUDPAtlkContext));
        if (ctx == 0) {
            return -1;
        }
        ctx->running = 1;
        ctx->assignedNode = 0;
        ctx->udpStream = 0;

        if (csudpInitMacTCP(ctx) != noErr) {
            DisposePtr((Ptr)ctx);
            return -1;
        }

        GetSetContextPointer((Ptr)ctx, 1);
        LAPWriteInsert(ctx_param, port);
        return 0;

    case kAShutdown:
        ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(0, 0);
        if (ctx != 0) {
            ctx->running = 0;
            csudpShutdownMacTCP(ctx);
            DisposePtr((Ptr)ctx);
        }
        GetSetContextPointer(0, 1);
        LAPWriteRemove(port);
        return 0;

    case kAGetInfo: {
        AInfo *info = (AInfo *)buffer;
        if (info == 0) {
            return -1;
        }
        info->version = 3;
        info->size = sizeof(AInfo);
        info->speed = 9600;
        info->bandwidth = 0;
        info->pad1 = 0;
        info->pad2 = 0;
        info->pad3 = 0;
        info->flags = 0;
        info->laplen = 1;
        info->maxnodes = 1;
        return 0;
    }

    case kAAddNode:
        ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(0, 0);
        if (ctx != 0) {
            ctx->assignedNode = (unsigned char)(*(unsigned long *)(pbuff + 0x1C) & 0xFF);
        }
        return 0;

    case kADelNode:
        return 0;

    case kAGetNodeRef:
        if (pbuff != 0) {
            *(short *)(pbuff + 0x2a) = (short)0xFFFF;
        }
        return 0;

    case kAOpen:
    case kAClose:
        return 0;

    default:
        return -1;
    }
}
