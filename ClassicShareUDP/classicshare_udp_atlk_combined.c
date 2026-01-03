/*
 * ClassicShare UDP ATLK - Combined entry point and implementation
 *
 * Uses MacTCP Device Manager API which works via A-line traps.
 * Compatible with both MacTCP and OpenTransport (via OT's MacTCP compatibility layer).
 *
 * The entry point assembly is in .rsrcheader section to be at offset 0.
 * Everything must be in one compilation unit for PC-relative calls to work.
 */

#include <Devices.h>
#include <MacTCP.h>
#include <Memory.h>
#include <Types.h>

/* Forward declarations for assembly references */
void csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars);
short csudpAtlkControl(short cmd, long ctx, long port, char *buffer, char *pbuff);
unsigned long ReadPacketC(Ptr buffer, unsigned long len);
long ReadRestC(Ptr buffer, unsigned long len);

/*
 * Entry point and assembly shims - MUST be first in the file
 * Placed in .rsrcheader section to appear at offset 0 of the resource
 */
__asm__(
    ".section .rsrcheader\n"
    ".globl __Startup__\n"

    /* Resource entry point */
"__Startup__:\n"
    "bra.s doWrite\n"
    "bra.s doControl\n"
    ".word 0\n"
    ".word 8\n"
    ".word 0x0004\n"
    ".word 0x8000\n"
    ".word 0\n"
    ".byte 3\n"
    ".ascii \"0.1\"\n"
    ".byte 16\n"
    ".ascii \"ClassicShare UDP\"\n"
    ".even\n"

    /* LAPWrite entry - called when AppleTalk writes a packet */
"doWrite:\n"
    "tst.b %d0\n"
    "bne.s .LdoneWrite\n"
    "movem.l %d0-%d2/%a0-%a2,-(%sp)\n"
    "move.l %a2,-(%sp)\n"       /* mppvars */
    "move.l %a1,-(%sp)\n"       /* wds */
    "move.l %d2,-(%sp)\n"       /* destaddr */
    "jbsr csudpAtlkWrite\n"     /* jbsr = PC-relative BSR, linker resolves */
    "lea 12(%sp),%sp\n"
    "movem.l (%sp)+,%d0-%d2/%a0-%a2\n"
".LdoneWrite:\n"
    "moveq #0,%d0\n"
    "jmp (%a0)\n"

    /* Control entry - called for AInstall, AShutdown, etc. */
"doControl:\n"
    "movem.l %d1-%d4/%a0-%a2,-(%sp)\n"
    "move.l %a0,-(%sp)\n"       /* pbuff */
    "move.l %a1,-(%sp)\n"       /* buffer */
    "move.l %d4,-(%sp)\n"       /* port */
    "move.l %d1,-(%sp)\n"       /* ctx */
    "ext.l %d0\n"
    "move.l %d0,-(%sp)\n"       /* cmd */
    "jbsr csudpAtlkControl\n"
    "lea 20(%sp),%sp\n"
    "movem.l (%sp)+,%d1-%d4/%a0-%a2\n"
    "rts\n"

    /* LAPWriteInsert - install our write hook */
"LAPWriteInsert:\n"
    "move.l %d1,%d4\n"
    "move.b #0,%d1\n"
    "move.l %d0,-(%sp)\n"
    "moveq #2,%d0\n"
    "moveq #0,%d2\n"
    "lea __Startup__(%pc),%a0\n"
    "move.l 0xB18,%a1\n"
    "jsr 2(%a1)\n"
    "move.l (%sp)+,%d0\n"
    "rts\n"

    /* LAPWriteRemove - remove our write hook */
"LAPWriteRemove:\n"
    "move.l %d0,%d4\n"
    "moveq #3,%d0\n"
    "move.l 0xB18,%a1\n"
    "jsr 2(%a1)\n"
    "rts\n"

    /* Context pointer storage and accessor */
"GetSetContextPointer:\n"
    "move.b 11(%sp),%d0\n"
    "tst.b %d0\n"
    "bne .Lsetpointer\n"
    "lea .Lpointerdata(%pc),%a1\n"
    "move.l (%a1),%d0\n"
    "rts\n"
".Lsetpointer:\n"
    "lea .Lpointerdata(%pc),%a1\n"
    "move.l 4(%sp),%d0\n"
    "move.l %d0,(%a1)\n"
    "rts\n"
".Lpointerdata:\n"
    ".long 0\n"

    /* LAP Read dispatch caller */
"CallLAPReadDispatch:\n"
    "lea .LRead(%pc),%a4\n"
    "move.l 4(%sp),%a2\n"
    "move.l 8(%sp),%a3\n"
    "move.l #0xFFFF0000,%d2\n"
    "move.b 19(%sp),%d2\n"
    "move.l 12(%sp),%d1\n"
    "moveq #1,%d0\n"
    "move.l 0xB18,%a1\n"
    "jsr 2(%a1)\n"
    "rts\n"

    /* Read entry table for LAP Manager */
".LRead:\n"
    "bra.s .LRdPkt\n"
    "bra.s .LRdRest\n"

".LRdPkt:\n"
    "movem.l %d2/%a0-%a3,-(%sp)\n"
    "move.l %d3,-(%sp)\n"
    "move.l %a3,-(%sp)\n"
    "jbsr ReadPacketC\n"
    "addq.l #8,%sp\n"
    "move.l %d0,%d1\n"
    "movem.l (%sp)+,%d2/%a0-%a3\n"
    "add.l %d3,%a3\n"
    "sub.l %d1,%a3\n"
    "tst.l %d1\n"
    "rts\n"

".LRdRest:\n"
    "movem.l %d2/%a0-%a2,-(%sp)\n"
    "move.l %d3,-(%sp)\n"
    "move.l %a3,-(%sp)\n"
    "jbsr ReadRestC\n"
    "addq.l #8,%sp\n"
    "move.l %d3,%d1\n"
    "move.l %d0,%d3\n"
    "movem.l (%sp)+,%d2/%a0-%a2\n"
    "sub.l %d3,%d1\n"
    "add.l %d1,%a3\n"
    "moveq #0,%d0\n"
    "rts\n"

    ".text\n"  /* Switch back to .text section for C code */
);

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

/* Context structure - MacTCP based */
typedef struct {
    Boolean running;
    unsigned char assignedNode;
    short tcpRefNum;
    StreamPtr udpStream;
    ip_addr busHost;
    unsigned short busPort;
    unsigned char *recvbuf;
    unsigned long recvbufSize;
    unsigned long recvlen;
    unsigned long recvoff;
    unsigned char *mppvars;
} ClassicShareUDPAtlkContext;

/* Assembly function declarations (defined in asm block above) */
extern void LAPWriteInsert(long ctx, long port);
extern void LAPWriteRemove(long port);
extern Ptr GetSetContextPointer(Ptr ctx, char set);
extern void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype);

static short csudpInitMacTCP(ClassicShareUDPAtlkContext *ctx);
static void csudpShutdownMacTCP(ClassicShareUDPAtlkContext *ctx);

/*
 * ReadPacketC - Called by LAP to read packet data
 */
unsigned long ReadPacketC(Ptr buffer, unsigned long len) {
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
 * ReadRestC - Called by LAP to read remaining packet data
 */
long ReadRestC(Ptr buffer, unsigned long len) {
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
    BlockMoveData(&ctx->recvbufSize, &udpPB, sizeof(udpPB));
    udpPB.ioCRefNum = ctx->tcpRefNum;
    udpPB.csCode = UDPCreate;
    udpPB.csParam.create.rcvBuff = (Ptr)ctx->recvbuf;
    udpPB.csParam.create.rcvBuffLen = ctx->recvbufSize;
    udpPB.csParam.create.notifyProc = 0;
    udpPB.csParam.create.localPort = 0;
    udpPB.csParam.create.userDataPtr = 0;

    err = PBControlSync((ParmBlkPtr)&udpPB);
    if (err != noErr) {
        DisposePtr((Ptr)ctx->recvbuf);
        ctx->recvbuf = 0;
        return err;
    }
    ctx->udpStream = udpPB.udpStream;

    ctx->busHost = 0xFFFFFFFF;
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

    for (idx = 0; wdsEntries[idx].length != 0; idx++) {
        total += wdsEntries[idx].length;
    }
    if (total == 0) {
        return;
    }

    buffer = (unsigned char *)NewPtrSysClear((Size)(headerLen + total));
    if (buffer == 0) {
        return;
    }

    *(unsigned short *)buffer = 2;
    buffer[2] = *(unsigned char *)mppvars;
    buffer[3] = (unsigned char)destaddr;

    {
        unsigned long offset = headerLen;
        for (idx = 0; wdsEntries[idx].length != 0; idx++) {
            BlockMoveData(wdsEntries[idx].ptr, buffer + offset, wdsEntries[idx].length);
            offset += wdsEntries[idx].length;
        }
    }

    sendWds[0].length = headerLen + total;
    sendWds[0].ptr = (Ptr)buffer;
    sendWds[1].length = 0;
    sendWds[1].ptr = 0;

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
