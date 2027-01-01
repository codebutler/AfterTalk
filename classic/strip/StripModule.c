// StripModule.c
// A module for the Control Strip: our icon, and how many messages came while AfterTalk Chat was in the background.
// A click brings the program to the front, or opens it. The Control Strip came with
// PowerBooks first and is a part of later systems on other Macs too.
//
// The Control Strip loads the code and calls `ChatStrip` with a message. The code has no variables of its own:
// what it must remember is in a handle, which the Control Strip passes back each time.
//
// References:
// - The numbers of messages and routines: Apple's interface file ControlStrip.h
// - How a module works: Apple's sample "MacCalendar", a module by Martin Minow. No code was taken from it
// - Inside Macintosh: Operating System Utilities, Chapter 1 "Gestalt Manager"
// - Inside Macintosh: Processes, Chapter 2 "Process Manager"
// - Inside Macintosh: More Macintosh Toolbox, Chapter 9 "Desktop Manager"

#include <Multiverse.h>
#include <Retro68Runtime.h>

#include "StripShare.h"

enum { kInit, kClose, kFeatures, kWidth, kTickle, kDraw, kClick };
enum { kWantsClicks = 1 << 0, kStaysLocked = 1 << 3 };  // Features
enum { kResize = 1 << 0 };                              // Answer to a tickle

enum {
    kIcon = 128, kIconSize = 16,
    kGap = 3,
    kLaunchNoFileFlags = 0x0800,
};

typedef struct {
    Handle icon;
    StripShare *share;
    short shown;  // The number that is drawn
    Boolean isWide;
} Module;

// _SBGetDetachIconSuite: the module's file is closed after the start, so the icons must not depend on it.
pascal OSErr GetStripIcon(Handle *icon, short number, unsigned long which) M68K_INLINE(0x303C, 0x0507, 0xAAF2);

// MARK: - The shared record

// `Gestalt` calls a small routine that gives the address. Both must stay when the module goes, so they are in the
// system heap, and a module that starts later finds them again.
static StripShare *MakeShare(void) {
    // pascal OSErr Answer(OSType selector, long *response)
    unsigned short code[10] = {
        0x205F,        // movea.l (sp)+,a0    Where to return to
        0x225F,        // movea.l (sp)+,a1    response
        0x588F,        // addq.l  #4,sp       selector
        0x4257,        // clr.w   (sp)        noErr
        0x22BC, 0, 0,  // move.l  #share,(a1)
        0x4ED0,        // jmp     (a0)
        0, 0,          // The record
    };
    long known;
    char *block;
    StripShare *share;
    if (Gestalt(kChatCreator, &known) == noErr) {
        share = (StripShare *)known;
        return share != NULL && share->version == kShareVersion ? share : NULL;
    }
    block = NewPtrSysClear(sizeof code);
    if (block == NULL) return NULL;
    share = (StripShare *)(block + 16);
    code[5] = (unsigned long)share >> 16;
    code[6] = (unsigned long)share;
    code[8] = kShareVersion;
    // Unlike `BlockMoveData`, this also empties the processor's caches, which is needed for code.
    BlockMove((Ptr)code, block, sizeof code);
    if (NewGestalt(kChatCreator, (SelectorFunctionUPP)block) != noErr) {
        DisposePtr(block);
        return NULL;
    }
    return share;
}

// MARK: - Opening the program

static Boolean SwitchToProgram(void) {
    ProcessSerialNumber process = {0, kNoProcess};
    ProcessInfoRec about;
    while (GetNextProcess(&process) == noErr) {
        about.processInfoLength = sizeof about;
        about.processName = NULL;
        about.processAppSpec = NULL;
        if (GetProcessInformation(&process, &about) == noErr && about.processSignature == kChatCreator) {
            SetFrontProcess(&process);
            return true;
        }
    }
    return false;
}

static Boolean Launch(FSSpec *program) {
    LaunchParamBlockRec launch;
    launch.reserved1 = launch.reserved2 = 0;
    launch.launchBlockID = extendedBlock;
    launch.launchEPBLength = extendedBlockLen;
    launch.launchFileFlags = 0;
    launch.launchControlFlags = launchContinue | kLaunchNoFileFlags;
    launch.launchAppSpec = program;
    launch.launchAppParameters = NULL;
    return LaunchApplication(&launch) == noErr;
}

// Each disk has a desktop database that knows where its programs are.
static Boolean FindAndLaunch(void) {
    short index;
    for (index = 1; ; index++) {
        HParamBlockRec volume;
        DTPBRec desktop;
        Str63 name;
        FSSpec program;
        volume.volumeParam.ioCompletion = NULL;
        volume.volumeParam.ioNamePtr = NULL;
        volume.volumeParam.ioVRefNum = 0;
        volume.volumeParam.ioVolIndex = index;
        if (PBHGetVInfoSync(&volume) != noErr) return false;
        desktop.ioCompletion = NULL;
        desktop.ioNamePtr = NULL;
        desktop.ioVRefNum = volume.volumeParam.ioVRefNum;
        if (PBDTGetPath(&desktop) != noErr) continue;
        desktop.ioNamePtr = name;
        desktop.ioIndex = 0;  // The newest one
        desktop.ioFileCreator = kChatCreator;
        if (PBDTGetAPPLSync(&desktop) != noErr) continue;
        if (FSMakeFSSpec(volume.volumeParam.ioVRefNum, desktop.ioAPPLParID, name, &program) == noErr
            && Launch(&program)) return true;
    }
}

// MARK: - Messages

static void NumberText(const Module *module, StringPtr text) {
    if (module->shown > 99) {
        text[0] = 3;
        text[1] = text[2] = '9';
        text[3] = '+';
    } else {
        NumToString(module->shown, text);
    }
}

static long Width(const Module *module) {
    Str15 text;
    if (module->shown == 0) return kIconSize;
    NumberText(module, text);
    return kIconSize + kGap + StringWidth(text) + module->isWide;
}

static void Draw(const Module *module, const Rect *all) {
    Rect icon = *all;
    Str15 text;
    FontInfo font;
    icon.top += (all->bottom - all->top - kIconSize) / 2;
    icon.right = icon.left + kIconSize;
    icon.bottom = icon.top + kIconSize;
    PlotIconSuite(&icon, atNone, ttNone, module->icon);
    if (module->shown == 0) return;
    NumberText(module, text);
    GetFontInfo(&font);
    MoveTo(icon.right + kGap, all->top + (all->bottom - all->top + font.ascent - font.descent) / 2);
    DrawString(text);
}

static long Start(void) {
    Module **module = (Module **)NewHandleSysClear(sizeof(Module));
    Handle icon = NULL;
    StripShare *share;
    OSErr error;
    if (module == NULL) return memFullErr;
    error = GetStripIcon(&icon, kIcon, svAllSmallData);
    share = error == noErr ? MakeShare() : NULL;
    if (share == NULL) {
        if (icon != NULL) DisposeIconSuite(icon, true);
        DisposeHandle((Handle)module);
        return error != noErr ? error : memFullErr;  // Anything below 0 makes the Control Strip leave us out
    }
    (*module)->icon = icon;
    (*module)->share = share;
    return (long)module;
}

pascal long ChatStrip(long message, Module **handle, const Rect *all, GrafPtr port) {
    Module *module;
    long answer = 0;
    (void)port;            // Already the current one
    RETRO68_RELOCATE();    // Tells the code where it is in memory
    if (message == kInit) return Start();
    if (handle == NULL) return 0;
    HLock((Handle)handle);
    module = *handle;
    switch (message) {
    case kClose:
        DisposeIconSuite(module->icon, true);
        DisposeHandle((Handle)handle);
        return 0;
    case kFeatures: answer = kWantsClicks | kStaysLocked; break;
    case kWidth: answer = Width(module); break;
    case kTickle:
        if (module->shown != module->share->unread) {
            module->shown = module->share->unread;
            // The Control Strip only draws again if the width is another one: 2 is as wide as 3.
            module->isWide = !module->isWide;
            answer = kResize;
        }
        break;
    case kDraw: Draw(module, all); break;
    case kClick: if (!SwitchToProgram() && !FindAndLaunch()) SysBeep(5); break;
    }
    HUnlock((Handle)handle);
    return answer;
}
