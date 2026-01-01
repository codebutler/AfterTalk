#include <Memory.h>
#include <OpenTransport.h>
#include <OpenTransportProviders.h>
#include <OpenTptAppleTalk.h>
#include <Resources.h>
#include <Strings.h>
#include <stddef.h>
#include <Types.h>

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

typedef struct {
    UInt16 length;
    Ptr ptr;
} WdsEntry;

typedef struct {
    Boolean running;
    UInt8 assignedNode;
    Boolean otInitialized;
    EndpointRef udpEndpoint;
    InetHost busHost;
    InetPort busPort;
    UInt8 *recvbuf;
    UInt32 recvbufSize;
    UInt32 recvlen;
    UInt32 recvoff;
    UInt8 *mppvars;
    OTNotifyUPP notifyUPP;
} ClassicShareUDPAtlkContext;

static ClassicShareUDPAtlkContext *gAtlkContext;

enum {
    kProtENQ = 1,
    kProtData = 2,
    kProtLogoff = 3,
    kProtKeepalive = 4,
    kProtAuth = 5
};

short csudpAtlkControl(short cmd, long ctx, long port, char *buffer, char *pbuff);
void csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars);
void LAPWriteInsert(long ctx, long port);
void LAPWriteRemove(long port);
Ptr GetSetContextPointer(Ptr ctx, char set);
void CallLAPReadDispatch(Ptr mppvars, Ptr buffer, unsigned long length, unsigned char laptype);
static OSStatus csudpAtlkInitOT(ClassicShareUDPAtlkContext *ctx);
static void csudpAtlkShutdownOT(ClassicShareUDPAtlkContext *ctx);
static void csudpAtlkHandlePacket(ClassicShareUDPAtlkContext *ctx, const UInt8 *data, UInt32 len);
static void csudpAtlkReceiveDatagrams(ClassicShareUDPAtlkContext *ctx);
static pascal void csudpUDPNotify(void *context, OTEventCode code, OTResult result, void *cookie);
static OSStatus csudpAtlkEnableBroadcast(EndpointRef endpoint);
unsigned long ReadPacket(Ptr buffer, unsigned long len) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(NULL, 0);
    unsigned long ret;
    unsigned long bytesLeft;

    if (ctx == NULL) {
        return 0;
    }
    bytesLeft = ctx->recvlen - ctx->recvoff;
    ret = len > bytesLeft ? bytesLeft : len;
    BlockMoveData(ctx->recvbuf + ctx->recvoff, buffer, ret);
    ctx->recvoff += ret;
    return ctx->recvlen - ctx->recvoff;
}

long ReadRest(Ptr buffer, unsigned long len) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(NULL, 0);
    long ret = 0;
    unsigned long bytesLeft;

    if (ctx == NULL) {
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

void csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)GetSetContextPointer(NULL, 0);
    WdsEntry *wdsEntries = (WdsEntry *)wds;
    UInt32 total = 0;
    UInt16 idx = 0;
    UInt8 *buffer = NULL;
    UInt16 headerLen = 12;
    InetAddress destAddr;
    TUnitData udata;

    if (ctx == NULL || !ctx->running || ctx->udpEndpoint == kOTInvalidEndpointRef) {
        return;
    }
    ctx->mppvars = (UInt8 *)mppvars;

    for (idx = 0; wdsEntries[idx].length != 0; idx++) {
        total += wdsEntries[idx].length;
    }
    if (total == 0) {
        return;
    }
    buffer = (UInt8 *)NewPtrSysClear((Size)(headerLen + total));
    if (buffer == NULL) {
        return;
    }

    *(UInt16 *)buffer = 2;
    buffer[2] = *(UInt8 *)mppvars;
    buffer[3] = (UInt8)destaddr;
    /* cookie left as zeros for now */

    {
        UInt32 offset = headerLen;
        for (idx = 0; wdsEntries[idx].length != 0; idx++) {
            BlockMoveData(wdsEntries[idx].ptr, buffer + offset, wdsEntries[idx].length);
            offset += wdsEntries[idx].length;
        }
    }

    OTInitInetAddress(&destAddr, ctx->busPort, ctx->busHost);
    udata.addr.buf = (UInt8 *)&destAddr;
    udata.addr.len = sizeof(destAddr);
    udata.addr.maxlen = sizeof(destAddr);
    udata.opt.buf = NULL;
    udata.opt.len = 0;
    udata.opt.maxlen = 0;
    udata.udata.buf = buffer;
    udata.udata.len = (UInt16)(headerLen + total);
    udata.udata.maxlen = (UInt16)(headerLen + total);

    OTSndUData(ctx->udpEndpoint, &udata);
    DisposePtr((Ptr)buffer);
}

static void csudpAtlkHandlePacket(ClassicShareUDPAtlkContext *ctx, const UInt8 *data, UInt32 len) {
    const UInt16 headerLen = 12;
    const UInt16 rhaLen = 5;
    UInt8 command;

    if (ctx == NULL || len < 2) {
        return;
    }
    command = data[1];
    switch (command) {
    case kProtAuth:
        /* Stateless mode ignores auth. */
        return;
    case kProtENQ:
        /* Stateless mode ignores ENQ. */
        return;
    case kProtKeepalive:
        return;
    case kProtData:
        if (len < headerLen + rhaLen) {
            return;
        }
        if (ctx->mppvars == NULL) {
            return;
        }
        /*
         * Filter unicast packets not addressed to this node. On real EtherTalk,
         * the NIC drops those frames before they reach the stack. The UDP bus
         * delivers everything to everyone, so we restore that behavior here.
         * Always pass broadcast (0xFF) and allow all traffic before a node
         * assignment has completed.
         */
        if (ctx->assignedNode != 0) {
            UInt8 destNode = data[headerLen + 1];
            if (destNode != ctx->assignedNode && destNode != 0xFF) {
                return;
            }
        }
        ctx->recvlen = len;
        ctx->recvoff = headerLen + rhaLen;
        BlockMoveData(data, ctx->recvbuf, len);
        BlockMoveData(ctx->recvbuf + headerLen, ctx->mppvars + 1, rhaLen);
        CallLAPReadDispatch((Ptr)ctx->mppvars, (Ptr)(ctx->mppvars + 6), ctx->recvlen - ctx->recvoff, ctx->recvbuf[headerLen + 2]);
        return;
    default:
        return;
    }
}

static void csudpAtlkReceiveDatagrams(ClassicShareUDPAtlkContext *ctx) {
    InetAddress fromAddr;
    TUnitData udata;
    OTFlags flags = 0;
    OSStatus err;

    if (ctx == NULL || ctx->udpEndpoint == kOTInvalidEndpointRef) {
        return;
    }

    while (true) {
        udata.addr.buf = (UInt8 *)&fromAddr;
        udata.addr.len = 0;
        udata.addr.maxlen = sizeof(fromAddr);
        udata.opt.buf = NULL;
        udata.opt.len = 0;
        udata.opt.maxlen = 0;
        udata.udata.buf = ctx->recvbuf;
        udata.udata.len = 0;
        udata.udata.maxlen = ctx->recvbufSize;

        err = OTRcvUData(ctx->udpEndpoint, &udata, &flags);
        if (err != noErr) {
            break;
        }
        if (udata.udata.len == 0) {
            break;
        }
        csudpAtlkHandlePacket(ctx, ctx->recvbuf, udata.udata.len);
    }
}

static pascal void csudpUDPNotify(void *context, OTEventCode code, OTResult result, void *cookie) {
    ClassicShareUDPAtlkContext *ctx = (ClassicShareUDPAtlkContext *)context;
    (void)result;
    (void)cookie;
    if (code == T_DATA) {
        csudpAtlkReceiveDatagrams(ctx);
    }
}

static OSStatus csudpAtlkInitOT(ClassicShareUDPAtlkContext *ctx) {
    OSStatus err = InitOpenTransport();
    TEndpointInfo info;
    TBind bindReq;
    TBind bindRet;
    InetAddress localAddr;

    if (err != noErr) {
        return err;
    }
    ctx->otInitialized = true;
    ctx->busPort = 1029;
    ctx->udpEndpoint = kOTInvalidEndpointRef;

    ctx->udpEndpoint = OTOpenEndpoint(OTCreateConfiguration(kUDPName), 0, &info, &err);
    if (err != noErr || ctx->udpEndpoint == kOTInvalidEndpointRef) {
        return err != noErr ? err : -1;
    }
    err = csudpAtlkEnableBroadcast(ctx->udpEndpoint);
    if (err != noErr) {
        return err;
    }

    /*
     * Broadcast-only UDP "bus": all peers send to 255.255.255.255:1029.
     * This keeps the transport stateless and avoids any "server" concept.
     *
     * TODO (multicast): replace the fixed broadcast address with a multicast
     * group (e.g., 239.x.y.z) and join it via OTSetOption on the UDP endpoint.
     * That will allow multi-subnet delivery when the network supports it, but
     * requires a configurable group and TTL handling.
     */
    ctx->busHost = 0xFFFFFFFF;

    OTInitInetAddress(&localAddr, 0, kOTAnyInetAddress);
    bindReq.addr.buf = (UInt8 *)&localAddr;
    bindReq.addr.len = sizeof(localAddr);
    bindReq.addr.maxlen = sizeof(localAddr);
    bindReq.qlen = 0;

    bindRet.addr.buf = (UInt8 *)&localAddr;
    bindRet.addr.len = sizeof(localAddr);
    bindRet.addr.maxlen = sizeof(localAddr);
    bindRet.qlen = 0;

    err = OTBind(ctx->udpEndpoint, &bindReq, &bindRet);
    if (err != noErr) {
        return err;
    }

    ctx->recvbufSize = 2048;
    ctx->recvbuf = (UInt8 *)NewPtrSysClear(ctx->recvbufSize);

    OTSetNonBlocking(ctx->udpEndpoint);
    OTSetAsynchronous(ctx->udpEndpoint);
    ctx->notifyUPP = NewOTNotifyUPP(csudpUDPNotify);
    OTInstallNotifier(ctx->udpEndpoint, ctx->notifyUPP, ctx);

    return noErr;
}

static OSStatus csudpAtlkEnableBroadcast(EndpointRef endpoint) {
    UInt8 buf[kOTBooleanOptionSize];
    TOption *opt = (TOption *)buf;
    TOptMgmt req;
    TOptMgmt ret;
    OSStatus err;

    opt->len = kOTBooleanOptionSize;
    opt->level = INET_IP;
    opt->name = IP_BROADCAST;
    opt->status = 0;
    *(UInt32 *)opt->value = T_YES;

    req.opt.buf = buf;
    req.opt.len = sizeof(buf);
    req.flags = T_NEGOTIATE;

    ret.opt.buf = buf;
    ret.opt.maxlen = sizeof(buf);

    err = OTOptionManagement(endpoint, &req, &ret);
    if (err != noErr) {
        return err;
    }
    if (opt->status != T_SUCCESS) {
        return opt->status;
    }
    return noErr;
}

static void csudpAtlkShutdownOT(ClassicShareUDPAtlkContext *ctx) {
    if (!ctx->otInitialized) {
        return;
    }
    if (ctx->udpEndpoint != kOTInvalidEndpointRef) {
        OTRemoveNotifier(ctx->udpEndpoint);
    }
    if (ctx->notifyUPP != NULL) {
        DisposeOTNotifyUPP(ctx->notifyUPP);
        ctx->notifyUPP = NULL;
    }
    if (ctx->udpEndpoint != kOTInvalidEndpointRef) {
        OTCloseProvider(ctx->udpEndpoint);
        ctx->udpEndpoint = kOTInvalidEndpointRef;
    }
    CloseOpenTransport();
    ctx->otInitialized = false;
    if (ctx->recvbuf != NULL) {
        DisposePtr((Ptr)ctx->recvbuf);
        ctx->recvbuf = NULL;
    }
}

short csudpAtlkControl(short cmd, long ctx, long port, char *buffer, char *pbuff) {
    (void)ctx;
    (void)port;
    switch (cmd) {
    case kAInstall:
        gAtlkContext = (ClassicShareUDPAtlkContext *)NewPtrSysClear(sizeof(ClassicShareUDPAtlkContext));
        if (gAtlkContext == NULL) {
            return -1;
        }
        gAtlkContext->running = true;
        gAtlkContext->assignedNode = 0;
        gAtlkContext->otInitialized = false;
        gAtlkContext->udpEndpoint = kOTInvalidEndpointRef;
        if (csudpAtlkInitOT(gAtlkContext) != noErr) {
            DisposePtr((Ptr)gAtlkContext);
            return -1;
        }
        GetSetContextPointer((Ptr)gAtlkContext, 1);
        LAPWriteInsert(ctx, port);
        return 0;
    case kAShutdown:
        gAtlkContext = (ClassicShareUDPAtlkContext *)GetSetContextPointer(NULL, 0);
        if (gAtlkContext != NULL) {
            gAtlkContext->running = false;
            csudpAtlkShutdownOT(gAtlkContext);
            DisposePtr((Ptr)gAtlkContext);
        }
        GetSetContextPointer(NULL, 1);
        LAPWriteRemove(port);
        return 0;
    case kAGetInfo: {
        AInfo *info = (AInfo *)buffer;
        if (info == NULL) {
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
        /*
         * Note: the UDP receive loop is installed during init and invokes the
         * LAP read dispatch for incoming packets. No additional setup required.
         */
        return 0;
    }
    case kAAddNode:
        /*
         * TODO: Accept or reject node assignment.
         * The LAP Manager passes the requested node in pbuff + 0x1C.
         */
        gAtlkContext = (ClassicShareUDPAtlkContext *)GetSetContextPointer(NULL, 0);
        if (gAtlkContext != NULL) {
            gAtlkContext->assignedNode = (UInt8)(*(unsigned long *)(pbuff + 0x1C) & 0xFF);
        }
        return 0;
    case kADelNode:
        return 0;
    case kAGetNodeRef:
        *(short *)(pbuff + 0x2a) = (short)0xFFFF;
        return 0;
    default:
        return -1;
    }
}
