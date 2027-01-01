// ChatProbe.c
// A test program, not something for people to use. It stays in a chat room of `aft chat serve` for as
// long as it is told to, writes a numbered message every few seconds, checks that every message of the
// other probes arrives exactly once, and reports what it saw and how much memory it needed. It answers
// one question: can a chat program for System 6 to Mac OS 9 be built on the classic .MPP and .ATP drivers?
//
// It was written from AfterTalk's own description of the room's packets
// (Sources/AfterTalkChat/GlobalTalkChatWire.swift) and Apple's published documentation. No source code
// of any other chat program was read for it. See ../README.md.
//
// References:
// - Inside Macintosh: Networking, Chapters 3 and 6 (see ../appletalk/AppleTalkDrivers.h)
// - Inside Macintosh: Macintosh Toolbox Essentials, Chapter 2 "Event Manager" (WaitNextEvent)

#include <Multiverse.h>

#include "../appletalk/AppleTalkDrivers.h"

enum {
    kTicksPerSecond = 60,
    kWindowWidth = 460, kWindowHeight = 220,
    kTranscriptLimit = 12000,  // TextEdit stops at 32,767 characters
    kTranscriptCut = 4000,
    kMaxPeers = 8,
    kMaxText = 500,
    kMaxResults = 16,
    kStuckTicks = 60 * kTicksPerSecond,  // A call may take 15 seconds with its repeats
    kNever = 0x7FFFFFFF,
};

// The room's packets, see GlobalTalkChatWire.swift.
enum {
    kUserBytes = 0x47435271,
    kProtocolVersion = 5,
    kRequestLogin = 2, kRequestLogout = 3, kRequestUsers = 4, kRequestMessage = 5, kRequestLines = 6,
    kErrorSession = 3,
    kLineHeader = 18,
    kLineMessage = 1,
};

// One request to the room and the memory that the driver uses for it.
typedef struct {
    ATPBlock block;
    ATPBuffer buffers[kATPMaxPackets];
    unsigned char request[kATPMaxData];
    Ptr reply;            // Room for `packets` packets
    short packets;
    Boolean running;
    long started;
} Request;

typedef struct {
    char name[32];
    long last;
} Peer;

static struct {
    Str32 nickname;
    long minutes;
    long interval;  // Seconds between two messages
} gSettings;

static struct {
    long sent, received, gaps, repeats, failures, stuck, logins, polls;
    long slowestSend;   // Ticks from the start of a message to its answer
    long slowestLoop;   // Ticks between two turns of the event loop
    long leastFree, leastStack;
} gStats;

static WindowPtr gWindow;
static TEHandle gTranscript;
static short gLog;
static Boolean gHasWaitNextEvent, gInBackground, gQuit;

static ATAddress gRoom;
static Boolean gRoomFound, gLoggedIn;
static NBPBlock gLookup;
static Boolean gLookupRunning;
static char gEntity[100], gResults[kMaxResults * 104];
static Request gPoll, gSend, gUsers, gLogin;
static unsigned long gSession, gLastLine;
static long gNumber = 1;
static long gStart, gNextSend, gNextUsers, gNextReport, gNextTry, gNextFlush, gLastTurn;
static short gPollFailures;
static Boolean gReportDue, gReportIsLast;
static long gEnding;  // When the last message was sent, or 0
static Peer gPeers[kMaxPeers];

// `TickCount` as a signed number, so that times can be compared and subtracted.
static long Ticks(void) { return TickCount(); }

// Where the application's heap must end and its stack begins: `ApplLimit` (Inside Macintosh, Volume II, p. 29).
static long ApplicationLimit(void) { return *(volatile long *)0x130; }

// MARK: - Text

typedef struct {
    char text[kMaxText];
    short length;
} Text;

static void Add(Text *text, const char *more) {
    while (*more && text->length < (short)sizeof text->text) text->text[text->length++] = *more++;
}

static void AddBytes(Text *text, const unsigned char *bytes, short count) {
    while (count-- > 0 && text->length < (short)sizeof text->text) text->text[text->length++] = *bytes++;
}

static void AddNumber(Text *text, long number) {
    char digits[12];
    short count = 0;
    if (number < 0) {
        Add(text, "-");
        number = -number;
    }
    do { digits[count++] = '0' + number % 10; } while ((number /= 10) != 0);
    while (count > 0) AddBytes(text, (unsigned char *)&digits[--count], 1);
}

static void AddField(Text *text, const char *name, long number) {
    Add(text, name);
    AddNumber(text, number);
}

// The end of the text in the window's coordinates.
static long TranscriptBottom(void) {
    TEPtr record = *gTranscript;
    return record->destRect.top + (long)record->nLines * record->lineHeight;
}

// Puts the last line at the bottom, or the first one at the top if all lines fit. That is upwards after a
// new line, and far downwards after the oldest lines were cut.
static void ScrollToEnd(void) {
    TEPtr record = *gTranscript;
    long distance = record->viewRect.bottom - TranscriptBottom();
    long toTop = record->viewRect.top - record->destRect.top;
    if (distance > toTop) distance = toTop;
    if (distance != 0) TEScroll(0, distance, gTranscript);
}

// Shows a line in the window and appends it to the log file.
static void Show(Text *line) {
    long count;

    Add(line, "\r");
    if ((*gTranscript)->teLength > kTranscriptLimit) {
        TESetSelect(0, kTranscriptCut, gTranscript);
        TEDelete(gTranscript);
    }
    TESetSelect(32767, 32767, gTranscript);
    TEInsert(line->text, line->length, gTranscript);
    ScrollToEnd();
    if (gLog != 0) {
        count = line->length;
        FSWrite(gLog, &count, line->text);
    }
}

static void Say(const char *words) {
    Text line = {{0}, 0};
    Add(&line, words);
    Show(&line);
}

static void SayNumber(const char *words, long number) {
    Text line = {{0}, 0};
    AddField(&line, words, number);
    Show(&line);
}

// MARK: - Packets, byte by byte: a 68000 cannot read a word at an odd address

static unsigned char *PutShort(unsigned char *to, unsigned short value) {
    *to++ = value >> 8;
    *to++ = value;
    return to;
}

static unsigned char *PutLong(unsigned char *to, unsigned long value) {
    return PutShort(PutShort(to, value >> 16), value);
}

static unsigned char *PutName(unsigned char *to, ConstStringPtr name) {
    short i;
    for (i = 0; i < 33; i++) *to++ = i <= name[0] ? name[i] : 0;
    return to;
}

static unsigned short GetShort(const unsigned char *from) { return from[0] << 8 | from[1]; }
static unsigned long GetLong(const unsigned char *from) {
    return (unsigned long)GetShort(from) << 16 | GetShort(from + 2);
}

// MARK: - Requests

static Boolean MakeRequest(Request *request, short packets) {
    request->packets = packets;
    request->reply = NewPtr((long)packets * kATPMaxData);
    return request->reply != NULL;
}

static void Start(Request *request, const unsigned char *end) {
    short i;
    OSErr error;
    for (i = 0; i < request->packets; i++) {
        request->buffers[i].bufferSize = kATPMaxData;
        request->buffers[i].buffer = request->reply + (long)i * kATPMaxData;
        request->buffers[i].dataSize = 0;
    }
    // The room holds a request for lines for 7 seconds and ignores repeats meanwhile, so repeating every
    // 3 seconds costs one or two small packets and brings a lost answer back quickly.
    error = ATPSend(&request->block, gRoom, kUserBytes, (Ptr)request->request, end - request->request,
                    request->buffers, request->packets, true, 3, 5);
    request->running = error == noErr;
    request->started = Ticks();
    if (error != noErr) {
        gStats.failures++;
        SayNumber("The driver refused a request: ", error);
    }
}

// Whether a request has ended since the last look. The data of its packets is then moved together.
static Boolean Ended(Request *request, OSErr *error, long *size) {
    short i;
    if (!request->running) return false;
    if (request->block.ioResult == kCallRunning) {
        if (Ticks() - request->started > kStuckTicks) {
            gStats.stuck++;
            SayNumber("A call is stuck. Ending it gave ", ATPKill(&request->block));
            request->started = Ticks();
        }
        return false;
    }
    request->running = false;
    *error = request->block.ioResult;
    *size = 0;
    if (*error == noErr) {
        for (i = 0; i < request->block.responseCount && i < request->packets; i++) {
            short count = request->buffers[i].dataSize;
            if (count < 0 || count > kATPMaxData) break;
            BlockMove(request->buffers[i].buffer, request->reply + *size, count);
            *size += count;
        }
        if (*size < 2) *error = paramErr;
    }
    return true;
}

static void Kill(Request *request) {
    long limit = Ticks() + 5 * kTicksPerSecond;
    if (!request->running) return;
    ATPKill(&request->block);
    while (request->block.ioResult == kCallRunning && Ticks() < limit) SystemTask();
    if (request->block.ioResult == kCallRunning) Say("A request did not end.");
    request->running = false;
}

static unsigned char *Begin(Request *request, short type) {
    return PutLong(PutShort(request->request, type), gSession);
}

static void StartLogin(void) {
    unsigned char *to = PutShort(gLogin.request, kRequestLogin);
    short i;
    to = PutShort(to, kProtocolVersion);
    to = PutShort(to, 0);
    to = PutName(to, gSettings.nickname);
    *to++ = 0;
    // Machine, system, zone, machine name and speed, which a room only shows.
    for (i = 0; i < 4 + 4 + 33 + 33 + 4; i++) *to++ = 0;
    Start(&gLogin, to);
}

static void StartPoll(void) {
    unsigned char *to = Begin(&gPoll, kRequestLines);
    *to++ = 1;  // Wait for a new line
    *to++ = 0;
    Start(&gPoll, PutLong(to, gLastLine));
    gStats.polls++;
}

static void StartMessage(const Text *text) {
    unsigned char *to = PutShort(Begin(&gSend, kRequestMessage), kLineMessage);
    to = PutShort(to, text->length);
    BlockMove((Ptr)text->text, (Ptr)to, text->length);
    Start(&gSend, to + text->length);
}

static void Lost(const char *why) {
    Say(why);
    gLoggedIn = false;
    gNextTry = Ticks() + 2 * kTicksPerSecond;
}

// MARK: - What the room says

// Reads `M <name> <number>` and checks the number against the last one of that probe.
static void Check(const unsigned char *text, short length) {
    char name[32];
    short at = 2, size = 0, i;
    long number = 0;
    if (length < 5 || text[0] != 'M' || text[1] != ' ') return;
    while (at < length && text[at] != ' ' && size < 31) name[size++] = text[at++];
    name[size] = 0;
    // Anyone in the room can write such a line. A number that no probe reaches in practice is not one.
    for (at++; at < length && text[at] >= '0' && text[at] <= '9'; at++) {
        if (number > 99999999) return;
        number = number * 10 + text[at] - '0';
    }
    for (i = 0; i < kMaxPeers; i++) {
        Peer *peer = &gPeers[i];
        short j = 0;
        if (peer->name[0] == 0) {
            BlockMove(name, peer->name, size + 1);
            peer->last = number;
            return;
        }
        while (name[j] && name[j] == peer->name[j]) j++;
        if (name[j] != peer->name[j]) continue;
        if (number <= peer->last) {
            gStats.repeats++;
        } else {
            gStats.gaps += number - peer->last - 1;
            peer->last = number;
        }
        return;
    }
}

static void ReadLines(const unsigned char *reply, long size) {
    const unsigned char *at = reply + 4, *end = reply + size;
    short count = size >= 4 ? GetShort(reply + 2) : 0;
    while (count-- > 0 && end - at >= kLineHeader) {
        unsigned short length = GetShort(at + 16);
        const unsigned char *text = at + kLineHeader;
        if (length > end - text) break;
        gLastLine = GetLong(at);
        if (GetShort(at + 8) == kLineMessage) {
            Text line = {{0}, 0};
            gStats.received++;
            Check(text, length);
            AddBytes(&line, text, length);
            Show(&line);
        }
        at = text + length;
    }
}

// MARK: - Turns of the event loop

static void Report(void) {
    Text text = {{0}, 0};
    Add(&text, "R ");
    AddBytes(&text, gSettings.nickname + 1, gSettings.nickname[0]);
    AddField(&text, " up=", (Ticks() - gStart) / kTicksPerSecond);
    AddField(&text, " sent=", gStats.sent);
    AddField(&text, " got=", gStats.received);
    AddField(&text, " gaps=", gStats.gaps);
    AddField(&text, " repeats=", gStats.repeats);
    AddField(&text, " failed=", gStats.failures);
    AddField(&text, " stuck=", gStats.stuck);
    AddField(&text, " logins=", gStats.logins);
    AddField(&text, " polls=", gStats.polls);
    AddField(&text, " slowestsend=", gStats.slowestSend);
    AddField(&text, " slowestloop=", gStats.slowestLoop);
    AddField(&text, " free=", gStats.leastFree);
    AddField(&text, " stack=", gStats.leastStack);
    AddField(&text, " zone=", ApplicationLimit() - (long)ApplicationZone());
    AddField(&text, " wne=", gHasWaitNextEvent);
    AddField(&text, " back=", gInBackground);
    AddField(&text, " shown=", TranscriptBottom() > (*gTranscript)->viewRect.top
                                   && TranscriptBottom() <= (*gTranscript)->viewRect.bottom);
    if (gEnding != 0) {
        // The last report, with the last number of each probe that was seen.
        short i;
        AddField(&text, " done=", 1);
        for (i = 0; i < kMaxPeers && gPeers[i].name[0] != 0; i++) {
            Add(&text, " last_");
            Add(&text, gPeers[i].name);
            AddField(&text, "=", gPeers[i].last);
        }
    }
    StartMessage(&text);
}

static void Measure(void) {
    long now = Ticks(), free = FreeMem(), stack = StackSpace();
    if (now - gLastTurn > gStats.slowestLoop) gStats.slowestLoop = now - gLastTurn;
    if (free < gStats.leastFree) gStats.leastFree = free;
    if (stack < gStats.leastStack) gStats.leastStack = stack;
    gLastTurn = now;
}

static void FindRoom(void) {
    Str32 name;
    if (gLookupRunning) {
        if (gLookup.ioResult == kCallRunning) return;
        gLookupRunning = false;
        if (gLookup.ioResult == noErr && ATLookupResult(&gLookup, 0, &gRoom, name)) {
            SayNumber("Found the room on network ", gRoom.network);
            gRoomFound = true;
            gPollFailures = 0;
            return;
        }
        SayNumber("No room yet. The look-up gave ", gLookup.ioResult);
        gNextTry = Ticks() + 3 * kTicksPerSecond;
    } else if (Ticks() >= gNextTry) {
        ATMakeEntity(gEntity, "\pTest Room", "\pGlobalTalk Chat ATP 2", "\p*");
        gLookupRunning = ATLookupStart(&gLookup, gEntity, gResults, sizeof gResults, 1) == noErr;
        if (!gLookupRunning) gNextTry = Ticks() + 3 * kTicksPerSecond;
    }
}

static void Turn(void) {
    long now = Ticks(), size;
    OSErr error;
    const unsigned char *reply;

    Measure();
    if (gLog != 0 && now >= gNextFlush) {
        FlushVol(NULL, 0);
        gNextFlush = now + 60 * kTicksPerSecond;
    }
    if (!gRoomFound) {
        FindRoom();
        return;
    }

    if (Ended(&gLogin, &error, &size)) {
        reply = (const unsigned char *)gLogin.reply;
        if (error == noErr && GetShort(reply) == 0 && size >= 16) {
            gSession = GetLong(reply + 4);
            gLoggedIn = true;
            gStats.logins++;
            gPollFailures = 0;
            if (gStats.logins == 1) gNextSend = gNextReport = now + 5 * kTicksPerSecond;
            Say("Logged in.");
        } else {
            gStats.failures++;
            SayNumber("Could not log in: ", error != noErr ? error : (short)GetShort(reply));
            gNextTry = now + 3 * kTicksPerSecond;
            gRoomFound = false;
        }
    }
    if (Ended(&gPoll, &error, &size)) {
        reply = (const unsigned char *)gPoll.reply;
        if (error != noErr) {
            gStats.failures++;
            SayNumber("A request for lines failed: ", error);
            if (++gPollFailures >= 3) {
                Lost("The room is gone.");
                gRoomFound = false;
            }
        } else if (GetShort(reply) == kErrorSession) {
            if (gLoggedIn) Lost("The room ended the session.");
        } else {
            gPollFailures = 0;
            ReadLines(reply, size);
        }
    }
    if (Ended(&gSend, &error, &size)) {
        if (now - gSend.started > gStats.slowestSend) gStats.slowestSend = now - gSend.started;
        reply = (const unsigned char *)gSend.reply;
        if (error != noErr) {
            // It may have arrived or not, so the same number is sent again.
            gStats.failures++;
            SayNumber("A message failed: ", error);
        } else if (GetShort(reply) != 0) {
            gStats.failures++;
            SayNumber("The room refused a message: ", (short)GetShort(reply));
            if (GetShort(reply) == kErrorSession && gLoggedIn) Lost("The room ended the session.");
        } else if (gReportDue) {
            gReportDue = false;
            if (gReportIsLast) {
                gQuit = true;
                return;
            }
        } else {
            gStats.sent++;
            gNumber++;
        }
    }
    if (Ended(&gUsers, &error, &size) && error != noErr) gStats.failures++;

    if (!gRoomFound) return;
    if (!gLoggedIn) {
        if (!gLogin.running && !gPoll.running && !gSend.running && !gUsers.running && now >= gNextTry) StartLogin();
        return;
    }
    if (!gPoll.running) StartPoll();
    if (!gSend.running) {
        if (gEnding != 0) {
            // Messages of others that are on their way still count.
            if (now - gEnding > 15 * kTicksPerSecond) {
                gReportDue = gReportIsLast = true;
                Report();
            }
        } else if (now - gStart > gSettings.minutes * 60 * kTicksPerSecond) {
            gEnding = now;
        } else if (now >= gNextReport) {
            gReportDue = true;
            gNextReport = now + 60 * kTicksPerSecond;
            Report();
        } else if (gReportDue) {
            Report();
        } else if (now >= gNextSend) {
            Text text = {{0}, 0};
            Add(&text, "M ");
            AddBytes(&text, gSettings.nickname + 1, gSettings.nickname[0]);
            AddField(&text, " ", gNumber);
            Add(&text, " The quick brown fox jumps over the lazy dog.");
            gNextSend = now + gSettings.interval * kTicksPerSecond;
            StartMessage(&text);
        }
    }
    if (!gUsers.running && now >= gNextUsers) {
        gNextUsers = now + 30 * kTicksPerSecond;
        Start(&gUsers, PutShort(Begin(&gUsers, kRequestUsers), 1));
    }
}

// MARK: - Starting and quitting

static Boolean HasTrap(short trap) {
    // An unknown trap has the address of `_Unimplemented` (Inside Macintosh: Operating System Utilities, "Trap Manager").
    return GetToolTrapAddress(trap) != GetToolTrapAddress(0xA89F);
}

static void ReadSettings(void) {
    // The program's own name holds them, so that a test can set them by naming the file: nickname, minutes
    // and seconds between two messages, such as `Ada 60 5`. `CurApName` is a Pascal string at 0x910
    // (Inside Macintosh, Volume II, p. 58).
    const unsigned char *name = (const unsigned char *)0x910;
    short i, word = 0;
    gSettings.nickname[0] = 0;
    gSettings.minutes = gSettings.interval = 0;
    for (i = 1; i <= name[0] && i < 32; i++) {
        long *number = word == 1 ? &gSettings.minutes : &gSettings.interval;
        if (name[i] == ' ') word++;
        else if (word == 0) gSettings.nickname[++gSettings.nickname[0]] = name[i];
        else if (word < 3 && name[i] >= '0' && name[i] <= '9') *number = *number * 10 + name[i] - '0';
    }
    if (gSettings.minutes == 0) gSettings.minutes = 60;
    if (gSettings.interval == 0) gSettings.interval = 5;
}

static void OpenLog(void) {
    Create("\pProbe Log", 0, 'ttxt', 'TEXT');
    if (FSOpen("\pProbe Log", 0, &gLog) != noErr) gLog = 0;
    else SetFPos(gLog, fsFromLEOF, 0);
}

static void MakeWindow(void) {
    Rect bounds, text;
    bounds.left = 20;
    bounds.top = 60;
    bounds.right = bounds.left + kWindowWidth;
    bounds.bottom = bounds.top + kWindowHeight;
    gWindow = NewWindow(NULL, &bounds, "\pChat Probe", true, noGrowDocProc, (WindowPtr)-1, false, 0);
    SetPort(gWindow);
    TextFont(1);  // The application font, Geneva
    TextSize(9);
    text = gWindow->portRect;
    InsetRect(&text, 4, 4);
    gTranscript = TENew(&text, &text);
}

static void HandleEvent(const EventRecord *event) {
    WindowPtr window;
    long choice;
    switch (event->what) {
    case mouseDown:
        switch (FindWindow(event->where, &window)) {
        case inMenuBar:
            choice = MenuSelect(event->where);
            if (choice != 0) gQuit = true;
            HiliteMenu(0);
            break;
        case inSysWindow: SystemClick((EventRecord *)event, window); break;
        case inDrag: DragWindow(window, event->where, &qd.screenBits.bounds); break;
        }
        break;
    case keyDown:
        if ((event->modifiers & cmdKey) != 0 && (event->message & charCodeMask) == 'q') gQuit = true;
        break;
    case updateEvt:
        BeginUpdate((WindowPtr)event->message);
        EraseRect(&gWindow->portRect);
        TEUpdate(&gWindow->portRect, gTranscript);
        EndUpdate((WindowPtr)event->message);
        break;
    case osEvt:
        // Suspend and resume (Toolbox Essentials, p. 2-60): message type 1, and bit 0 set for resume.
        if ((event->message >> 24 & 0xFF) == 1) gInBackground = (event->message & 1) == 0;
        break;
    }
}

int main(void) {
    MenuHandle menu;
    EventRecord event;

    SetApplLimit((Ptr)(ApplicationLimit() - 8 * 1024));  // More stack than the 8 KB of a small Mac
    MaxApplZone();
    MoreMasters();
    InitGraf(&qd.thePort);
    InitFonts();
    InitWindows();
    InitMenus();
    TEInit();
    InitDialogs(NULL);
    InitCursor();
    FlushEvents(everyEvent, 0);

    menu = NewMenu(1, "\pFile");
    AppendMenu(menu, "\pQuit/Q");
    InsertMenu(menu, 0);
    DrawMenuBar();
    MakeWindow();
    ReadSettings();
    OpenLog();
    gHasWaitNextEvent = HasTrap(0xA860);
    gStats.leastFree = gStats.leastStack = kNever;
    gStart = gLastTurn = Ticks();
    SayNumber("Free memory at the start: ", FreeMem());

    {
        OSErr error = ATOpenDrivers();
        if (error != noErr) {
            SayNumber("AppleTalk is off: ", error);
            gSettings.minutes = 0;
        }
    }
    if (!MakeRequest(&gPoll, 8) || !MakeRequest(&gUsers, 8) || !MakeRequest(&gSend, 1) || !MakeRequest(&gLogin, 1)) {
        Say("Not enough memory.");
        gSettings.minutes = 0;
    }

    while (!gQuit) {
        Boolean got;
        if (gHasWaitNextEvent) {
            got = WaitNextEvent(everyEvent, &event, 6, NULL);
        } else {
            SystemTask();
            got = GetNextEvent(everyEvent, &event);
        }
        if (got) HandleEvent(&event);
        if (gSettings.minutes == 0) continue;  // Only shows what went wrong
        Turn();
    }

    // The drivers must be done with our memory before it goes away.
    if (gLookupRunning) ATLookupKill(&gLookup);
    Kill(&gPoll);
    Kill(&gUsers);
    Kill(&gSend);
    Kill(&gLogin);
    if (gLoggedIn) {
        long limit = Ticks() + 5 * kTicksPerSecond;
        Start(&gLogin, Begin(&gLogin, kRequestLogout));
        while (gLogin.running && gLogin.block.ioResult == kCallRunning && Ticks() < limit) SystemTask();
        Kill(&gLogin);
    }
    Say("Done.");
    if (gLog != 0) FSClose(gLog);
    FlushVol(NULL, 0);
    // In place of the Finder, the Mac would only start it again. `FinderName` is at 0x2E0.
    while (EqualString((ConstStringPtr)0x910, (ConstStringPtr)0x2E0, false, true)) {
        SystemTask();
        GetNextEvent(everyEvent, &event);
    }
    return 0;
}
