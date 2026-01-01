#include <Devices.h>
#include <Dialogs.h>
#include <Controls.h>
#include <Errors.h>
#include <Files.h>
#include <Debugging.h>
#include <Folders.h>
#include <Memory.h>
#include <OpenTransport.h>
#include <OpenTptInternet.h>
#include <OpenTptAppleTalk.h>
#include <Resources.h>
#include <Strings.h>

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

enum {
    kAdevVersion = 3
};

enum {
    kAdevResourceID = 172,
    kPrefsResourceID = 128
};

enum {
    kOptionsDialogID = 128,
    kItemBridgeEtherTalk = 1,
    kItemBridgeLocalTalk = 2,
    kItemFullBridge = 3,
    kItemNodeMap = 4,
    kItemMulticast = 5,
    kItemDebugLabel = 6,
    kItemDebugDisabled = 7,
    kItemDebugMacsBug = 8,
    kItemDebugSerial = 9,
    kItemTrace = 10,
    kItemStatus = 11,
    kItemNoteText = 12,
    kItemOK = 13,
    kItemCancel = 14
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
    EndpointRef udpEndpoint;
    EndpointRef atalkEndpoint;
    Boolean otInitialized;
    Boolean running;
    UInt8 assignedNode;
    UInt8 bridgeFlags;
    UInt8 debugMode;
    Boolean tracePackets;
    short serialRefNum;
    OSErr lastError;
    Boolean debugPopupShown;
} ClassicShareUDPContext;

static ClassicShareUDPContext gContext;

enum {
    kBridgeEtherTalk = 1 << 0,
    kBridgeLocalTalk = 1 << 1,
    kBridgeFullMesh = 1 << 2,
    kBridgeNodeMap = 1 << 3
};

enum {
    kDebugDisabled = 0,
    kDebugMacsBug = 1,
    kDebugSerial = 2
};

unsigned long csudpSelectADEV(unsigned long currentD1, unsigned long token);
static OSErr csudpInitOpenTransport(void);
static void csudpShutdownOpenTransport(void);
static void csudpPoll(void);
static void csudpBridgeUDPToAppleTalk(void);
static void csudpBridgeAppleTalkToUDP(void);
static short csudpOpenPrefsFile(void);
static void csudpSavePrefs(UInt8 bridgeFlags, UInt8 debugMode);
static UInt32 csudpBuildPramValue(UInt8 bridgeFlags);
static void csudpShowFatalError(OSErr err);
static void csudpShowDebugPopup(void);
static void csudpUpdateStatusText(DialogPtr dialog);
static void csudpAppendCString(Str255 dst, const char *src);
static void csudpAppendPString(Str255 dst, const Str255 src);
static UInt8 csudpStrLen(const char *src);
static void csudpLogCString(const char *message);
static void csudpLogError(const char *prefix, OSErr err);
static Boolean csudpEnsureSerial(void);
static void csudpCloseSerial(void);
static void csudpSerialWrite(const char *message);

short csudpOpen(IOParamPtr p, DCtlPtr d);
short csudpControl(CntrlParamPtr p, DCtlPtr d);
short csudpClose(IOParamPtr p, DCtlPtr d);

short csudpOpen(IOParamPtr p, DCtlPtr d) {
    d->dCtlFlags |= dNeedLockMask | dRAMBasedMask | dOpenedMask;
    d->dCtlStorage = (Handle)&gContext;
    d->dCtlDelay = 1;
    d->dCtlFlags |= dNeedTimeMask;
    return noErr;
}

static OSErr csudpInitOpenTransport(void) {
    if (gContext.otInitialized) {
        return noErr;
    }
    OSErr err = InitOpenTransport();
    if (err != noErr) {
        gContext.lastError = err;
        csudpLogError("ClassicShare UDP: OT init failed", err);
        return err;
    }
    gContext.otInitialized = true;
    gContext.udpEndpoint = kOTInvalidEndpointRef;
    gContext.atalkEndpoint = kOTInvalidEndpointRef;
    gContext.bridgeFlags = kBridgeEtherTalk;
    gContext.debugMode = kDebugDisabled;
    gContext.tracePackets = false;
    gContext.serialRefNum = -1;
    gContext.lastError = noErr;
    csudpLogCString("ClassicShare UDP: Open Transport initialized.");
    return noErr;
}

static void csudpShutdownOpenTransport(void) {
    if (!gContext.otInitialized) {
        return;
    }
    if (gContext.udpEndpoint != kOTInvalidEndpointRef) {
        OTCloseProvider(gContext.udpEndpoint);
        gContext.udpEndpoint = kOTInvalidEndpointRef;
    }
    if (gContext.atalkEndpoint != kOTInvalidEndpointRef) {
        OTCloseProvider(gContext.atalkEndpoint);
        gContext.atalkEndpoint = kOTInvalidEndpointRef;
    }
    CloseOpenTransport();
    gContext.otInitialized = false;
    csudpCloseSerial();
    csudpLogCString("ClassicShare UDP: Open Transport shut down.");
}

static void csudpPoll(void) {
    if (!gContext.running) {
        return;
    }
    csudpBridgeUDPToAppleTalk();
    csudpBridgeAppleTalkToUDP();
}

static void csudpBridgeUDPToAppleTalk(void) {
    /*
     * TODO: Open Transport UDP read loop.
     * - Read a UDP datagram (nonblocking) from the tunnel port.
     * - Parse the avpn framing (12-byte header + RHA + DDP payload).
     * - Inject into the AppleTalk provider as a DDP packet.
     *
     * TODO (node-map toggle): The initial bridge should behave like a hub/bus:
     *   every UDP packet gets forwarded to AppleTalk and any AppleTalk packet
     *   gets broadcast to every UDP peer. This matches EtherTalk behavior.
     *
     *   Add a runtime toggle to enable node mapping:
     *     - Learn peer -> node from the DDP source address.
     *     - Unicast UDP when the destination node is known.
     *     - Broadcast only for 0xFF or unknown nodes.
     *     - Expire mappings after a timeout to avoid stale routes.
     *
     * TODO (full bridge): If kBridgeFullMesh is enabled and both EtherTalk and
     * LocalTalk are selected, forward packets between EtherTalk and LocalTalk
     * in addition to UDP. This increases the risk of loops and packet storms
     * unless we also implement loop prevention (e.g., packet origin tagging,
     * TTL, or explicit interface filters). Keep disabled by default.
     */
}

static void csudpBridgeAppleTalkToUDP(void) {
    /*
     * TODO: Open Transport AppleTalk read loop.
     * - Read DDP packets from the AppleTalk provider.
     * - Wrap in avpn framing.
     * - Send over UDP to the appropriate peer(s).
     *
     * TODO: Respect bridge flags:
     *   - kBridgeEtherTalk: forward to UDP peers.
     *   - kBridgeLocalTalk: forward to UDP peers.
     *   - kBridgeFullMesh: forward between EtherTalk and LocalTalk (see loop note).
     *   - kBridgeNodeMap: use learned unicast destinations instead of broadcast.
     */
}

static short csudpOpenPrefsFile(void) {
    short vRefNum = 0;
    long dirID = 0;
    OSErr err = FindFolder(kOnSystemDisk, kPreferencesFolderType, true, &vRefNum, &dirID);
    if (err != noErr) {
        return -1;
    }
    {
        Str255 name;
        name[0] = csudpStrLen("ClassicShare UDP Prefs");
        BlockMoveData("ClassicShare UDP Prefs", name + 1, name[0]);
        short refNum = HOpenResFile(vRefNum, dirID, name, fsRdWrPerm);
        if (refNum == -1 || ResError() != noErr) {
            HCreateResFile(vRefNum, dirID, name);
            refNum = HOpenResFile(vRefNum, dirID, name, fsRdWrPerm);
            if (refNum == -1 || ResError() != noErr) {
                return -1;
            }
        }
        return refNum;
    }
}

static void csudpSavePrefs(UInt8 bridgeFlags, UInt8 debugMode) {
    short curResFile = CurResFile();
    short prefRef = csudpOpenPrefsFile();
    if (prefRef == -1) {
        return;
    }
    UseResFile(prefRef);
    Handle pref = Get1Resource('CSUD', kPrefsResourceID);
    if (pref == NULL) {
        pref = NewHandleClear(3);
        if (pref == NULL) {
            UseResFile(curResFile);
            CloseResFile(prefRef);
            return;
        }
        AddResource(pref, 'CSUD', kPrefsResourceID, "\pBridgeFlags");
    }
    HLock(pref);
    ((UInt8 *)*pref)[0] = bridgeFlags;
    ((UInt8 *)*pref)[1] = debugMode;
    ((UInt8 *)*pref)[2] = (UInt8)(gContext.tracePackets ? 1 : 0);
    HUnlock(pref);
    ChangedResource(pref);
    WriteResource(pref);
    UseResFile(curResFile);
    CloseResFile(prefRef);
}

static UInt32 csudpBuildPramValue(UInt8 bridgeFlags) {
    UInt32 value = 0;
    value |= ((UInt32)'C') << 24;
    value |= ((UInt32)'S') << 16;
    value |= ((UInt32)bridgeFlags) << 8;
    value |= (UInt32)kAdevResourceID;
    return value;
}

static void csudpLoadBridgePrefs(void) {
    short curResFile = CurResFile();
    short prefRef = csudpOpenPrefsFile();
    UInt8 flags = kBridgeEtherTalk;
    UInt8 debugMode = kDebugDisabled;
    Boolean tracePackets = false;
    if (prefRef != -1) {
        Handle pref = NULL;
        UseResFile(prefRef);
        pref = Get1Resource('CSUD', kPrefsResourceID);
        if (pref != NULL && GetHandleSize(pref) >= 1) {
            HLock(pref);
            flags = ((UInt8 *)*pref)[0];
            if (GetHandleSize(pref) >= 2) {
                debugMode = ((UInt8 *)*pref)[1];
            }
            if (GetHandleSize(pref) >= 3) {
                tracePackets = ((UInt8 *)*pref)[2] != 0;
            }
            HUnlock(pref);
        }
        UseResFile(curResFile);
        CloseResFile(prefRef);
    }
    gContext.bridgeFlags = flags;
    gContext.debugMode = debugMode;
    gContext.tracePackets = tracePackets;
}

static void csudpShowOptionsDialog(void) {
    DialogPtr dialog = GetNewDialog(kOptionsDialogID, NULL, (WindowPtr)-1);
    short hit = 0;
    Handle controlHandle = NULL;
    Rect box;
    short itemType = 0;
    UInt8 flags = gContext.bridgeFlags;

    if (dialog == NULL) {
        return;
    }

    csudpUpdateStatusText(dialog);
    GetDialogItem(dialog, kItemBridgeEtherTalk, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, (flags & kBridgeEtherTalk) ? 1 : 0);
    }
    GetDialogItem(dialog, kItemBridgeLocalTalk, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, (flags & kBridgeLocalTalk) ? 1 : 0);
    }
    GetDialogItem(dialog, kItemFullBridge, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, (flags & kBridgeFullMesh) ? 1 : 0);
    }
    GetDialogItem(dialog, kItemNodeMap, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, (flags & kBridgeNodeMap) ? 1 : 0);
        HiliteControl((ControlHandle)controlHandle, 255);
    }
    GetDialogItem(dialog, kItemMulticast, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, 0);
        HiliteControl((ControlHandle)controlHandle, 255);
    }
    GetDialogItem(dialog, kItemDebugDisabled, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, gContext.debugMode == kDebugDisabled ? 1 : 0);
    }
    GetDialogItem(dialog, kItemDebugMacsBug, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, gContext.debugMode == kDebugMacsBug ? 1 : 0);
    }
    GetDialogItem(dialog, kItemDebugSerial, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, gContext.debugMode == kDebugSerial ? 1 : 0);
    }
    GetDialogItem(dialog, kItemTrace, &itemType, &controlHandle, &box);
    if (controlHandle != NULL) {
        SetControlValue((ControlHandle)controlHandle, gContext.tracePackets ? 1 : 0);
    }

    ShowWindow(dialog);
    do {
        ModalDialog(NULL, &hit);
    } while (hit != kItemOK && hit != kItemCancel);

    if (hit == kItemOK) {
        flags = 0;
        GetDialogItem(dialog, kItemBridgeEtherTalk, &itemType, &controlHandle, &box);
        if (controlHandle != NULL && GetControlValue((ControlHandle)controlHandle)) {
            flags |= kBridgeEtherTalk;
        }
        GetDialogItem(dialog, kItemBridgeLocalTalk, &itemType, &controlHandle, &box);
        if (controlHandle != NULL && GetControlValue((ControlHandle)controlHandle)) {
            flags |= kBridgeLocalTalk;
        }
        GetDialogItem(dialog, kItemFullBridge, &itemType, &controlHandle, &box);
        if (controlHandle != NULL && GetControlValue((ControlHandle)controlHandle)) {
            flags |= kBridgeFullMesh;
        }
        GetDialogItem(dialog, kItemDebugMacsBug, &itemType, &controlHandle, &box);
        if (controlHandle != NULL && GetControlValue((ControlHandle)controlHandle)) {
            gContext.debugMode = kDebugMacsBug;
        } else {
            GetDialogItem(dialog, kItemDebugSerial, &itemType, &controlHandle, &box);
            if (controlHandle != NULL && GetControlValue((ControlHandle)controlHandle)) {
                gContext.debugMode = kDebugSerial;
            } else {
                gContext.debugMode = kDebugDisabled;
            }
        }
        if (gContext.debugMode != kDebugSerial) {
            csudpCloseSerial();
        }
        GetDialogItem(dialog, kItemTrace, &itemType, &controlHandle, &box);
        if (controlHandle != NULL) {
            gContext.tracePackets = GetControlValue((ControlHandle)controlHandle) ? true : false;
        }
        if (flags == 0) {
            flags = kBridgeEtherTalk;
        }
        gContext.bridgeFlags = flags;
        csudpSavePrefs(flags, gContext.debugMode);
    }

    DisposeDialog(dialog);
}

unsigned long csudpSelectADEV(unsigned long currentD1, unsigned long token) {
    (void)currentD1;
    (void)token;
    if (!gContext.debugPopupShown) {
        csudpShowDebugPopup();
        gContext.debugPopupShown = true;
    }
    csudpLoadBridgePrefs();
    csudpShowOptionsDialog();
    return csudpBuildPramValue(gContext.bridgeFlags);
}

short csudpControl(CntrlParamPtr p, DCtlPtr d) {
    switch (p->csCode) {
    case accRun:
        if (!gContext.running) {
            csudpLoadBridgePrefs();
            if (csudpInitOpenTransport() == noErr) {
                gContext.running = true;
                csudpLogCString("ClassicShare UDP: running.");
            } else {
                csudpShowFatalError(gContext.lastError);
            }
        }
        csudpPoll();
        return noErr;
    default:
        return paramErr;
    }
}

short csudpClose(IOParamPtr p, DCtlPtr d) {
    gContext.running = false;
    csudpShutdownOpenTransport();
    d->dCtlFlags &= dNeedTimeMask;
    csudpLogCString("ClassicShare UDP: stopped.");
    return noErr;
}

static void csudpShowFatalError(OSErr err) {
    Str255 errStr;
    Str255 message;
    const char *prefix = "Open Transport init failed (error ";
    const char *suffix = ")";
    UInt8 prefixLen = csudpStrLen(prefix);
    UInt8 suffixLen = csudpStrLen(suffix);
    NumToString((long)err, errStr);
    message[0] = (UInt8)(prefixLen + errStr[0] + suffixLen);
    BlockMoveData(prefix, message + 1, prefixLen);
    BlockMoveData(errStr + 1, message + 1 + prefixLen, errStr[0]);
    BlockMoveData(suffix, message + 1 + prefixLen + errStr[0], suffixLen);
    ParamText(message, NULL, NULL, NULL);
    StopAlert(129, NULL);
}

static void csudpShowDebugPopup(void) {
    StopAlert(130, NULL);
}

static void csudpUpdateStatusText(DialogPtr dialog) {
    Handle itemHandle = NULL;
    Rect box;
    short itemType = 0;
    Str255 status;

    status[0] = 0;
    if (gContext.running) {
        csudpAppendCString(status, "Status: running");
    } else {
        csudpAppendCString(status, "Status: stopped");
    }
    switch (gContext.debugMode) {
    case kDebugMacsBug:
        csudpAppendCString(status, " | debug: MacsBug");
        break;
    case kDebugSerial:
        csudpAppendCString(status, " | debug: serial");
        break;
    default:
        csudpAppendCString(status, " | debug: disabled");
        break;
    }
    if (gContext.tracePackets) {
        csudpAppendCString(status, " | trace: on");
    } else {
        csudpAppendCString(status, " | trace: off");
    }
    if (gContext.lastError != noErr) {
        Str255 errStr;
        NumToString((long)gContext.lastError, errStr);
        if ((UInt8)(status[0] + 14 + errStr[0]) < 255) {
            csudpAppendCString(status, " | error: ");
            csudpAppendPString(status, errStr);
        }
    }

    GetDialogItem(dialog, kItemStatus, &itemType, &itemHandle, &box);
    if (itemHandle != NULL) {
        SetDialogItemText(itemHandle, status);
    }
}

static void csudpAppendCString(Str255 dst, const char *src) {
    UInt8 dstLen = dst[0];
    UInt8 addLen = csudpStrLen(src);
    if ((UInt16)dstLen + addLen > 255) {
        addLen = (UInt8)(255 - dstLen);
    }
    if (addLen == 0) {
        return;
    }
    BlockMoveData(src, dst + 1 + dstLen, addLen);
    dst[0] = (UInt8)(dstLen + addLen);
}

static void csudpAppendPString(Str255 dst, const Str255 src) {
    UInt8 dstLen = dst[0];
    UInt8 addLen = src[0];
    if ((UInt16)dstLen + addLen > 255) {
        addLen = (UInt8)(255 - dstLen);
    }
    if (addLen == 0) {
        return;
    }
    BlockMoveData(src + 1, dst + 1 + dstLen, addLen);
    dst[0] = (UInt8)(dstLen + addLen);
}

static UInt8 csudpStrLen(const char *src) {
    UInt16 len = 0;
    while (src[len] != '\0' && len < 255) {
        len++;
    }
    return (UInt8)len;
}

static void csudpLogCString(const char *message) {
    Str255 pstr;
    UInt8 len = csudpStrLen(message);
    pstr[0] = len;
    BlockMoveData(message, pstr + 1, len);
    switch (gContext.debugMode) {
    case kDebugMacsBug:
        DebugStr(pstr);
        break;
    case kDebugSerial:
        csudpSerialWrite(message);
        break;
    default:
        break;
    }
}

static void csudpLogError(const char *prefix, OSErr err) {
    Str255 errStr;
    Str255 message;
    NumToString((long)err, errStr);
    message[0] = 0;
    csudpAppendCString(message, prefix);
    csudpAppendCString(message, " ");
    csudpAppendPString(message, errStr);
    {
        char cstr[256];
        UInt8 len = message[0];
        BlockMoveData(message + 1, cstr, len);
        cstr[len] = '\0';
        csudpLogCString(cstr);
    }
}

static Boolean csudpEnsureSerial(void) {
    if (gContext.serialRefNum != -1) {
        return true;
    }
    {
        short refNum = -1;
        OSErr err = OpenDriver("\p.AOut", &refNum);
        if (err != noErr) {
            err = OpenDriver("\p.BOut", &refNum);
        }
        if (err != noErr) {
            gContext.lastError = err;
            return false;
        }
        gContext.serialRefNum = refNum;
        return true;
    }
}

static void csudpCloseSerial(void) {
    if (gContext.serialRefNum != -1) {
        CloseDriver(gContext.serialRefNum);
        gContext.serialRefNum = -1;
    }
}

static void csudpSerialWrite(const char *message) {
    IOParam pb;
    Str255 pstr;
    UInt8 len = csudpStrLen(message);
    if (!csudpEnsureSerial()) {
        return;
    }

    pstr[0] = len;
    BlockMoveData(message, pstr + 1, len);
    pb.ioRefNum = gContext.serialRefNum;
    pb.ioBuffer = (Ptr)(pstr + 1);
    pb.ioReqCount = pstr[0];
    pb.ioPosMode = fsAtMark;
    pb.ioPosOffset = 0;
    PBWriteSync((ParmBlkPtr)&pb);

    pb.ioBuffer = (Ptr)"\r";
    pb.ioReqCount = 1;
    PBWriteSync((ParmBlkPtr)&pb);
}

__attribute__((section(".text.csudp_main")))
short main(IOParamPtr p, DCtlPtr d, short cmd) {
    switch (cmd) {
    case 0:
        return csudpOpen(p, d);
    case 1:
        return paramErr;
    case 2:
        return csudpControl((CntrlParamPtr)p, d);
    case 3:
        return statusErr;
    case 4:
        return csudpClose(p, d);
    }
    return noErr;
}
