// Files.c
// Files that one person sends to another. An offer is a message with two words to click, and nothing moves before the
// other person has chosen where to save it. Connection.c does the talking: it asks here for the next step.
//
// A file goes as one stream: MacBinary II, which has both forks, type, creator and dates, and then a checksum
// (docs/CLASSIC_CHAT_PROTOCOL.md, section 7).
//
// References:
// - Inside Macintosh: Files, Chapters 2 "File Manager" and 3 "Standard File Package"
// - MacBinary II Standard, 1987

#include "Chat.h"

enum {
    kHeader = 128, kBlock = 128,     // Of MacBinary. Each fork fills whole blocks
    kChecksum = 4,
    kMaxOffers = 12,                 // From others, which wait for an answer or are on their way
    kFileFlags = 0xAC00,             // Of the Finder's: alias, bundle, stationery, custom icon. Never invisible or locked
    kPauseTicks = kTicksPerSecond / 4,
    kPutWidth = 304, kGetWidth = 348,  // Of the dialogs
};

typedef struct Offer {
    struct Offer *next;
    Connection *connection;
    long person;
    unsigned long number;        // Our own count, for those from here
    unsigned long event;         // 0 as long as the room has not got it
    Boolean isMine, isAccepted;
    Boolean isTold;              // The room knows that it ended, and its event is still to come
    FileStep step;               // Still to be told, or 0
    Str31 name;
    Str31 part;                  // Of the file with what has come so far, until it is complete
    Boolean replaces;            // The user said so
    OSType type, creator;
    short volume;
    long folder;
    short data, resources;       // Open forks, or 0
    long size, done;             // Of the stream
    short percent;               // Shown last
    long nextTry;
    unsigned char header[kHeader];
    unsigned long sum;           // Of the first `summed` bytes
    long summed;
} Offer;

static Offer *gFirst;
static unsigned long gOffers;

// MARK: - The stream

static long GetLong(const unsigned char *at) { return (long)at[0] << 24 | (long)at[1] << 16 | (long)at[2] << 8 | at[3]; }

static void PutLong(unsigned char *at, unsigned long value) {
    at[0] = value >> 24;
    at[1] = value >> 16;
    at[2] = value >> 8;
    at[3] = value;
}

// CRC-32 as in Ethernet and ZIP, four bits at a time.
static unsigned long AddToSum(unsigned long sum, const unsigned char *bytes, long length) {
    static const unsigned long table[16] = {
        0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC, 0x76DC4190, 0x6B6B51F4, 0x4DB26158, 0x5005713C,
        0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C, 0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C,
    };
    sum = ~sum & 0xFFFFFFFF;
    while (length-- > 0) {
        sum ^= *bytes++;
        sum = sum >> 4 ^ table[sum & 15];
        sum = sum >> 4 ^ table[sum & 15];
    }
    return ~sum & 0xFFFFFFFF;
}

// Of the header, by the same rule as XMODEM.
static unsigned short HeaderSum(const unsigned char *header) {
    unsigned short sum = 0, i, bit;
    for (i = 0; i < 124; i++) {
        sum ^= header[i] << 8;
        for (bit = 0; bit < 8; bit++) sum = sum & 0x8000 ? sum << 1 ^ 0x1021 : sum << 1;
    }
    return sum;
}

static long Blocks(long size) { return (size + kBlock - 1) / kBlock * kBlock; }
static long DataSize(const Offer *offer) { return GetLong(offer->header + 83); }
static long ResourceSize(const Offer *offer) { return GetLong(offer->header + 87); }

typedef enum { kInHeader, kInData, kInResources, kInPadding, kInChecksum } Part;

// What is at a place in the stream, and how many bytes of it follow.
static Part PartAt(const Offer *offer, long place, long *left) {
    long data = DataSize(offer), resources = ResourceSize(offer);
    if (place < kHeader) {
        *left = kHeader - place;
        return kInHeader;
    }
    place -= kHeader;
    if (place < data) {
        *left = data - place;
        return kInData;
    }
    if (place < Blocks(data)) {
        *left = Blocks(data) - place;
        return kInPadding;
    }
    place -= Blocks(data);
    if (place < resources) {
        *left = resources - place;
        return kInResources;
    }
    if (place < Blocks(resources)) {
        *left = Blocks(resources) - place;
        return kInPadding;
    }
    *left = kChecksum - (place - Blocks(resources));
    return kInChecksum;
}

// Whether the forks that the header names are as long as the offer said. They come from another program.
static Boolean HeaderFits(const Offer *offer) {
    long data = DataSize(offer), resources = ResourceSize(offer), room = offer->size - kHeader - kChecksum;
    return offer->header[0] == 0 && offer->header[74] == 0 && data >= 0 && resources >= 0 && data <= room && resources <= room
        && Blocks(data) <= room && Blocks(resources) == room - Blocks(data);
}

// Reads the next bytes to send.
static OSErr ReadPiece(Offer *offer, long place, unsigned char *to, long length) {
    OSErr error = noErr;
    while (length > 0 && error == noErr) {
        long left, size;
        Part part = PartAt(offer, place, &left);
        size = left < length ? left : length;
        switch (part) {
        case kInHeader: BlockMove((Ptr)offer->header + place, (Ptr)to, size); break;
        case kInPadding: Clear(to, size); break;
        case kInData: case kInResources: {
            short fork = part == kInData ? offer->data : offer->resources;
            long got = size;
            error = SetFPos(fork, fsFromStart, (part == kInData ? DataSize(offer) : ResourceSize(offer)) - left);
            if (error == noErr) error = FSRead(fork, &got, (Ptr)to);
            break;
        }
        case kInChecksum: {
            unsigned char sum[kChecksum];
            PutLong(sum, offer->sum);
            BlockMove((Ptr)sum + kChecksum - left, (Ptr)to, size);
            break;
        }
        }
        if (part != kInChecksum && place + size > offer->summed) {
            // Not what is read a second time.
            long old = offer->summed - place;
            offer->sum = AddToSum(offer->sum, to + old, size - old);
            offer->summed = place + size;
        }
        to += size;
        place += size;
        length -= size;
    }
    return error;
}

// Writes the next bytes that came. `isBad` is set if they can't be right.
static OSErr WritePiece(Offer *offer, const unsigned char *from, long length, Boolean *isBad) {
    OSErr error = noErr;
    while (length > 0 && error == noErr) {
        long left, size;
        Part part = PartAt(offer, offer->done, &left);
        size = left < length ? left : length;
        switch (part) {
        case kInHeader: BlockMove((Ptr)from, (Ptr)offer->header + offer->done, size); break;
        case kInPadding: break;
        case kInData: case kInResources: {
            long put = size;
            error = FSWrite(part == kInData ? offer->data : offer->resources, &put, (Ptr)from);
            break;
        }
        case kInChecksum: {
            unsigned char sum[kChecksum];
            long i;
            PutLong(sum, offer->sum);
            for (i = 0; i < size; i++) if (sum[kChecksum - left + i] != from[i]) *isBad = true;
            break;
        }
        }
        if (part != kInChecksum) offer->sum = AddToSum(offer->sum, from, size);
        offer->done += size;
        from += size;
        length -= size;
        if (offer->done == kHeader && !HeaderFits(offer)) *isBad = true;
        if (*isBad) break;
    }
    return error;
}

// MARK: - The list

static Offer *FindOffer(const Connection *connection, unsigned long event) {
    Offer *offer = gFirst;
    while (offer != NULL && (offer->connection != connection || offer->event != event)) offer = offer->next;
    return event == 0 ? NULL : offer;
}

static void CloseForks(Offer *offer) {
    if (offer->data != 0) FSClose(offer->data);
    if (offer->resources != 0) FSClose(offer->resources);
    offer->data = offer->resources = 0;
}

static void Dispose(Offer *offer) {
    Offer **link = &gFirst;
    Connection *connection = offer->connection;
    long person = offer->person;
    while (*link != offer) link = &(*link)->next;
    *link = offer->next;
    CloseForks(offer);
    DisposePtr((Ptr)offer);
    ShowProgress(connection, person);
}

// The file on the disk that the forks belong to.
static StringPtr FileName(Offer *offer) { return offer->isMine ? offer->name : offer->part; }

// Throws away what has come of a file, which is no use to anybody.
static void DropPart(Offer *offer) {
    if (offer->isMine || offer->part[0] == 0) return;
    CloseForks(offer);
    HDelete(offer->volume, offer->folder, offer->part);
    offer->part[0] = 0;
}

static void AppendName(StringPtr text, const Offer *offer) {
    unsigned char name[3 * 31];
    long length = RomanToText(offer->name + 1, offer->name[0], name + 1, sizeof name - 1);
    name[0] = length < 0 ? 0 : length;
    AppendString(text, "\p\342\200\234", 255);
    AppendString(text, name, 255);
    AppendString(text, "\p\342\200\235", 255);
}

static void ShowFileNote(const Offer *offer, ConstStringPtr text) {
    Str255 note;
    note[0] = 0;
    AppendName(note, offer);
    AppendString(note, text, 255);
    ShowNote(offer->connection, offer->person, note);
}

// Ends it from here, and tells the room so.
static void Stop(Offer *offer, ConstStringPtr why) {
    if (why != NULL) ShowFileNote(offer, why);
    DropPart(offer);
    CloseForks(offer);
    offer->step = kFileEnded;
    offer->nextTry = 0;
}

void ForgetFiles(Connection *connection, Boolean tells) {
    Offer *offer, *next;
    for (offer = gFirst; offer != NULL; offer = next) {
        next = offer->next;
        if (offer->connection != connection) continue;
        if (tells && offer->step != kFileEnded) ShowFileNote(offer, "\p can't be sent any more, because the room started again.");
        DropPart(offer);
        Dispose(offer);
    }
}

// MARK: - Sending

static Offer *NewOffer(Connection *connection, long person) {
    Offer *offer = (Offer *)NewPtr(sizeof *offer);
    if (offer == NULL) return NULL;
    Clear(offer, sizeof *offer);
    offer->connection = connection;
    offer->person = person;
    offer->next = gFirst;
    gFirst = offer;
    return offer;
}

static OSErr MakeHeader(Offer *offer) {
    HParamBlockRec block;
    unsigned char *header = offer->header;
    unsigned short flags;
    OSErr error;
    Clear(&block, sizeof block);
    block.fileParam.ioNamePtr = offer->name;
    block.fileParam.ioVRefNum = offer->volume;
    block.fileParam.ioDirID = offer->folder;
    error = PBHGetFInfoSync(&block);
    if (error != noErr) return error;
    flags = block.fileParam.ioFlFndrInfo.fdFlags;
    offer->type = block.fileParam.ioFlFndrInfo.fdType;
    offer->creator = block.fileParam.ioFlFndrInfo.fdCreator;
    CopyString(header + 1, offer->name, 31);
    PutLong(header + 65, offer->type);
    PutLong(header + 69, offer->creator);
    header[73] = flags >> 8;
    PutLong(header + 83, block.fileParam.ioFlLgLen);
    PutLong(header + 87, block.fileParam.ioFlRLgLen);
    PutLong(header + 91, block.fileParam.ioFlCrDat);
    PutLong(header + 95, block.fileParam.ioFlMdDat);
    header[101] = flags;
    header[122] = header[123] = 129;
    header[124] = HeaderSum(header) >> 8;
    header[125] = HeaderSum(header);
    // Far from the end of what a `long` holds.
    if (DataSize(offer) > 0x3FFFFF00 || ResourceSize(offer) > 0x3FFFFF00) return fsDSIntErr;
    offer->size = kHeader + Blocks(DataSize(offer)) + Blocks(ResourceSize(offer)) + kChecksum;
    return noErr;
}

Boolean OfferFile(Connection *connection, long to, short volume, long folder, ConstStringPtr name) {
    Offer *offer = NewOffer(connection, to);
    unsigned char text[3 * 31];
    long length;
    if (offer == NULL) {
        Tell("\pThere is not enough memory to send a file.", "\p");
        return false;
    }
    CopyString(offer->name, name, 31);
    offer->volume = volume;
    offer->folder = folder;
    offer->isMine = true;
    offer->number = ++gOffers;
    if (MakeHeader(offer) != noErr) {
        Dispose(offer);
        Tell("\pThis file can't be sent.", "\p");
        return false;
    }
    length = RomanToText(offer->name + 1, offer->name[0], text, sizeof text);
    if (!PostFile(connection, to, offer->number, text, length, offer->size, offer->type, offer->creator)) {
        Dispose(offer);
        SysBeep(5);
        return false;
    }
    return true;
}

Boolean ChooseFile(Connection *connection, long to) {
    SFReply reply;
    Point corner;
    SetPt(&corner, (qd.screenBits.bounds.right - kGetWidth) / 2, 60);
    InitCursor();
    SFGetFile(corner, "\p", NULL, -1, NULL, NULL, &reply);  // -1: all types
    // `vRefNum` is a working directory, which stands for volume and folder.
    return reply.good && OfferFile(connection, to, reply.vRefNum, 0, reply.fName);
}

void FileWasPosted(Connection *connection, unsigned long number, unsigned long event) {
    Offer *offer = gFirst;
    while (offer != NULL && (offer->connection != connection || !offer->isMine || offer->number != number)) offer = offer->next;
    if (offer == NULL) return;
    if (event == 0) Dispose(offer);
    else offer->event = event;
}

static Boolean OpenForks(Offer *offer, SignedByte permission) {
    if (HOpen(offer->volume, offer->folder, FileName(offer), permission, &offer->data) != noErr) offer->data = 0;
    if (HOpenRF(offer->volume, offer->folder, FileName(offer), permission, &offer->resources) != noErr) offer->resources = 0;
    if (offer->data != 0 && offer->resources != 0) return true;
    CloseForks(offer);
    return false;
}

// The other person wants it.
static void StartSending(Offer *offer) {
    unsigned char old[kHeader];
    BlockMove((Ptr)offer->header, (Ptr)old, kHeader);
    offer->isAccepted = true;
    if (MakeHeader(offer) != noErr || !OpenForks(offer, fsRdPerm)) {
        Stop(offer, "\p can't be opened any more, so it was not sent.");
    } else if (GetLong(old + 83) != DataSize(offer) || GetLong(old + 87) != ResourceSize(offer)) {
        Stop(offer, "\p has changed since you offered it. Send it again.");
    }
}

// MARK: - Receiving

static Boolean HasRoom(short volume, long size) {
    HParamBlockRec block;
    Clear(&block, sizeof block);
    block.volumeParam.ioVRefNum = volume;
    if (PBHGetVInfoSync(&block) != noErr || block.volumeParam.ioVAlBlkSiz <= 0) return true;  // The disk will tell
    // Two forks, and each can waste a part of a block.
    return size / block.volumeParam.ioVAlBlkSiz + 2 <= (long)block.volumeParam.ioVFrBlk;
}

// The offer of an event, or the oldest one from a person that waits for an answer.
static Offer *WaitingOffer(const Connection *connection, long person, unsigned long event) {
    Offer *offer, *found = NULL;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        if (offer->connection != connection || offer->isMine || offer->isAccepted || offer->step != 0) continue;
        if (event != 0 ? offer->event == event : offer->person == person) found = offer;  // New ones are in front
    }
    return found;
}

Boolean HasWaitingFile(const Connection *connection, long person) { return WaitingOffer(connection, person, 0) != NULL; }

// Makes an empty file beside the one that it will become. What the user wants to replace stays until all has come.
static Boolean MakePart(Offer *offer) {
    short i;
    for (i = 1; i <= 20; i++) {
        Str31 number;
        OSErr error;
        CopyString(offer->part, offer->name, 22);
        NumToString(i, number);
        AppendString(offer->part, "\p.part", 31);
        AppendString(offer->part, number, 31);
        error = HCreate(offer->volume, offer->folder, offer->part, 'ATch', 'part');
        if (error == noErr) return true;
        if (error != dupFNErr) break;
    }
    offer->part[0] = 0;
    return false;
}

// Whether another file gets this name once it is complete. Nobody has agreed to replace that one.
static Boolean IsTaken(short volume, ConstStringPtr name) {
    const Offer *offer;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        if (offer->part[0] != 0 && offer->volume == volume && EqualString(offer->name, name, false, true)) return true;
    }
    return false;
}

void SaveFile(Connection *connection, long person, unsigned long event) {
    Offer *offer = WaitingOffer(connection, person, event);
    SFReply reply;
    Point corner;
    FInfo info;
    if (offer == NULL) {
        SysBeep(5);
        return;
    }
    SetPt(&corner, (qd.screenBits.bounds.right - kPutWidth) / 2, 60);
    InitCursor();
    // Nothing of ours runs while the dialog is open, so the offer stays where it is.
    SFPutFile(corner, "\pSave the file as:", offer->name, NULL, &reply);
    if (!reply.good) return;
    if (!HasRoom(reply.vRefNum, offer->size)) {
        Tell("\pThere is not enough room on this disk for the file.", "\p");
        return;
    }
    if (IsTaken(reply.vRefNum, reply.fName)) {
        Tell("\pAnother file is being saved with this name.", "\p Choose another name.");
        return;
    }
    CopyString(offer->name, reply.fName, 31);
    offer->volume = reply.vRefNum;
    offer->folder = 0;
    // The dialog has asked whether to replace it.
    offer->replaces = HGetFInfo(offer->volume, 0, offer->name, &info) == noErr;
    if (!MakePart(offer) || !OpenForks(offer, fsRdWrPerm)) {
        DropPart(offer);
        Tell("\pThe file can't be saved here.", "\p Choose another disk or folder.");
        return;
    }
    offer->isAccepted = true;
    offer->step = kFileAccepted;
}

// Gives the file what belongs to it besides its forks, and its name.
static OSErr Finish(Offer *offer) {
    HParamBlockRec block;
    OSErr error;
    CloseForks(offer);
    Clear(&block, sizeof block);
    block.fileParam.ioNamePtr = offer->part;
    block.fileParam.ioVRefNum = offer->volume;
    block.fileParam.ioDirID = offer->folder;
    error = PBHGetFInfoSync(&block);
    if (error != noErr) return error;
    block.fileParam.ioFlFndrInfo.fdType = GetLong(offer->header + 65);
    block.fileParam.ioFlFndrInfo.fdCreator = GetLong(offer->header + 69);
    block.fileParam.ioFlFndrInfo.fdFlags = (offer->header[73] << 8) & kFileFlags;
    block.fileParam.ioFlCrDat = GetLong(offer->header + 91);
    block.fileParam.ioFlMdDat = GetLong(offer->header + 95);
    block.fileParam.ioDirID = offer->folder;  // The call put the number of the file there
    error = PBHSetFInfoSync(&block);
    if (error == noErr && offer->replaces) {
        error = HDelete(offer->volume, offer->folder, offer->name);
        if (error == fnfErr) error = noErr;
    }
    if (error == noErr) {
        // The file is complete, and the one that it replaces is gone: from here on it stays, even if it keeps this name.
        if (HRename(offer->volume, offer->folder, offer->part, offer->name) != noErr) {
            CopyString(offer->name, offer->part, 31);
            ShowFileNote(offer, "\p is what you received. It could not be renamed.");
        }
        offer->part[0] = 0;
    }
    FlushVol(NULL, offer->volume);
    return error;
}

static void TakePiece(Offer *offer, const unsigned char *bytes, long length) {
    Boolean isBad = length > offer->size - offer->done;
    OSErr error = noErr;
    if (length == 0) {
        offer->nextTry = Ticks() + kPauseTicks;
        return;
    }
    if (!isBad) error = WritePiece(offer, bytes, length, &isBad);
    if (isBad) Stop(offer, "\p arrived damaged, so it was not saved.");
    else if (error == dskFulErr) Stop(offer, "\p was not saved, because the disk is full.");
    else if (error != noErr) Stop(offer, "\p can't be saved, because the disk does not take it.");
    else if (offer->done >= offer->size) {
        if (Finish(offer) == noErr) offer->step = kFileArrived;
        else Stop(offer, "\p can't be saved, because the disk does not take it.");
    }
}

// MARK: - Stopping

static Offer *OpenOffer(const Connection *connection, long person, unsigned long event) {
    Offer *offer, *found = NULL;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        if (offer->connection != connection || offer->step == kFileEnded || offer->step == kFileArrived || offer->event == 0) continue;
        if (event != 0 ? offer->event != event : offer->person != person) continue;
        // What moves now comes first, then the oldest.
        if (found == NULL || offer->isAccepted || !found->isAccepted) found = offer;
    }
    return found;
}

Boolean HasFile(const Connection *connection, long person) { return OpenOffer(connection, person, 0) != NULL; }

void StopFile(Connection *connection, long person, unsigned long event) {
    Offer *offer = OpenOffer(connection, person, event);
    if (offer == NULL) SysBeep(5);
    else Stop(offer, NULL);
}

// MARK: - For Connection.c

FileNews NoteFile(Connection *connection, const ChatEvent *event) {
    Offer *offer;
    Boolean isMine = (event->flags & kEventIsMine) != 0, wasAccepted;
    if (event->kind == kEventFile && isMine) {
        // The answer to the post says the same, but may come later than this.
        Offer *first = NULL;
        for (offer = gFirst; offer != NULL; offer = offer->next) {
            if (offer->connection == connection && offer->event == event->number) return kFileIsKnown;
            if (offer->connection == connection && offer->isMine && offer->event == 0 && offer->person == event->to) first = offer;
        }
        if (first != NULL) first->event = event->number;
        return kFileIsKnown;
    }
    if (event->kind == kEventFile) {
        short count = 0, i;
        for (offer = gFirst; offer != NULL; offer = offer->next) count += !offer->isMine;
        if (count >= kMaxOffers || event->fileSize < kHeader + kChecksum || (offer = NewOffer(connection, event->from)) == NULL) {
            return kFileIsUnknown;
        }
        offer->event = event->number;
        offer->size = event->fileSize;
        offer->type = event->fileType;
        offer->name[0] = TextToRoman(event->text, event->length, offer->name + 1, 31, false);
        // A colon separates folders, and names that begin with a period belong to drivers (Files, p. 2-28).
        for (i = 1; i <= offer->name[0]; i++) if (offer->name[i] == ':' || offer->name[i] < ' ') offer->name[i] = '-';
        if (offer->name[1] == '.') offer->name[1] = '-';
        return kFileIsKnown;
    }
    offer = FindOffer(connection, event->about);
    if (offer == NULL) return kFileIsUnknown;
    wasAccepted = offer->isAccepted;
    switch (event->step) {
    case kFileAccepted: if (offer->isMine && !wasAccepted && offer->step == 0) StartSending(offer); break;
    case kFileEnded:
        // Our own word, or the room said it because it had not heard from this Mac for too long. A request that says
        // the same may still run, and its answer finds nothing any more.
        DropPart(offer);
        Dispose(offer);
        break;
    case kFileArrived: if (offer->isMine) Dispose(offer); break;
    }
    return wasAccepted ? kFileWasAccepted : kFileIsKnown;
}

Boolean WantedFile(Connection *connection, FileWork *work, unsigned char *bytes) {
    static Offer *last;          // So that several files take turns
    Offer *offer, *found = NULL;
    Boolean isPast = false;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        if (offer->connection == connection && offer->event != 0 && !offer->isTold && Ticks() >= offer->nextTry
            && (offer->step != 0 || (offer->isAccepted && offer->done < offer->size)) && (found == NULL || isPast)) {
            found = offer;
            if (isPast) break;
        }
        if (offer == last) isPast = true;
    }
    last = found;
    if (found == NULL) return false;
    work->event = found->event;
    work->step = found->step;
    work->offset = found->done;
    work->length = 0;
    work->isMine = found->isMine;
    if (found->step != 0 || !found->isMine) return true;
    work->length = found->size - found->done < kFilePiece ? found->size - found->done : kFilePiece;
    if (ReadPiece(found, found->done, bytes, work->length) == noErr) return true;
    Stop(found, "\p can't be read any more.");
    return false;
}

void FileAnswered(Connection *connection, const FileWork *work, FileAnswer answer, const unsigned char *bytes, long length) {
    Offer *offer = FindOffer(connection, work->event);
    short percent;
    // It may have ended meanwhile.
    if (offer == NULL) return;
    if (answer == kAnswerLost) {
        offer->nextTry = Ticks() + kTicksPerSecond;
        return;
    }
    if (work->step == kFileEnded && answer == kAnswerIsThere) {
        // It stays until the event, which needs to know whether the file was accepted.
        offer->isTold = true;
        return;
    }
    if (work->step == kFileEnded || work->step == kFileArrived) {
        Dispose(offer);
        return;
    }
    if (offer->step != work->step) return;
    if (answer == kAnswerRefused) {
        ShowFileNote(offer, "\p is not offered any more.");
        DropPart(offer);
        Dispose(offer);
        return;
    }
    if (work->step == kFileAccepted) {
        offer->step = 0;
    } else if (!offer->isMine) {
        if (work->offset == offer->done) TakePiece(offer, bytes, length);
    } else {
        long wanted = length == 4 ? GetLong(bytes) : -1;
        if (wanted < 0 || wanted > work->offset + work->length) return;
        // The room is full until the other Mac has taken more, or the end of all is there.
        if (wanted == offer->done) offer->nextTry = Ticks() + kPauseTicks;
        offer->done = wanted;
    }
    // In the title of the window, and not for each piece.
    percent = offer->size < 100 ? 0 : offer->done / (offer->size / 100);
    if (percent != offer->percent) {
        offer->percent = percent;
        ShowProgress(connection, offer->person);
    }
}

Boolean AreFilesMoving(void) {
    const Offer *offer;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        if (offer->isAccepted && offer->step != kFileEnded && offer->done < offer->size && Ticks() >= offer->nextTry) return true;
    }
    return false;
}

// MARK: - For ChatWindow.c

void GetProgress(const Connection *connection, long person, Str255 text) {
    const Offer *offer;
    text[0] = 0;
    for (offer = gFirst; offer != NULL; offer = offer->next) {
        Str31 number;
        if (offer->connection != connection || offer->person != person || !offer->isAccepted || offer->step == kFileEnded
            || offer->done >= offer->size) continue;
        CopyString(text, offer->name, 31);
        NumToString(offer->percent > 100 ? 100 : offer->percent, number);
        AppendString(text, "\p: ", 255);
        AppendString(text, number, 255);
        AppendString(text, "\p%", 255);
        return;
    }
}

void GetSizeText(long size, Str31 text) {
    Str31 part;
    long kilobytes = (size + 1023) / 1024;
    if (kilobytes < 1024) {
        NumToString(kilobytes, text);
        AppendString(text, "\pK", 31);
        return;
    }
    NumToString(kilobytes / 1024, text);
    NumToString(kilobytes % 1024 * 10 / 1024, part);
    AppendString(text, "\p.", 31);
    AppendString(text, part, 31);
    AppendString(text, "\p MB", 31);
}
