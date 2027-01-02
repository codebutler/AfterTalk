// ChatWindow.c
// The window with a conversation: what was said, a field to write in, and the people in the room. A direct
// conversation with one person has a window of its own, without the list of people.
//
// References:
// - Inside Macintosh: Text, Chapter 2 "TextEdit"
// - Inside Macintosh: Macintosh Toolbox Essentials, Chapters 4 "Window Manager" and 5 "Control Manager"
// - Inside Macintosh: More Macintosh Toolbox, Chapter 4 "List Manager"

#include "Chat.h"

enum {
    kWidth = 490, kHeight = 260,
    kMinWidth = 330, kMinHeight = 140,
    kPeopleWidth = 160,
    kInputHeight = 31,           // Two lines of text
    kMargin = 4,
    kStyleButton = 15,           // B, I and U, side by side with one line between two
    kPaletteIcon = 0,            // The first emoji, a smiling face
    kZoomWindow = 8,             // A document window with a zoom box (Toolbox Essentials, p. 4-9)
    // TextEdit stops at 32,767 characters, and at as many dots from top to bottom. What the room sends at once is
    // much less, as `kMaxNames` limits how long it can become here.
    kTranscriptLimit = 18000, kTranscriptKept = 13000,
    kLineLimit = 1800,
    kRunLimit = 4000,            // Changes of font or style: letters and emoji in turn make one for each character
    kMaxNames = 20,              // Emoji without a picture in one line. 500 names keep a 68000 busy for more than a minute
    kGuestWindows = 4,           // Direct windows that other people's messages have opened
    kKnownLines = 60,            // At the end of the transcript, which can be answered
    kPictureLine = 0xCA,         // A space that is the whole line below a picture (MacRoman for U+00A0)
    kSpareMemory = 40 * 1024L,   // A new window must leave this much
};

// What a line of the transcript is, for those that can be answered.
typedef struct {
    unsigned long number;        // 0 for all others
    Str31 name;                  // Who wrote it, perhaps cut
    unsigned long file;          // The event of a file that can be saved, or 0
} KnownLine;

typedef struct Chat {
    struct Chat *next;
    WindowPtr window;
    Connection *connection;
    long person;                 // 0 for the room
    Str255 title;                // The name of the room or the person, in MacRoman
    TEHandle transcript, input;
    Boolean isUnread;            // A direct message came while the window was not in front
    Boolean isFromOther;         // Another person's message opened it
    KnownLine lines[kKnownLines];  // In turn
    short newestLine;            // Its place in `lines`
    KnownLine answered;          // What the next message is a reply to
    Look look;                   // Chosen for what is typed next
    short lookPlace;             // If the insertion point is still there
    Look shownLook;              // By the buttons
    Boolean writes;              // Typing goes to the input. Otherwise text in the transcript is selected
    ControlHandle bar;
    ListHandle people;           // Only in a room's window
} Chat;

static const ConstStringPtr kSaveWord = "\pSave";

static Chat *gFirst;
static short gOpened;            // To stagger the windows
static Chat *gTracking;          // During a click in the scroll bar

static Chat *ChatOf(WindowPtr window) {
    Chat *chat = gFirst;
    while (chat != NULL && chat->window != window) chat = chat->next;
    return window == NULL ? NULL : chat;
}

Boolean IsChatWindow(WindowPtr window) { return ChatOf(window) != NULL; }

static Chat *FindChat(const Connection *connection, long person) {
    Chat *chat = gFirst;
    while (chat != NULL && (chat->connection != connection || chat->person != person)) chat = chat->next;
    return chat;
}

// MARK: - Layout

typedef struct { Rect transcript, bar, people, input, styles, palette; } Layout;

static void MakeLayout(const Chat *chat, Layout *to) {
    Rect all = chat->window->portRect;
    short split = all.bottom - kInputHeight;
    short right = chat->person == 0 ? all.right - kPeopleWidth : all.right;
    SetRect(&to->transcript, 0, 0, right - kScrollBarWidth - 1, split - 1);
    SetRect(&to->bar, right - kScrollBarWidth - 1, -1, right, split);
    SetRect(&to->people, right, 0, all.right - kScrollBarWidth, split - 1);
    // The grow box is in the corner, and the line above it goes on across the window.
    SetRect(&to->styles, 0, split + 1, 3 * (kStyleButton - 1) + 1, split + 1 + kStyleButton);
    OffsetRect(&to->styles, all.right - kScrollBarWidth - 2 - to->styles.right, 0);
    SetRect(&to->input, 0, split, to->styles.left - 2, all.bottom);
    // Above the grow box.
    SetRect(&to->palette, all.right - kScrollBarWidth, split + 1, all.right, split + 1 + kEmojiDots + 2);
}

static short LineHeight(void) {
    FontInfo font;
    GetFontInfo(&font);
    return font.ascent + font.descent + font.leading;
}

static void PlaceText(TEHandle text, const Rect *frame, short line) {
    Rect inner = *frame;
    short top = (*text)->destRect.top - (*text)->viewRect.top;
    InsetRect(&inner, kMargin, kMargin - 1);
    // Whole lines only, so that none is cut in half.
    inner.bottom = inner.top + (inner.bottom - inner.top) / line * line;
    (*text)->viewRect = inner;
    OffsetRect(&inner, 0, top);
    (*text)->destRect = inner;
    TECalText(text);
}

// MARK: - Scrolling

static short VisibleLines(const Chat *chat) {
    Rect view = (*chat->transcript)->viewRect;
    return (view.bottom - view.top) / LineHeight();
}

static short LastPosition(const Chat *chat) {
    short hidden = (*chat->transcript)->nLines - VisibleLines(chat);
    return hidden > 0 ? hidden : 0;
}

static short Position(const Chat *chat) {
    return ((*chat->transcript)->viewRect.top - (*chat->transcript)->destRect.top) / LineHeight();
}

static void ScrollTo(Chat *chat, short line) {
    short last = LastPosition(chat);
    short distance;
    if (line > last) line = last;
    if (line < 0) line = 0;
    distance = (Position(chat) - line) * LineHeight();
    if (distance != 0) {
        TEScroll(0, distance, chat->transcript);
        DrawPictures(chat->transcript);
    }
    SetControlMaximum(chat->bar, last);
    SetControlValue(chat->bar, line);
}

static pascal void ScrollStep(ControlHandle bar, short part) {
    short page = VisibleLines(gTracking) - 1;
    short line = GetControlValue(bar);
    switch (part) {
    case inUpButton: line--; break;
    case inDownButton: line++; break;
    case inPageUp: line -= page; break;
    case inPageDown: line += page; break;
    default: return;
    }
    ScrollTo(gTracking, line);
}

// MARK: - Opening and closing

static Chat *OpenChat(Connection *connection, long person, ConstStringPtr title, Boolean inFront) {
    Chat *chat;
    Rect bounds, screen = qd.screenBits.bounds;
    Layout layout;
    WindowPtr behind = inFront || FrontWindow() == NULL ? (WindowPtr)-1 : FrontWindow();
    short line, step = gOpened++ % 4;

    if (FreeMem() < kSpareMemory || (chat = (Chat *)NewPtr(sizeof *chat)) == NULL) return NULL;
    Clear(chat, sizeof *chat);
    SetRect(&bounds, 0, 0, person == 0 ? kWidth : kWidth - kPeopleWidth, person == 0 ? kHeight : kHeight - 80);
    OffsetRect(&bounds, 10 + step * 14, 44 + step * 20);
    // Away from the room's window, as it can open behind that one.
    if (person != 0) OffsetRect(&bounds, screen.right - 20 - step * 28 - bounds.right, screen.bottom - 10 - step * 40 - bounds.bottom);
    if (bounds.right > screen.right - 6) bounds.right = screen.right - 6;
    if (bounds.bottom > screen.bottom - 6) bounds.bottom = screen.bottom - 6;
    chat->window = gHasColor
        ? NewCWindow(NULL, &bounds, title, false, kZoomWindow, behind, true, 0)
        : NewWindow(NULL, &bounds, title, false, kZoomWindow, behind, true, 0);
    if (chat->window == NULL) {
        DisposePtr((Ptr)chat);
        return NULL;
    }
    chat->connection = connection;
    chat->person = person;
    CopyString(chat->title, title, 255);
    chat->writes = true;
    chat->lookPlace = -1;
    SetPort(chat->window);
    TextFont(kGeneva);
    TextSize(kGlyphSize);
    line = LineHeight();
    MakeLayout(chat, &layout);
    chat->transcript = TEStyleNew(&layout.transcript, &layout.transcript);
    chat->input = TEStyleNew(&layout.input, &layout.input);
    chat->bar = NewControl(chat->window, &layout.bar, "\p", true, 0, 0, 0, scrollBarProc, 0);
    if (person == 0) chat->people = NewPeopleList(chat->window, &layout.people, connection);
    chat->next = gFirst;
    gFirst = chat;
    if (chat->transcript == NULL || chat->input == NULL || chat->bar == NULL
        || (person == 0 && chat->people == NULL)) {
        CloseChatWindow(chat->window);
        return NULL;
    }
    PlaceText(chat->transcript, &layout.transcript, line);
    PlaceText(chat->input, &layout.input, line);
    TEAutoView(true, chat->input);
    ShowColorEmoji(chat->transcript);
    ShowColorEmoji(chat->input);
    AcceptDrops(chat->window);
    ShowWindow(chat->window);
    return chat;
}

void OpenRoomWindow(ConstStringPtr room, ATAddress address) {
    Connection *connection;
    WindowPtr window = FindRoomWindow(room);
    if (window != NULL) {
        // The window stays, with what was said and what is being written.
        JoinAgain(WindowConnection(window), address);
        SelectWindow(window);
        return;
    }
    connection = OpenConnection(room, address);
    if (connection != NULL && OpenChat(connection, 0, room, true) != NULL) return;
    if (connection != NULL) LeaveRoom(connection);
    Tell("\pThere is not enough memory for another room.", "\p Close a window and try again.");
}

WindowPtr FindRoomWindow(ConstStringPtr room) {
    Chat *chat;
    for (chat = gFirst; chat != NULL; chat = chat->next) {
        if (chat->person != 0) continue;
        if (room[0] == 0 || EqualString(RoomName(chat->connection), room, false, true)) return chat->window;
    }
    return NULL;
}

Connection *WindowConnection(WindowPtr window) { return ChatOf(window)->connection; }

TEHandle WindowTranscript(WindowPtr window) { return ChatOf(window)->transcript; }

static void Destroy(Chat *chat) {
    Chat **link = &gFirst;
    ClosePalette();  // It can be for this window
    while (*link != chat) link = &(*link)->next;
    *link = chat->next;
    SetPort(chat->window);
    StopDrops(chat->window);
    if (chat->transcript != NULL) {
        RemovePictures(chat->transcript);
        TEDispose(chat->transcript);
    }
    if (chat->input != NULL) TEDispose(chat->input);
    if (chat->people != NULL) LDispose(chat->people);
    DisposeWindow(chat->window);  // And its scroll bar
    DisposePtr((Ptr)chat);
}

void CloseChatWindow(WindowPtr window) {
    Chat *chat = ChatOf(window), *other, *next;
    Connection *connection = chat->connection;
    if (chat->person == 0) {
        // Leaving the room also ends the direct conversations in it.
        for (other = gFirst; other != NULL; other = next) {
            next = other->next;
            if (other != chat && other->connection == connection) Destroy(other);
        }
        LeaveRoom(connection);
    }
    Destroy(chat);
}

void CloseAllChatWindows(void) {
    Chat *chat;
    while (gFirst != NULL) {
        // Room windows, which take the others along.
        for (chat = gFirst; chat->person != 0 && chat->next != NULL;) chat = chat->next;
        CloseChatWindow(chat->window);
    }
}

// MARK: - Adding lines

// A line for the transcript, which goes in piece by piece.
typedef struct {
    Chat *chat;
    GlyphLine glyphs;
    GrafPtr port;
    short start, end, position;      // The selection, and what is at the top
    Boolean follows;
} ChatLine;

static short StyleRuns(TEHandle field) {
    TEStyleHandle styles = TEGetStyleHandle(field);
    return styles == NULL ? 0 : (*styles)->nRuns;
}

static Boolean IsFull(TEHandle field) {
    return (*field)->teLength > kTranscriptLimit || (*field)->nLines > kLineLimit || StyleRuns(field) > kRunLimit;
}

// Whether something else begins after this character. The empty lines below a picture belong to it.
static Boolean IsNewLine(TEPtr field, short at) {
    const unsigned char *text = (const unsigned char *)*field->hText;
    return text[at] == '\r' && (at + 1 >= field->teLength || text[at + 1] != kPictureLine);
}

// Takes the oldest lines away, so that the next one has room.
static void CutOldLines(Chat *chat) {
    Boolean hasManyRuns = StyleRuns(chat->transcript) > kRunLimit;
    TEPtr text = *chat->transcript;
    short cut = hasManyRuns ? text->teLength / 2 : 0, selected, end;
    if (text->nLines > kLineLimit) cut = text->lineStarts[text->nLines - kLineLimit * 3 / 4];
    if (text->teLength > kTranscriptLimit && cut < text->teLength - kTranscriptKept) cut = text->teLength - kTranscriptKept;
    if (cut == 0) return;
    while (cut < text->teLength && !IsNewLine(text, cut)) cut++;
    if (cut < text->teLength) cut++;
    selected = text->selStart - cut;
    end = text->selEnd - cut;
    TESetSelect(0, cut, chat->transcript);
    TEDelete(chat->transcript);
    MovePictures(chat->transcript, cut);
    TESetSelect(selected > 0 ? selected : 0, end > 0 ? end : 0, chat->transcript);
}

static void BeginLine(Chat *chat, ChatLine *line) {
    chat->newestLine = (chat->newestLine + 1) % kKnownLines;
    chat->lines[chat->newestLine].number = 0;
    chat->lines[chat->newestLine].file = 0;
    GetPort(&line->port);
    SetPort(chat->window);
    line->chat = chat;
    // Whoever reads further up stays there.
    line->position = Position(chat);
    line->follows = line->position >= LastPosition(chat);
    if (IsFull(chat->transcript)) {
        short before = (*chat->transcript)->nLines;
        CutOldLines(chat);
        line->position -= before - (*chat->transcript)->nLines;
    }
    line->start = (*chat->transcript)->selStart;
    line->end = (*chat->transcript)->selEnd;
    TESetSelect(32767, 32767, chat->transcript);
    BeginGlyphs(&line->glyphs, chat->transcript);
    line->glyphs.names = kMaxNames;
    // Between two lines and not after each, because TextEdit doesn't count an empty line at the end.
    if ((*chat->transcript)->teLength > 0) AddText(&line->glyphs, "\p\r" + 1, 1, 0);
}

static void EndLine(ChatLine *line) {
    EndGlyphs(&line->glyphs);
    TESetSelect(line->start, line->end, line->chat->transcript);
    ScrollTo(line->chat, line->follows ? 32767 : line->position);
    DrawPictures(line->chat->transcript);
    SetPort(line->port);
}

// What somebody wrote, in its styles and with `face`, and with the web addresses in it underlined.
static void AddWords(ChatLine *line, const unsigned char *text, short length, const unsigned char *styles, Look face) {
    Boolean hasLinks = CanOpenLinks();
    short at = 0, start = 0, end = 0;    // Of the next address
    short until = 0, left = styles == NULL ? 0 : *styles++;
    Look look = 0;
    if (left > kMaxStretches) left = kMaxStretches;
    while (at < length) {
        short stop;
        while (at >= until) {
            long size = length;
            look = 0;
            if (left-- > 0) {
                size = styles[0] << 8 | styles[1];
                look = styles[2] & (kFaces | kColors);
                if ((look & kColors) == (kLinkLook & kColors)) look &= kFaces;
                styles += 3;
            }
            until = size > length - at ? length : at + size;
        }
        if (at >= end && !(hasLinks && FindLink(text, length, end, &start, &end))) start = end = length;
        stop = at < start ? start : end;
        if (stop > until) stop = until;
        AddText(&line->glyphs, text + at, stop - at, face | (at < start ? look : (look & kFaces) | kLinkLook));
        at = stop;
    }
}

static void AddString(ChatLine *line, ConstStringPtr text, Look look) {
    AddText(&line->glyphs, text + 1, text[0], look);
}

static void AddGray(ChatLine *line, ConstStringPtr text) { AddString(line, text, kGrayLook); }

// What a reply answers, in front of its words.
static void AddQuote(ChatLine *line, const ChatEvent *event) {
    if (event->quote[0] == 0) return;
    AddGray(line, "\p(to ");
    AddGray(line, event->quote);
    AddGray(line, "\p) ");
}

static void AddTime(ChatLine *line, unsigned long time) {
    Str255 roman;
    unsigned char text[64];
    IUTimeString(time, false, roman);
    AppendString(roman, "\p  ", 255);
    AddText(&line->glyphs, text, RomanToText(roman + 1, roman[0], text, sizeof text), kGrayLook);
}

static void AddFileName(ChatLine *line, const ChatEvent *event) {
    AddText(&line->glyphs, "\p\342\200\234" + 1, 3, kGrayLook);
    AddText(&line->glyphs, event->text, event->length, kGrayLook);
    AddText(&line->glyphs, "\p\342\200\235" + 1, 3, kGrayLook);
}

// The words to click have the look of a web address, which no message can have.
static void AddOffer(ChatLine *line, const ChatEvent *event, Boolean canSave) {
    Str31 size;
    AddGray(line, (event->flags & kEventIsMine) != 0 ? "\p offers the file " : "\p wants to send you the file ");
    AddFileName(line, event);
    GetSizeText(event->fileSize, size);
    AddGray(line, "\p, ");
    AddGray(line, size);
    AddGray(line, "\p.");
    if (!canSave) return;
    AddGray(line, "\p  ");
    AddString(line, kSaveWord, kLinkLook);
    AddGray(line, "\p  ");
    AddString(line, "\pDecline", kLinkLook);
}

static void AddFileStep(ChatLine *line, const ChatEvent *event, FileNews news) {
    switch (event->step) {
    case kFileAccepted: AddGray(line, "\p accepted the file "); break;
    case kFileArrived: AddGray(line, "\p has received the file "); break;
    default: AddGray(line, news == kFileWasAccepted ? "\p stopped the file " : "\p declined or took back the file ");
    }
    AddFileName(line, event);
    AddGray(line, "\p.");
}

void ShowEvent(Connection *connection, const ChatEvent *event, FileNews news) {
    long person = event->to == 0 ? 0 : event->flags & kEventIsMine ? event->to : event->from;
    Chat *chat = FindChat(connection, person), *other;
    short windows = 0;
    ChatLine line;
    Str255 words;
    Boolean isPicture = event->kind == kEventPicture;
    Boolean isTalk = event->kind == kEventMessage || event->kind == kEventAction || isPicture
        || event->kind == kEventFile;
    Boolean isShown = isPicture && event->width > 0 && event->width <= kMaxPictureWidth && event->height > 0
        && event->height <= kMaxPictureHeight;
    short lines = 0, i;
    // What calls the person by name is easy to find.
    Look face = event->flags & kEventMentionsMe ? bold : normal;

    if (chat == NULL && person != 0 && isTalk) {
        // What the person wrote in a window that is closed by now.
        if (event->flags & kEventIsMine) return;
        for (other = gFirst; other != NULL; other = other->next) windows += other->isFromOther;
        if (windows < kGuestWindows) {
            NameToRoman(event->name, words);
            chat = OpenChat(connection, person, words, false);
            if (chat != NULL) chat->isFromOther = true;
        }
    }
    if (chat == NULL) chat = FindChat(connection, 0);
    if (chat == NULL) return;
    if (event->kind >= kEventCame && event->kind <= kEventLost && !gSettings.showsPresence) return;
    if (event->kind < kEventMessage || event->kind > kEventFileStep) return;  // From a later version of the protocol
    if (chat->person != person && !isTalk && (event->flags & kEventIsMine) != 0) return;

    BeginLine(chat, &line);
    // In the room's window, a message to one person can't be answered.
    if (event->kind == kEventFile) {
        if (news == kFileIsKnown && (event->flags & kEventIsMine) == 0) chat->lines[chat->newestLine].file = event->number;
    } else if (isTalk && person == chat->person) {
        chat->lines[chat->newestLine].number = event->number;
        CopyString(chat->lines[chat->newestLine].name, event->name, 31);
    }
    if (event->kind != kEventNote) AddTime(&line, event->time);
    switch (event->kind) {
    case kEventMessage: case kEventPicture:
        AddString(&line, event->name, bold);
        // There is no window for it: too many are open, or memory is short.
        if (person != chat->person) AddString(&line, "\p (only to you)", bold);
        AddString(&line, "\p: ", bold);
        AddQuote(&line, event);
        if (!isPicture) AddWords(&line, event->text, event->length, event->styles, face);
        else if (!isShown) AddText(&line.glyphs, event->text, event->length, kGrayLook);
        else lines = PictureLines(chat->transcript, event->height);
        break;
    case kEventAction:
        AddString(&line, event->name, italic);
        AddString(&line, "\p ", italic);
        AddQuote(&line, event);
        AddWords(&line, event->text, event->length, event->styles, italic | face);
        break;
    case kEventCame: case kEventLeft: case kEventLost:
        AddGray(&line, event->name);
        AddGray(&line, event->kind == kEventCame ? "\p came in"
                : event->kind == kEventLeft ? "\p left" : "\p lost the connection");
        break;
    case kEventReaction: case kEventReactionBack:
        AddGray(&line, event->name);
        if (person != chat->person) AddGray(&line, "\p (only to you)");
        AddGray(&line, event->kind == kEventReaction ? "\p reacted " : "\p took back ");
        AddText(&line.glyphs, event->text, event->length, kGrayLook);
        if (event->kind == kEventReactionBack) break;
        AddGray(&line, "\p to ");
        AddGray(&line, event->quote);
        break;
    case kEventFile:
        AddString(&line, event->name, bold);
        AddOffer(&line, event, news == kFileIsKnown && (event->flags & kEventIsMine) == 0);
        break;
    case kEventFileStep:
        AddGray(&line, event->name);
        AddFileStep(&line, event, news);
        break;
    case kEventNote:
        AddText(&line.glyphs, event->text, event->length, kGrayLook);
        break;
    }
    if (lines > 0) {
        short start;
        EndGlyphs(&line.glyphs);
        start = (*chat->transcript)->teLength;
        for (i = 0; i < lines; i++) AddText(&line.glyphs, "\p\r\302\240" + 1, 3, 0);
        EndGlyphs(&line.glyphs);
        // Each of its lines has two characters, and the first of all is the end of the line before. Without memory,
        // some are not there.
        if ((*chat->transcript)->teLength == start + 2 * lines) {
            AddPicture(connection, chat->transcript, event->number, start + 1, event->width, event->height);
        }
    }
    EndLine(&line);
    if (isTalk && !event->isOld && (event->flags & kEventIsMine) == 0) {
        if (person != 0 && chat->person == person && !chat->isUnread && chat->window != FrontWindow()) {
            CopyString(words, event->name, 63);
            AppendString(words, "\p wrote to you in another window.", 255);
            ShowNote(connection, 0, words);
            chat->isUnread = true;
        }
        Notify();
        if ((event->flags & kEventMentionsMe) && !gInBackground && gSettings.playsSound && chat->window != FrontWindow()) {
            SysBeep(5);
        }
        if (event->kind != kEventFile) Speak(event);
    }
}

void ShowNote(Connection *connection, long person, ConstStringPtr text) {
    Chat *chat = FindChat(connection, person);
    ChatLine line;
    if (chat == NULL) chat = FindChat(connection, 0);
    if (chat == NULL) return;
    BeginLine(chat, &line);
    AddGray(&line, text);
    EndLine(&line);
}

void ShowPeople(Connection *connection) {
    Chat *chat = FindChat(connection, 0);
    if (chat != NULL) UpdatePeopleList(chat->people);
}

// Says in the title what is going on, as there is no other place for it.
static void UpdateTitle(Chat *chat) {
    Str255 title, name;
    CopyString(title, chat->title, 255);
    if (chat->answered.number != 0) {
        NameToRoman(chat->answered.name, name);
        AppendString(title, "\p (reply to ", 255);
        AppendString(title, name, 255);
        AppendString(title, "\p)", 255);
    }
    // The room's window has a list for it.
    if (chat->person != 0 && IsTyping(chat->connection, chat->person, true)) AppendString(title, "\p (typing)", 255);
    GetProgress(chat->connection, chat->person, name);
    if (chat->person != 0 && name[0] != 0) {
        AppendString(title, "\p (", 255);
        AppendString(title, name, 255);
        AppendString(title, "\p)", 255);
    }
    SetWTitle(chat->window, title);
}

void ShowTyping(Connection *connection, long person) {
    Chat *chat = FindChat(connection, 0);
    if (chat != NULL) UpdatePerson(chat->people, person);
    chat = FindChat(connection, person);
    if (chat != NULL) UpdateTitle(chat);
}

void ShowProgress(Connection *connection, long person) {
    Chat *chat = FindChat(connection, person);
    if (chat != NULL) UpdateTitle(chat);
}

// MARK: - Direct conversations

// The selected person, if messages can go only to them.
static Boolean SelectedPerson(const Chat *chat, Person *person) {
    Cell cell;
    SetPt(&cell, 0, 0);
    return chat != NULL && chat->people != NULL && LGetSelect(true, &cell, chat->people)
        && GetPerson(chat->connection, cell.v, person) && (person->flags & kPersonTakesDirect) != 0
        && (person->flags & kPersonIsMe) == 0;
}

Boolean CanOpenDirect(WindowPtr window) {
    Person person;
    return SelectedPerson(ChatOf(window), &person);
}

void OpenDirectWindow(WindowPtr window) {
    Chat *chat = ChatOf(window), *direct;
    Person person;
    Str255 title;
    if (!SelectedPerson(chat, &person)) return;
    NameToRoman(person.name, title);
    direct = FindChat(chat->connection, person.id);
    if (direct != NULL) SelectWindow(direct->window);
    else if (OpenChat(chat->connection, person.id, title, true) == NULL) {
        Tell("\pThere is not enough memory for another window.", "\p");
    }
}

// MARK: - Events

// Of the selected letters, or of the next one.
static Look LookNow(const Chat *chat) {
    TEPtr field = *chat->input;
    if (field->selStart == field->selEnd && field->selStart == chat->lookPlace) return chat->look;
    return FieldLook(chat->input, field->selStart, field->selEnd);
}

// What is typed next looks like this, also after an emoji, which has no look.
static void KeepLook(Chat *chat, Look look) {
    chat->look = look;
    chat->lookPlace = (*chat->input)->selStart;
}

static void Insert(Chat *chat, const unsigned char *text, short length) {
    Look look = LookNow(chat);
    InsertText(chat->input, text, length, look);
    KeepLook(chat, look);
}

static void DrawStyleButtons(Chat *chat) {
    static const char letters[] = "BIU";
    Layout layout;
    Rect box;
    short i;
    MakeLayout(chat, &layout);
    chat->shownLook = LookNow(chat);
    box = layout.styles;
    box.right = box.left + kStyleButton;
    for (i = 0; i < 3; i++) {
        Rect inside = box;
        InsetRect(&inside, 1, 1);
        FrameRect(&box);
        EraseRect(&inside);
        TextFace(1 << i);
        MoveTo(box.left + (kStyleButton + 1 - CharWidth(letters[i])) / 2, box.top + 11);
        DrawChar(letters[i]);
        TextFace(normal);
        if ((chat->shownLook & 1 << i) != 0) InvertRect(&inside);
        OffsetRect(&box, kStyleButton - 1, 0);
    }
}

static void DrawLines(Chat *chat) {
    Layout layout;
    MakeLayout(chat, &layout);
    MoveTo(0, layout.input.top - 1);
    LineTo(chat->window->portRect.right, layout.input.top - 1);
    FrameRect(&layout.bar);  // Also when the scroll bar is hidden
    DrawEmoji(kPaletteIcon, layout.palette.left + 1, layout.palette.top + 1);
    DrawStyleButtons(chat);
}

void DrawChatWindow(WindowPtr window) {
    Chat *chat = ChatOf(window);
    RgnHandle old;
    SetPort(window);
    EraseRect(&window->portRect);
    DrawLines(chat);
    TEUpdate(&window->portRect, chat->transcript);
    DrawPictures(chat->transcript);
    TEUpdate(&window->portRect, chat->input);
    UpdateControls(window, window->visRgn);
    if (chat->people != NULL) LUpdate(window->visRgn, chat->people);
    if ((old = NewRgn()) != NULL) {
        // Only the box itself. The Window Manager would also draw the lines of two scroll bars.
        Rect box = window->portRect;
        box.left = box.right - kScrollBarWidth;
        box.top = box.bottom - kScrollBarWidth;
        GetClip(old);
        ClipRect(&box);
        DrawGrowIcon(window);
        SetClip(old);
        DisposeRgn(old);
    }
}

static void FocusText(Chat *chat, Boolean writes) {
    chat->writes = writes;
    TEDeactivate(writes ? chat->transcript : chat->input);
    TEActivate(writes ? chat->input : chat->transcript);
    DrawPictures(chat->transcript);
}

void ActivateChatWindow(WindowPtr window, Boolean active) {
    Chat *chat = ChatOf(window);
    Rect box = window->portRect;
    SetPort(window);
    if (active) {
        chat->isUnread = false;
        FocusText(chat, chat->writes);
    } else {
        TEDeactivate(chat->transcript);
        TEDeactivate(chat->input);
        DrawPictures(chat->transcript);
    }
    // A window in the background shows no scroll bars, as the List Manager does for the people.
    if (active) ShowControl(chat->bar);
    else HideControl(chat->bar);
    if (chat->people != NULL) LActivate(active, chat->people);
    box.left = box.right - kScrollBarWidth;
    box.top = box.bottom - kScrollBarWidth;
    InvalRect(&box);
}

// Tells the others that the person is writing, or has deleted it all.
static void NoteTyping(Chat *chat) { SayTyping(chat->connection, chat->person, (*chat->input)->teLength > 0); }

static Boolean IsLink(short offset, TEHandle transcript) {
    TextStyle style;
    short height, ascent;
    TEGetStyle(offset, &style, &height, &ascent, transcript);
    // No text in a message has this color.
    return style.tsColor.red == 0 && style.tsColor.green == 0 && style.tsColor.blue == 0xCCCC;
}

// Whether it is a web address, and not one of the words after a file.
static Boolean IsAddress(ConstStringPtr link) {
    short start, end;
    return FindLink(link + 1, link[0], 0, &start, &end) && start == 0;
}

// The web address or the word to click at a place in the transcript, if there is one. Between two addresses is always something else.
static Boolean GetLinkAt(Chat *chat, short offset, StringPtr link) {
    TEHandle text = chat->transcript;
    short first = offset, end = offset;
    if (offset >= (*text)->teLength || !IsLink(offset, text)) return false;
    while (first > 0 && end - first < kMaxLink && IsLink(first - 1, text)) first--;
    while (end < (*text)->teLength && end - first < kMaxLink && IsLink(end, text)) end++;
    link[0] = end - first;
    BlockMove(*(*text)->hText + first, (Ptr)link + 1, link[0]);
    return true;
}

// MARK: - Replies and reactions

// What is known of the line at a place in the transcript, or NULL if it is too old.
static const KnownLine *AnyLineAt(const Chat *chat, short offset) {
    TEPtr field = *chat->transcript;
    short after = 0, place;
    for (; offset < field->teLength; offset++) if (IsNewLine(field, offset)) after++;
    if (after >= kKnownLines) return NULL;
    place = chat->newestLine - after;
    return &chat->lines[place < 0 ? place + kKnownLines : place];
}

// Or NULL if nobody can answer it.
static const KnownLine *LineAt(const Chat *chat, short offset) {
    const KnownLine *line = AnyLineAt(chat, offset);
    return line == NULL || line->number == 0 ? NULL : line;
}

// The event of a file whose words are there, or 0.
static unsigned long FileAt(const Chat *chat, short offset) {
    const KnownLine *line = AnyLineAt(chat, offset);
    return line == NULL ? 0 : line->file;
}

// The one where the person clicked, or else the newest message.
static const KnownLine *ChosenLine(const Chat *chat) {
    short i;
    if (chat == NULL) return NULL;
    if (!chat->writes) return LineAt(chat, (*chat->transcript)->selStart);
    for (i = 0; i < kKnownLines; i++) {
        const KnownLine *line = &chat->lines[(chat->newestLine + kKnownLines - i) % kKnownLines];
        if (line->number != 0) return line;
    }
    return NULL;
}

Boolean CanAnswer(WindowPtr window) { return ChosenLine(ChatOf(window)) != NULL; }

// The next message is a reply to `line`, or to none if it is NULL.
static void SetAnswered(Chat *chat, const KnownLine *line) {
    if (line == NULL && chat->answered.number == 0) return;
    if (line != NULL) chat->answered = *line;
    else chat->answered.number = 0;
    UpdateTitle(chat);
}

void ForgetLines(Connection *connection) {
    Chat *chat;
    short i;
    for (chat = gFirst; chat != NULL; chat = chat->next) {
        if (chat->connection != connection) continue;
        for (i = 0; i < kKnownLines; i++) chat->lines[i].number = chat->lines[i].file = 0;
        SetAnswered(chat, NULL);
    }
    ForgetPictures(connection);
    ForgetFiles(connection, true);
}

void Answer(WindowPtr window) {
    Chat *chat = ChatOf(window);
    const KnownLine *line = ChosenLine(chat);
    if (line == NULL) return;
    SetPort(window);
    SetAnswered(chat, line);
    FocusText(chat, true);
}

static void ReactTo(Chat *chat, unsigned long number, short item) {
    // In the order of the menu.
    static const unsigned char emoji[][5] = {
        "\360\237\221\215", "\360\237\221\216", "\360\237\230\202", "\360\237\216\211",
        "\360\237\230\256", "\360\237\230\242", "\360\237\221\200", "\360\237\231\217",
    };
    if (item < 1 || item > (short)(sizeof emoji / sizeof emoji[0])) return;
    if (!SendText(chat->connection, chat->person, number, kPostReaction, emoji[item - 1], 4, NULL)) SysBeep(5);
}

void React(WindowPtr window, short item) {
    Chat *chat = ChatOf(window);
    const KnownLine *line = ChosenLine(chat);
    if (line != NULL) ReactTo(chat, line->number, item);
}

// MARK: - Contextual menus

// A Control-click. This is `PopUpMenuSelect` of the Menu Manager and not the Contextual Menu Manager of Mac OS 8, so
// that it works on every system.
enum { kContextMenu = 200 };
typedef enum { kNoChoice, kOpenLink, kCopyLink, kMessagePerson, kMentionPerson, kCopyPerson, kAnswer, kEditChoice } ContextChoice;  // Edit items follow

static void Offer(MenuHandle menu, unsigned char *choices, ContextChoice choice, ConstStringPtr text, Boolean isEnabled) {
    short item = CountMItems(menu) + 1;
    AppendMenu(menu, text);
    if (isEnabled) EnableItem(menu, item);
    else DisableItem(menu, item);
    choices[item] = choice;
}

static void Copy(ConstStringPtr text) {
    Str255 roman;
    NameToRoman(text, roman);
    ZeroScrap();
    PutScrap(roman[0], 'TEXT', (Ptr)roman + 1);
    PutScrap(text[0], kTextFlavor, (Ptr)text + 1);
}

// Returns false if nothing was copied.
static Boolean CopySelection(TEHandle field) {
    Handle text, roman;
    OSErr error;
    if ((*field)->selStart >= (*field)->selEnd) return false;
    if (!GetFieldTexts(field, (*field)->selStart, (*field)->selEnd, &text, &roman)) {
        SysBeep(5);
        return false;
    }
    ZeroScrap();
    // The lines below a picture.
    while (Munger(text, 0, (Ptr)"\r\302\240", 3, (Ptr)"", 0) >= 0) {}
    while (Munger(roman, 0, (Ptr)"\r\312", 2, (Ptr)"", 0) >= 0) {}
    HLock(text);
    HLock(roman);
    error = PutScrap(GetHandleSize(roman), 'TEXT', *roman);
    if (error == noErr) error = PutScrap(GetHandleSize(text), kTextFlavor, *text);
    DisposeHandle(text);
    DisposeHandle(roman);
    if (error != noErr) SysBeep(5);
    return error == noErr;
}

// Puts words in place of the selection, as one line. Beeps and returns false if they are too long.
static Boolean InsertInto(Chat *chat, Handle words, Boolean isText) {
    short spare = SpareBytes(chat->input, kMaxText);
    unsigned char text[kMaxText];
    long length = GetHandleSize(words), i;
    HLock(words);
    if (!isText) length = RomanToText((unsigned char *)*words, length, text, spare);
    else if (length <= spare) BlockMove(*words, (Ptr)text, length);
    HUnlock(words);
    if (length < 0 || length > spare) {
        SysBeep(5);
        return false;
    }
    for (i = 0; i < length; i++) if (text[i] < ' ') text[i] = ' ';
    Insert(chat, text, length);
    return true;
}

// Calls a person by name in the message, as `@name`.
static void Mention(Chat *chat, ConstStringPtr name) {
    Str255 text;
    TEPtr field = *chat->input;
    unsigned char before = field->selStart > 0 ? ((unsigned char *)*field->hText)[field->selStart - 1] : ' ';
    // A name right after a word calls nobody.
    Boolean isJoined = before >= 0x80 || (before >= '0' && before <= '9') || ((before | 0x20) >= 'a' && (before | 0x20) <= 'z');
    CopyString(text, isJoined ? "\p @" : "\p@", 255);
    AppendString(text, name, 255);
    AppendString(text, "\p ", 255);
    if (text[0] > SpareBytes(chat->input, kMaxText)) {
        SysBeep(5);
        return;
    }
    FocusText(chat, true);
    Insert(chat, text + 1, text[0]);
    NoteTyping(chat);
}

void ChoosePicture(WindowPtr window) {
    Chat *chat = ChatOf(window);
    if (SendPictureFile(chat->connection, chat->person, chat->answered.number)) SetAnswered(chat, NULL);
}

// Files go from one person to another only.
static Boolean IsDirect(const Chat *chat) { return chat != NULL && chat->person != 0; }

Boolean CanSendFile(WindowPtr window) { return IsDirect(ChatOf(window)); }
Boolean CanSaveFile(WindowPtr window) {
    Chat *chat = ChatOf(window);
    return IsDirect(chat) && HasWaitingFile(chat->connection, chat->person);
}
Boolean CanStopFile(WindowPtr window) {
    Chat *chat = ChatOf(window);
    return IsDirect(chat) && HasFile(chat->connection, chat->person);
}

void DoFileItem(WindowPtr window, short item) {
    Chat *chat = ChatOf(window);
    if (!IsDirect(chat)) return;
    if (item == kFileItem) ChooseFile(chat->connection, chat->person);
    else if (item == kSaveItem) SaveFile(chat->connection, chat->person, 0);
    else StopFile(chat->connection, chat->person, 0);
}

Boolean DropFile(WindowPtr window, short volume, long folder, ConstStringPtr name) {
    Chat *chat = ChatOf(window);
    return IsDirect(chat) && OfferFile(chat->connection, chat->person, volume, folder, name);
}

// A click on one of the words after a file, or on a web address.
static void Follow(Chat *chat, short offset, ConstStringPtr link) {
    unsigned long file = FileAt(chat, offset);
    if (IsAddress(link)) OpenLink(link + 1, link[0]);
    else if (file == 0) SysBeep(5);  // The room has started again, or much has been said since
    else if (EqualString(link, kSaveWord, true, true)) SaveFile(chat->connection, 0, file);
    else StopFile(chat->connection, 0, file);
}

static void Paste(Chat *chat) {
    Handle words = NewHandle(0);
    long offset;
    Boolean isText;
    if (words == NULL) return;
    isText = GetScrap(words, kTextFlavor, &offset) > 0;
    if (isText || GetScrap(words, 'TEXT', &offset) > 0) InsertInto(chat, words, isText);
    else if (SendScrapPicture(chat->connection, chat->person, chat->answered.number)) SetAnswered(chat, NULL);
    DisposeHandle(words);
}

// Selects the row under the pointer, as the menu is about it, and returns its number or -1.
static short SelectRowAt(Chat *chat, Point where) {
    ListPtr list = *chat->people;
    Cell cell, old;
    SetPt(&cell, 0, list->visible.top + (where.v - list->rView.top) / list->cellSize.v);
    if (cell.v >= list->dataBounds.bottom || where.h >= list->rView.right) return -1;
    SetPt(&old, 0, 0);
    while (LGetSelect(true, &old, chat->people)) LSetSelect(false, old, chat->people);
    LSetSelect(true, cell, chat->people);
    return cell.v;
}

static void ClickForMenu(Chat *chat, Point where, const Layout *layout) {
    MenuHandle menu;
    unsigned char choices[16];
    Str255 link;
    Person person;
    KnownLine line;
    Point corner = where;
    long choice;
    short scrap;
    long offset;

    if (chat->people != NULL && PtInRect(where, &layout->people)) {
        if (!GetPerson(chat->connection, SelectRowAt(chat, where), &person)) return;
    } else if (PtInRect(where, &layout->transcript) || PtInRect(where, &layout->input)) {
        person.name[0] = 0;
        FocusText(chat, PtInRect(where, &layout->input));
    } else {
        return;
    }
    line.number = 0;
    if ((menu = NewMenu(kContextMenu, "\p")) == NULL) return;
    if (person.name[0] != 0) {
        Offer(menu, choices, kMessagePerson, "\pSend Direct Message", CanOpenDirect(chat->window));
        Offer(menu, choices, kMentionPerson, "\pMention in Message", person.id != 0 && (person.flags & kPersonIsMe) == 0);
        Offer(menu, choices, kCopyPerson, "\pCopy Name", true);
    } else {
        TEHandle text = chat->writes ? chat->input : chat->transcript;
        Boolean hasSelection = (*text)->selStart < (*text)->selEnd;
        // A copy, as new lines can come while the menu is open.
        const KnownLine *known = chat->writes ? NULL : LineAt(chat, TEGetOffset(where, text));
        if (known != NULL) {
            line = *known;
            Offer(menu, choices, kAnswer, "\pReply", true);
            Offer(menu, choices, kNoChoice, "\pReact", true);
            SetItemCmd(menu, CountMItems(menu), kSubmenu);
            SetItemMark(menu, CountMItems(menu), kReactMenu);
            Offer(menu, choices, kNoChoice, "\p-", false);
        }
        if (!chat->writes && GetLinkAt(chat, TEGetOffset(where, text), link) && IsAddress(link)) {
            Offer(menu, choices, kOpenLink, "\pOpen Link", true);
            Offer(menu, choices, kCopyLink, "\pCopy Link", true);
            Offer(menu, choices, kNoChoice, "\p-", false);
        }
        if (chat->writes) Offer(menu, choices, kEditChoice + kCutItem, "\pCut", hasSelection);
        Offer(menu, choices, kEditChoice + kCopyItem, "\pCopy", hasSelection);
        if (chat->writes) {
            scrap = GetScrap(NULL, 'TEXT', &offset) > 0 || GetScrap(NULL, 'PICT', &offset) > 0;
            Offer(menu, choices, kEditChoice + kPasteItem, "\pPaste", scrap);
            Offer(menu, choices, kEditChoice + kClearItem, "\pClear", hasSelection);
        }
        Offer(menu, choices, kEditChoice + kSelectAllItem, "\pSelect All", (*text)->teLength > 0);
    }
    InsertMenu(menu, -1);  // -1: not in the menu bar
    LocalToGlobal(&corner);
    InitCursor();
    choice = PopUpMenuSelect(menu, corner.v, corner.h + 1, 0);
    DeleteMenu(kContextMenu);
    DisposeMenu(menu);
    if (choice >> 16 == kReactMenu && line.number != 0) ReactTo(chat, line.number, choice & 0xFFFF);
    if (choice >> 16 != kContextMenu) return;
    SetPort(chat->window);
    switch (choices[choice & 0xFFFF]) {
    case kNoChoice: break;
    case kOpenLink: OpenLink(link + 1, link[0]); break;
    case kCopyLink: Copy(link); break;
    case kMessagePerson: OpenDirectWindow(chat->window); break;
    case kMentionPerson: Mention(chat, person.name); break;
    case kCopyPerson: Copy(person.name); break;
    case kAnswer:
        SetAnswered(chat, &line);
        FocusText(chat, true);
        break;
    default: EditChatWindow(chat->window, choices[choice & 0xFFFF] - kEditChoice);
    }
}

void ClickInChatWindow(WindowPtr window, const EventRecord *event) {
    Chat *chat = ChatOf(window);
    Point where = event->where;
    ControlHandle control;
    Layout layout;
    Boolean extends = (event->modifiers & shiftKey) != 0;
    short part;

    SetPort(window);
    GlobalToLocal(&where);
    MakeLayout(chat, &layout);
    if ((event->modifiers & ControlKey) != 0) {
        ClickForMenu(chat, where, &layout);
        return;
    }
    layout.people.right += kScrollBarWidth;
    if (chat->people != NULL && PtInRect(where, &layout.people)) {
        if (LClick(where, event->modifiers, chat->people)) OpenDirectWindow(window);
    } else if ((part = FindControl(where, window, &control)) != 0) {
        gTracking = chat;
        if (part == inThumb) {
            if (TrackControl(control, where, NULL) != 0) ScrollTo(chat, GetControlValue(control));
        } else {
            TrackControl(control, where, NewControlActionUPP(ScrollStep));
        }
    } else if (PtInRect(where, &layout.transcript)) {
        if (chat->writes) FocusText(chat, false);
        else if (!extends && DragSelection(chat->transcript, event)) return;
        TEClick(where, extends, chat->transcript);
        DrawPictures(chat->transcript);
        // A click that selected nothing
        if (!extends && (*chat->transcript)->selStart == (*chat->transcript)->selEnd) {
            Str255 link;
            short offset = TEGetOffset(where, chat->transcript);
            if (GetLinkAt(chat, offset, link)) Follow(chat, offset, link);
        }
    } else if (PtInRect(where, &layout.input)) {
        if (!chat->writes) FocusText(chat, true);
        TEClick(where, extends, chat->input);
    } else if (PtInRect(where, &layout.styles)) {
        short button = (where.h - layout.styles.left) / (kStyleButton - 1);
        Look face = 1 << (button > 2 ? 2 : button);
        StyleChatWindow(window, face, LookNow(chat) & face ? 0 : face);
    } else if (PtInRect(where, &layout.palette)) {
        // The click itself has closed an open one.
        if (!WasPaletteFor(window)) ToggleChatPalette(window);
    }
}

Look ChatWindowLook(WindowPtr window) { return LookNow(ChatOf(window)); }

void StyleChatWindow(WindowPtr window, Look remove, Look add) {
    Chat *chat = ChatOf(window);
    SetPort(window);
    if (!chat->writes) FocusText(chat, true);
    if ((*chat->input)->selStart < (*chat->input)->selEnd) {
        ChangeLook(chat->input, remove, add);
        chat->lookPlace = -1;
    } else {
        KeepLook(chat, (LookNow(chat) & ~remove) | add);
    }
    DrawStyleButtons(chat);
}

void ToggleChatPalette(WindowPtr window) {
    Layout layout;
    Point corner;
    SetPort(window);
    MakeLayout(ChatOf(window), &layout);
    SetPt(&corner, layout.palette.right, layout.palette.top - 4);
    LocalToGlobal(&corner);
    TogglePalette(window, corner);
}

void InsertEmoji(WindowPtr window, short index) {
    Chat *chat = ChatOf(window);
    unsigned char text[4];
    short length = GetEmoji(index, text);
    if (chat == NULL) return;
    SetPort(window);
    chat->writes = true;             // The window comes to the front now
    if (length > SpareBytes(chat->input, kMaxText)) SysBeep(5);
    else Insert(chat, text, length);
    NoteTyping(chat);
}

// Reads the input, with its styles. Returns the length, or -1 if it is too long.
static long ReadInput(const Chat *chat, unsigned char text[kMaxText], unsigned char styles[kStylesSize]) {
    static unsigned char draft[4 * kMaxText];  // The name of an emoji without a picture is longer than what is sent
    long length = 0;
    short start = 0, end;
    Boolean isPlain = true;
    styles[0] = 0;
    for (; start < (*chat->input)->teLength; start = end) {
        Look look;
        unsigned char *next;
        long size;
        end = EndOfStretch(chat->input, start, &look);
        size = FieldToText(chat->input, start, end, draft, sizeof draft);
        if (size > 0) size = ReadNames(draft, size, text + length, kMaxText - length);
        if (size < 0) return -1;
        length += size;
        if (size == 0 || styles[0] == kMaxStretches) continue;
        next = styles + 1 + 3 * styles[0]++;
        next[0] = size >> 8;
        next[1] = size;
        next[2] = look;
        if (look != 0) isPlain = false;
    }
    if (isPlain) styles[0] = 0;
    return length;
}

// The styles of a text without its first bytes.
static void DropStyles(unsigned char *styles, short bytes) {
    while (styles[0] > 0) {
        short size = styles[1] << 8 | styles[2];
        if (size > bytes) {
            styles[1] = (size - bytes) >> 8;
            styles[2] = size - bytes;
            return;
        }
        bytes -= size;
        styles[0]--;
        BlockMove((Ptr)styles + 4, (Ptr)styles + 1, 3 * styles[0]);
    }
}

// Sends what is in the input. `/me waves` is an action, as in other chat programs.
static void Send(Chat *chat) {
    unsigned char text[kMaxText], styles[kStylesSize];
    long length = ReadInput(chat, text, styles), i;
    Boolean isAction = length > 4 && text[0] == '/' && text[1] == 'm' && text[2] == 'e' && text[3] == ' ';
    for (i = 0; i < length && text[i] == ' '; i++) {}
    if (isAction) DropStyles(styles, 4);
    if (i < length && !SendText(chat->connection, chat->person, chat->answered.number, isAction ? kPostAction : kPostMessage,
                                isAction ? text + 4 : text, isAction ? length - 4 : length, styles)) length = -1;
    if (length < 0) {
        SysBeep(5);
        return;
    }
    TESetSelect(0, 32767, chat->input);
    TEDelete(chat->input);
    chat->lookPlace = -1;            // The next one starts plain
    SetAnswered(chat, NULL);
}

void TypeInChatWindow(WindowPtr window, char key) {
    Chat *chat = ChatOf(window);
    Boolean isArrow = key >= 28 && key <= 31, isDelete = key == 8 || key == kForwardDelete;
    SetPort(window);
    switch (key) {
    case 1: ScrollTo(chat, 0); return;                                       // Home
    case 4: ScrollTo(chat, 32767); return;                                   // End
    case 11: ScrollTo(chat, Position(chat) - VisibleLines(chat) + 1); return;  // Page Up
    case 12: ScrollTo(chat, Position(chat) + VisibleLines(chat) - 1); return;  // Page Down
    }
    if (key == 27) {                                                         // Escape
        SetAnswered(chat, NULL);
        return;
    }
    if (!chat->writes) FocusText(chat, true);
    if (key == '\r' || key == 3) {
        Send(chat);
    } else if (isArrow || isDelete || (unsigned char)key >= ' ') {
        if (!isArrow && !isDelete && SpareBytes(chat->input, kMaxText) < KeyBytes(key)) SysBeep(5);
        else if (key == kForwardDelete) DeleteForward(chat->input);
        else if (isArrow || isDelete) TypeGlyph(chat->input, key, 0);
        else {
            Look look = LookNow(chat);
            TypeGlyph(chat->input, key, look);
            KeepLook(chat, look);
        }
        if (!isArrow) NoteTyping(chat);
    }
}

void GetInputFrame(WindowPtr window, Rect *frame) {
    Layout layout;
    MakeLayout(ChatOf(window), &layout);
    *frame = layout.input;
}

Boolean DropInChatWindow(WindowPtr window, Handle words, Boolean isText, Point where) {
    Chat *chat = ChatOf(window);
    short offset;
    // Dropped from another program, the window is not active.
    if (gInBackground || window != FrontWindow()) chat->writes = true;
    else if (!chat->writes) FocusText(chat, true);
    offset = TEGetOffset(where, chat->input);
    TESetSelect(offset, offset, chat->input);
    if (!InsertInto(chat, words, isText)) return false;
    NoteTyping(chat);
    return true;
}

void EditChatWindow(WindowPtr window, short item) {
    Chat *chat = ChatOf(window);
    TEHandle field;
    SetPort(window);
    if (item == kPasteItem && !chat->writes) FocusText(chat, true);
    field = chat->writes ? chat->input : chat->transcript;
    switch (item) {
    case kSelectAllItem:
        TESetSelect(0, 32767, field);
        DrawPictures(chat->transcript);
        break;
    case kCopyItem: CopySelection(field); break;
    case kCutItem:
        if (CopySelection(field) && chat->writes) TEDelete(field);
        break;
    case kPasteItem: Paste(chat); break;
    case kClearItem: if (chat->writes) TEDelete(field); break;
    }
    if (chat->writes && item != kSelectAllItem && item != kCopyItem) NoteTyping(chat);
}

static void LayOutAgain(Chat *chat) {
    Layout layout;
    short line = LineHeight();
    Boolean follows = GetControlValue(chat->bar) >= GetControlMaximum(chat->bar);
    MakeLayout(chat, &layout);
    EraseRect(&chat->window->portRect);
    HideControl(chat->bar);
    MoveControl(chat->bar, layout.bar.left, layout.bar.top);
    SizeControl(chat->bar, layout.bar.right - layout.bar.left, layout.bar.bottom - layout.bar.top);
    PlaceText(chat->transcript, &layout.transcript, line);
    PlaceText(chat->input, &layout.input, line);
    if (chat->people != NULL) {
        ListPtr list = *chat->people;
        list->rView.left = layout.people.left;
        list->rView.right = layout.people.right;
        LSize(layout.people.right - layout.people.left, layout.people.bottom - layout.people.top, chat->people);
        if ((*chat->people)->vScroll != NULL) {
            MoveControl((*chat->people)->vScroll, layout.people.right, -1);
        }
    }
    ScrollTo(chat, follows ? 32767 : Position(chat));
    ShowControl(chat->bar);
    InvalRect(&chat->window->portRect);
}

void ResizeChatWindow(WindowPtr window, Point start) {
    Rect limits;
    long size;
    SetRect(&limits, kMinWidth, kMinHeight, 32767, 32767);
    size = GrowWindow(window, start, &limits);
    if (size == 0) return;
    SetPort(window);
    SizeWindow(window, size & 0xFFFF, size >> 16 & 0xFFFF, true);
    LayOutAgain(ChatOf(window));
}

void ZoomChatWindow(WindowPtr window, Point start, short part) {
    if (!TrackBox(window, start, part)) return;
    SetPort(window);
    EraseRect(&window->portRect);
    ZoomWindow(window, part, true);
    LayOutAgain(ChatOf(window));
}

void IdleChatWindow(WindowPtr window) {
    Chat *chat = ChatOf(window);
    Point where;
    Layout layout;
    SetPort(window);
    if (chat->writes) TEIdle(chat->input);
    if (LookNow(chat) != chat->shownLook) DrawStyleButtons(chat);
    GetMouse(&where);
    MakeLayout(chat, &layout);
    if (PtInRect(where, &layout.transcript) || PtInRect(where, &layout.input)) SetCursor(*GetCursor(iBeamCursor));
    else InitCursor();
}
