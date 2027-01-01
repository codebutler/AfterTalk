// Palette.c
// Emoji to choose from, in a small window above a conversation. It goes away with the choice, like a menu, and with
// any click or key that is not for it.
//
// References:
// - Inside Macintosh: Macintosh Toolbox Essentials, Chapter 4 "Window Manager"

#include "Chat.h"

enum {
    kColumns = 24, kRows = 11,       // Room for the largest group
    kCell = kEmojiDots + 3,
    kEdge = 4,
    kTabWidth = 24, kTabHeight = 18,
    kNameHeight = 14,
    kWidth = kColumns * kCell + 2 * kEdge,
    kHeight = kTabHeight + kRows * kCell + kNameHeight + 2 * kEdge,
};

static WindowPtr gPalette, gTarget;
static WindowPtr gClosedFor;         // See `ClosePaletteByClick`
static short gGroup;                 // Stays for the next time
static short gPointed = -1;          // The emoji under the pointer

Boolean IsPalette(WindowPtr window) { return window != NULL && window == gPalette; }

void ClosePalette(void) {
    WindowPtr palette = gPalette;
    gPalette = NULL;
    if (palette != NULL) DisposeWindow(palette);
}

void ClosePaletteByClick(void) {
    gClosedFor = gPalette != NULL ? gTarget : NULL;
    ClosePalette();
}

Boolean WasPaletteFor(WindowPtr window) { return window == gClosedFor; }

void TogglePalette(WindowPtr window, Point corner) {
    Rect bounds, screen = (*GetGrayRgn())->rgnBBox;
    if (gPalette != NULL) {
        ClosePalette();
        return;
    }
    SetRect(&bounds, corner.h - kWidth, corner.v - kHeight, corner.h, corner.v);
    if (bounds.top < screen.top + 4) OffsetRect(&bounds, 0, screen.top + 4 - bounds.top);
    if (bounds.left < screen.left + 4) OffsetRect(&bounds, screen.left + 4 - bounds.left, 0);
    if (bounds.right > screen.right - 6) OffsetRect(&bounds, screen.right - 6 - bounds.right, 0);
    gPalette = gHasColor ? NewCWindow(NULL, &bounds, "\p", true, altDBoxProc, (WindowPtr)-1, false, 0)
        : NewWindow(NULL, &bounds, "\p", true, altDBoxProc, (WindowPtr)-1, false, 0);
    gTarget = window;
    gPointed = -1;
    if (gPalette == NULL) {
        SysBeep(5);
        return;
    }
    SetPort(gPalette);
    TextFont(kGeneva);
    TextSize(kGlyphSize);
}

// The frame around an emoji.
static void GetCell(short index, Rect *cell) {
    short place = index - FirstEmoji(gGroup);
    SetRect(cell, 0, 0, kCell, kCell);
    OffsetRect(cell, kEdge + place % kColumns * kCell, kEdge + kTabHeight + place / kColumns * kCell);
}

static void GetTab(short group, Rect *tab) {
    SetRect(tab, 0, 0, kTabWidth, kTabHeight - 2);
    OffsetRect(tab, kEdge + group * kTabWidth, kEdge - 1);
}

static short EmojiAt(Point where) {
    short column = (where.h - kEdge) / kCell, row = (where.v - kEdge - kTabHeight) / kCell, index;
    if (where.h < kEdge || where.v < kEdge + kTabHeight || column >= kColumns || row >= kRows) return -1;
    index = FirstEmoji(gGroup) + row * kColumns + column;
    return index < FirstEmoji(gGroup + 1) ? index : -1;
}

static void DrawName(void) {
    Rect line;
    Str63 name;
    SetRect(&line, kEdge, kHeight - kEdge - kNameHeight + 2, kWidth - kEdge, kHeight - 1);
    EraseRect(&line);
    if (gPointed < 0) return;
    GetEmojiName(gPointed, name);
    MoveTo(kEdge + 2, kHeight - kEdge - 2);
    DrawString(name);
}

void DrawPalette(void) {
    short i, end = FirstEmoji(gGroup + 1);
    Rect frame;
    SetPort(gPalette);
    EraseRect(&gPalette->portRect);
    for (i = 0; i < kEmojiGroups; i++) {
        GetTab(i, &frame);
        DrawEmoji(FirstEmoji(i), frame.left + (kTabWidth - kEmojiDots) / 2, frame.top + 2);
        if (i == gGroup) FrameRoundRect(&frame, 6, 6);
    }
    MoveTo(0, kEdge + kTabHeight - 2);
    LineTo(kWidth, kEdge + kTabHeight - 2);
    for (i = FirstEmoji(gGroup); i < end; i++) {
        GetCell(i, &frame);
        DrawEmoji(i, frame.left + 2, frame.top + 2);
    }
    if (gPointed >= 0) {
        GetCell(gPointed, &frame);
        FrameRect(&frame);
    }
    DrawName();
}

void ClickInPalette(const EventRecord *event) {
    Point where = event->where;
    short group, index;
    Rect tab;
    SetPort(gPalette);
    GlobalToLocal(&where);
    for (group = 0; group < kEmojiGroups; group++) {
        GetTab(group, &tab);
        if (!PtInRect(where, &tab)) continue;
        gGroup = group;
        gPointed = -1;
        InvalRect(&gPalette->portRect);
        return;
    }
    index = EmojiAt(where);
    if (index < 0) return;
    ClosePalette();
    InsertEmoji(gTarget, index);
}

void IdlePalette(void) {
    Point where;
    short index;
    Rect cell;
    SetPort(gPalette);
    InitCursor();
    GetMouse(&where);
    index = EmojiAt(where);
    if (index == gPointed) return;
    PenMode(patXor);                 // Away with the old frame, if there is one, and the new one
    if (gPointed >= 0) {
        GetCell(gPointed, &cell);
        FrameRect(&cell);
    }
    if (index >= 0) {
        GetCell(index, &cell);
        FrameRect(&cell);
    }
    PenNormal();
    gPointed = index;
    DrawName();
}
