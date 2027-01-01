// FontProbe.c
// An experiment, not something for people to use: can a program for System 6 to Mac OS 9 show UTF-8 text with emoji
// in a field of TextEdit, with fonts that only it has, and how fast is that? Results go to the file "Font Log".
//
// Every code point is looked up in a table and becomes one byte in one of our fonts.
//
// References: Inside Macintosh, Volume V, "Font Manager" (fonts with colors: NFNT, FOND, fctb), and
// Inside Macintosh: Text, Chapter 2 "TextEdit" (TEStyleInsert).

#include <Multiverse.h>

pascal OSErr SetScreenDepth(GDHandle screen, short depth, short which, short flags) M68K_INLINE(0x303C, 0x0A13, 0xAAA2);
pascal short HasScreenDepth(GDHandle screen, short depth, short which, short flags) M68K_INLINE(0x303C, 0x0A14, 0xAAA2);

enum { kGeneva = 3, kFirst = 0x21, kEmoji = 16100, kSoft = 16106, kPictureLines = 10 };

typedef struct { unsigned char style, color; const char *text; } Part;  // style 0xFF ends, 0xFE starts a line

static WindowPtr gWindow;
static TEHandle gText;
static short gLog, gSize = 9;
static Handle gTable;
static short gEntries;
static long gPictureAt = -1;
static Boolean gColor, gInColor;

static void Log(const char *text) {
    long length = 0;
    while (text[length]) length++;
    FSWrite(gLog, &length, (Ptr)text);
}

static void LogNumber(const char *name, long number) {
    Str255 digits;
    long length;
    Log(name);
    Log(" ");
    NumToString(number, digits);
    length = digits[0];
    FSWrite(gLog, &length, (Ptr)digits + 1);
    length = 1;
    FSWrite(gLog, &length, "\r");
    FlushVol(NULL, 0);
}

// MARK: - UTF-8

// The next code point, or 0xFFFD. Never reads past `end`.
static unsigned long Next(const unsigned char **at, const unsigned char *end) {
    unsigned char first = *(*at)++;
    unsigned long code;
    short more;
    if (first < 0x80) return first;
    if (first >= 0xF0 && first < 0xF5) { code = first & 7; more = 3; }
    else if (first >= 0xE0) { code = first & 15; more = 2; }
    else if (first >= 0xC2) { code = first & 31; more = 1; }
    else return 0xFFFD;
    while (more-- > 0) {
        if (*at >= end || (**at & 0xC0) != 0x80) return 0xFFFD;
        code = code << 6 | (*(*at)++ & 0x3F);
    }
    return code;
}

// The font and character for a code point: entries of 24 bits, font and character, sorted.
static Boolean Find(unsigned long code, short *font, unsigned char *character) {
    const unsigned char *table = (const unsigned char *)*gTable;
    short low = 0, high = gEntries - 1;
    while (low <= high) {
        short middle = (low + high) >> 1;
        const unsigned char *entry = table + middle * 5;
        unsigned long value = (unsigned long)entry[0] << 16 | (unsigned short)(entry[1] << 8 | entry[2]);
        if (value == code) {
            *font = entry[3] == 255 ? kGeneva : kEmoji + entry[3] + (gInColor && entry[3] < 8 ? 20 : 0);
            *character = entry[4];
            return true;
        }
        if (value < code) low = middle + 1;
        else high = middle - 1;
    }
    return false;
}

typedef struct {
    unsigned char text[600];
    short length, runs;
    struct { short start, font; unsigned char style, color; } run[40];
} ChatLine;

static void Put(ChatLine *line, unsigned char byte, short font, unsigned char style, unsigned char color) {
    short last = line->runs - 1;
    if (font >= kEmoji && font != kEmoji + 10 && font != kEmoji + 11 && font != kEmoji + 12 && font != kEmoji + 13) style = 0, color = 0;  // Emoji are never bold
    if (last < 0 || line->run[last].font != font || line->run[last].style != style || line->run[last].color != color) {
        if (line->runs == 40) return;
        last = line->runs++;
        line->run[last].start = line->length;
        line->run[last].font = font;
        line->run[last].style = style;
        line->run[last].color = color;
    }
    if (line->length < (short)sizeof line->text) line->text[line->length++] = byte;
}

static void Decode(ChatLine *line, const unsigned char *text, short length, unsigned char style, unsigned char color) {
    const unsigned char *end = text + length;
    while (text < end) {
        unsigned long code = Next(&text, end);
        short font = kGeneva;
        unsigned char character = (unsigned char)code;
        if (code == 0xFE0F || code == 0x200D || (code >= 0x1F3FB && code <= 0x1F3FF)) continue;
        if (code >= 0x80 && !Find(code, &font, &character)) character = '?';
        Put(line, character, font, style, color);
    }
}

// MARK: - Showing

static const RGBColor kColors[] = {
    {0, 0, 0}, {0xCCCC, 0, 0}, {0xCCCC, 0x6666, 0}, {0, 0x7777, 0}, {0, 0, 0xCCCC}, {0x7777, 0, 0x9999}, {0x7777, 0x7777, 0x7777},
};

static void Insert(const ChatLine *line) {
    StScrpHandle styles = (StScrpHandle)NewHandle(sizeof(short) + line->runs * sizeof(ScrpSTElement));
    short i;
    if (styles == NULL) return;
    (*styles)->scrpNStyles = line->runs;
    for (i = 0; i < line->runs; i++) {
        ScrpSTElement *style = &(*styles)->scrpStyleTab[i];
        style->scrpStartChar = line->run[i].start;
        style->scrpHeight = gSize == 9 ? 12 : 16;
        style->scrpAscent = gSize == 9 ? 10 : 13;
        style->scrpFont = line->run[i].font;
        style->scrpFace = line->run[i].style;
        style->filler = 0;
        style->scrpSize = gSize;
        style->scrpColor = kColors[line->run[i].color];
    }
    TESetSelect(32767, 32767, gText);
    TEStyleInsert((Ptr)line->text, line->length, styles, gText);
    DisposeHandle((Handle)styles);
}

static void Say(const Part *parts) {
    ChatLine *line = (ChatLine *)NewPtrClear(sizeof(ChatLine));
    if (line == NULL) return;
    for (; parts->style != 0xFF; parts++) {
        short length = 0;
        if (parts->style == 0xFE) {
            Insert(line);
            line->length = line->runs = 0;
            Put(line, '\r', kGeneva, 0, 0);
            LogNumber("said, free", FreeMem());
        }
        else {
            while (parts->text[length]) length++;
            Decode(line, (const unsigned char *)parts->text, length, parts->style, parts->color);
        }
    }
    Insert(line);
    DisposePtr((Ptr)line);
}

static short Depth(void) { return gColor ? (**(**GetMainDevice()).gdPMap).pixelSize : 1; }

// The picture lies over empty lines of the text.
static void DrawChatPicture(void) {
    Handle data;
    Rect from, to;
    Point where;
    short *size;
    short depth = Depth();
    if (gPictureAt < 0 || (data = GetResource(depth >= 4 ? 'Pic8' : 'Pic1', 128)) == NULL) return;
    HLock(data);
    size = (short *)*data;
    SetRect(&from, 0, 0, size[0], size[1]);
    *(long *)&where = TEGetPoint((short)gPictureAt, gText);
    to = from;
    OffsetRect(&to, where.h + 8, where.v + 3 - (where.v - (*gText)->destRect.top) % 12);
    if (depth >= 4) {
        PixMapHandle map = NewPixMap();
        (**map).baseAddr = (Ptr)(size + 2);
        (**map).rowBytes = (short)0x8000 | size[0];
        (**map).bounds = from;
        (**map).pixelType = 0;
        (**map).pixelSize = (**map).cmpSize = 8;
        (**map).cmpCount = 1;
        DisposeHandle((Handle)(**map).pmTable);
        (**map).pmTable = GetCTable(8);
        HLock((Handle)map);
        CopyBits((BitMap *)*map, &gWindow->portBits, &from, &to, srcCopy, NULL);
        HUnlock((Handle)map);
        DisposePixMap(map);
    } else {
        BitMap map;
        map.baseAddr = (Ptr)(size + 2);
        map.rowBytes = (size[0] + 15) / 16 * 2;
        map.bounds = from;
        CopyBits(&map, &gWindow->portBits, &from, &to, srcCopy, NULL);
    }
    HUnlock(data);
}

// On a screen with thousands or millions of colors, QuickDraw of a 68k Mac draws color fonts in wrong colors. There the
// text has the black and white ones, and this copies the color pictures over them, straight from the font resource.
static void DrawColorsOver(void) {
    PixMapHandle map;
    short at, end = (*gText)->nLines > 20 ? (*gText)->lineStarts[20] : (*gText)->teLength;
    if (Depth() <= 8) return;
    map = NewPixMap();
    (**map).pixelType = 0;
    (**map).pixelSize = (**map).cmpSize = 8;
    (**map).cmpCount = 1;
    DisposeHandle((Handle)(**map).pmTable);
    (**map).pmTable = GetCTable(8);
    HLock((Handle)map);
    for (at = 0; at < end; at++) {
        TextStyle style;
        short height, ascent, index;
        short *record, *places;
        Handle font;
        Rect from, to;
        Point where;
        TEGetStyle(at, &style, &height, &ascent, gText);
        if (style.tsFont < kEmoji || style.tsFont > kEmoji + 6) continue;
        font = GetResource('NFNT', kEmoji + 2 + (style.tsFont - kEmoji) * 10);
        if (font == NULL) continue;
        HLock(font);
        record = (short *)*font;
        index = ((unsigned char *)*(*gText)->hText)[at] - record[1];
        places = (short *)(*font + 26 + record[12] * 16L * 12);
        SetRect(&from, places[index], 0, places[index + 1], 12);
        (**map).baseAddr = *font + 26;
        (**map).rowBytes = (short)0x8000 | record[12] * 16;
        SetRect(&(**map).bounds, 0, 0, record[12] * 16, 12);
        *(long *)&where = TEGetPoint(at, gText);
        SetRect(&to, where.h, where.v - 12, where.h + 12, where.v);
        CopyBits((BitMap *)*map, &gWindow->portBits, &from, &to, srcCopy, NULL);
        HUnlock(font);
    }
    HUnlock((Handle)map);
    DisposePixMap(map);
}

static void Draw(void) {
    SetPort(gWindow);
    EraseRect(&gWindow->portRect);
    TEUpdate(&gWindow->portRect, gText);
    DrawColorsOver();
    DrawChatPicture();
}

static void Pause(long ticks) {
    long end = TickCount() + ticks;
    EventRecord event;
    while ((long)TickCount() < end) {
        SystemTask();
        if (GetNextEvent(everyEvent, &event) && event.what == updateEvt) {
            BeginUpdate((WindowPtr)event.message);
            EndUpdate((WindowPtr)event.message);
            Draw();
        }
    }
}

// MARK: - Measuring

static const char kLong[] =
    "So we took the old SE/30 out of the box \xF0\x9F\x93\xA6, cleaned it \xF0\x9F\xA7\xBD and it starts! \xF0\x9F\x8E\x89\xF0\x9F\x8E\x89 "
    "Za\xC5\xBC\xC3\xB3\xC5\x82\xC4\x87 g\xC4\x99\xC5\x9Bl\xC4\x85 ja\xC5\xBA\xC5\x84 "
    "The disk makes a terrible noise \xF0\x9F\x98\xB1 but everything is still on it, even the letters from 1991. "
    "Has anyone got a spare power supply? \xF0\x9F\x94\x8C I can trade a LaserWriter toner \xF0\x9F\x96\xA8 or pizza \xF0\x9F\x8D\x95. "
    "Ah, and the battery has not leaked \xF0\x9F\x94\x8B, so somebody took care of it \xE2\x9D\xA4 "
    "I will bring it on Saturday if the weather \xE2\x98\x94 allows. See you then, and thanks for all the help so far!";

static void Measure(void) {
    ChatLine *line = (ChatLine *)NewPtrClear(sizeof(ChatLine));
    long start, i;
    Str255 latin, emoji;
    Rect blank;
    start = TickCount();
    for (i = 0; i < 100; i++) {
        line->length = line->runs = 0;
        Decode(line, (const unsigned char *)kLong, sizeof kLong - 1, 0, 0);
    }
    LogNumber("decode, bytes", sizeof kLong - 1);
    LogNumber("decode, 100 times, ticks", TickCount() - start);
    latin[0] = emoji[0] = 20;
    for (i = 1; i <= 20; i++) latin[i] = 'a' + i, emoji[i] = 0x60 + i;
    SetRect(&blank, 0, 250, 480, 270);
    EraseRect(&blank);
    TextFont(kGeneva); TextSize(9); TextFace(0);
    start = TickCount();
    for (i = 0; i < 200; i++) { MoveTo(5, 262); DrawString(latin); }
    LogNumber("200 x 20 letters, ticks", TickCount() - start);
    TextFont(kEmoji + (gInColor ? 20 : 0));
    start = TickCount();
    for (i = 0; i < 200; i++) { MoveTo(5, 262); DrawString(emoji); }
    LogNumber("200 x 20 emoji, ticks", TickCount() - start);
    TextFont(kGeneva);
    start = TickCount();
    for (i = 0; i < 20; i++) DrawChatPicture();
    LogNumber("20 x picture, ticks", TickCount() - start);
    start = TickCount();
    for (i = 0; i < 10; i++) Draw();
    LogNumber("10 x whole window, ticks", TickCount() - start);
    DisposePtr((Ptr)line);
}

// Long texts, as after a day in a room.
static void MeasureMany(void) {
    ChatLine *line = (ChatLine *)NewPtrClear(sizeof(ChatLine));
    long start = TickCount(), i;
    for (i = 0; i < 30; i++) {
        line->length = line->runs = 0;
        Put(line, '\r', kGeneva, 0, 0);
        Decode(line, (const unsigned char *)"10:42  ", 7, 0, 6);
        Decode(line, (const unsigned char *)"Ada: ", 5, bold, 0);
        Decode(line, (const unsigned char *)kLong, sizeof kLong - 1, 0, 0);
        Insert(line);
    }
    LogNumber("30 long messages, ticks", TickCount() - start);
    LogNumber("characters now", (*gText)->teLength);
    start = TickCount();
    for (i = 0; i < 20; i++) TEScroll(0, -12, gText);
    LogNumber("20 x scroll one line, ticks", TickCount() - start);
    LogNumber("free", FreeMem());
    DisposePtr((Ptr)line);
}

// Each family alone, so that the log shows the one that ends the program.
static void TryFamilies(Boolean all) {
    unsigned char text[20];
    short i;
    for (i = 0; i < 20; i++) text[i] = kFirst + i;
    TextSize(9); TextFace(0); TextMode(srcOr);
    for (i = 0; all && i < 7; i++) {
        LogNumber("family", kEmoji + i + 20);
        TextFont(kEmoji + 20 + i);
        MoveTo(210, 268); DrawText((Ptr)text, 0, 20);
    }
    for (i = 0; i < 3; i++) {
        LogNumber("way", i);
        TextFont(16200 + i);
        TextMode(i == 0 ? srcCopy : i == 1 ? 36 : 32);  // 36: transparent, 32: blend
        MoveTo(250, 75 + i * 14); DrawText((Ptr)text, 0, 20);
    }
    TextFont(kGeneva);
    TextMode(srcOr);
}

// MARK: - A character that comes later

// Draws a character, changes its pixels in memory as if it came over the network, and draws it again.
static void TryLateCharacter(void) {
    static const short base[] = {0, 1, 2};
    unsigned char both[2] = {kFirst, kFirst + 40};
    short i;
    TextFont(kSoft + (gInColor ? 20 : 0)); TextSize(9); TextFace(0); TextMode(Depth() > 8 ? 36 : srcOr);
    MoveTo(380, 262); DrawText((Ptr)both, 0, 2);
    for (i = 0; i < 3; i++) {
        Handle font = Get1Resource('NFNT', kEmoji + 60 + base[i]);
        short bits = i == 0 ? 1 : i == 1 ? 4 : 8, row, x;
        short rowWords;
        if (font == NULL) continue;
        LoadResource(font);
        HNoPurge(font);
        rowWords = ((short *)*font)[12];
        // Copies the second character onto the first. They are 12 wide, and 40 of them are 480 dots.
        for (row = 0; row < 12; row++) {
            unsigned char *line = (unsigned char *)*font + 26 + row * rowWords * 2L * bits;
            for (x = 0; x < 12; x++) {
                long fromBit = (480L + x) * bits, toBit = (long)x * bits;
                unsigned char mask = (1 << bits) - 1;
                unsigned char value = line[fromBit >> 3] >> (8 - bits - (fromBit & 7)) & mask;
                unsigned char shift = 8 - bits - (toBit & 7);
                line[toBit >> 3] = (line[toBit >> 3] & ~(mask << shift)) | value << shift;
            }
        }
    }
    MoveTo(420, 262); DrawText((Ptr)both, 0, 2);
    TextFont(kGeneva);
}

static const Part kPage[] = {
    {0, 6, "10:41  "}, {bold, 0, "Ada: "}, {0, 0, "Hello \xF0\x9F\x91\x8B it works! \xF0\x9F\x98\x80\xF0\x9F\x98\x82\xF0\x9F\x98\x89\xF0\x9F\x98\x8D\xF0\x9F\x98\xAD\xF0\x9F\xA4\x94\xF0\x9F\x98\xA1\xF0\x9F\x98\xB4 \xF0\x9F\x8E\x89 \xF0\x9F\x94\xA5 \xE2\x9C\xA8 \xF0\x9F\x9A\x80 \xF0\x9F\x8D\x95 \xE2\x98\x95 \xF0\x9F\x8D\xBA \xF0\x9F\x90\xB6 \xF0\x9F\x90\xB1 \xF0\x9F\xA6\x84 \xF0\x9F\x92\xBE \xF0\x9F\x8C\x88"}, {0xFE, 0, 0},
    {0, 6, "10:42  "}, {bold, 0, "Grace: "}, {0, 0, "normal, "}, {bold, 0, "bold"}, {0, 0, ", "}, {italic, 0, "italic"}, {0, 0, ", "}, {underline, 0, "underlined"}, {0, 0, ", "}, {bold | italic, 0, "both"}, {0, 0, ", "},
    {0, 1, "red "}, {0, 2, "orange "}, {0, 3, "green "}, {0, 4, "blue "}, {0, 5, "purple"}, {0xFE, 0, 0},
    {0, 6, "10:43  "}, {bold, 0, "Alan: "}, {0, 0, "Za\xC5\xBC\xC3\xB3\xC5\x82\xC4\x87 g\xC4\x99\xC5\x9Bl\xC4\x85 ja\xC5\xBA\xC5\x84, \xCE\xBA\xCE\xB1\xCE\xBB\xCE\xB7\xCE\xBC\xCE\xAD\xCF\x81\xCE\xB1, \xD0\x9F\xD1\x80\xD0\xB8\xD0\xB2\xD0\xB5\xD1\x82, caf\xC3\xA9, \xC4\x8C" "esky, T\xC3\xBCrk\xC3\xA7" "e \xC4\xB0\xC5\x9F\xC4\xB1k"}, {0xFE, 0, 0},
    {0, 6, "10:44  "}, {bold, 0, "Edsger: "}, {0, 0, "Look at this:"}, {0xFF, 0, 0},
};

__attribute__((unused)) static const Part kBig[] = {
    {0xFE, 0, 0}, {0, 0, "And at 16 dots: \xF0\x9F\x98\x80\xF0\x9F\x98\x82\xF0\x9F\x98\x89\xF0\x9F\x98\x8D\xF0\x9F\x98\xAD \xF0\x9F\x8E\x89 \xF0\x9F\x94\xA5 \xF0\x9F\x9A\x80 \xF0\x9F\x8D\x95 \xF0\x9F\x8D\xBA \xF0\x9F\x90\xB6 \xF0\x9F\x92\xBE \xF0\x9F\x8C\x88 \xF0\x9F\x8E\x84 \xF0\x9F\x91\x8D \xF0\x9F\x92\xAF"}, {0xFF, 0, 0},
};

static void Fill(void) {
    short line, i;
    gPictureAt = -1;
    TESetSelect(0, 32767, gText);
    TEDelete(gText);
    Say(kPage);
    for (line = 0; line < 1; line++) {
        ChatLine *empty = (ChatLine *)NewPtrClear(sizeof(ChatLine));
        Put(empty, '\r', kGeneva, 0, 0);
        Insert(empty);
        gPictureAt = (*gText)->teLength;
        for (i = 0; i < kPictureLines; i++) { empty->length = empty->runs = 0; Put(empty, '\r', kGeneva, 0, 0); Insert(empty); }
        DisposePtr((Ptr)empty);
    }
}

int main(void) {
    static const short depths[] = {1, 4, 8, 16, 32};
    Rect bounds, inside;
    SysEnvRec system;
    EventRecord event;
    long answer, free;
    short i;
    short volume = 0;
    Handle sample;

    MaxApplZone();
    for (i = 0; i < 4; i++) MoreMasters();
    InitGraf(&qd.thePort);
    InitFonts();
    FlushEvents(everyEvent, 0);
    InitWindows();
    InitMenus();
    TEInit();
    InitDialogs(NULL);
    InitCursor();
    for (i = 0; i < 20; i++) EventAvail(everyEvent, &event);
    SysEnvirons(1, &system);
    gColor = system.hasColorQD;
    FSDelete("\pFont Log", volume);
    Create("\pFont Log", volume, 'ttxt', 'TEXT');
    FSOpen("\pFont Log", volume, &gLog);
    LogNumber("system", system.systemVersion);
    LogNumber("processor", system.processor);
    LogNumber("color QuickDraw", gColor);
    if (Gestalt('qd  ', &answer) == noErr) LogNumber("QuickDraw", answer);
    free = FreeMem();
    LogNumber("free at start", free);

    SetRect(&bounds, 8, 44, 500, 330);
    gWindow = gColor ? NewCWindow(NULL, &bounds, "\pUTF-8 in TextEdit", true, documentProc, (WindowPtr)-1, false, 0)
        : NewWindow(NULL, &bounds, "\pUTF-8 in TextEdit", true, documentProc, (WindowPtr)-1, false, 0);
    SetPort(gWindow);
    TextFont(kGeneva);
    TextSize(9);
    gTable = GetResource('UTab', 128);
    HNoPurge(gTable);
    gEntries = GetHandleSize(gTable) / 5;
    SetRect(&inside, 5, 3, 487, 243);
    TryFamilies(true);
    gText = TEStyleNew(&inside, &inside);
    LogNumber("field, free", FreeMem());
    gInColor = Depth() >= 4 && Depth() <= 8;
    Fill();
    LogNumber("free with text", FreeMem());
    LogNumber("lines", (*gText)->nLines);
    Draw();

    for (i = 0; i < 5; i++) {
        if (i > 0 && !gColor) break;
        if (Depth() != depths[i]) {
            GDHandle screen;
            if (Gestalt('qd  ', &answer) != noErr || NGetTrapAddress(0xAAA2, 1) == NGetTrapAddress(0xA89F, 1)) continue;
            screen = GetMainDevice();
            if (!HasScreenDepth(screen, depths[i], 1, 1) || SetScreenDepth(screen, depths[i], 1, 1) != noErr) {
                LogNumber("no screen depth", depths[i]);
                continue;
            }
        }
        LogNumber("--- screen depth", Depth());
        gInColor = Depth() >= 4 && Depth() <= 8;
        // On a screen without a color table, srcOr turns the colors around.
        (*gText)->txMode = srcOr;
        Fill();
        Draw();
        Pause(60);
        Measure();
        Draw();
        TryFamilies(false);
        TryLateCharacter();
        LogNumber("free", FreeMem());
        Pause(60); Draw(); TryFamilies(false);
        // The test takes a picture when the log says so.
        LogNumber("look", depths[i]);
        Pause(60 * 6);
    }
    sample = GetResource('NFNT', kEmoji);
    LogNumber("size of the first font", sample ? GetHandleSize(sample) : -1);
    MeasureMany();
    DrawColorsOver();
    LogNumber("done", 1);
    TESetSelect(0, 400, gText);
    TEActivate(gText);
    Pause(60 * 600);
    FSClose(gLog);
    return 0;
}
