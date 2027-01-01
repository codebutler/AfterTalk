// Glyphs.c
// Text in UTF-8 on a Mac that has no Unicode: each character becomes one in Geneva or in a font of our own, for the
// letters that Geneva lacks and for emoji. TextEdit mixes these fonts like any others. Where only MacRoman is possible,
// such as in a window's title, letters lose their accents and emoji become names such as `:tada:`.
//
// The fonts are in Glyphs.r. They are black and white, because fonts with colors are wrong on Systems 7.5.5 and 8.1
// with thousands of colors. Where there is color, TextEdit calls us to draw a stretch of text, and we copy color
// pictures instead. They have the size of the black and white ones, so TextEdit measures right.
//
// References:
// - The Unicode Standard, section 3.9 "Unicode Encoding Forms" (UTF-8, table 3-7)
// - Inside Macintosh: Text, Chapters 2 "TextEdit" (TECustomHook, p. 2-112) and 4 "Font Manager"
// - Inside Macintosh: Imaging With QuickDraw, Chapter 4 "Color QuickDraw"

#include "Chat.h"

enum {
    kFirst = 0x21, kPage = 223,      // Characters in a font
    kEmojiFonts = 16100, kLetterFonts = 16120, kLastFont = 16139,
    // The font in a table entry: one for letters, or `kGenevaPage`, or else one for emoji.
    kLetterPage = 0x40, kNoPicture = 0x80, kGenevaPage = 0xFF,
    kDitherCopy = 64,                // A mode of `CopyBits` that the free headers lack
    kStrip = 32,                     // Emoji in an `EmoC`
    kUnknown = 0xFFFD,
    kDrawHook = 1,                   // `intDrawHook`
    kTextEditVersion = 4,            // `gestaltTE4`, System 6.0.5
};

// An entry of `UTab`, sorted by character.
typedef struct {
    unsigned long character;         // The code point (24 bits), and the nearest one in MacRoman or 0
    unsigned char page, glyph;
} Entry;

static Handle gTable, gNames, gGroups;
static unsigned short gPlaces[14][223];  // For each glyph of ours its place in `UTab`, from 1. Emoji, then letters
static unsigned long gRoman[128];    // The characters from 0x80 on

// The system may take a resource away when memory is short. Then it is read again.
static Ptr Load(Handle *kept, ResType type) {
    if (*kept == NULL) *kept = GetResource(type, 128);
    else if (**kept == NULL) LoadResource(*kept);
    return *kept == NULL ? NULL : **kept;
}

// MARK: - Characters

static const Entry *Find(unsigned long character) {
    const Entry *table = (const Entry *)Load(&gTable, 'UTab');
    short low = 0, high;
    if (table == NULL) return NULL;
    high = GetHandleSize(gTable) / sizeof(Entry) - 1;
    while (low <= high) {
        short middle = (low + high) >> 1;
        unsigned long value = table[middle].character >> 8;
        if (value == character) return &table[middle];
        if (value < character) low = middle + 1;
        else high = middle - 1;
    }
    return NULL;
}

static unsigned short *PlaceOf(unsigned char page, unsigned char glyph) {
    page = (page & kLetterPage) ? (page & ~kLetterPage) + 7 : page & ~kNoPicture;
    return page < 14 && glyph >= kFirst && glyph - kFirst < kPage ? &gPlaces[page][glyph - kFirst] : NULL;
}

// The character of a glyph in our fonts, also of an emoji without a picture.
static unsigned long FindGlyph(unsigned char page, unsigned char glyph) {
    const Entry *table = (const Entry *)Load(&gTable, 'UTab');
    static Boolean isReady;
    unsigned short *place;
    if (table == NULL) return kUnknown;
    if (!isReady) {
        short i, count = GetHandleSize(gTable) / sizeof(Entry);
        for (i = 0; i < count; i++) {
            place = table[i].page == kGenevaPage ? NULL : PlaceOf(table[i].page, table[i].glyph);
            if (place != NULL && *place == 0) *place = i + 1;
        }
        isReady = true;
    }
    place = PlaceOf(page, glyph);
    return place == NULL || *place == 0 ? kUnknown : table[*place - 1].character >> 8;
}

static void LoadRoman(void) {
    const Entry *entry = (const Entry *)Load(&gTable, 'UTab');
    const Entry *end = entry == NULL ? NULL : entry + GetHandleSize(gTable) / sizeof(Entry);
    short i;
    if (gRoman[0] != 0) return;
    for (i = 0; i < 128; i++) gRoman[i] = kUnknown;
    for (; entry < end; entry++) if (entry->page == kGenevaPage) gRoman[entry->glyph - 0x80] = entry->character >> 8;
    // These come from our font, as Geneva has them only on some systems. They can still be typed.
    gRoman[0xDB - 0x80] = 0x20AC;    // The euro
    gRoman[0xF5 - 0x80] = 0x0131;    // The i without a dot
}

static Boolean IsEmojiFont(short font) { return font >= kEmojiFonts && font < kLetterFonts; }
static Boolean IsGlyphFont(short font) { return font >= kEmojiFonts && font <= kLastFont; }

static unsigned long CharacterOf(short font, unsigned char glyph) {
    if (IsGlyphFont(font)) return FindGlyph(IsEmojiFont(font) ? font - kEmojiFonts : font - kLetterFonts + kLetterPage, glyph);
    if (glyph < 0x80) return glyph;
    LoadRoman();
    return gRoman[glyph - 0x80];
}

// The next character, or `kUnknown`. Never reads past the end.
static unsigned long Next(const unsigned char **at, const unsigned char *end) {
    unsigned char first = *(*at)++;
    unsigned long character;
    short more;
    if (first < 0x80) return first;
    if (first >= 0xC2 && first < 0xE0) { character = first & 0x1F; more = 1; }
    else if (first >= 0xE0 && first < 0xF0) { character = first & 0x0F; more = 2; }
    else if (first >= 0xF0 && first < 0xF5) { character = first & 7; more = 3; }
    else return kUnknown;
    while (more-- > 0) {
        if (*at >= end || (**at & 0xC0) != 0x80) return kUnknown;
        character = character << 6 | (*(*at)++ & 0x3F);
    }
    return character;
}

// Writes as much as there is room for. Without `to`, it only counts.
typedef struct {
    unsigned char *to;
    long length, limit;
    Boolean isFull;
} Output;

static void Write(Output *output, const unsigned char *bytes, short count) {
    if (output->length + count > output->limit) output->isFull = true;
    if (output->isFull) return;      // Also nothing shorter that comes after it
    if (output->to != NULL) BlockMove((Ptr)bytes, (Ptr)output->to + output->length, count);
    output->length += count;
}

static short SizeInUTF8(unsigned long character) {
    return character < 0x80 ? 1 : character < 0x800 ? 2 : character < 0x10000 ? 3 : 4;
}

static void WriteCharacter(Output *output, unsigned long character) {
    unsigned char bytes[4];
    short count = SizeInUTF8(character), i;
    for (i = count - 1; i > 0; i--) {
        bytes[i] = 0x80 | (character & 0x3F);
        character >>= 6;
    }
    bytes[0] = count == 1 ? character : (0xF00 >> count & 0xF0) | character;
    Write(output, bytes, count);
}

// Characters that change others, such as the color of a hand, and have no look of their own here. A family of several
// emoji is shown as these, one after the other.
static Boolean IsInvisible(unsigned long character) {
    return (character >= 0x0300 && character < 0x0370) || (character >= 0x200B && character <= 0x200F)
        || (character >= 0xFE00 && character <= 0xFE0F) || character == 0x20E3 || character == 0xFEFF
        || (character >= 0x1F3FB && character <= 0x1F3FF) || (character >= 0xE0000 && character < 0xE0200);
}

// A flag is two of these, for the letters of its country.
static short FlagLetter(unsigned long character) {
    return character >= 0x1F1E6 && character <= 0x1F1FF ? 'a' + (short)(character - 0x1F1E6) : 0;
}

// MARK: - Names of emoji

// The name at a place among all emoji.
static Boolean GetName(short index, Str63 name) {
    const unsigned char *at = (const unsigned char *)Load(&gNames, 'EmoN');
    const unsigned char *end;
    short i;
    name[0] = 0;
    if (at == NULL) return false;
    for (end = at + GetHandleSize(gNames); at < end && index > 0; index--) at += 1 + at[0];
    if (at >= end) return false;
    for (i = 1; i <= at[0] && at[i] != ' ' && i < 62; i++) name[i] = at[i];
    name[0] = i - 1;
    return true;
}

// The emoji with a name, or `kUnknown`.
static unsigned long FindName(const unsigned char *name, short length) {
    const unsigned char *at = (const unsigned char *)Load(&gNames, 'EmoN');
    const unsigned char *end = at == NULL ? NULL : at + GetHandleSize(gNames);
    short index, from, i;
    for (index = 0; at < end; index++, at += 1 + at[0]) {
        for (from = 1; from + length <= at[0] + 1; from++) {
            if (from > 1 && at[from - 1] != ' ') continue;
            for (i = 0; i < length && at[from + i] == name[i]; i++) {}
            if (i == length && (from + i > at[0] || at[from + i] == ' ')) {
                return FindGlyph(index / kPage, kFirst + index % kPage);
            }
        }
    }
    return kUnknown;
}

static Boolean IsNameLetter(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '+' || c == '-';
}

// If `text` begins with a name such as `:tada:`, its emoji and its length.
static unsigned long ReadName(const unsigned char *text, long length, short *size) {
    short i;
    if (length < 3 || text[0] != ':') return kUnknown;
    for (i = 1; i < length && i < 63 && IsNameLetter(text[i]); i++) {}
    if (i == 1 || i >= length || text[i] != ':') return kUnknown;
    *size = i + 1;
    return FindName(text + 1, i - 1);
}

// A name that touches one of these stays, as in `10:100:20` and `00:0a:cd:12`. The same rule is in EmojiNames.swift.
// From 0xC0 on letters follow each other up to the punctuation at 0x2000, and then those of Japanese to Korean.
static Boolean IsLetterOrDigit(unsigned long character) {
    return (character >= '0' && character <= '9') || ((character | 0x20) >= 'a' && (character | 0x20) <= 'z')
        || (character >= 0xC0 && character < 0x2000 && character != 0xD7 && character != 0xF7)
        || (character >= 0x3040 && character < 0xD7A4);
}

// If `text` begins with the name of an emoji or a flag, writes it and returns the length of the name. Or else 0.
// The caller looks at the character before it.
static short WriteNamed(Output *output, const unsigned char *text, long length, Boolean isRoman) {
    short size;
    unsigned long emoji;
    const unsigned char *after;
    Boolean isFlag = length >= 9 && text[0] == ':' && text[1] == 'f' && text[2] == 'l' && text[3] == 'a' && text[4] == 'g' && text[5] == '_'
        && text[6] >= 'a' && text[6] <= 'z' && text[7] >= 'a' && text[7] <= 'z' && text[8] == ':';
    emoji = isFlag ? 0 : ReadName(text, length, &size);
    if (emoji == kUnknown) return 0;
    if (isFlag) size = 9;
    after = text + size;
    if (size < length && IsLetterOrDigit(isRoman ? CharacterOf(kGeneva, *after) : Next(&after, text + length))) return 0;
    if (isFlag) {
        WriteCharacter(output, 0x1F1E6 + text[6] - 'a');
        WriteCharacter(output, 0x1F1E6 + text[7] - 'a');
    } else {
        WriteCharacter(output, emoji);
    }
    return size;
}

long ReadNames(const unsigned char *text, short length, unsigned char *to, long limit) {
    Output output = {to, 0, limit, false};
    const unsigned char *at = text, *end = text + length;
    Boolean isTouched = false;
    while (at < end) {
        const unsigned char *start = at;
        short size = isTouched ? 0 : WriteNamed(&output, at, end - at, false);
        if (size == 0) {
            isTouched = IsLetterOrDigit(Next(&at, end));
            Write(&output, start, at - start);
        } else {
            at += size;
        }
    }
    return output.isFull ? -1 : output.length;
}

// MARK: - To glyphs

// Gets each stretch of a text: some characters of one font.
typedef void (*GlyphProc)(void *to, short font, const unsigned char *glyphs, short count);

static void ShowName(void *to, GlyphProc put, const unsigned char *name, short length) {
    put(to, kGeneva, "\p:" + 1, 1);
    put(to, kGeneva, name, length);
    put(to, kGeneva, "\p:" + 1, 1);
}

// At most `names` names are written out, and a question mark for the rest.
static void ToGlyphs(const unsigned char *text, short length, GlyphProc put, void *to, short *names) {
    const unsigned char *end = text + length;
    while (text < end) {
        const unsigned char *start = text;
        const Entry *entry;
        unsigned long character;
        unsigned char glyph, flag[7];
        short page;
        while (text < end && *text < 0x80) text++;
        if (text > start) put(to, kGeneva, start, text - start);
        if (text >= end) return;
        character = Next(&text, end);
        if (IsInvisible(character)) continue;
        if (FlagLetter(character) != 0 && text < end) {
            const unsigned char *after = text;
            short second = FlagLetter(Next(&after, end));
            if (second != 0 && --*names >= 0) {
                BlockMove("flag_", (Ptr)flag, 5);
                flag[5] = FlagLetter(character);
                flag[6] = second;
                ShowName(to, put, flag, 7);
                text = after;
                continue;
            }
        }
        if ((entry = Find(character)) == NULL || (entry->page != kGenevaPage && (entry->page & kNoPicture) && --*names < 0)) {
            put(to, kGeneva, "\p?" + 1, 1);
            continue;
        }
        glyph = entry->glyph;        // The table can move during `put`
        page = entry->page;
        if (page == kGenevaPage) {
            put(to, kGeneva, &glyph, 1);
        } else if (page & kNoPicture) {
            Str63 name;
            GetName((page & ~kNoPicture) * kPage + glyph - kFirst, name);
            ShowName(to, put, name + 1, name[0]);
        } else {
            put(to, page & kLetterPage ? kLetterFonts + (page & ~kLetterPage) : kEmojiFonts + page, &glyph, 1);
        }
    }
}

// MARK: - MacRoman

long TextToRoman(const unsigned char *text, long length, unsigned char *to, long limit, Boolean isSpoken) {
    const unsigned char *end = text + length;
    Output output = {to, 0, limit, false};
    while (text < end) {
        unsigned long character = Next(&text, end);
        const Entry *entry;
        unsigned char roman;
        short i;
        if (character < 0x80) {
            roman = character;
            Write(&output, &roman, 1);
            continue;
        }
        if (IsInvisible(character)) continue;
        entry = Find(character);
        if (entry != NULL && (entry->page < kLetterPage || (entry->page >= kNoPicture && entry->page != kGenevaPage))) {
            Str63 name;
            unsigned char edge = isSpoken ? ' ' : ':';
            GetName((entry->page & ~kNoPicture) * kPage + entry->glyph - kFirst, name);
            for (i = 1; isSpoken && i <= name[0]; i++) if (name[i] == '_') name[i] = ' ';
            Write(&output, &edge, 1);
            Write(&output, name + 1, name[0]);
            Write(&output, &edge, 1);
            continue;
        }
        roman = entry != NULL && (entry->character & 0xFF) != 0 ? entry->character & 0xFF : '?';
        if (FlagLetter(character) != 0) roman = FlagLetter(character);
        Write(&output, &roman, 1);
    }
    return output.length;
}

void NameToRoman(ConstStringPtr name, Str255 to) { to[0] = TextToRoman(name + 1, name[0], to + 1, 255, false); }

long RomanToText(const unsigned char *roman, long length, unsigned char *to, long limit) {
    Output output = {to, 0, limit, false};
    long i = 0;
    Boolean isTouched = false;
    while (i < length) {
        short size = isTouched ? 0 : WriteNamed(&output, roman + i, length - i, true);
        if (size == 0) {
            unsigned long character = CharacterOf(kGeneva, roman[i++]);
            isTouched = IsLetterOrDigit(character);
            WriteCharacter(&output, character);
        } else {
            i += size;
        }
    }
    return output.isFull ? -1 : output.length;
}

// MARK: - Fields of TextEdit

// Calls `put` for each stretch of a field in one font.
static void ReadField(TEHandle field, short start, short end, GlyphProc put, void *to) {
    TEStyleHandle styles = TEGetStyleHandle(field);
    short run, count = (*styles)->nRuns;
    for (run = 0; run < count; run++) {
        const StyleRun *runs = (*styles)->runs;
        short from = runs[run].startChar, until = runs[run + 1].startChar;  // The last is followed by one for the end
        short font = ((STElement *)*(*styles)->styleTab)[runs[run].styleIndex].stFont;
        if (from < start) from = start;
        if (until > end) until = end;
        if (from >= until) continue;
        HLock((*field)->hText);
        put(to, font, (unsigned char *)*(*field)->hText + from, until - from);
        HUnlock((*field)->hText);
    }
}

// The colors by their numbers. All are dark enough to become black on a screen without colors. The last is for links.
static const RGBColor kShades[8] = {
    {0, 0, 0}, {0xDDDD, 0, 0}, {0xCCCC, 0x5555, 0}, {0, 0x7777, 0}, {0, 0x3333, 0xDDDD}, {0x8888, 0, 0xAAAA},
    {0x7777, 0x7777, 0x7777}, {0, 0, 0xCCCC},
};

static Look LookOf(const STElement *style) {
    Look look = style->stFace & kFaces;
    short i;
    for (i = 1; i < 8; i++) {
        const RGBColor *shade = &kShades[i];
        if (style->stColor.red == shade->red && style->stColor.green == shade->green && style->stColor.blue == shade->blue) {
            return look | i * kColorStep;
        }
    }
    return look;
}

// A stretch of a field in one style, by its number. Returns false if there are not so many.
static Boolean GetRun(TEHandle field, short run, short *from, short *until, STElement *style) {
    TEStyleHandle styles = TEGetStyleHandle(field);
    if (run >= (*styles)->nRuns) return false;
    *from = (*styles)->runs[run].startChar;
    *until = (*styles)->runs[run + 1].startChar;
    *style = ((STElement *)*(*styles)->styleTab)[(*styles)->runs[run].styleIndex];
    return true;
}

Look FieldLook(TEHandle field, short start, short end) {
    Look look = 0;
    Boolean isPlace = start == end && start > 0, isFirst = true;
    short run, from, until;
    STElement style;
    if ((*field)->teLength == 0) return 0;
    if (start == 0 && end == 0) end = 1;
    for (run = 0; GetRun(field, run, &from, &until, &style) && from < end; run++) {
        Look other;
        if ((!isPlace && until <= start) || IsEmojiFont(style.stFont)) continue;
        other = LookOf(&style);
        if (isPlace || isFirst) look = other;
        else look = (look & other & kFaces) | ((look & kColors) == (other & kColors) ? look & kColors : 0);
        isFirst = false;
    }
    return look;
}

short EndOfStretch(TEHandle field, short start, Look *look) {
    Boolean isFirst = true;
    short run, from, until, end = (*field)->teLength;
    STElement style;
    *look = 0;
    for (run = 0; GetRun(field, run, &from, &until, &style) && from < end; run++) {
        Look other;
        if (until <= start || IsEmojiFont(style.stFont)) continue;
        other = LookOf(&style);
        if (isFirst && from <= start) *look = other;
        else if (other != *look) return from;
        isFirst = false;
    }
    return end;
}

static void SetLook(TextStyle *style, Look look) {
    style->tsFace = look & kFaces;
    style->filler = 0;
    style->tsColor = kShades[(look & kColors) / kColorStep];
}

void ChangeLook(TEHandle field, Look remove, Look add) {
    short start = (*field)->selStart, end = (*field)->selEnd, at = start;
    Boolean isActive = (*field)->active != 0;
    Rect view;
    TEDeactivate(field);
    while (at < end) {
        short run = 0, from, until;
        STElement style;
        // From the beginning each time, as the change divides and joins stretches.
        while (GetRun(field, run, &from, &until, &style) && until <= at) run++;
        if (until <= at) break;
        if (until > end) until = end;
        if (!IsEmojiFont(style.stFont)) {
            TextStyle change;
            SetLook(&change, (LookOf(&style) & ~remove) | add);
            TESetSelect(at, until, field);
            TESetStyle(doFace | doColor, &change, false, field);
        }
        at = until;
    }
    TESetSelect(start, end, field);
    TECalText(field);
    view = (*field)->viewRect;
    EraseRect(&view);
    TEUpdate(&view, field);
    if (isActive) TEActivate(field);
}

static void WriteGlyphs(void *to, short font, const unsigned char *glyphs, short count) {
    while (count-- > 0) WriteCharacter(to, CharacterOf(font, *glyphs++));
}

long FieldToText(TEHandle field, short start, short end, unsigned char *to, long limit) {
    Output output = {to, 0, limit, false};
    ReadField(field, start, end, WriteGlyphs, &output);
    return output.isFull ? -1 : output.length;
}

static void CountBytes(void *to, short font, const unsigned char *glyphs, short count) {
    short *bytes = to;
    while (count-- > 0) *bytes += SizeInUTF8(CharacterOf(font, *glyphs++));
}

short KeyBytes(unsigned char key) { return SizeInUTF8(CharacterOf(kGeneva, key)); }

static short UsedBytes(TEHandle field, short start, short end) {
    short bytes = 0;
    ReadField(field, start, end, CountBytes, &bytes);
    return bytes;
}

short SpareBytes(TEHandle field, short limit) {
    short selected = (*field)->selStart;
    return limit - UsedBytes(field, 0, selected) - UsedBytes(field, (*field)->selEnd, (*field)->teLength);
}

Boolean GetFieldTexts(TEHandle field, short start, short end, Handle *text, Handle *roman) {
    long length = FieldToText(field, start, end, NULL, 0x7FFFFFFF);
    *roman = NULL;
    *text = NewHandle(length);
    if (*text == NULL) return false;
    HLock(*text);
    FieldToText(field, start, end, (unsigned char *)**text, length);
    length = TextToRoman((unsigned char *)**text, length, NULL, 0x7FFFFFFF, false);
    *roman = NewHandle(length);
    if (*roman != NULL) {
        HLock(*roman);  // Reading the names of emoji from the resources moves memory
        TextToRoman((unsigned char *)**text, GetHandleSize(*text), (unsigned char *)**roman, length, false);
        HUnlock(*roman);
        HUnlock(*text);
        return true;
    }
    DisposeHandle(*text);
    *text = NULL;
    return false;
}

void BeginGlyphs(GlyphLine *line, TEHandle field) {
    line->field = field;
    line->length = line->runs = 0;
    line->names = 32767;
}

void EndGlyphs(GlyphLine *line) {
    StScrpHandle styles;
    FontInfo font;
    short i;
    if (line->length == 0) return;
    if ((*line->field)->teLength > kFieldLimit - line->length) {
        line->length = line->runs = 0;  // TextEdit does not check this itself
        return;
    }
    styles = (StScrpHandle)NewHandle(sizeof(short) + line->runs * sizeof(ScrpSTElement));
    if (styles == NULL) {
        line->length = line->runs = 0;  // Lost, but there is room for what follows
        return;
    }
    GetFontInfo(&font);
    (*styles)->scrpNStyles = line->runs;
    for (i = 0; i < line->runs; i++) {
        ScrpSTElement *style = &(*styles)->scrpStyleTab[i];
        style->scrpStartChar = line->run[i].start;
        style->scrpHeight = font.ascent + font.descent + font.leading;
        style->scrpAscent = font.ascent;
        style->scrpFont = line->run[i].font;
        style->scrpFace = line->run[i].look & kFaces;
        style->filler = 0;
        style->scrpSize = kGlyphSize;
        style->scrpColor = kShades[(line->run[i].look & kColors) / kColorStep];
    }
    TEStyleInsert((Ptr)line->glyph, line->length, styles, line->field);
    DisposeHandle((Handle)styles);
    line->length = line->runs = 0;
}

static void AddRun(void *to, short font, const unsigned char *glyphs, short count) {
    GlyphLine *line = to;
    Look look = IsEmojiFont(font) ? 0 : line->look;
    while (count > 0) {
        short last = line->runs - 1, fits;
        if (line->length == sizeof line->glyph) {
            EndGlyphs(line);
            last = -1;
        }
        if (last < 0 || line->run[last].font != font || line->run[last].look != look) {
            if (line->runs == kMaxRuns) EndGlyphs(line);
            last = line->runs++;
            line->run[last].start = line->length;
            line->run[last].font = font;
            line->run[last].look = look;
        }
        fits = sizeof line->glyph - line->length;
        if (fits > count) fits = count;
        BlockMove((Ptr)glyphs, (Ptr)line->glyph + line->length, fits);
        line->length += fits;
        glyphs += fits;
        count -= fits;
    }
}

void AddText(GlyphLine *line, const unsigned char *text, short length, Look look) {
    line->look = look;
    ToGlyphs(text, length, AddRun, line, &line->names);
}

void InsertText(TEHandle field, const unsigned char *text, short length, Look look) {
    GlyphLine line;
    TEDelete(field);
    BeginGlyphs(&line, field);
    AddText(&line, text, length, look);
    EndGlyphs(&line);
}

// TextEdit gives a typed letter the font of the one before it, which can be an emoji.
void TypeGlyph(TEHandle field, unsigned char key, Look look) {
    if (key >= ' ') {
        TextStyle style;
        TEDelete(field);
        style.tsFont = kGeneva;
        SetLook(&style, look);
        TESetStyle(doFont | doFace | doColor, &style, false, field);
    }
    TEKey(key, field);
    if (key == ':') {
        // The end of a name such as `:tada:`?
        unsigned char name[64];
        unsigned char emoji[4];
        short end = (*field)->selStart, start, size;
        Output output = {emoji, 0, sizeof emoji, false};
        unsigned long character;
        for (start = end - 2; start >= 0 && end - start < 64 && IsNameLetter(((unsigned char *)*(*field)->hText)[start]);) start--;
        if (start < 0 || end - start >= 64 || FieldToText(field, start, end, name, sizeof name) != end - start) return;
        character = ReadName(name, end - start, &size);
        if (character == kUnknown || size != end - start) return;
        if (start > 0) {
            // What comes after it is not known yet. After a colon, as in `fe80::a:`, it can still be a part of something.
            const unsigned char *at = name;
            long length = FieldToText(field, start - 1, start, name, sizeof name);
            unsigned long before = length > 0 ? Next(&at, name + length) : kUnknown;
            if (before == ':' || IsLetterOrDigit(before)) return;
        }
        WriteCharacter(&output, character);
        TESetSelect(start, end, field);
        InsertText(field, emoji, output.length, look);
    }
}

// MARK: - Drawing

Boolean DrawsInColor(void) { return gHasColor && (**(**GetMainDevice()).gdPMap).pixelSize >= 4; }

Boolean CopyDots(Handle dots, short rowBytes, short depth, const Rect *bounds, const Rect *from, const Rect *to,
                 Boolean mixes) {
    static PixMapHandle map;
    RGBColor old, black = {0, 0, 0};
    BitMap bits;
    long version;
    short mode = srcCopy;
    if (depth == 1) {
        HLock(dots);
        bits.baseAddr = *dots;
        bits.rowBytes = rowBytes;
        bits.bounds = *bounds;
        CopyBits(&bits, &qd.thePort->portBits, from, to, srcCopy, NULL);
        HUnlock(dots);
        return true;
    }
    if (map == NULL) {
        map = NewPixMap();
        if (map == NULL) return false;
        (**map).pixelType = 0;
        (**map).pixelSize = (**map).cmpSize = 8;
        (**map).cmpCount = 1;
        DisposeHandle((Handle)(**map).pmTable);
        (**map).pmTable = GetCTable(8);  // The system's colors, for which the pictures were made
    }
    if ((**map).pmTable == NULL) return false;
    // With 16 colors, the others are mixed from dots, where QuickDraw can do that (Imaging With QuickDraw, p. 4-38).
    if (mixes && (**(**GetMainDevice()).gdPMap).pixelSize < 8 && Ask('qd  ', &version) && (version & 0xFFFF) >= 0x0200) mode = kDitherCopy;
    HLock(dots);
    HLock((Handle)map);
    (**map).rowBytes = (short)0x8000 | rowBytes;
    (**map).bounds = *bounds;
    (**map).baseAddr = *dots;
    // `CopyBits` colors everything with the color of the port (Imaging With QuickDraw, p. 4-27).
    GetForeColor(&old);
    RGBForeColor(&black);
    CopyBits((BitMap *)*map, &qd.thePort->portBits, from, to, mode, NULL);
    RGBForeColor(&old);
    HUnlock((Handle)map);
    HUnlock(dots);
    return true;
}

// Copies an emoji's color picture. Returns false if there is none, as memory is short.
static Boolean CopyEmoji(short index, short left, short top) {
    Handle dots = GetResource('EmoC', 128 + index / kStrip);
    Rect strip, from, to;
    if (dots == NULL || *dots == NULL) return false;
    SetRect(&strip, 0, 0, kStrip * kEmojiDots, kEmojiDots);
    SetRect(&from, 0, 0, kEmojiDots, kEmojiDots);
    OffsetRect(&from, index % kStrip * kEmojiDots, 0);
    SetRect(&to, left, top, left + kEmojiDots, top + kEmojiDots);
    return CopyDots(dots, kStrip * kEmojiDots, 8, &strip, &from, &to, false);
}

// Some characters in the font of the port, from the pen on.
static void DrawGlyphs(const unsigned char *glyphs, long count) __asm__("DrawGlyphs") __attribute__((used));
static void DrawGlyphs(const unsigned char *glyphs, long count) {
    short font = qd.thePort->txFont;
    if (!IsEmojiFont(font) || !DrawsInColor()) {
        DrawText((Ptr)glyphs, 0, count);
        return;
    }
    while (count-- > 0) {
        Point pen;
        GetPen(&pen);
        if (CopyEmoji((font - kEmojiFonts) * kPage + *glyphs - kFirst, pen.h, pen.v - kEmojiAscent)) Move(kEmojiDots + 1, 0);
        else DrawText((Ptr)glyphs, 0, 1);
        glyphs++;
    }
}

// What TextEdit calls to draw: the text in A0, from the offset in D0 on, as many characters as D1 says. All registers
// must stay as they are (Inside Macintosh: Text, p. 2-114).
void DrawHook(void);
__asm__(
    ".text\n"
    "    .even\n"
    "    .globl DrawHook\n"
    "DrawHook:\n"
    "    movem.l %d0-%d7/%a0-%a6,-(%sp)\n"
    "    ext.l   %d1\n"
    "    move.l  %d1,-(%sp)\n"
    "    pea     (%a0,%d0.w)\n"
    "    jsr     DrawGlyphs\n"
    "    addq.l  #8,%sp\n"
    "    movem.l (%sp)+,%d0-%d7/%a0-%a6\n"
    "    rts\n"
);

void ShowColorEmoji(TEHandle field) {
    ProcPtr hook = (ProcPtr)DrawHook;
    long version;
    if (gHasColor && Ask('te  ', &version) && version >= kTextEditVersion) TECustomHook(kDrawHook, &hook, field);
}

typedef struct {
    short count, width;
    short font[96];
    unsigned char glyph[96];
} ShortText;

static void CollectGlyphs(void *to, short font, const unsigned char *glyphs, short count) {
    ShortText *text = to;
    TextFont(font);
    for (; count > 0 && text->count < 95; count--, glyphs++) {
        text->font[text->count] = font;
        text->glyph[text->count++] = *glyphs;
        text->width += CharWidth(*glyphs);
    }
}

short FittingWidth(const unsigned char *text, short length) {
    ShortText line;
    short names = 32767;
    line.count = line.width = 0;
    ToGlyphs(text, length, CollectGlyphs, &line, &names);
    TextFont(kGeneva);
    return line.width;
}

void DrawFitting(const unsigned char *text, short length, short right) {
    ShortText line;
    Point pen;
    short i, start, names = 32767;
    line.count = line.width = 0;
    ToGlyphs(text, length, CollectGlyphs, &line, &names);
    GetPen(&pen);
    if (line.width > right - pen.h) {
        short more;
        TextFont(kGeneva);
        more = CharWidth(0xC9);      // An ellipsis
        while (line.count > 0 && line.width + more > right - pen.h) {
            TextFont(line.font[--line.count]);
            line.width -= CharWidth(line.glyph[line.count]);
        }
        line.font[line.count] = kGeneva;
        line.glyph[line.count++] = 0xC9;
    }
    for (start = 0; start < line.count; start = i) {
        for (i = start + 1; i < line.count && line.font[i] == line.font[start]; i++) {}
        TextFont(line.font[start]);
        DrawGlyphs(line.glyph + start, i - start);
    }
    TextFont(kGeneva);
}

// MARK: - For the palette

short FirstEmoji(short group) {
    const short *starts = (const short *)Load(&gGroups, 'EmoG');
    return starts == NULL ? 0 : starts[group];
}

void DrawEmoji(short index, short left, short top) {
    unsigned char glyph = kFirst + index % kPage;
    TextFont(kEmojiFonts + index / kPage);
    MoveTo(left, top + kEmojiAscent);
    DrawGlyphs(&glyph, 1);
    TextFont(kGeneva);
}

short GetEmoji(short index, unsigned char *text) {
    Output output = {text, 0, 4, false};
    WriteCharacter(&output, FindGlyph(index / kPage, kFirst + index % kPage));
    return output.length;
}

void GetEmojiName(short index, Str63 name) {
    Str63 plain;
    GetName(index, plain);
    CopyString(name, "\p:", 63);
    AppendString(name, plain, 62);
    AppendString(name, "\p:", 63);
}
