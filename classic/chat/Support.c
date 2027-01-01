// Support.c
// Text, settings and the blinking icon. See Chat.h.
//
// References:
// - Inside Macintosh: Processes, Chapter 5 "Notification Manager"
// - Inside Macintosh: Files, Chapter 2 "File Manager"; Macintosh Toolbox Essentials, Chapter 7 "Finder
//   Interface" (FindFolder)

#include "Chat.h"
#include "../strip/StripShare.h"

enum {
    kSettingsVersion = 2,
    kChooserName = -16096,   // `STR ` of the System file with the owner's name from the Chooser
    kGestaltTrap = 0xA1AD,
    kNotificationType = 8,   // `nmType`
    kMachineNames = -16395,  // `STR#` of the System file, by `gestaltMachineType`
    kAllSmallIcons = 0xFF00,  // `svAllSmallData`
};

typedef struct {
    short version;
    Settings settings;
} SettingsFile;

Settings gSettings;
Boolean gInBackground, gQuit, gHasColor, gHasIcons, gIsPlatinum;

static NMRec gNotice;
static Handle gNoticeIcon;
static Boolean gNoticeIsShown;
static short gUnread;

void Clear(void *memory, long size) {
    char *byte = memory;
    while (size-- > 0) *byte++ = 0;
}

void CopyString(StringPtr to, ConstStringPtr from, short limit) {
    to[0] = 0;
    AppendString(to, from, limit);
}

void AppendString(StringPtr to, ConstStringPtr more, short limit) {
    short length = more[0];
    if (length > limit - to[0]) length = limit - to[0];
    if (length <= 0) return;
    BlockMove((Ptr)more + 1, (Ptr)to + 1 + to[0], length);
    to[0] += length;
}

void Tell(ConstStringPtr text, ConstStringPtr more) {
    ParamText(text, more, "\p", "\p");
    InitCursor();
    Alert(kMessageAlert, NULL);
}

// The Gestalt Manager is there from System 6.0.4 on (Inside Macintosh: Operating System Utilities, p. 1-7).
Boolean Ask(OSType selector, long *answer) {
    *answer = 0;
    return GetOSTrapAddress(kGestaltTrap) != GetToolTrapAddress(kUnknownTrap) && Gestalt(selector, answer) == noErr;
}

// What the forward Delete key of a large keyboard does.
void DeleteForward(TEHandle field) {
    short start = (*field)->selStart;
    if (start == (*field)->selEnd && start < (*field)->teLength) TESetSelect(start, start + 1, field);
    TEDelete(field);
}

// MARK: - Settings

// Opens our file in the Preferences folder, or in the System Folder on a System 6 Mac, which has none.
static OSErr OpenSettings(Boolean creates, short *file) {
    ConstStringPtr name = "\pAfterTalk Chat Preferences";
    short volume;
    long folder = 0, answer;
    OSErr error;

    if (!Ask('fold', &answer) || (answer & 1) == 0
        || FindFolder((short)0x8000, 'pref', creates, &volume, &folder) != noErr) {
        SysEnvRec system;
        folder = 0;
        if (SysEnvirons(1, &system) != noErr) return fnfErr;
        volume = system.sysVRefNum;  // A working directory, which stands for volume and folder
    }
    if (creates) {
        error = HCreate(volume, folder, name, 'ATch', 'pref');
        if (error != noErr && error != dupFNErr) return error;
    }
    return HOpen(volume, folder, name, creates ? fsRdWrPerm : fsRdPerm, file);
}

void LoadSettings(void) {
    SettingsFile saved;
    long size = sizeof saved;
    short file;
    OSErr error = OpenSettings(false, &file);

    gSettings.showsPresence = gSettings.playsSound = true;
    if (error == noErr) {
        error = FSRead(file, &size, (Ptr)&saved);
        FSClose(file);
        if (error == noErr && saved.version == kSettingsVersion && saved.settings.nickname[0] <= 31) {
            gSettings = saved.settings;
        }
    }
    if (gSettings.nickname[0] == 0) {
        StringHandle owner = GetString(kChooserName);
        if (owner != NULL) CopyString(gSettings.nickname, *owner, 31);
    }
}

void SaveSettings(void) {
    SettingsFile saved;
    long size = sizeof saved;
    short file;
    saved.version = kSettingsVersion;
    saved.settings = gSettings;
    // A locked disk only means that they have to be chosen again next time.
    if (OpenSettings(true, &file) != noErr) return;
    FSWrite(file, &size, (Ptr)&saved);
    FSClose(file);
}

// The system's own names for the models, and for System 6 those of its time, by the numbers of the Gestalt Manager
// (Inside Macintosh: Operating System Utilities, Chapter 1).
void GetMachineName(Str31 name) {
    static const ConstStringPtr known[] = {
        "\pMacintosh", "\pMacintosh XL", "\pMacintosh 512K enhanced", "\pMacintosh Plus", "\pMacintosh SE",
        "\pMacintosh II", "\pMacintosh IIx", "\pMacintosh IIcx", "\pMacintosh SE/30", "\pMacintosh Portable",
        "\pMacintosh IIci", "\p", "\pMacintosh IIfx", "\p", "\p", "\p", "\pMacintosh Classic",
        "\pMacintosh IIsi", "\pMacintosh LC", "\pMacintosh Quadra 900", "\pPowerBook 170", "\pMacintosh Quadra 700",
        "\pMacintosh Classic II", "\pPowerBook 100", "\pPowerBook 140", "\pMacintosh Quadra 950", "\pMacintosh LC III",
    };
    Str255 text;
    long model;
    name[0] = 0;
    if (!Ask(gestaltMachineType, &model)) {
        // `SysEnvirons` counts them from two less, and has negative numbers for the oldest (Inside Macintosh, Volume V).
        SysEnvRec system;
        if (SysEnvirons(1, &system) != noErr || system.machineType < 1) return;
        model = system.machineType + 2;
    }
    if (model < 1) return;
    text[0] = 0;
    GetIndString(text, kMachineNames, model);
    // Not every system has all of them in the list.
    if ((text[0] == 0 || EqualString(text, known[0], false, true)) && model <= (long)(sizeof known / sizeof *known)) CopyString(text, known[model - 1], 31);
    CopyString(name, text, 31);
}

// MARK: - Notification

// An icon suite where there are Icon Utilities (More Macintosh Toolbox, Chapter 5), which is from System 7. See `Chat.r`.
static Handle LoadNoticeIcon(void) {
    Handle icon = NULL;
    if (!gHasIcons || GetIconSuite(&icon, kNoticeIcon, kAllSmallIcons) != noErr) {
        icon = GetResource('SICN', kNoticeIcon);
    }
    // The Notification Manager reads the icon when it blinks, which can be at any time.
    if (icon != NULL) HNoPurge(icon);
    return icon;
}

// The module of the Control Strip shows the number, if the Mac has one.
static void TellStrip(void) {
    long share;
    if (!Ask(kChatCreator, &share) || share == 0) return;
    if (((StripShare *)share)->version == kShareVersion) ((StripShare *)share)->unread = gUnread;
}

void Notify(void) {
    if (!gInBackground) return;
    if (gUnread < 32767) gUnread++;
    TellStrip();
    if (gNoticeIsShown) return;
    Clear(&gNotice, sizeof gNotice);
    gNotice.qType = kNotificationType;
    gNotice.nmMark = 1;  // A mark beside our name in the menu of programs
    if (gNoticeIcon == NULL) gNoticeIcon = LoadNoticeIcon();
    gNotice.nmIcon = gNoticeIcon;
    gNotice.nmSound = gSettings.playsSound ? (Handle)-1 : NULL;  // -1 is the system's alert sound
    gNoticeIsShown = NMInstall(&gNotice) == noErr;
}

void EndNotice(void) {
    if (gNoticeIsShown) NMRemove(&gNotice);
    gNoticeIsShown = false;
    gUnread = 0;
    TellStrip();
}
