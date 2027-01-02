// Pictures.c
// Pictures in conversations. In the transcript, a picture is a few empty lines, over which it is drawn. Its dots come
// from the room only while it is on the screen, and go away when memory is short. The Mac never opens a file that
// somebody else made: the room has drawn the picture already, in the size and the colors for this Mac.
//
// References:
// - docs/CLASSIC_CHAT_PROTOCOL.md, operations 8 and 9
// - Inside Macintosh: Text, Chapter 2 "TextEdit"
// - Inside Macintosh: Imaging With QuickDraw, Chapters 6 "Offscreen Graphics Worlds" and 7 "Pictures"
// - Inside Macintosh, Volume I, Chapter 20 "The Standard File Package"

#include "Chat.h"

enum {
    kSpareMemory = 40 * 1024L,   // What must be left for everything else
    kMaxSentWidth = 320, kMaxSentHeight = 240,
    kTemporaryHandles = 0x60,    // Real and returned at the end: bits 5 and 6 of the answer about the system
    kFileHeader = 512,           // Of a picture file, before the picture (Imaging With QuickDraw, p. 7-22)
    kOffscreenVersion = 0x0200,  // 32-Bit QuickDraw brought offscreen graphics worlds (same, p. 6-3)
    kTopGap = 2,
};

typedef struct RoomPicture {
    struct RoomPicture *next;
    Connection *connection;
    TEHandle field;
    unsigned long number;        // Of its event. 0 if the room does not know it any more
    short start;                 // The first of its lines: the place of the character in the field
    short width, height;
    short depth;                 // Of `dots`: 1 or 8 bits
    Handle dots;                 // Or NULL
    long got;                    // How much of it has come
    Boolean isGone;              // The room has it no more
} RoomPicture;

static RoomPicture *gFirst;

static short RowBytes(short width, short depth) { return (width * depth + 15) / 16 * 2; }
static long SizeOf(const RoomPicture *picture) { return (long)RowBytes(picture->width, picture->depth) * picture->height; }

static short HeightOfLine(TEHandle field) {
    FontInfo font;
    GrafPtr port;
    GetPort(&port);
    SetPort((*field)->inPort);
    GetFontInfo(&font);
    SetPort(port);
    return font.ascent + font.descent + font.leading;
}

short PictureLines(TEHandle field, short height) {
    short line = HeightOfLine(field);
    return (height + 2 * kTopGap + line - 1) / line;
}

// MARK: - The pictures of a transcript

static void Remove(RoomPicture **link) {
    RoomPicture *picture = *link;
    *link = picture->next;
    if (picture->dots != NULL) DisposeHandle(picture->dots);
    DisposePtr((Ptr)picture);
}

void AddPicture(Connection *connection, TEHandle field, unsigned long number, short start, short width, short height) {
    RoomPicture *picture = (RoomPicture *)NewPtr(sizeof *picture);
    if (picture == NULL) return;  // Its lines stay empty
    Clear(picture, sizeof *picture);
    picture->connection = connection;
    picture->field = field;
    picture->number = number;
    picture->start = start;
    picture->width = width;
    picture->height = height;
    picture->next = gFirst;
    gFirst = picture;
}

void MovePictures(TEHandle field, short cut) {
    RoomPicture **link = &gFirst;
    while (*link != NULL) {
        RoomPicture *picture = *link;
        if (picture->field == field && picture->start < cut) {
            Remove(link);
            continue;
        }
        if (picture->field == field) picture->start -= cut;
        link = &picture->next;
    }
}

void RemovePictures(TEHandle field) { MovePictures(field, 32767); }

void ForgetPictures(Connection *connection) {
    RoomPicture *picture;
    for (picture = gFirst; picture != NULL; picture = picture->next) {
        if (picture->connection == connection) picture->number = 0;
    }
}

// MARK: - Drawing

// Where it is in its window. Returns false if nothing of it can be seen.
static Boolean Place(const RoomPicture *picture, Rect *place) {
    TEPtr field = *picture->field;
    short low = 0, high = field->nLines, room = field->viewRect.right - field->viewRect.left, top;
    Rect view = field->viewRect, seen;
    long width = picture->width, height = picture->height;
    // The last line that starts at or before it.
    while (high - low > 1) {
        short middle = (low + high) / 2;
        if (field->lineStarts[middle] <= picture->start) low = middle;
        else high = middle;
    }
    if (width > room) {
        height = height * room / width;
        width = room;
    }
    // TextEdit draws no more than 32,767 dots from top to bottom, so this fits.
    top = field->destRect.top + kTopGap;
    top += low * HeightOfLine(picture->field);
    SetRect(place, view.left, top, view.left + width, top + height);
    return SectRect(place, &view, &seen);
}

static void Draw(const RoomPicture *picture) {
    Rect place, bounds, view = (*picture->field)->viewRect;
    RgnHandle old;
    if (!Place(picture, &place) || (old = NewRgn()) == NULL) return;
    GetClip(old);
    ClipRect(&view);
    SetRect(&bounds, 0, 0, picture->width, picture->height);
    if (picture->dots == NULL || picture->got < SizeOf(picture)
        || !CopyDots(picture->dots, RowBytes(picture->width, picture->depth), picture->depth, &bounds, &bounds, &place,
                     true)) {
        EraseRect(&place);
        FrameRect(&place);
        if (place.right - place.left > 50 && place.bottom - place.top > 14) {
            MoveTo((place.left + place.right - StringWidth("\pPicture")) / 2, (place.top + place.bottom) / 2 + 3);
            DrawString("\pPicture");
        }
    }
    SetClip(old);
    DisposeRgn(old);
}

void DrawPictures(TEHandle field) {
    const RoomPicture *picture;
    GrafPtr port;
    GetPort(&port);
    SetPort((*field)->inPort);
    for (picture = gFirst; picture != NULL; picture = picture->next) if (picture->field == field) Draw(picture);
    SetPort(port);
}

// MARK: - From the room

static void DropDots(RoomPicture *picture) {
    if (picture->dots != NULL) DisposeHandle(picture->dots);
    picture->dots = NULL;
    picture->got = 0;
}

// Makes room by forgetting pictures that nobody sees.
static Boolean HasMemory(long size) {
    RoomPicture *picture;
    Rect place;
    for (picture = gFirst; picture != NULL && FreeMem() < size + kSpareMemory; picture = picture->next) {
        if (picture->dots != NULL && !Place(picture, &place)) DropDots(picture);
    }
    return FreeMem() >= size + kSpareMemory;
}

// A handle for a picture that this Mac sends. It comes from the memory that no program uses, because a picture of the
// whole screen takes more than is left in ours. From System 7 on such a handle is like any other, and goes back by
// itself when the program ends (Inside Macintosh: Memory, p. 2-11). Otherwise it is from our own memory.
static Handle NewLargeHandle(long size) {
    long attributes;
    OSErr error;
    Handle handle = NULL;
    if (Ask('os  ', &attributes) && (attributes & kTemporaryHandles) == kTemporaryHandles) handle = TempNewHandle(size, &error);
    if (handle == NULL && HasMemory(size)) handle = NewHandle(size);
    return handle;
}

Boolean WantedPicture(Connection *connection, unsigned long *number, short *depth, long *offset) {
    RoomPicture *picture;
    Rect place;
    short now = DrawsInColor() ? 8 : 1;
    for (picture = gFirst; picture != NULL; picture = picture->next) {
        if (picture->connection != connection || picture->number == 0 || picture->isGone) continue;
        if (picture->dots != NULL && picture->depth == now && picture->got >= SizeOf(picture)) continue;
        if (!Place(picture, &place)) continue;
        if (picture->depth != now) {
            DropDots(picture);
            picture->depth = now;
        }
        if (picture->dots == NULL && (!HasMemory(SizeOf(picture)) || (picture->dots = NewHandle(SizeOf(picture))) == NULL)) continue;
        *number = picture->number;
        *depth = now;
        *offset = picture->got;
        return true;
    }
    return false;
}

void TakePicture(Connection *connection, unsigned long number, short depth, long offset, long total,
                 const unsigned char *dots, long length) {
    RoomPicture *picture;
    for (picture = gFirst; picture != NULL; picture = picture->next) {
        if (picture->connection != connection || picture->number != number) continue;
        // It can have been forgotten meanwhile.
        if (picture->dots == NULL || picture->depth != depth || picture->got != offset) continue;
        if (length <= 0 || total != SizeOf(picture) || length > total - offset) {
            DropDots(picture);
            picture->isGone = true;
            return;
        }
        BlockMove((Ptr)dots, *picture->dots + offset, length);
        picture->got += length;
        if (picture->got == total) {
            GrafPtr port;
            GetPort(&port);
            SetPort((*picture->field)->inPort);
            Draw(picture);
            SetPort(port);
        }
        return;
    }
}

void LosePicture(Connection *connection, unsigned long number) {
    RoomPicture *picture;
    for (picture = gFirst; picture != NULL; picture = picture->next) {
        if (picture->connection != connection || picture->number != number) continue;
        DropDots(picture);
        picture->isGone = true;
    }
}

// MARK: - Pictures of this Mac

// Draws with an 8-bit offscreen world. Returns NULL if there is no memory for it.
static Handle DrawInColor(PicHandle picture, const Rect *bounds) {
    short width = bounds->right, height = bounds->bottom, row = RowBytes(width, 8), y;
    GWorldPtr world = NULL;
    PixMapHandle map;
    CGrafPtr port;
    GDHandle device;
    Handle dots = NewLargeHandle((long)row * height);
    QDErr error;
    if (dots == NULL) return NULL;
    // Without a color table, it has the system's colors (Imaging With QuickDraw, p. 6-17).
    error = NewGWorld(&world, 8, bounds, NULL, NULL, useTempMem);
    if ((error != noErr || world == NULL) && HasMemory((long)(row + 4) * height)) error = NewGWorld(&world, 8, bounds, NULL, NULL, 0);
    if (error != noErr || world == NULL) {
        DisposeHandle(dots);
        return NULL;
    }
    GetGWorld(&port, &device);
    SetGWorld((CGrafPtr)world, NULL);
    // GetGWorldPixMap gives this too, but only since System 7 (Imaging With QuickDraw, p. 6-32).
    map = ((CGrafPtr)world)->portPixMap;
    if (LockPixels(map)) {
        Ptr from;
        EraseRect(bounds);
        DrawPicture(picture, bounds);
        from = GetPixBaseAddr(map);
        // Its rows can be longer than ours.
        for (y = 0; y < height; y++) BlockMove(from + (long)y * ((**map).rowBytes & 0x3FFF), *dots + (long)y * row, row);
        UnlockPixels(map);
    } else {
        DisposeHandle(dots);
        dots = NULL;
    }
    SetGWorld(port, device);
    DisposeGWorld(world);
    return dots;
}

static Handle DrawInBlack(PicHandle picture, const Rect *bounds) {
    GrafPort port;
    GrafPtr old;
    BitMap bits;
    Handle dots = NewLargeHandle((long)RowBytes(bounds->right, 1) * bounds->bottom);
    if (dots == NULL) return NULL;
    HLock(dots);
    bits.baseAddr = *dots;
    bits.rowBytes = RowBytes(bounds->right, 1);
    bits.bounds = *bounds;
    GetPort(&old);
    OpenPort(&port);
    SetPortBits(&bits);
    port.portRect = *bounds;
    RectRgn(port.visRgn, bounds);
    ClipRect(&port.portRect);
    EraseRect(bounds);
    DrawPicture(picture, bounds);
    SetPort(old);
    ClosePort(&port);
    HUnlock(dots);
    return dots;
}

// Sends a picture, which still belongs to the caller.
static void SendDrawn(Connection *connection, long to, unsigned long about, PicHandle picture) {
    Rect frame = (**picture).picFrame, bounds;
    long width = (long)frame.right - frame.left, height = (long)frame.bottom - frame.top, version;
    Boolean hasOffscreen = gHasColor && Ask('qd  ', &version) && (version & 0xFFFF) >= kOffscreenVersion;
    Handle dots = NULL;
    short depth = 8;
    if (width <= 0 || height <= 0) {
        Tell("\pThis picture can't be sent.", "\p");
        return;
    }
    if (width > kMaxSentWidth) {
        height = height * kMaxSentWidth / width;
        width = kMaxSentWidth;
    }
    if (height > kMaxSentHeight) {
        width = width * kMaxSentHeight / height;
        height = kMaxSentHeight;
    }
    SetRect(&bounds, 0, 0, width < 1 ? 1 : width, height < 1 ? 1 : height);
    if (hasOffscreen) dots = DrawInColor(picture, &bounds);
    if (dots == NULL) {
        depth = 1;
        dots = DrawInBlack(picture, &bounds);
    }
    if (dots == NULL) {
        Tell("\pThere is not enough memory for this picture.", "\p");
    } else if (!SendDots(connection, to, about, dots, bounds.right, bounds.bottom, depth)) {
        DisposeHandle(dots);
        Tell("\pThe picture was not sent, because another one is still on its way.", "\p Try again in a moment.");
    }
}

Boolean SendScrapPicture(Connection *connection, long to, unsigned long about) {
    long offset, size = GetScrap(NULL, 'PICT', &offset);
    Handle picture;
    if (size < (long)sizeof(Picture)) return false;
    if ((picture = NewLargeHandle(size)) == NULL) {
        Tell("\pThere is not enough memory for this picture.", "\p");
        return true;
    }
    if (GetScrap(picture, 'PICT', &offset) >= (long)sizeof(Picture)) SendDrawn(connection, to, about, (PicHandle)picture);
    DisposeHandle(picture);
    return true;
}

Boolean SendPictureFile(Connection *connection, long to, unsigned long about) {
    OSType types[] = {'PICT'};
    SFReply reply;
    Point corner;
    long size;
    short file;
    Handle picture = NULL;
    OSErr error;
    SetPt(&corner, (qd.screenBits.bounds.right - 348) / 2, 60);  // The dialog is 348 dots wide
    InitCursor();
    SFGetFile(corner, "\p", NULL, 1, types, NULL, &reply);
    if (!reply.good) return false;
    if (FSOpen(reply.fName, reply.vRefNum, &file) != noErr) {
        Tell("\pThis file can't be opened.", "\p");
        return false;
    }
    error = GetEOF(file, &size);
    size -= kFileHeader;
    if (error == noErr && size < (long)sizeof(Picture)) error = eofErr;
    if (error == noErr && (picture = NewLargeHandle(size)) == NULL) error = memFullErr;
    if (error == noErr) error = SetFPos(file, fsFromStart, kFileHeader);
    if (error == noErr) {
        HLock(picture);
        error = FSRead(file, &size, *picture);
        HUnlock(picture);
    }
    FSClose(file);
    if (error == noErr) SendDrawn(connection, to, about, (PicHandle)picture);
    else if (error == memFullErr) Tell("\pThere is not enough memory for this picture.", "\p");
    else Tell("\pThere is no picture in this file.", "\p");
    if (picture != NULL) DisposeHandle(picture);
    return error == noErr;
}
