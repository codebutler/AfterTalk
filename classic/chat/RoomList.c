// RoomList.c
// The window with the chat rooms on the network and the name to use in them.
//
// References:
// - Inside Macintosh: Networking, Chapter 3 "Name-Binding Protocol"
// - Inside Macintosh: More Macintosh Toolbox, Chapter 4 "List Manager"

#include "Chat.h"

enum {
    kWidth = 300, kHeight = 210,
    kMaxRooms = 32,
    kLookEvery = 8 * kTicksPerSecond,
    kMissesUntilGone = 3,
    kSpareMemory = 16 * 1024L,   // The window must leave this much
};

typedef struct {
    Str32 name;
    ATAddress address;
    short misses;   // Look-ups in a row that did not find it
} Room;

static WindowPtr gWindow;
static ListHandle gList;
static TEHandle gName;
static ControlHandle gJoin;
static const Rect kListFrame = {26, 12, 130, 288}, kNameFrame = {142, 92, 162, 288}, kJoinFrame = {176, 208, 196, 288};

static Room gRooms[kMaxRooms];
static short gCount;
static Boolean gHasLooked, gIsWanted;  // Wanted: by a script, while the window is closed
static NBPBlock gLookup;
static Boolean gIsLooking;
static long gNextLook;
static char gEntity[100], gResults[kMaxRooms * 104];

Boolean IsRoomList(WindowPtr window) { return window != NULL && window == gWindow; }

static short SelectedRoom(void) {
    Cell cell;
    if (gWindow == NULL) return -1;
    SetPt(&cell, 0, 0);
    return LGetSelect(true, &cell, gList) && cell.v < gCount ? cell.v : -1;
}

Boolean GetRoom(short index, StringPtr name, ATAddress *address) {
    if (index < 0 || index >= gCount) return false;
    CopyString(name, gRooms[index].name, 32);
    *address = gRooms[index].address;
    return true;
}

void SetNickname(ConstStringPtr name) {
    if (EqualString(name, gSettings.nickname, true, true)) return;
    if (gWindow != NULL) {
        // The field follows, unless the person has typed something else there.
        TEPtr field = *gName;
        if (field->teLength == gSettings.nickname[0]
            && IUMagIDString(*field->hText, (Ptr)gSettings.nickname + 1, field->teLength, field->teLength) == 0) {
            GrafPtr port;
            GetPort(&port);
            SetPort(gWindow);
            TESetText((Ptr)name + 1, name[0], gName);
            InvalRect(&gWindow->portRect);
            SetPort(port);
        }
    }
    CopyString(gSettings.nickname, name, 31);
    SaveSettings();
}

void FindRoomsNow(void) {
    long limit = Ticks() + 10 * kTicksPerSecond;
    if (gWindow != NULL && gHasLooked) return;  // At most some seconds old
    if (gWindow == NULL) {
        gHasLooked = false;
        gCount = 0;
    }
    gIsWanted = true;
    gNextLook = 0;
    while (!gHasLooked && Ticks() < limit) RunWhileWaiting();
    gIsWanted = false;
}

// MARK: - Looking for rooms

static void UpdateJoin(void) {
    Boolean ready = SelectedRoom() >= 0 && (*gName)->teLength > 0;
    short state = ready && !gInBackground && FrontWindow() == gWindow ? 0 : 255;
    if ((*gJoin)->contrlHilite == state) return;
    HiliteControl(gJoin, state);
    InvalRect(&gWindow->portRect);
}

static void ShowRooms(ConstStringPtr selected) {
    short rows, i;
    Cell cell;
    GrafPtr port;
    if (gWindow == NULL) return;
    rows = (*gList)->dataBounds.bottom;
    GetPort(&port);
    SetPort(gWindow);
    LSetDrawingMode(false, gList);
    if (rows > gCount) LDelRow(rows - gCount, gCount, gList);
    if (rows < gCount) LAddRow(gCount - rows, rows, gList);
    for (i = 0; i < gCount; i++) {
        SetPt(&cell, 0, i);
        LSetCell((Ptr)gRooms[i].name + 1, gRooms[i].name[0], cell, gList);
        // With only one room there is nothing to choose.
        LSetSelect(gCount == 1 || EqualString(gRooms[i].name, selected, false, true), cell, gList);
    }
    LSetDrawingMode(true, gList);
    InvalRect(&gWindow->portRect);
    UpdateJoin();
    SetPort(port);
}

// The order of names in the person's language (Inside Macintosh: Text, Chapter 5 "Text Utilities").
static Boolean IsBefore(ConstStringPtr first, ConstStringPtr second) {
    return IUMagString((Ptr)first + 1, (Ptr)second + 1, first[0], second[0]) < 0;
}

// Merges what a look-up found into the list. A room stays for some time without an answer, because one
// packet can get lost.
static void TakeResults(void) {
    Boolean changed = !gHasLooked;
    Str32 selected, name;
    ATAddress address;
    short i, at, index = SelectedRoom();
    selected[0] = 0;
    if (index >= 0) CopyString(selected, gRooms[index].name, 32);
    gHasLooked = true;
    for (i = 0; i < gCount; i++) gRooms[i].misses++;
    for (i = 0; ATLookupResult(&gLookup, i, &address, name); i++) {
        for (at = 0; at < gCount && IsBefore(gRooms[at].name, name);) at++;
        if (at == gCount || !EqualString(gRooms[at].name, name, false, true)) {
            if (gCount == kMaxRooms) continue;
            BlockMove((Ptr)&gRooms[at], (Ptr)&gRooms[at + 1], (long)(gCount - at) * sizeof(Room));
            CopyString(gRooms[at].name, name, 32);
            gCount++;
            changed = true;
        }
        gRooms[at].address = address;
        gRooms[at].misses = 0;
    }
    for (i = gCount - 1; i >= 0; i--) {
        if (gRooms[i].misses < kMissesUntilGone) continue;
        BlockMove((Ptr)&gRooms[i + 1], (Ptr)&gRooms[i], (long)(gCount - 1 - i) * sizeof(Room));
        gCount--;
        changed = true;
    }
    if (changed) ShowRooms(selected);
}

void RunRoomList(void) {
    if (gIsLooking) {
        if (gLookup.ioResult == kCallRunning) return;
        gIsLooking = false;
        gNextLook = Ticks() + kLookEvery;
        // A full buffer still holds the ones that fit.
        if ((gWindow != NULL || gIsWanted) && (gLookup.ioResult == noErr || gLookup.ioResult == kNBPBufferOverflow)) TakeResults();
    } else if ((gWindow != NULL || gIsWanted) && Ticks() >= gNextLook) {
        ATMakeEntity(gEntity, "\p=", "\pAfterTalk Room", "\p*");
        gIsLooking = ATLookupStart(&gLookup, gEntity, gResults, sizeof gResults, kMaxRooms) == noErr;
        gNextLook = Ticks() + kLookEvery;
    }
}

void EndRoomList(void) {
    long limit = Ticks() + 5 * kTicksPerSecond;
    if (!gIsLooking) return;
    if (gLookup.ioResult == kCallRunning) ATLookupKill(&gLookup);
    while (gLookup.ioResult == kCallRunning && Ticks() < limit) SystemTask();
    gIsLooking = false;
}

// MARK: - The window

void ShowRoomList(void) {
    Rect bounds, rows = {0, 0, 0, 1}, inner;
    Point cell;
    if (gWindow != NULL) {
        SelectWindow(gWindow);
        return;
    }
    gList = NULL;
    gName = NULL;
    SetRect(&bounds, 0, 0, kWidth, kHeight);
    OffsetRect(&bounds, (qd.screenBits.bounds.right - kWidth) / 2, 60);
    gWindow = gHasColor ? NewCWindow(NULL, &bounds, "\pChat Rooms", false, noGrowDocProc, (WindowPtr)-1, true, 0)
        : NewWindow(NULL, &bounds, "\pChat Rooms", false, noGrowDocProc, (WindowPtr)-1, true, 0);
    if (gWindow == NULL) {
        SysBeep(5);
        return;
    }
    SetPort(gWindow);
    TextFont(0);  // The system font, as in dialogs
    inner = kListFrame;
    InsetRect(&inner, 1, 1);
    inner.right -= kScrollBarWidth;
    cell.h = inner.right - inner.left;
    cell.v = 16;
    gList = LNew(&inner, &rows, cell, 0, gWindow, true, false, false, true);
    inner = kNameFrame;
    InsetRect(&inner, 3, 2);
    gName = TENew(&inner, &inner);
    gJoin = NewControl(gWindow, &kJoinFrame, "\pJoin", true, 255, 0, 1, pushButProc, 0);
    if (gList == NULL || gName == NULL || gJoin == NULL || FreeMem() < kSpareMemory) {
        HideRoomList();
        Tell("\pThere is not enough memory for the list of rooms.", "\p Close a window and try again.");
        return;
    }
    (*gList)->selFlags = lOnlyOne;
    TESetText((Ptr)gSettings.nickname + 1, gSettings.nickname[0], gName);
    TESetSelect(0, 32767, gName);
    HiliteControl(gJoin, 255);
    gHasLooked = false;
    gCount = 0;
    gNextLook = 0;
    ShowWindow(gWindow);
}

void HideRoomList(void) {
    if (gWindow == NULL) return;
    SetPort(gWindow);
    if (gList != NULL) LDispose(gList);
    if (gName != NULL) TEDispose(gName);
    DisposeWindow(gWindow);
    gWindow = NULL;
}

enum { kWhite = 0xFFFF, kGray = 0xDDDD, kShadow = 0xAAAA };

static void SetBack(unsigned short shade) {
    RGBColor color;
    if (!gHasColor) return;
    color.red = color.green = color.blue = shade;
    RGBBackColor(&color);
}

// A frame around white, which looks sunken on gray: dark above and at the left, and light below and at the right.
// Leaves the background white, which the text in it needs.
static void DrawField(const Rect *frame) {
    Rect inside = *frame;
    FrameRect(frame);
    SetBack(kWhite);
    InsetRect(&inside, 1, 1);
    EraseRect(&inside);
    if (gIsPlatinum) {
        RGBColor color, black;
        GetForeColor(&black);
        color.red = color.green = color.blue = kShadow;
        RGBForeColor(&color);
        MoveTo(frame->left - 1, frame->bottom - 1);
        LineTo(frame->left - 1, frame->top - 1);
        LineTo(frame->right - 1, frame->top - 1);
        color.red = color.green = color.blue = kWhite;
        RGBForeColor(&color);
        MoveTo(frame->right, frame->top);
        LineTo(frame->right, frame->bottom);
        LineTo(frame->left, frame->bottom);
        RGBForeColor(&black);
    }
}

void DrawRoomList(void) {
    Rect ring = kJoinFrame;
    SetPort(gWindow);
    if (gIsPlatinum) SetBack(kGray);
    EraseRect(&gWindow->portRect);
    MoveTo(kListFrame.left, 18);
    DrawString("\pRooms on your network:");
    DrawField(&kListFrame);
    LUpdate(gWindow->visRgn, gList);
    if (gCount == 0) {
        MoveTo(kListFrame.left + 10, kListFrame.top + 20);
        DrawString(gHasLooked ? "\pNo rooms found yet." : "\pLooking\311");
    }
    MoveTo(kListFrame.left, kNameFrame.top + 14);
    DrawString("\pYour name:");
    DrawField(&kNameFrame);
    TEUpdate(&kNameFrame, gName);
    if (gIsPlatinum) SetBack(kGray);
    UpdateControls(gWindow, gWindow->visRgn);
    SetBack(kWhite);
    // The ring around the button that Return presses.
    InsetRect(&ring, -4, -4);
    PenSize(3, 3);
    if ((*gJoin)->contrlHilite == 255) PenPat(&qd.gray);
    FrameRoundRect(&ring, 16, 16);
    PenNormal();
}

void ActivateRoomList(Boolean active) {
    SetPort(gWindow);
    if (active) TEActivate(gName);
    else TEDeactivate(gName);
    LActivate(active, gList);
    UpdateJoin();
}

static void Join(void) {
    short index = SelectedRoom(), i, length = (*gName)->teLength;
    const unsigned char *text = (const unsigned char *)*(*gName)->hText;
    Str31 name;
    while (length > 0 && text[length - 1] == ' ') length--;
    for (i = 0; i < length && text[i] == ' ';) i++;
    name[0] = length - i;
    BlockMove((Ptr)text + i, (Ptr)name + 1, name[0]);
    if (index < 0 || name[0] == 0) {
        SysBeep(5);
        return;
    }
    SetNickname(name);
    OpenRoomWindow(gRooms[index].name, gRooms[index].address);
}

void ClickInRoomList(const EventRecord *event) {
    Point where = event->where;
    ControlHandle control;
    SetPort(gWindow);
    GlobalToLocal(&where);
    if (PtInRect(where, &kListFrame)) {
        Boolean isDouble = LClick(where, event->modifiers, gList);
        UpdateJoin();
        if (isDouble) Join();
    } else if (PtInRect(where, &kNameFrame)) {
        TEClick(where, (event->modifiers & shiftKey) != 0, gName);
    } else if (FindControl(where, gWindow, &control) != 0 && control == gJoin) {
        if (TrackControl(gJoin, where, NULL) != 0) Join();
    }
}

void TypeInRoomList(char key) {
    SetPort(gWindow);
    if (key == '\r' || key == 3) {
        Join();
        return;
    }
    if (key == 30 || key == 31) {
        // Up and down choose a room.
        short index = SelectedRoom(), next = key == 30 ? index - 1 : index + 1;
        Cell cell;
        if (next < 0 || next >= gCount) return;
        SetPt(&cell, 0, index);
        if (index >= 0) LSetSelect(false, cell, gList);
        cell.v = next;
        LSetSelect(true, cell, gList);
        LAutoScroll(gList);
    } else if (key == 8 || key == 28 || key == 29) {
        TEKey(key, gName);
    } else if (key == kForwardDelete) {
        DeleteForward(gName);
    } else if ((unsigned char)key >= ' ') {
        if ((*gName)->teLength - ((*gName)->selEnd - (*gName)->selStart) >= 31) SysBeep(5);
        else TEKey(key, gName);
    }
    UpdateJoin();
}

void EditRoomList(short item) {
    SetPort(gWindow);
    EditText(gName, item, false, 31);
    UpdateJoin();
}

void IdleRoomList(void) {
    Point where;
    SetPort(gWindow);
    TEIdle(gName);
    GetMouse(&where);
    if (PtInRect(where, &kNameFrame)) SetCursor(*GetCursor(iBeamCursor));
    else InitCursor();
}
