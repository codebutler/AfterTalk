// PeopleList.c
// The list of the people in a room: each computer, and behind it the people who are there, with an icon.
//
// References:
// - Inside Macintosh: More Macintosh Toolbox, Chapters 4 "List Manager" (list definition procedures) and
//   5 "Icon Utilities"
// - Inside Macintosh: Imaging With QuickDraw, Chapter 4 (highlighting)

#include "Chat.h"

enum {
    kIconSize = 16,
    kStep = 14,             // Of each level
    kHiliteModeBit = 0x80,  // Clear: `InvertRect` uses the color for highlighting, once
};

// The number of the person in a row, which is all that a cell holds.
static long PersonIn(ListHandle list, short row) {
    long person = 0;
    short size = sizeof person;
    Cell cell;
    SetPt(&cell, 0, row);
    LGetCell((Ptr)&person, &size, cell, list);
    return size == sizeof person ? person : 0;
}

static void DrawIcon(short icon, short left, short top, Boolean isSelected) {
    Rect to;
    SetRect(&to, left, top, left + kIconSize, top + kIconSize);
    if (gHasIcons) {
        PlotIconID(&to, atNone, isSelected ? ttSelected : ttNone, icon);
    } else {
        // Black and white, for System 6. The mask is not needed, as the row is white.
        Handle bits = GetResource('ics#', icon);
        BitMap from;
        if (bits == NULL) return;
        HLock(bits);
        from.baseAddr = *bits;
        from.rowBytes = 2;
        SetRect(&from.bounds, 0, 0, kIconSize, kIconSize);
        CopyBits(&from, &qd.thePort->portBits, &from.bounds, &to, srcOr, NULL);
        HUnlock(bits);
    }
}

static void DrawPerson(const Person *person, const Rect *row, Boolean isTyping, Boolean isSelected) {
    RGBColor gray = {0x7777, 0x7777, 0x7777}, black = {0, 0, 0};
    FontInfo font;
    Str255 name;
    short left = row->left + 3 + (person->level > 4 ? 4 : person->level) * kStep;
    short icon = person->level == 0 ? kComputerIcon : kPersonIcon;
    short top = row->top + (row->bottom - row->top - kIconSize) / 2;

    // With Icon Utilities the icon comes last, as the system darkens it for a selected row.
    if (!gHasIcons) DrawIcon(icon, left, top, false);
    GetFontInfo(&font);
    MoveTo(left + kIconSize + 4, (row->top + row->bottom + font.ascent - font.descent) / 2);
    CopyString(name, person->name, 63);
    if (person->flags & kPersonIsMe) AppendString(name, "\p (you)", 255);
    else if (isTyping) AppendString(name, "\p (typing)", 255);
    else if (person->flags & kPersonIsIdle) AppendString(name, "\p (idle)", 255);
    if (person->machine[0] != 0) AppendString(name, "\p, ", 255);
    DrawFitting(name + 1, name[0], row->right - 2);
    if (gHasColor && !isSelected) RGBForeColor(&gray);
    DrawFitting(person->machine + 1, person->machine[0], row->right - 2);
    if (gHasColor) RGBForeColor(&black);
    if (isSelected) {
        LMSetHiliteMode(LMGetHiliteMode() & ~kHiliteModeBit);
        InvertRect(row);
    }
    if (gHasIcons) DrawIcon(icon, left, top, isSelected);
}

// The list definition procedure.
static pascal void DrawCell(INTEGER message, Boolean isSelected, Rect *row, Cell cell, INTEGER offset, INTEGER length,
                            ListHandle list) {
    Connection *connection = (Connection *)(*list)->refCon;
    Person person;
    (void)offset;
    (void)length;
    if (message != lDrawMsg && message != lHiliteMsg) return;
    EraseRect(row);
    if (!GetPerson(connection, cell.v, &person)) return;
    DrawPerson(&person, row, person.id != 0 && IsTyping(connection, person.id, false), isSelected);
}

ListHandle NewPeopleList(WindowPtr window, const Rect *frame, Connection *connection) {
    Rect one = {0, 0, 0, 1};
    Point size;
    ListHandle list;
    Handle code = GetResource('LDEF', kPeopleList);  // See Chat.r
    if (code == NULL) return NULL;
    HNoPurge(code);
    *(ListDefProcPtr *)(*code + 6) = DrawCell;
    size.h = frame->right - frame->left;
    size.v = kPersonHeight;
    list = LNew((Rect *)frame, &one, size, kPeopleList, window, true, false, false, true);
    if (list == NULL) return NULL;
    (*list)->selFlags = lOnlyOne;
    (*list)->refCon = (long)connection;
    return list;
}

void UpdatePerson(ListHandle list, long person) {
    Cell cell;
    SetPt(&cell, 0, 0);
    for (; cell.v < (*list)->dataBounds.bottom; cell.v++) if (PersonIn(list, cell.v) == person) LDraw(cell, list);
}

void UpdatePeopleList(ListHandle list) {
    Connection *connection = (Connection *)(*list)->refCon;
    short count = CountPeople(connection), rows = (*list)->dataBounds.bottom, i;
    long selected = 0;
    Cell cell;
    Person person;
    Rect all;
    GrafPtr port;

    GetPort(&port);
    SetPort((*list)->port);
    LSetDrawingMode(false, list);
    SetPt(&cell, 0, 0);
    if (LGetSelect(true, &cell, list)) {
        selected = PersonIn(list, cell.v);
        LSetSelect(false, cell, list);
    }
    if (rows > count) LDelRow(rows - count, count, list);
    if (rows < count) LAddRow(count - rows, rows, list);
    for (i = 0; GetPerson(connection, i, &person); i++) {
        SetPt(&cell, 0, i);
        LSetCell((Ptr)&person.id, sizeof person.id, cell, list);
        if (person.id != 0 && person.id == selected) LSetSelect(true, cell, list);
    }
    LSetDrawingMode(true, list);
    all = (*list)->rView;
    all.right += kScrollBarWidth;
    InvalRect(&all);
    SetPort(port);
}
