// Connection.c
// One chat room, reached over AppleTalk with the protocol in docs/CLASSIC_CHAT_PROTOCOL.md.
//
// A connection has seven requests, each with its own memory: one that waits for news, one that sends what the person
// wrote, one for the list of people, one that says that the person is writing, one for pictures, one for files, and one to join and
// leave. They run in the background, and `RunConnections` looks at them from the event loop.
//
// References:
// - docs/CLASSIC_CHAT_PROTOCOL.md
// - Inside Macintosh: Networking, Chapters 3 and 6 (see ../appletalk/AppleTalkDrivers.h)

#include "Chat.h"

enum {
    kVersion = 1,
    kJoin = 2, kPoll = 3, kPost = 4, kPeople = 5, kLeave = 6, kTyping = 7, kGetPicture = 8, kPutPicture = 9,
    kTellFile = 10, kPutFile = 11, kGetFile = 12,

    kOK = 0, kWrongVersion, kNoSession, kBadName, kTooFast, kFull, kNoText, kNoPerson, kBadRequest, kNoLine, kNoPicture,

    kPollSeconds = 10,
    kSystem6PollSeconds = 2,
    kPackets = 4,               // For news and people. Answers use only as many as a request has room for
    kQueue = 4,                 // Messages that can wait to be sent
    kMaxPeople = 250,
    kMaxWriters = 8,
    kPiece = 512,               // Bytes of a picture in one request
    kTypingTicks = 4 * kTicksPerSecond,  // Between two words that the person still writes. The room forgets it after twice that
    kStuckTicks = 90 * kTicksPerSecond,
    kDrainTicks = 5 * kTicksPerSecond,
};

typedef struct {
    ATPBlock block;
    ATPBuffer buffers[kPackets];
    unsigned char request[kATPMaxData];
    unsigned char *end;         // Of what was written into `request`
    Ptr reply;
    short packets;
    Boolean isRunning;
    long started;
} Request;

typedef struct {
    long to, number;
    unsigned long about;
    PostKind kind;
    unsigned long picture;      // Its number, if it is one. Or that of a file
    unsigned long file[3];      // Size, type and creator of a file
    short length;
    unsigned char text[kMaxText];
    unsigned char styles[kStylesSize];
} Outgoing;

// A picture on its way to the room, which gets the message about it afterwards.
typedef struct {
    Handle dots;                // NULL if there is none
    short width, height, depth;
    long size, sent;
    unsigned long number;       // Our own count
    long to;
    unsigned long about;
} Upload;

// `kDraining`: the window is closed, and the last messages are still on their way.
typedef enum { kFinding, kJoining, kJoined, kDraining, kLeaving, kGone } State;

struct Connection {
    Connection *next;
    Str32 room;
    Str63 nickname;             // In UTF-8, as it is sent. The settings may have another by the time of a new session
    ATAddress address;
    State state;
    Boolean isOver;             // The room does not want us. No more tries
    Boolean hasToldTrouble;
    Boolean isRenamed;          // Since the request to join that is on its way
    Str63 joinedAs;             // The last nickname that the room allowed
    long nextTry, nextSend;
    short failures;
    short pollSeconds;

    NBPBlock lookup;
    Boolean isLookingUp;
    char entity[100], results[104];

    unsigned long nonce, session, run, lastEvent;
    unsigned long newestOld;    // The last event that was there before we came into this run of the room
    long me;
    unsigned long peopleVersion;   // Of the list that is shown or loading
    unsigned long newestPeople;    // The last one that the room told about
    Boolean wantsPeople, knowsPeople;  // The second once the list of this session is complete
    short peopleCount, peopleLoading, loadingTotal;
    Handle people, loading;     // `Person` records: shown, and not yet complete

    long typingTo, toldTyping;
    Boolean isTyping, wantsTyping;  // What the room was told last, and whether it is still to be told
    unsigned long writersMark;      // Which others are writing, as the room told last
    short writerCount;
    struct { long person; Boolean isToMe; } writers[kMaxWriters];

    Request poll, post, list, typing, door;

    Request picture;            // Gets a picture that is on the screen, or sends a piece of `upload`
    Boolean isSending;          // Which of the two
    unsigned long gettingNumber;
    short gettingDepth;
    long gettingOffset, nextPicture;
    Upload upload;
    unsigned long uploads;

    Request file;
    FileWork fileWork;          // What it says or asks
    long nextFile;

    long nextNumber;
    short queued;
    Outgoing queue[kQueue];
};

static Connection *gFirst;
static Boolean gLostMessage;

// MARK: - Packets, byte by byte: a 68000 cannot read a word at an odd address

static void Put(Request *request, unsigned long value, short bytes) {
    while (bytes-- > 0) *request->end++ = value >> (8 * bytes);
}

static void PutString(Request *request, ConstStringPtr string) {
    BlockMove((Ptr)string, (Ptr)request->end, 1 + string[0]);
    request->end += 1 + string[0];
}

// Reads an answer. After a read beyond its end, `isBad` is set and everything else reads as 0.
typedef struct {
    const unsigned char *at, *end;
    Boolean isBad;
} Reader;

static Boolean Has(Reader *reader, short bytes) {
    if (reader->end - reader->at < bytes) reader->isBad = true;
    return !reader->isBad;
}

static unsigned long Get(Reader *reader, short bytes) {
    unsigned long value = 0;
    if (!Has(reader, bytes)) return 0;
    while (bytes-- > 0) value = value << 8 | *reader->at++;
    return value;
}

static void GetName(Reader *reader, StringPtr name, short limit) {
    short length = Get(reader, 1), fits = length > limit ? limit : length;
    name[0] = 0;
    if (!Has(reader, length)) return;
    // Not in the middle of a character of UTF-8.
    while (fits > 0 && fits < length && (reader->at[fits] & 0xC0) == 0x80) fits--;
    name[0] = fits;
    BlockMove((Ptr)reader->at, (Ptr)name + 1, fits);
    reader->at += length;
}

// A nickname as the room gets it.
static void NicknameToText(ConstStringPtr nickname, Str63 to) {
    // A longer one than that becomes shorter in the room too.
    unsigned char text[3 * 31];
    long length = RomanToText(nickname + 1, nickname[0], text, sizeof text);
    if (length > 63) {
        length = 63;
        while (length > 0 && (text[length] & 0xC0) == 0x80) length--;  // Not in the middle of a character
    }
    if (length < 0) length = 0;
    to[0] = length;
    BlockMove((Ptr)text, (Ptr)to + 1, length);
}

static const unsigned char *GetText(Reader *reader, short *length) {
    const unsigned char *text;
    unsigned short size = Get(reader, 2);
    *length = 0;
    // Nothing in an answer is that long, and a negative number must not get through.
    if (size > kPackets * kATPMaxData) reader->isBad = true;
    if (!Has(reader, size)) return NULL;
    text = reader->at;
    reader->at += size;
    *length = size;
    return text;
}

// Returns where they begin, with how many there are.
static const unsigned char *GetStyles(Reader *reader) {
    const unsigned char *styles = reader->at;
    short size = 3 * Get(reader, 1);
    if (!Has(reader, size)) return NULL;
    reader->at += size;
    return styles;
}

// MARK: - Requests

static Boolean Prepare(Request *request, short packets) {
    request->packets = packets;
    request->reply = NewPtr((long)packets * kATPMaxData);
    return request->reply != NULL;
}

static void Begin(Request *request) { request->end = request->request; }

static OSErr Start(Connection *connection, Request *request, short operation, Boolean exactlyOnce) {
    short i;
    OSErr error;
    for (i = 0; i < request->packets; i++) {
        request->buffers[i].bufferSize = kATPMaxData;
        request->buffers[i].buffer = request->reply + (long)i * kATPMaxData;
        request->buffers[i].dataSize = 0;
    }
    // 24 seconds on the Mac's clock for most requests. The room measures its wait on its own clock.
    error = ATPSend(&request->block, connection->address, (long)operation << 24 | (long)kVersion << 16,
                    (Ptr)request->request, request->end - request->request, request->buffers, request->packets,
                    exactlyOnce, 3, operation == kLeave || operation == kTyping ? 1 : 7);
    request->isRunning = error == noErr;
    request->started = Ticks();
    return error;
}

// Whether a request has ended since the last look. `result` is then what the room answered, or the negative
// error of the driver, and the data of the packets is moved together.
static Boolean Ended(Request *request, short *result, Reader *answer) {
    long size = 0;
    short i;
    if (!request->isRunning) return false;
    if (request->block.ioResult == kCallRunning) {
        if (Ticks() - request->started > kStuckTicks) {
            ATPKill(&request->block);
            request->started = Ticks();
        }
        return false;
    }
    request->isRunning = false;
    *result = request->block.ioResult;
    answer->at = answer->end = (const unsigned char *)request->reply;
    answer->isBad = false;
    if (*result != noErr) return true;
    for (i = 0; i < request->block.responseCount && i < request->packets; i++) {
        short count = request->buffers[i].dataSize;
        if (count < 0 || count > kATPMaxData) break;
        BlockMove(request->buffers[i].buffer, request->reply + size, count);
        size += count;
    }
    answer->end += size;
    // The first byte of the first packet's user bytes.
    *result = (unsigned long)request->buffers[0].userBytes >> 24;
    return true;
}

static void Kill(Request *request) {
    if (request->isRunning && request->block.ioResult == kCallRunning) ATPKill(&request->block);
}

static Boolean IsIdle(Request *request) {
    if (request->isRunning && request->block.ioResult != kCallRunning) request->isRunning = false;
    return !request->isRunning;
}

// MARK: - Opening and closing

static void Dispose(Connection *connection) {
    Connection **link = &gFirst;
    while (*link != NULL && *link != connection) link = &(*link)->next;
    if (*link != NULL) *link = connection->next;
    if (connection->poll.reply != NULL) DisposePtr(connection->poll.reply);
    if (connection->post.reply != NULL) DisposePtr(connection->post.reply);
    if (connection->list.reply != NULL) DisposePtr(connection->list.reply);
    if (connection->typing.reply != NULL) DisposePtr(connection->typing.reply);
    if (connection->door.reply != NULL) DisposePtr(connection->door.reply);
    if (connection->picture.reply != NULL) DisposePtr(connection->picture.reply);
    if (connection->file.reply != NULL) DisposePtr(connection->file.reply);
    if (connection->upload.dots != NULL) DisposeHandle(connection->upload.dots);
    if (connection->people != NULL) DisposeHandle(connection->people);
    if (connection->loading != NULL) DisposeHandle(connection->loading);
    DisposePtr((Ptr)connection);
}

Connection *OpenConnection(ConstStringPtr room, ATAddress address) {
    unsigned long time;
    SysEnvRec system;
    Connection *connection = (Connection *)NewPtr(sizeof *connection);
    if (connection == NULL) return NULL;
    Clear(connection, sizeof *connection);
    connection->next = gFirst;
    gFirst = connection;
    CopyString(connection->room, room, 32);
    NicknameToText(gSettings.nickname, connection->nickname);
    connection->address = address;
    connection->state = kJoining;
    // Snow can run System 6 fast enough to exhaust all eight ATP attempts in eight real seconds.
    // Ask for a shorter idle wait (CLASSIC_CHAT_PROTOCOL.md §3) so even a quiet room answers in time.
    connection->pollSeconds = SysEnvirons(1, &system) == noErr && system.systemVersion < 0x0700
        ? kSystem6PollSeconds : kPollSeconds;
    connection->nextNumber = 1;
    GetDateTime(&time);
    connection->nonce = (time * 60 + TickCount()) ^ (unsigned long)Random() << 16;
    connection->people = NewHandle(0);
    connection->loading = NewHandle(0);
    if (!Prepare(&connection->poll, kPackets) || !Prepare(&connection->list, kPackets)
        || !Prepare(&connection->picture, kPackets) || !Prepare(&connection->file, kPackets)
        || !Prepare(&connection->typing, 1) || !Prepare(&connection->post, 1) || !Prepare(&connection->door, 1)
        || connection->people == NULL || connection->loading == NULL) {
        Dispose(connection);
        return NULL;
    }
    return connection;
}

static Boolean HasUnsent(const Connection *connection) { return connection->queued > 0 || connection->upload.dots != NULL; }

static void Leave(Connection *connection) {
    connection->state = kLeaving;
    if (HasUnsent(connection)) gLostMessage = true;
    ForgetFiles(connection, false);
    if (connection->isLookingUp && connection->lookup.ioResult == kCallRunning) ATLookupKill(&connection->lookup);
    Kill(&connection->poll);
    Kill(&connection->post);
    Kill(&connection->list);
    Kill(&connection->typing);
    Kill(&connection->picture);
    Kill(&connection->file);
    Kill(&connection->door);
}

void LeaveRoom(Connection *connection) {
    if (connection->state != kJoined || !HasUnsent(connection)) {
        Leave(connection);
        return;
    }
    connection->state = kDraining;
    connection->nextTry = Ticks() + kDrainTicks;
}

static void RunDraining(Connection *connection) {
    if (!HasUnsent(connection) || Ticks() > connection->nextTry) Leave(connection);
}

static void RunLeaving(Connection *connection) {
    if (connection->isLookingUp) {
        if (connection->lookup.ioResult == kCallRunning) return;
        connection->isLookingUp = false;
    }
    // All of them, because each look also notes the end.
    if (!IsIdle(&connection->poll) | !IsIdle(&connection->post) | !IsIdle(&connection->list)
        | !IsIdle(&connection->typing) | !IsIdle(&connection->picture) | !IsIdle(&connection->file) | !IsIdle(&connection->door)) return;
    if (connection->state == kLeaving && connection->session != 0) {
        connection->state = kGone;
        Begin(&connection->door);
        Put(&connection->door, connection->session, 4);
        if (Start(connection, &connection->door, kLeave, true) == noErr) return;
    }
    Dispose(connection);
}

Boolean HasConnections(void) { return gFirst != NULL; }

void TellLostMessage(void) {
    if (!gLostMessage) return;
    gLostMessage = false;
    Tell("\pSome of your last messages may not have been sent, because their room did not answer.", "\p");
}

ConstStringPtr RoomName(const Connection *connection) { return connection->room; }
short CountPeople(const Connection *connection) { return connection->peopleCount; }

Boolean GetPerson(const Connection *connection, short index, Person *person) {
    if (index < 0 || index >= connection->peopleCount) return false;
    *person = ((Person *)*connection->people)[index];
    return true;
}

// MARK: - Writing now

Boolean IsTyping(const Connection *connection, long person, Boolean isDirect) {
    short i;
    for (i = 0; i < connection->writerCount; i++) {
        if (connection->writers[i].person == person && (connection->writers[i].isToMe || !isDirect)) return true;
    }
    return false;
}

// Reads who is writing from an answer, or forgets all without one.
static void ReadWriters(Connection *connection, Reader *answer) {
    long old[kMaxWriters];
    short oldCount = connection->writerCount, count, i;
    unsigned long mark = 0;
    if (answer != NULL) {
        mark = Get(answer, 4);
        count = Get(answer, 1);
        if (!Has(answer, 5 * count)) return;
    } else {
        count = 0;
    }
    if (mark == connection->writersMark) return;
    for (i = 0; i < oldCount; i++) old[i] = connection->writers[i].person;
    connection->writersMark = mark;
    connection->writerCount = count > kMaxWriters ? kMaxWriters : count;
    for (i = 0; i < connection->writerCount; i++) {
        connection->writers[i].person = Get(answer, 4);
        connection->writers[i].isToMe = Get(answer, 1) & 1;
    }
    for (i = 0; i < oldCount; i++) ShowTyping(connection, old[i]);
    for (i = 0; i < connection->writerCount; i++) ShowTyping(connection, connection->writers[i].person);
}

void SayTyping(Connection *connection, long to, Boolean isTyping) {
    Boolean isKnown = connection->isTyping && connection->typingTo == to;
    if (isTyping ? isKnown && Ticks() - connection->toldTyping < kTypingTicks : !isKnown) return;
    connection->typingTo = to;
    connection->isTyping = isTyping;
    connection->toldTyping = Ticks();
    connection->wantsTyping = true;
}

static void RunTyping(Connection *connection) {
    Request *request = &connection->typing;
    short result;
    Reader answer;
    // Whatever the room answers: it is only a courtesy, and the next one comes soon.
    Ended(request, &result, &answer);
    if (!connection->wantsTyping || request->isRunning) return;
    connection->wantsTyping = false;
    Begin(request);
    Put(request, connection->session, 4);
    Put(request, connection->typingTo, 4);
    Put(request, connection->isTyping, 1);
    Start(connection, request, kTyping, false);
}

// MARK: - Joining

// Finds the room again, which can have moved to another address, and then joins.
static void LookAgain(Connection *connection, short seconds) {
    if (!connection->hasToldTrouble) ShowNote(connection, 0, "\pThe room does not answer. Trying again.");
    connection->hasToldTrouble = true;
    ReadWriters(connection, NULL);
    connection->state = kFinding;
    connection->nextTry = Ticks() + seconds * kTicksPerSecond;
}

static void RunFinding(Connection *connection) {
    Str32 name;
    if (connection->isLookingUp) {
        if (connection->lookup.ioResult == kCallRunning) return;
        connection->isLookingUp = false;
        if (connection->lookup.ioResult == noErr
            && ATLookupResult(&connection->lookup, 0, &connection->address, name)) {
            connection->state = kJoining;
        } else {
            connection->nextTry = Ticks() + 5 * kTicksPerSecond;
        }
    } else if (Ticks() >= connection->nextTry) {
        ATMakeEntity(connection->entity, connection->room, "\pAfterTalk Room", "\p*");
        connection->isLookingUp = ATLookupStart(&connection->lookup, connection->entity, connection->results,
                                                sizeof connection->results, 1) == noErr;
        connection->nextTry = Ticks() + 5 * kTicksPerSecond;
    }
}

static void Joined(Connection *connection, Reader *answer) {
    unsigned long run, start, newest;
    short length;
    const unsigned char *note;
    connection->session = Get(answer, 4);
    connection->me = Get(answer, 4);
    run = Get(answer, 4);
    start = Get(answer, 4);
    note = GetText(answer, &length);
    if (answer->isBad) {
        LookAgain(connection, 5);
        return;
    }
    newest = Get(answer, 4);
    if (run != connection->run) {
        // A new room, or one that started again and counts from 1.
        short i;
        ForgetLines(connection);
        for (i = 0; i < connection->queued; i++) connection->queue[i].about = 0;
        connection->upload.about = 0;
        connection->run = run;
        connection->newestPeople = 0;
        connection->lastEvent = start;
        connection->newestOld = newest;
        if (length > 0) {
            ChatEvent event;
            Clear(&event, sizeof event);
            event.kind = kEventNote;
            event.text = note;
            event.length = length;
            ShowEvent(connection, &event, kFileIsUnknown);
        }
    } else if (connection->hasToldTrouble) {
        ShowNote(connection, 0, "\pConnected again.");
    }
    connection->state = kJoined;
    connection->hasToldTrouble = false;
    connection->failures = 0;
    connection->nextTry = 0;    // It was the pause before another request to join
    CopyString(connection->joinedAs, connection->nickname, 63);
    connection->peopleLoading = 0;
    connection->wantsPeople = true;
    connection->knowsPeople = false;
}

static void RunJoining(Connection *connection) {
    Str31 machine;
    Str63 text;
    long length;
    short result;
    Reader answer;
    if (Ended(&connection->door, &result, &answer)) {
        if (connection->isRenamed) {
            connection->isRenamed = false;
            connection->nextTry = 0;
            return;
        }
        switch (result) {
        case kOK: Joined(connection, &answer); return;
        case kTooFast: connection->nextTry = Ticks() + 2 * kTicksPerSecond; return;
        case kWrongVersion: ShowNote(connection, 0, "\pThis room needs another version of AfterTalk Chat."); break;
        case kBadName:
            if (connection->joinedAs[0] != 0 && !EqualString(connection->joinedAs, connection->nickname, true, true)) {
                // Back to the old one, whose session the room has kept.
                ShowNote(connection, 0, "\pThe room does not allow this name, so you keep the old one.");
                CopyString(connection->nickname, connection->joinedAs, 63);
                connection->joinedAs[0] = 0;
                connection->nextTry = 0;
                return;
            }
            ShowNote(connection, 0, "\pThe room does not allow this name. Someone else may be using it."); break;
        case kFull: ShowNote(connection, 0, "\pThe room is full."); break;
        default: LookAgain(connection, 5); return;
        }
        connection->isOver = true;
        return;
    }
    if (connection->door.isRunning || Ticks() < connection->nextTry) return;
    // Requests of an old session would be taken for answers of the new one.
    Kill(&connection->poll);
    Kill(&connection->list);
    Kill(&connection->post);
    Kill(&connection->typing);
    Kill(&connection->picture);
    Kill(&connection->file);
    if (!IsIdle(&connection->poll) | !IsIdle(&connection->list) | !IsIdle(&connection->post)
        | !IsIdle(&connection->typing) | !IsIdle(&connection->picture) | !IsIdle(&connection->file)) return;
    connection->peopleLoading = 0;
    Begin(&connection->door);
    Put(&connection->door, connection->nonce, 4);
    PutString(&connection->door, connection->nickname);
    GetMachineName(machine);
    length = RomanToText(machine + 1, machine[0], text + 1, 63);
    text[0] = length < 0 ? 0 : length;
    PutString(&connection->door, text);
    connection->nextTry = Ticks() + 2 * kTicksPerSecond;
    Start(connection, &connection->door, kJoin, true);
}

// MARK: - In the room

static void SessionEnded(Connection *connection) {
    if (connection->state != kJoined) return;
    connection->state = kJoining;
    connection->nextTry = 0;
    ReadWriters(connection, NULL);
}

static void Failed(Connection *connection) {
    if (++connection->failures >= 2 && connection->state == kJoined) LookAgain(connection, 0);
}

static void ReadNews(Connection *connection, Reader *answer) {
    unsigned long run = Get(answer, 4), people = Get(answer, 4);
    short count;
    Get(answer, 1);  // Whether there is more. The next poll comes at once anyway
    count = Get(answer, 1);
    if (answer->isBad || run != connection->run) {
        SessionEnded(connection);
        return;
    }
    if (people != connection->newestPeople) {
        connection->newestPeople = people;
        connection->wantsPeople = true;
    }
    while (count-- > 0) {
        ChatEvent event;
        event.number = Get(answer, 4);
        event.time = Get(answer, 4);
        event.kind = Get(answer, 1);
        event.flags = Get(answer, 1);
        event.from = Get(answer, 4);
        event.to = Get(answer, 4);
        GetName(answer, event.name, 63);
        event.text = GetText(answer, &event.length);
        event.styles = GetStyles(answer);
        event.about = Get(answer, 4);
        GetName(answer, event.quote, 63);
        event.width = event.kind == kEventPicture ? Get(answer, 2) : 0;
        event.height = event.kind == kEventPicture ? Get(answer, 2) : 0;
        event.fileSize = event.kind == kEventFile ? Get(answer, 4) : 0;
        event.fileType = event.kind == kEventFile ? Get(answer, 4) : 0;
        if (event.kind == kEventFile) Get(answer, 4);  // Its creator, which the file brings along
        event.step = event.kind == kEventFileStep ? Get(answer, 1) : 0;
        if (answer->isBad) return;
        event.isOld = event.number <= connection->newestOld;
        // Never twice, whatever the room sends.
        if (event.number <= connection->lastEvent) continue;
        connection->lastEvent = event.number;
        ShowEvent(connection, &event, event.kind >= kEventFile ? NoteFile(connection, &event) : kFileIsUnknown);
    }
    ReadWriters(connection, answer);
}

static void ReadPeople(Connection *connection, Reader *answer) {
    unsigned long version = Get(answer, 4);
    short total = Get(answer, 2), count = Get(answer, 2);
    if (answer->isBad || total < 0 || count < 0) return;
    if (total > kMaxPeople) total = kMaxPeople;
    if (connection->peopleLoading > 0
        && (version != connection->peopleVersion || total != connection->loadingTotal)) {
        // It changed between two parts. The handle has room for the total of the first one only.
        connection->peopleLoading = 0;
        return;
    }
    connection->peopleVersion = version;
    connection->loadingTotal = total;
    SetHandleSize(connection->loading, (long)total * sizeof(Person));
    if (MemError() != noErr) {
        connection->wantsPeople = false;
        return;
    }
    if (count == 0) total = connection->peopleLoading;
    while (count-- > 0 && connection->peopleLoading < total) {
        Person person;
        person.id = Get(answer, 4);
        person.level = Get(answer, 1);
        person.flags = Get(answer, 1);
        GetName(answer, person.name, 63);
        GetName(answer, person.machine, 31);
        if (answer->isBad) return;
        ((Person *)*connection->loading)[connection->peopleLoading++] = person;
    }
    if (connection->peopleLoading >= total) {
        Handle old = connection->people;
        connection->people = connection->loading;
        connection->loading = old;
        connection->peopleCount = total;
        connection->knowsPeople = true;
        connection->peopleLoading = 0;
        // A poll can have told of a newer one while this one was on its way.
        connection->wantsPeople = (long)(connection->newestPeople - version) > 0;
        ShowPeople(connection);
    }
}

static void RunQueue(Connection *connection) {
    short result, i;
    Reader answer;
    if (Ended(&connection->post, &result, &answer)) {
        switch (result) {
        case kTooFast: connection->nextSend = Ticks() + kTicksPerSecond; return;
        case kNoSession: SessionEnded(connection); return;
        case kOK: break;
        case kNoText: break;
        case kNoPerson:
            ShowNote(connection, connection->queue[0].to, "\pThis person has left, so it was not sent.");
            break;
        case kNoPicture: ShowNote(connection, connection->queue[0].to, "\pThe picture was lost on its way. Send it again."); break;
        case kNoLine: ShowNote(connection, connection->queue[0].to, "\pThis message can't have that reaction."); break;
        default:
            if (result < 0) {
                // It may have arrived or not. The same number is sent again, so it can't be posted twice.
                Failed(connection);
                return;
            }
            ShowNote(connection, 0, "\pThe room did not take your message.");
        }
        if (connection->queue[0].kind == kPostFile) {
            unsigned long event = result == kOK ? Get(&answer, 4) : 0;
            FileWasPosted(connection, connection->queue[0].picture, answer.isBad ? 0 : event);
        }
        connection->queued--;
        for (i = 0; i < connection->queued; i++) connection->queue[i] = connection->queue[i + 1];
    }
    if ((connection->state == kJoined || connection->state == kDraining) && connection->queued > 0 && !connection->post.isRunning
        && Ticks() >= connection->nextSend) {
        Request *request = &connection->post;
        const Outgoing *next = &connection->queue[0];
        Begin(request);
        Put(request, connection->session, 4);
        Put(request, next->number, 4);
        Put(request, next->to, 4);
        Put(request, next->about, 4);
        Put(request, next->kind, 1);
        Put(request, next->length, 2);
        BlockMove((Ptr)next->text, (Ptr)request->end, next->length);
        request->end += next->length;
        BlockMove((Ptr)next->styles, (Ptr)request->end, 1 + 3 * next->styles[0]);
        request->end += 1 + 3 * next->styles[0];
        if (next->kind == kPostPicture) Put(request, next->picture, 4);
        if (next->kind == kPostFile) for (i = 0; i < 3; i++) Put(request, next->file[i], 4);
        connection->nextSend = Ticks() + kTicksPerSecond / 2;
        if (Start(connection, request, kPost, true) != noErr) {
            connection->nextSend = Ticks() + kTicksPerSecond;
            Failed(connection);
        }
    }
}

// MARK: - Pictures

static void DropUpload(Connection *connection, ConstStringPtr why) {
    if (connection->upload.dots != NULL) DisposeHandle(connection->upload.dots);
    connection->upload.dots = NULL;
    if (why != NULL) ShowNote(connection, connection->upload.to, why);
}

Boolean SendDots(Connection *connection, long to, unsigned long about, Handle dots, short width, short height, short depth) {
    Upload *upload = &connection->upload;
    short i;
    if (connection->isOver || upload->dots != NULL) return false;
    // The room keeps one picture for each Mac, until the message with its number is there.
    for (i = 0; i < connection->queued; i++) if (connection->queue[i].kind == kPostPicture) return false;
    upload->dots = dots;
    upload->width = width;
    upload->height = height;
    upload->depth = depth;
    upload->size = GetHandleSize(dots);
    upload->sent = 0;
    upload->number = ++connection->uploads;
    upload->to = to;
    upload->about = about;
    return true;
}

// The room has all of it, and now gets the message.
static void PostUpload(Connection *connection) {
    const Upload *upload = &connection->upload;
    if (!SendText(connection, upload->to, upload->about, kPostPicture, NULL, 0, NULL)) return;  // Once there is room
    connection->queue[connection->queued - 1].picture = upload->number;
    DropUpload(connection, NULL);
}

static void PictureEnded(Connection *connection, short result, Reader *answer) {
    connection->nextPicture = 0;
    if (result < 0) {
        // Lost: the same piece goes again. So does the same question.
        connection->nextPicture = Ticks() + kTicksPerSecond;
        Failed(connection);
    } else if (result == kNoSession) {
        SessionEnded(connection);
    } else if (connection->isSending) {
        long sent = Get(answer, 4);
        if (connection->upload.dots == NULL) return;
        if (result == kNoPicture) DropUpload(connection, "\pPictures can't be sent in this room.");
        else if (result != kOK || answer->isBad) DropUpload(connection, "\pThe room did not take your picture.");
        else if (sent >= 0 && sent <= connection->upload.size) connection->upload.sent = sent;
    } else if (result == kOK) {
        long total = Get(answer, 4);
        TakePicture(connection, connection->gettingNumber, connection->gettingDepth, connection->gettingOffset, total,
                    answer->at, answer->isBad ? 0 : answer->end - answer->at);
    } else {
        LosePicture(connection, connection->gettingNumber);
    }
}

static void RunPictures(Connection *connection) {
    Request *request = &connection->picture;
    Upload *upload = &connection->upload;
    short result;
    Reader answer;
    if (Ended(request, &result, &answer)) PictureEnded(connection, result, &answer);
    if (request->isRunning || (connection->state != kJoined && connection->state != kDraining)) return;
    if (upload->dots != NULL && upload->sent >= upload->size) PostUpload(connection);
    if (Ticks() < connection->nextPicture) return;
    Begin(request);
    Put(request, connection->session, 4);
    if (upload->dots != NULL && upload->sent < upload->size) {
        long length = upload->size - upload->sent;
        if (length > kPiece) length = kPiece;
        Put(request, upload->number, 4);
        Put(request, upload->width, 2);
        Put(request, upload->height, 2);
        Put(request, upload->depth, 1);
        Put(request, upload->sent, 4);
        BlockMove(*upload->dots + upload->sent, (Ptr)request->end, length);
        request->end += length;
        connection->isSending = true;
    } else if (connection->state == kJoined && WantedPicture(connection, &connection->gettingNumber,
                                                             &connection->gettingDepth, &connection->gettingOffset)) {
        Put(request, connection->gettingNumber, 4);
        Put(request, connection->gettingDepth, 1);
        Put(request, connection->gettingOffset, 4);
        connection->isSending = false;
    } else {
        // Looking at every picture is too much for each turn of the event loop.
        connection->nextPicture = Ticks() + kTicksPerSecond / 4;
        return;
    }
    if (Start(connection, request, connection->isSending ? kPutPicture : kGetPicture, false) != noErr) {
        connection->nextPicture = Ticks() + kTicksPerSecond;
    }
}

// MARK: - Files

static void RunFiles(Connection *connection) {
    Request *request = &connection->file;
    FileWork *work = &connection->fileWork;
    short result, operation;
    Reader answer;
    if (Ended(request, &result, &answer)) {
        if (result == kNoSession) SessionEnded(connection);
        else if (result < 0) Failed(connection);
        FileAnswered(connection, work, result < 0 || result == kNoSession ? kAnswerLost : result == kOK ? kAnswerIsThere : kAnswerRefused,
                     answer.at, answer.end - answer.at);
    }
    if (request->isRunning || connection->state != kJoined || Ticks() < connection->nextFile) return;
    Begin(request);
    Put(request, connection->session, 4);
    if (!WantedFile(connection, work, request->end + 8)) return;
    Put(request, work->event, 4);
    if (work->step != 0) {
        operation = kTellFile;
        Put(request, work->step, 1);
    } else {
        operation = work->isMine ? kPutFile : kGetFile;
        Put(request, work->offset, 4);
        request->end += work->length;
    }
    // A step goes exactly once: a second time, the room would not know the file any more.
    if (Start(connection, request, operation, operation == kTellFile) != noErr) connection->nextFile = Ticks() + kTicksPerSecond;
}

static void RunJoined(Connection *connection) {
    short result;
    Reader answer;
    if (Ended(&connection->poll, &result, &answer)) {
        if (result == kOK) {
            connection->failures = 0;
            ReadNews(connection, &answer);
        } else if (result == kNoSession) {
            SessionEnded(connection);
        } else {
            connection->nextTry = Ticks() + kTicksPerSecond;
            Failed(connection);
        }
    }
    if (connection->state == kJoined && Ended(&connection->list, &result, &answer)) {
        if (result == kOK) ReadPeople(connection, &answer);
        else if (result == kNoSession) SessionEnded(connection);
        else connection->peopleLoading = 0;
    }
    if (connection->state != kJoined) return;
    RunTyping(connection);

    if (!connection->poll.isRunning && Ticks() >= connection->nextTry) {
        Request *request = &connection->poll;
        Begin(request);
        Put(request, connection->session, 4);
        Put(request, connection->run, 4);
        Put(request, connection->lastEvent, 4);
        Put(request, connection->newestPeople, 4);
        Put(request, connection->pollSeconds, 1);
        Put(request, IsUnattended(), 1);
        Put(request, connection->writersMark, 4);
        if (Start(connection, request, kPoll, false) != noErr) {
            // AppleTalk was turned off, for example.
            connection->nextTry = Ticks() + kTicksPerSecond;
            Failed(connection);
            if (connection->state != kJoined) return;
        }
    }
    if (connection->wantsPeople && !connection->list.isRunning && Ticks() >= connection->nextTry) {
        Request *request = &connection->list;
        Begin(request);
        Put(request, connection->session, 4);
        Put(request, connection->peopleVersion, 4);
        Put(request, connection->peopleLoading, 2);
        Start(connection, request, kPeople, false);
    }
}

// With the old nonce, so that the room still knows which messages it has.
void JoinAgain(Connection *connection, ATAddress address) {
    Str63 old;
    CopyString(old, connection->nickname, 63);
    NicknameToText(gSettings.nickname, connection->nickname);
    if (!connection->isOver) {
        if (EqualString(old, connection->nickname, true, true)) return;
        // The room ends the session with the old name when we ask for one with the new.
        connection->isRenamed = connection->door.isRunning;
        SessionEnded(connection);
        return;
    }
    connection->address = address;
    connection->isOver = false;
    connection->state = kJoining;
    connection->nextTry = 0;
}

RoomState GetRoomState(const Connection *connection) {
    if (connection->isOver) return kRoomRefused;
    return connection->state == kJoined ? kRoomIsOpen : kRoomIsAsked;
}

Boolean HasNickname(const Connection *connection, ConstStringPtr nickname) {
    Str63 text;
    NicknameToText(nickname, text);
    return EqualString(connection->nickname, text, true, true);
}

Boolean KnowsPeople(const Connection *connection) { return connection->knowsPeople; }

Boolean SendText(Connection *connection, long to, unsigned long about, PostKind kind, const unsigned char *text,
                 short length, const unsigned char *styles) {
    Outgoing *last;
    if (connection->isOver || connection->queued >= kQueue) return false;
    last = &connection->queue[connection->queued++];
    last->to = to;
    last->about = about;
    last->kind = kind;
    last->number = connection->nextNumber++;
    last->length = length > kMaxText ? kMaxText : length;
    if (length > 0) BlockMove((Ptr)text, (Ptr)last->text, last->length);
    last->styles[0] = 0;
    if (styles != NULL) BlockMove((Ptr)styles, (Ptr)last->styles, 1 + 3 * styles[0]);
    // The message itself tells the room that the person has finished.
    if (kind == kPostMessage || kind == kPostAction) connection->isTyping = connection->wantsTyping = false;
    return true;
}

Boolean PostFile(Connection *connection, long to, unsigned long number, const unsigned char *name, short length,
                 long size, OSType type, OSType creator) {
    Outgoing *last;
    if (!SendText(connection, to, 0, kPostFile, name, length, NULL)) return false;
    last = &connection->queue[connection->queued - 1];
    last->picture = number;
    last->file[0] = size;
    last->file[1] = type;
    last->file[2] = creator;
    return true;
}

void RunConnections(void) {
    Connection *connection = gFirst, *next;
    for (; connection != NULL; connection = next) {
        next = connection->next;
        switch (connection->state) {
        case kLeaving: case kGone: RunLeaving(connection); continue;
        case kFinding: if (!connection->isOver) RunFinding(connection); break;
        case kJoining: if (!connection->isOver) RunJoining(connection); break;
        case kJoined: RunJoined(connection); break;
        case kDraining: break;
        }
        RunPictures(connection);
        RunFiles(connection);
        RunQueue(connection);
        if (connection->state == kDraining) RunDraining(connection);
    }
}
