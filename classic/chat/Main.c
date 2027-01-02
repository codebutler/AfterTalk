// Main.c
// AfterTalk Chat, a chat program for classic Macs from System 6 to Mac OS 9: starting, menus and events.
//
// References:
// - Inside Macintosh: Macintosh Toolbox Essentials, Chapters 2 "Event Manager" and 3 "Menu Manager"
// - Inside Macintosh: Interapplication Communication, Chapter 4 "Responding to Apple Events"
// - Inside Macintosh: Text, Chapter 2 "TextEdit"

#include "Chat.h"

enum {
    kSleep = 6,                  // Ticks between two turns of the event loop
    kIdleTicks = 5 * 60 * kTicksPerSecond,
    kExtraStack = 8 * 1024,      // A small Mac gives a program only 8 KB
    kWaitNextEventTrap = 0xA860, kIconDispatchTrap = 0xABC9,
};

static Boolean gHasWaitNextEvent, gHasAppleEvents;

// MARK: - Editing text

Boolean InsertWords(TEHandle text, Handle words, short limit) {
    long i, length = GetHandleSize(words);
    if (length > limit - (*text)->teLength + (*text)->selEnd - (*text)->selStart) {
        SysBeep(5);
        return false;
    }
    // One message is one line.
    for (i = 0; i < length; i++) if ((unsigned char)(*words)[i] < ' ') (*words)[i] = ' ';
    HLock(words);
    TEDelete(text);
    TEInsert(*words, length, text);
    HUnlock(words);
    return true;
}

Boolean EditText(TEHandle text, short item, Boolean isReadOnly, short limit) {
    short selected = (*text)->selEnd - (*text)->selStart;
    Handle paste;
    long length, offset;
    switch (item) {
    case kSelectAllItem: TESetSelect(0, 32767, text); return false;
    case kCopyItem: case kCutItem:
        if (selected == 0) return false;
        ZeroScrap();
        HLock((*text)->hText);
        PutScrap(selected, 'TEXT', *(*text)->hText + (*text)->selStart);
        HUnlock((*text)->hText);
        if (item == kCopyItem || isReadOnly) return false;
        TEDelete(text);
        return true;
    case kClearItem:
        if (isReadOnly) return false;
        TEDelete(text);
        return true;
    case kPasteItem:
        paste = NewHandle(0);
        if (isReadOnly || paste == NULL) return false;
        length = GetScrap(paste, 'TEXT', &offset);
        if (length > 0) InsertWords(text, paste, limit);
        DisposeHandle(paste);
        return length > 0;
    }
    return false;
}

// MARK: - Menus

static void SetEnabled(MenuHandle menu, short item, Boolean enabled) {
    if (enabled) EnableItem(menu, item);
    else DisableItem(menu, item);
}

static void UpdateMenus(void) {
    WindowPtr front = FrontWindow();
    MenuHandle file = GetMenuHandle(kFileMenu), edit = GetMenuHandle(kEditMenu), chat = GetMenuHandle(kChatMenu);
    MenuHandle style = GetMenuHandle(kStyleMenu), color = GetMenuHandle(kColorMenu);
    Boolean isOurs = front == NULL || IsChatWindow(front) || IsRoomList(front);
    Look look = IsChatWindow(front) ? ChatWindowLook(front) : 0;
    short item;
    SetEnabled(file, kCloseItem, front != NULL);
    // Undo is for desk accessories only.
    SetEnabled(edit, kUndoItem, !isOurs);
    for (item = kCutItem; item <= kSelectAllItem; item++) SetEnabled(edit, item, front != NULL);
    SetEnabled(chat, kDirectItem, CanOpenDirect(front));
    SetEnabled(chat, kEmojiItem, IsChatWindow(front));
    SetEnabled(chat, kPictureItem, IsChatWindow(front));
    SetEnabled(chat, kFileItem, CanSendFile(front));
    SetEnabled(chat, kSaveItem, CanSaveFile(front));
    SetEnabled(chat, kStopItem, CanStopFile(front));
    SetEnabled(chat, kReplyItem, CanAnswer(front));
    SetEnabled(chat, kReactItem, CanAnswer(front));
    for (item = kPlainItem; item <= kColorItem; item++) {
        if (item != kPlainItem + 1 && item != kColorItem - 1) SetEnabled(style, item, IsChatWindow(front));
    }
    CheckItem(style, kPlainItem, IsChatWindow(front) && look == 0);
    for (item = 0; item < 3; item++) CheckItem(style, kBoldItem + item, (look & 1 << item) != 0);
    CheckItem(color, kDefaultColorItem, (look & kColors) == 0);
    for (item = 0; item < 6; item++) CheckItem(color, kFirstColorItem + item, (look & kColors) == (item + 1) * kColorStep);
    CheckItem(chat, kPresenceItem, gSettings.showsPresence);
    CheckItem(chat, kSoundItem, gSettings.playsSound);
    if (CanSpeak()) CheckItem(chat, kSpeakItem, gSettings.speaks);
}

static void CloseFront(WindowPtr window) {
    if (window == NULL) return;
    if (IsChatWindow(window)) CloseChatWindow(window);
    else if (IsRoomList(window)) HideRoomList();
    else CloseDeskAcc(((WindowPeek)window)->windowKind);
}

static void Choose(long choice) {
    short menu = choice >> 16, item = choice & 0xFFFF;
    WindowPtr front = FrontWindow();
    Str255 name;
    GrafPtr port;
    switch (menu) {
    case kAppleMenu:
        if (item == kAboutItem) {
            InitCursor();
            Alert(kAboutAlert, NULL);
        } else {
            GetPort(&port);
            GetMenuItemText(GetMenuHandle(kAppleMenu), item, name);
            OpenDeskAcc(name);
            SetPort(port);
        }
        break;
    case kFileMenu:
        if (item == kRoomsItem) ShowRoomList();
        else if (item == kCloseItem) CloseFront(front);
        else if (item == kQuitItem) gQuit = true;
        break;
    case kEditMenu:
        if (IsChatWindow(front)) EditChatWindow(front, item);
        else if (IsRoomList(front)) EditRoomList(item);
        else SystemEdit(item - 1);
        break;
    case kStyleMenu:
        if (!IsChatWindow(front)) break;
        if (item == kPlainItem) {
            StyleChatWindow(front, kFaces | kColors, 0);
        } else if (item >= kBoldItem && item <= kUnderlineItem) {
            Look face = 1 << (item - kBoldItem);
            Boolean isOn = (ChatWindowLook(front) & face) != 0;
            StyleChatWindow(front, face, isOn ? 0 : face);
        }
        break;
    case kColorMenu:
        if (!IsChatWindow(front)) break;
        StyleChatWindow(front, kColors, item == kDefaultColorItem ? 0 : (item - kFirstColorItem + 1) * kColorStep);
        break;
    case kReactMenu: React(front, item); break;
    case kChatMenu:
        if (item == kDirectItem) OpenDirectWindow(front);
        else if (item == kEmojiItem) ToggleChatPalette(front);
        else if (item == kPictureItem) ChoosePicture(front);
        else if (item == kReplyItem) Answer(front);
        else if (item >= kFileItem && item <= kStopItem) DoFileItem(front, item);
        else if (item == kPresenceItem) gSettings.showsPresence = !gSettings.showsPresence;
        else if (item == kSoundItem) gSettings.playsSound = !gSettings.playsSound;
        else if (item == kSpeakItem) {
            gSettings.speaks = !gSettings.speaks;
            if (!gSettings.speaks) EndSpeech();
        }
        if (item >= kPresenceItem) SaveSettings();
        break;
    }
    HiliteMenu(0);
}

// MARK: - Events

static void Activate(WindowPtr window, Boolean active) {
    if (IsChatWindow(window)) ActivateChatWindow(window, active);
    else if (IsRoomList(window)) ActivateRoomList(active);
}

static void MouseDown(const EventRecord *event) {
    WindowPtr window;
    short part = FindWindow(event->where, &window);
    Rect limits = (*GetGrayRgn())->rgnBBox;
    if (IsPalette(window)) {
        ClickInPalette(event);
        return;
    }
    ClosePaletteByClick();
    switch (part) {
    case inMenuBar:
        UpdateMenus();
        Choose(MenuSelect(event->where));
        break;
    case inSysWindow: SystemClick((EventRecord *)event, window); break;
    case inDrag:
        InsetRect(&limits, 4, 4);
        DragWindow(window, event->where, &limits);
        break;
    case inGoAway: if (TrackGoAway(window, event->where)) CloseFront(window); break;
    case inGrow: if (IsChatWindow(window)) ResizeChatWindow(window, event->where); break;
    case inZoomIn: case inZoomOut: if (IsChatWindow(window)) ZoomChatWindow(window, event->where, part); break;
    case inContent:
        if (window != FrontWindow()) SelectWindow(window);
        else if (IsChatWindow(window)) ClickInChatWindow(window, event);
        else if (IsRoomList(window)) ClickInRoomList(event);
        break;
    }
}

static void HandleEvent(const EventRecord *event) {
    WindowPtr window = (WindowPtr)event->message, front = FrontWindow();
    char key = event->message & charCodeMask;
    switch (event->what) {
    case mouseDown: MouseDown(event); break;
    case keyDown: case autoKey:
        if (IsPalette(front)) {
            ClosePalette();
            front = FrontWindow();
            // Escape, and the key that opened it.
            if (key == 27 || ((event->modifiers & cmdKey) != 0 && (key == 'e' || key == 'E'))) break;
        }
        if ((event->modifiers & cmdKey) != 0) {
            if (event->what == autoKey) break;
            UpdateMenus();
            Choose(MenuKey(key));
        } else if (IsChatWindow(front)) {
            TypeInChatWindow(front, key);
        } else if (IsRoomList(front)) {
            TypeInRoomList(key);
        }
        break;
    case updateEvt:
        BeginUpdate(window);
        if (IsChatWindow(window)) DrawChatWindow(window);
        else if (IsRoomList(window)) DrawRoomList();
        else if (IsPalette(window)) DrawPalette();
        EndUpdate(window);
        break;
    case activateEvt: Activate(window, (event->modifiers & activeFlag) != 0); break;
    case osEvt:
        // Suspend and resume (Toolbox Essentials, p. 2-60): message type 1, and bit 0 set for resume.
        if ((event->message >> 24 & 0xFF) != 1) break;
        ClosePalette();
        front = FrontWindow();
        gInBackground = (event->message & 1) == 0;
        if (!gInBackground) EndNotice();
        // Our `SIZE` resource says that we do this ourselves.
        if (front != NULL) Activate(front, !gInBackground);
        break;
    case kHighLevelEvent: if (gHasAppleEvents) AEProcessAppleEvent((EventRecord *)event); break;
    }
}

static pascal OSErr Ignore(const AppleEvent *event, AppleEvent *reply, long reference) {
    (void)event, (void)reply, (void)reference;
    return noErr;
}

static pascal OSErr Quit(const AppleEvent *event, AppleEvent *reply, long reference) {
    (void)event, (void)reply, (void)reference;
    gQuit = true;
    return noErr;
}

// MARK: - Whether somebody is there

static long gLastInput;

// Looks at the mouse and the keys themselves, as events for other programs don't come here.
static void NoteInput(void) {
    static Point last;
    static unsigned char lastKeys[16];
    // The system's own copy of the place of the pointer (`Mouse`, among the global variables in Inside
    // Macintosh, Volume III). `GetMouse` needs a window.
    Point mouse = LMGetMouseLocation2();
    unsigned char keys[16];
    Boolean isNew = Button();
    short i;
    GetKeys(keys);
    if (mouse.h != last.h || mouse.v != last.v) isNew = true;
    for (i = 0; i < (short)sizeof keys; i++) if (keys[i] != lastKeys[i]) isNew = true;
    last = mouse;
    BlockMove((Ptr)keys, (Ptr)lastKeys, sizeof keys);
    if (isNew) gLastInput = Ticks();
}

Boolean IsUnattended(void) { return Ticks() - gLastInput >= kIdleTicks; }

// MARK: - Starting and quitting

static Boolean HasTrap(short trap) {
    // An unknown trap has the address of `_Unimplemented` (Inside Macintosh: Operating System Utilities, "Trap Manager").
    return GetToolTrapAddress(trap) != GetToolTrapAddress(kUnknownTrap);
}

static Boolean StartUp(void) {
    SysEnvRec system;
    Handle bar;
    long answer;

    // `ApplLimit`, where the heap ends and the stack begins (Inside Macintosh, Volume II, p. 29).
    SetApplLimit((Ptr)(*(volatile long *)0x130 - kExtraStack));
    MaxApplZone();
    MoreMasters();
    MoreMasters();
    InitGraf(&qd.thePort);
    InitFonts();
    InitWindows();
    InitMenus();
    TEInit();
    InitDialogs(NULL);
    InitCursor();
    FlushEvents(everyEvent, 0);
    GetDateTime((unsigned long *)&qd.randSeed);

    if (SysEnvirons(1, &system) != noErr || system.systemVersion < 0x0600) {
        Tell("\pAfterTalk Chat needs System 6 or later.", "\p");
        return false;
    }
    gHasColor = system.hasColorQD;
    // System 7.5.5 has them without an answer to Gestalt's 'icon'.
    gHasIcons = system.systemVersion >= 0x0700 && HasTrap(kIconDispatchTrap);
    gIsPlatinum = gHasColor && Ask('appr', &answer) && (answer & 1) != 0;  // Appearance Manager
    gHasWaitNextEvent = HasTrap(kWaitNextEventTrap);
    gHasAppleEvents = Ask('evnt', &answer) && (answer & 1) != 0;
    if (gHasAppleEvents) {
        // The four that the Finder sends (Interapplication Communication, p. 4-12).
        AEInstallEventHandler('aevt', 'oapp', NewAEEventHandlerUPP(Ignore), 0, false);
        AEInstallEventHandler('aevt', 'odoc', NewAEEventHandlerUPP(Ignore), 0, false);
        AEInstallEventHandler('aevt', 'pdoc', NewAEEventHandlerUPP(Ignore), 0, false);
        AEInstallEventHandler('aevt', 'quit', NewAEEventHandlerUPP(Quit), 0, false);
        InstallScriptCommands();
    }
    bar = GetNewMBar(kAppleMenu);
    if (bar == NULL) return false;
    SetMenuBar(bar);
    AppendResMenu(GetMenuHandle(kAppleMenu), 'DRVR');
    // A submenu: the item has its number in place of a mark (Toolbox Essentials, p. 3-64).
    InsertMenu(GetMenu(kColorMenu), -1);
    SetItemCmd(GetMenuHandle(kStyleMenu), kColorItem, kSubmenu);
    SetItemMark(GetMenuHandle(kStyleMenu), kColorItem, kColorMenu);
    InsertMenu(GetMenu(kReactMenu), -1);
    SetItemCmd(GetMenuHandle(kChatMenu), kReactItem, kSubmenu);
    SetItemMark(GetMenuHandle(kChatMenu), kReactItem, kReactMenu);
    if (!CanSpeak()) DeleteMenuItem(GetMenuHandle(kChatMenu), kSpeakItem);
    DrawMenuBar();
    LoadSettings();
    if (ATOpenDrivers() != noErr) {
        Tell("\pAppleTalk is turned off.", "\p Turn it on in the Chooser or the AppleTalk control panel, and open "
             "AfterTalk Chat again.");
        return false;
    }
    return true;
}

static void ShutDown(void) {
    long limit = Ticks() + 20 * kTicksPerSecond;  // 5 for the last messages, and 6 to leave
    EndNotice();
    EndSpeech();
    HideRoomList();
    EndRoomList();
    CloseAllChatWindows();
    // The drivers must be done with our memory before it goes away.
    while (HasConnections() && Ticks() < limit) {
        RunConnections();
        SystemTask();
    }
    TellLostMessage();
}

void RunWhileWaiting(void) {
    EventRecord event;
    // No kind of event is asked for, so this only gives time to the other programs.
    WaitNextEvent(0, &event, kSleep, NULL);
    RunRoomList();
    RunConnections();
}

int main(void) {
    EventRecord event;
    if (!StartUp()) return 0;
    gLastInput = Ticks();
    ShowRoomList();
    while (!gQuit) {
        WindowPtr front = FrontWindow();
        Boolean got;
        NoteInput();
        if (gHasWaitNextEvent) {
            got = WaitNextEvent(everyEvent, &event, AreFilesMoving() ? 1 : kSleep, NULL);
        } else {
            SystemTask();
            got = GetNextEvent(everyEvent, &event);
        }
        if (got) {
            HandleEvent(&event);
        } else if (!gInBackground) {
            if (IsChatWindow(front)) IdleChatWindow(front);
            else if (IsRoomList(front)) IdleRoomList();
            else if (IsPalette(front)) IdlePalette();
        }
        RunRoomList();
        RunConnections();
        RunSpeech();
        if (!gQuit && !gInBackground) TellLostMessage();
    }
    ShutDown();
    return 0;
}
