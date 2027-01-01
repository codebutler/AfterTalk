// PeopleList.c
// The list of the people in a room, like the one in the desktop app: a gray bar for each computer, which also stands for
// whoever uses AfterTalk there, and below it the people at Macs, with an icon of their model. At the right is who is there.
//
// References:
// - Inside Macintosh: More Macintosh Toolbox, Chapters 4 "List Manager" (list definition procedures) and
//   5 "Icon Utilities"
// - Inside Macintosh: Imaging With QuickDraw, Chapter 4 (highlighting)

#include <string.h>

#include "Chat.h"

enum {
    kIconSize = 16,
    kStep = 8,              // Of each level below the first
    kDotSize = 8,
    kPatternSize = 10,      // Of a dot without colors
    kLeastModel = 24,       // Less room than this is not worth a model's name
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

// A dot for a screen without colors. QuickDraw's own patterns would begin at
// another place of the dot in each row.
static void DrawPattern(short left, short top, const unsigned short *rows) {
    BitMap from;
    Rect to;
    from.baseAddr = (Ptr)rows;
    from.rowBytes = 2;
    SetRect(&from.bounds, 0, 0, kPatternSize, kPatternSize);
    to = from.bounds;
    OffsetRect(&to, left, top);
    EraseOval(&to);
    CopyBits(&from, &qd.thePort->portBits, &from.bounds, &to, srcOr, NULL);
}

// The dot at the right tells who is there: green for online, orange for idle, gray for nobody. Without colors it is
// black, striped, or has a few dots.
static void DrawDot(short left, short top, const Person *person) {
    static const unsigned short online[] = {0x1E00, 0x7F80, 0x7F80, 0xFFC0, 0xFFC0, 0xFFC0, 0xFFC0, 0x7F80, 0x7F80, 0x1E00};
    static const unsigned short idle[] = {0x1E00, 0x7F80, 0x4080, 0xFFC0, 0x8040, 0xFFC0, 0x8040, 0x7F80, 0x6180, 0x1E00};
    static const unsigned short away[] = {0x1E00, 0x6180, 0x4080, 0x9240, 0x8040, 0x8040, 0x9240, 0x4080, 0x6180, 0x1E00};
    RGBColor green = {0x0000, 0xBBBB, 0x3333}, orange = {0xFFFF, 0x9999, 0x0000}, gray = {0xBBBB, 0xBBBB, 0xBBBB};
    RGBColor black = {0, 0, 0};
    Rect dot;
    Boolean isAway = person->id == 0, isIdle = (person->flags & kPersonIsIdle) != 0;
    SetRect(&dot, left, top, left + kDotSize, top + kDotSize);
    if (!DrawsInColor()) {
        DrawPattern(left - 1, top - 1, isAway ? away : isIdle ? idle : online);
        return;
    }
    RGBForeColor(isAway ? &gray : isIdle ? &orange : &green);
    PaintOval(&dot);
    RGBForeColor(&black);
    FrameOval(&dot);
}

// The gray bar of a computer, without colors only its lines.
static void DrawBar(const Rect *row, Boolean isSelected) {
    if (DrawsInColor() && !isSelected) {
        RGBColor face = {0xDDDD, 0xDDDD, 0xDDDD}, shade = {0x9999, 0x9999, 0x9999}, black = {0, 0, 0};
        Rect bar = *row;
        bar.bottom--;
        RGBForeColor(&face);
        PaintRect(&bar);
        RGBForeColor(&shade);
        MoveTo(bar.left, bar.bottom - 1);
        LineTo(bar.right - 1, bar.bottom - 1);
        LineTo(bar.right - 1, bar.top);
        ForeColor(whiteColor);
        MoveTo(bar.left, bar.bottom - 1);
        LineTo(bar.left, bar.top);
        LineTo(bar.right - 1, bar.top);
        RGBForeColor(&black);
    } else {
        // The list's own frame is above the first row, and the line of another computer can be.
        MoveTo(row->left, row->top);
        LineTo(row->right, row->top);
    }
    MoveTo(row->left, row->bottom - 1);
    LineTo(row->right, row->bottom - 1);
}

// The model without what most names begin with.
static const unsigned char *ShortModel(const unsigned char *model, short *length) {
    static const ConstStringPtr starts[] = {"\pPower Macintosh ", "\pMacintosh "};
    short i;
    *length = model[0];
    for (i = 0; i < 2; i++) {
        short start = starts[i][0];
        if (*length > start && memcmp(model + 1, starts[i] + 1, start) == 0) {
            *length -= start;
            return model + 1 + start;
        }
    }
    return model + 1;
}

static void DrawPerson(const Person *person, const Rect *row, Boolean isTyping, Boolean isSelected) {
    RGBColor gray = {0x7777, 0x7777, 0x7777}, black = {0, 0, 0};
    FontInfo font;
    Str255 name;
    Boolean isComputer = person->level == 0;
    short level = person->level > 4 ? 3 : person->level - 1;
    short left = row->left + 3 + (isComputer ? 0 : level * kStep);
    short icon = person->machine[0] == 0 ? kPeerIcon : IconOfMac(person->machine);
    short top = row->top + (row->bottom - row->top - kIconSize) / 2, line, right = row->right - 3 - kDotSize, width;
    ConstStringPtr word;

    if (isComputer) DrawBar(row, isSelected);
    // With Icon Utilities the icon comes last, as the system darkens it for a selected row.
    if (!gHasIcons) DrawIcon(icon, left, top, false);
    GetFontInfo(&font);
    line = (row->top + row->bottom + font.ascent - font.descent) / 2;
    left += kIconSize + 4;
    DrawDot(right, (row->top + row->bottom - kDotSize) / 2, person);
    right -= 4;

    CopyString(name, person->name, 63);
    TextFace(isComputer ? bold : 0);
    width = FittingWidth(name + 1, name[0]);
    TextFace(0);
    word = person->id == 0 ? "\pAway" : isTyping ? "\pTyping" : person->flags & kPersonIsIdle ? "\pIdle"
        : person->flags & kPersonIsMe ? "\pYou" : isComputer ? "\pOnline" : "\p";
    // The dot says the same as "Online" and "Away", so a long name gets their place.
    if (word[0] != 0) {
        short size = StringWidth(word);
        if (left + width + 6 <= right - size || (person->id != 0 && word[1] != 'O')) {
            right -= size;
            MoveTo(right, line);
            if (gHasColor && !isSelected) RGBForeColor(&gray);
            DrawString(word);
            if (gHasColor) RGBForeColor(&black);
            right -= 6;
        }
    }

    MoveTo(left, line);
    TextFace(isComputer ? bold : 0);
    DrawFitting(name + 1, name[0], right);
    TextFace(0);
    if (person->machine[0] != 0 && left + width + 6 + kLeastModel <= right) {
        short length;
        const unsigned char *model = ShortModel(person->machine, &length);
        if (gHasColor && !isSelected) RGBForeColor(&gray);
        MoveTo(left + width + 6, line);
        DrawFitting(model, length, right);
        if (gHasColor) RGBForeColor(&black);
    }
    if (isSelected) {
        LMSetHiliteMode(LMGetHiliteMode() & ~kHiliteModeBit);
        InvertRect(row);
    }
    if (gHasIcons) DrawIcon(icon, row->left + 3 + (isComputer ? 0 : level * kStep), top, isSelected);
}

// MARK: - Models

// The words and numbers in the names of models, for each icon. The first line with a match counts, so that a
// "PowerBook 550" is a PowerBook. The same as `VintageHardwareIconCatalog` in the desktop app, for the Macs that can
// run this program.
static const struct {
    short icon;
    const char *words;
} kModels[] = {
    {kIBookIcon, " ibook "},
    {kIMacIcon, " imac "},
    {kPowerBookIcon, " powerbook duo "},
    {kAllInOneIcon, " color tv 250 520 550 575 577 578 580 588 5200 5260 5300 5400 5500 "},
    {kCompactIcon, " plus se classic xl 128 512 200 "},
    {kG4Icon, " g4 "},
    {kTowerIcon, " 700 800 840 900 950 6400 6500 8100 8150 8500 8550 8600 9150 9500 9600 9650 "},
    {kPizzaBoxIcon, " lc iisi 400 405 410 430 450 460 466 467 475 476 605 610 660 6100 6110 6112 6115 6116 6117 6118 "},
    {kDesktopIcon, " ii iix iicx iici iifx iivi iivx iivm g3 600 630 631 635 636 637 638 650 4400 6200 6300 6320 6360 7100"
                   " 7200 7220 7300 7500 7600 "},
};

short IconOfMac(const unsigned char *model) {
    short best = sizeof kModels / sizeof *kModels, i = 1, length = model[0];
    while (i <= length) {
        char word[34];
        short count = 1, k;
        Boolean isNumber;
        word[0] = ' ';
        for (; i <= length; i++) {
            unsigned char letter = model[i];
            if (letter >= 'A' && letter <= 'Z') letter += 'a' - 'A';
            isNumber = letter >= '0' && letter <= '9';
            // Letters after a number, as in "840AV", don't count.
            if (count > 1 && word[1] >= '0' && word[1] <= '9' && !isNumber) break;
            if (!isNumber && (letter < 'a' || letter > 'z')) break;
            if (count < 32) word[count++] = letter;
        }
        if (count > 1 && word[1] >= '0' && word[1] <= '9') {
            while (i <= length && ((model[i] | 32) >= 'a' && (model[i] | 32) <= 'z')) i++;
        }
        i++;
        if (count == 1) continue;
        word[count++] = ' ';
        word[count] = 0;
        for (k = 0; k < best; k++) if (strstr(kModels[k].words, word) != NULL) best = k;
    }
    return best < (short)(sizeof kModels / sizeof *kModels) ? kModels[best].icon : kCompactIcon;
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
