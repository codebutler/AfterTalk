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
    kWidth = 460, kHeight = 260,
    kMinWidth = 300, kMinHeight = 140,
    kPeopleWidth = 130,
    kInputHeight = 31,           // Two lines of text
    kMargin = 4,
    kFontSize = 9,
    kZoomWindow = 8,             // A document window with a zoom box (Toolbox Essentials, p. 4-9)
    kIndent = 8,                 // Of people behind a computer
    // TextEdit stops at 32,767 characters, and at as many dots from top to bottom.
    kTranscriptLimit = 20000, kTranscriptCut = 5000,
    kLineLimit = 1800,
    kSpareMemory = 40 * 1024L,   // A new window must leave this much
};

typedef struct Chat {
    struct Chat *next;
    WindowPtr window;
    Connection *connection;
    long person;                 // 0 for the room
    TEHandle transcript, input;
    Boolean writes;              // Typing goes to the input. Otherwise text in the transcript is selected
    ControlHandle bar;
    ListHandle people;           // Only in a room's window
} Chat;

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

typedef struct { Rect transcript, bar, people, input; } Layout;

static void MakeLayout(const Chat *chat, Layout *to) {
    Rect all = chat->window->portRect;
    short split = all.bottom - kInputHeight;
    short right = chat->person == 0 ? all.right - kPeopleWidth : all.right;
    SetRect(&to->transcript, 0, 0, right - kScrollBarWidth - 1, split - 1);
    SetRect(&to->bar, right - kScrollBarWidth - 1, -1, right, split);
    SetRect(&to->people, right, 0, all.right - kScrollBarWidth, split - 1);
    // The grow box is in the corner, and the line above it goes on across the window.
    SetRect(&to->input, 0, split, all.right - kScrollBarWidth - 1, all.bottom);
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
    if (distance != 0) TEScroll(0, distance, chat->transcript);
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
    WindowPtr behind = inFront ? (WindowPtr)-1 : NULL;
    short line;

    if (FreeMem() < kSpareMemory || (chat = (Chat *)NewPtr(sizeof *chat)) == NULL) return NULL;
    Clear(chat, sizeof *chat);
    SetRect(&bounds, 0, 0, person == 0 ? kWidth : kWidth - kPeopleWidth, person == 0 ? kHeight : kHeight - 80);
    OffsetRect(&bounds, 10 + gOpened % 4 * 14, 44 + gOpened % 4 * 20);
    if (bounds.right > screen.right - 6) bounds.right = screen.right - 6;
    if (bounds.bottom > screen.bottom - 6) bounds.bottom = screen.bottom - 6;
    gOpened++;
    chat->window = gHasColor
        ? NewCWindow(NULL, &bounds, title, false, kZoomWindow, behind, true, 0)
        : NewWindow(NULL, &bounds, title, false, kZoomWindow, behind, true, 0);
    if (chat->window == NULL) {
        DisposePtr((Ptr)chat);
        return NULL;
    }
    chat->connection = connection;
    chat->person = person;
    chat->writes = true;
    SetPort(chat->window);
    TextFont(kGeneva);
    TextSize(kFontSize);
    line = LineHeight();
    MakeLayout(chat, &layout);
    chat->transcript = TEStyleNew(&layout.transcript, &layout.transcript);
    chat->input = TENew(&layout.input, &layout.input);
    chat->bar = NewControl(chat->window, &layout.bar, "\p", true, 0, 0, 0, scrollBarProc, 0);
    if (person == 0) {
        Rect one = {0, 0, 0, 1};
        Point cell;
        cell.h = layout.people.right - layout.people.left;
        cell.v = line + 1;
        chat->people = LNew(&layout.people, &one, cell, 0, chat->window, true, false, false, true);
        if (chat->people != NULL) (*chat->people)->selFlags = lOnlyOne;
    }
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
    while (*link != chat) link = &(*link)->next;
    *link = chat->next;
    SetPort(chat->window);
    StopDrops(chat->window);
    if (chat->transcript != NULL) TEDispose(chat->transcript);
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

enum { kMaxRuns = 16 };  // A line break, the time, the name, a colon and the text need five. The others are for links

typedef struct {
    unsigned char text[kMaxText + 120];
    short length;
    short runs;
    struct { short start; Style face; Boolean isGray; } run[kMaxRuns];  // Underlined: a link
} ChatLine;

static void AddRun(ChatLine *line, const unsigned char *text, short length, Style face, Boolean isGray) {
    if (length > (short)sizeof line->text - line->length) length = sizeof line->text - line->length;
    if (length <= 0 || line->runs == kMaxRuns) return;
    line->run[line->runs].start = line->length;
    line->run[line->runs].face = face;
    line->run[line->runs++].isGray = isGray;
    BlockMove((Ptr)text, (Ptr)line->text + line->length, length);
    line->length += length;
}

// Takes the oldest lines away before TextEdit has too much.
static void CutOldLines(Chat *chat) {
    TEPtr text = *chat->transcript;
    short cut = 0, selected, end;
    if (text->teLength > kTranscriptLimit) cut = kTranscriptCut;
    else if (text->nLines > kLineLimit) cut = text->lineStarts[kLineLimit / 4];
    if (cut == 0) return;
    while (cut < text->teLength && (*(CharsHandle)text->hText)[cut] != '\r') cut++;
    if (cut < text->teLength) cut++;
    selected = text->selStart - cut;
    end = text->selEnd - cut;
    TESetSelect(0, cut, chat->transcript);
    TEDelete(chat->transcript);
    TESetSelect(selected > 0 ? selected : 0, end > 0 ? end : 0, chat->transcript);
}

static void AddLine(Chat *chat, const ChatLine *line) {
    StScrpHandle styles = (StScrpHandle)NewHandle(sizeof(short) + line->runs * sizeof(ScrpSTElement));
    FontInfo font;
    short i, start, end, position;
    Boolean follows;
    GrafPtr port;

    if (styles == NULL) return;
    GetPort(&port);
    SetPort(chat->window);
    // Whoever reads further up stays there.
    position = Position(chat);
    follows = position >= LastPosition(chat);
    start = (*chat->transcript)->selStart;
    end = (*chat->transcript)->selEnd;
    if ((*chat->transcript)->teLength > kTranscriptLimit || (*chat->transcript)->nLines > kLineLimit) {
        short before = (*chat->transcript)->nLines;
        CutOldLines(chat);
        position -= before - (*chat->transcript)->nLines;
        start = (*chat->transcript)->selStart;
        end = (*chat->transcript)->selEnd;
    }

    GetFontInfo(&font);
    (*styles)->scrpNStyles = line->runs;
    for (i = 0; i < line->runs; i++) {
        ScrpSTElement *style = &(*styles)->scrpStyleTab[i];
        unsigned short shade = line->run[i].isGray && gHasColor ? 0x7777 : 0;
        style->scrpStartChar = line->run[i].start;
        style->scrpHeight = font.ascent + font.descent + font.leading;
        style->scrpAscent = font.ascent;
        style->scrpFont = kGeneva;
        style->scrpFace = line->run[i].face;
        style->filler = 0;
        style->scrpSize = kFontSize;
        style->scrpColor.red = style->scrpColor.green = style->scrpColor.blue = shade;
        if ((line->run[i].face & underline) != 0 && gHasColor) style->scrpColor.blue = 0xCCCC;
    }
    TESetSelect(32767, 32767, chat->transcript);
    TEStyleInsert((Ptr)line->text, line->length, styles, chat->transcript);
    DisposeHandle((Handle)styles);
    TESetSelect(start, end, chat->transcript);
    ScrollTo(chat, follows ? 32767 : position);
    SetPort(port);
}

// What somebody wrote, with the web addresses in it underlined.
static void AddWords(ChatLine *line, const unsigned char *text, short length, Style face) {
    short from = 0, start, end;
    while (line->runs + 3 <= kMaxRuns && CanOpenLinks() && FindLink(text, length, from, &start, &end)) {
        AddRun(line, text + from, start - from, face, false);
        AddRun(line, text + start, end - start, face | underline, false);
        from = end;
    }
    AddRun(line, text + from, length - from, face, false);
}

static void BeginLine(const Chat *chat, ChatLine *line) {
    line->length = line->runs = 0;
    // Between two lines and not after each, because TextEdit doesn't count an empty line at the end.
    if ((*chat->transcript)->teLength > 0) AddRun(line, "\r", 1, normal, false);
}

static void AddTime(ChatLine *line, unsigned long time) {
    Str255 text;
    IUTimeString(time, false, text);
    AppendString(text, "\p  ", 255);
    AddRun(line, text + 1, text[0], normal, true);
}

static void AddString(ChatLine *line, ConstStringPtr text, Style face) { AddRun(line, text + 1, text[0], face, false); }

void ShowEvent(Connection *connection, const ChatEvent *event) {
    long person = event->to == 0 ? 0 : event->flags & kEventIsMine ? event->to : event->from;
    Chat *chat = FindChat(connection, person);
    ChatLine line;
    Str255 words;
    Boolean isTalk = event->kind == kEventMessage || event->kind == kEventAction;

    if (chat == NULL && person != 0 && isTalk) chat = OpenChat(connection, person, event->name, false);
    if (chat == NULL) chat = FindChat(connection, 0);
    if (chat == NULL) return;
    if (event->kind >= kEventCame && event->kind <= kEventLost && !gSettings.showsPresence) return;

    BeginLine(chat, &line);
    if (event->kind != kEventNote) AddTime(&line, event->time);
    switch (event->kind) {
    case kEventMessage:
        AddString(&line, event->name, bold);
        AddString(&line, "\p: ", bold);
        AddWords(&line, event->text, event->length, normal);
        break;
    case kEventAction:
        AddString(&line, event->name, italic);
        AddString(&line, "\p ", italic);
        AddWords(&line, event->text, event->length, italic);
        break;
    case kEventCame: case kEventLeft: case kEventLost:
        CopyString(words, event->name, 31);
        AppendString(words, event->kind == kEventCame ? "\p came in"
                     : event->kind == kEventLeft ? "\p left" : "\p lost the connection", 255);
        AddRun(&line, words + 1, words[0], normal, true);
        break;
    case kEventNote:
        AddRun(&line, event->text, event->length, normal, true);
        break;
    default: return;  // From a later version of the protocol
    }
    AddLine(chat, &line);
    if (isTalk && (event->flags & kEventIsMine) == 0) {
        Notify();
        Speak(event);
    }
}

void ShowNote(Connection *connection, ConstStringPtr text) {
    Chat *chat = FindChat(connection, 0);
    ChatLine line;
    if (chat == NULL) return;
    BeginLine(chat, &line);
    AddRun(&line, text + 1, text[0], normal, true);
    AddLine(chat, &line);
}

void ShowPeople(Connection *connection) {
    Chat *chat = FindChat(connection, 0);
    short count = CountPeople(connection), i, rows;
    Cell cell;
    Person person;
    long selected = 0;
    GrafPtr port;
    if (chat == NULL) return;
    GetPort(&port);
    SetPort(chat->window);
    SetPt(&cell, 0, 0);
    // Each row holds the person's number and name, and shows the name: the number would be drawn too. So
    // the selection is kept by row, which is right unless someone above came or left.
    if (LGetSelect(true, &cell, chat->people)) selected = cell.v + 1;
    LSetDrawingMode(false, chat->people);
    rows = (*chat->people)->dataBounds.bottom;
    if (rows > count) LDelRow(rows - count, count, chat->people);
    if (rows < count) LAddRow(count - rows, rows, chat->people);
    for (i = 0; GetPerson(connection, i, &person); i++) {
        Str63 text;
        short spaces = person.level * 3;
        for (text[0] = 0; spaces > 0 && text[0] < 24; spaces--) text[++text[0]] = ' ';
        AppendString(text, person.name, 63);
        if (person.flags & kPersonIsMe) AppendString(text, "\p (you)", 63);
        SetPt(&cell, 0, i);
        LSetCell((Ptr)text + 1, text[0], cell, chat->people);
    }
    if (selected > count) {
        SetPt(&cell, 0, selected - 1);
        LSetSelect(false, cell, chat->people);
    }
    LSetDrawingMode(true, chat->people);
    {
        Layout layout;
        MakeLayout(chat, &layout);
        layout.people.right += kScrollBarWidth;
        InvalRect(&layout.people);
    }
    SetPort(port);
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
    if (!SelectedPerson(chat, &person)) return;
    direct = FindChat(chat->connection, person.id);
    if (direct != NULL) SelectWindow(direct->window);
    else if (OpenChat(chat->connection, person.id, person.name, true) == NULL) {
        Tell("\pThere is not enough memory for another window.", "\p");
    }
}

// MARK: - Events

static void DrawLines(const Chat *chat) {
    Layout layout;
    MakeLayout(chat, &layout);
    MoveTo(0, layout.input.top - 1);
    LineTo(chat->window->portRect.right, layout.input.top - 1);
    FrameRect(&layout.bar);  // Also when the scroll bar is hidden
}

void DrawChatWindow(WindowPtr window) {
    Chat *chat = ChatOf(window);
    SetPort(window);
    EraseRect(&window->portRect);
    DrawLines(chat);
    TEUpdate(&window->portRect, chat->transcript);
    TEUpdate(&window->portRect, chat->input);
    UpdateControls(window, window->visRgn);
    if (chat->people != NULL) LUpdate(window->visRgn, chat->people);
    {
        // Only the box itself. The Window Manager would also draw the lines of two scroll bars.
        RgnHandle old = NewRgn();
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
}

void ActivateChatWindow(WindowPtr window, Boolean active) {
    Chat *chat = ChatOf(window);
    Rect box = window->portRect;
    SetPort(window);
    if (active) {
        FocusText(chat, chat->writes);
    } else {
        TEDeactivate(chat->transcript);
        TEDeactivate(chat->input);
    }
    // A window in the background shows no scroll bars, as the List Manager does for the people.
    if (active) ShowControl(chat->bar);
    else HideControl(chat->bar);
    if (chat->people != NULL) LActivate(active, chat->people);
    box.left = box.right - kScrollBarWidth;
    box.top = box.bottom - kScrollBarWidth;
    InvalRect(&box);
}

// The web address at a place in the transcript, if there is one. Only the program underlines text there.
static Boolean GetLinkAt(Chat *chat, short offset, StringPtr link) {
    unsigned char line[kMaxText + 120];
    const unsigned char *text;
    TextStyle style;
    short height, ascent, first = offset, last = offset, start, end = 0, all = (*chat->transcript)->teLength;
    if (offset >= all) return false;
    TEGetStyle(offset, &style, &height, &ascent, chat->transcript);
    if ((style.tsFace & underline) == 0) return false;
    text = (const unsigned char *)*(*chat->transcript)->hText;
    while (first > 0 && text[first - 1] != '\r') first--;
    while (last < all && text[last] != '\r') last++;
    if (last - first > (short)sizeof line) return false;
    BlockMove((Ptr)text + first, (Ptr)line, last - first);
    while (FindLink(line, last - first, end, &start, &end)) {
        if (offset - first >= start && offset - first < end) {
            link[0] = end - start;  // At most `kMaxLink`
            BlockMove((Ptr)line + start, (Ptr)link + 1, link[0]);
            return true;
        }
    }
    return false;
}

// MARK: - Contextual menus

// A Control-click. This is `PopUpMenuSelect` of the Menu Manager and not the Contextual Menu Manager of Mac OS 8, so
// that it works on every system.
enum { kContextMenu = 200 };
typedef enum { kNoChoice, kOpenLink, kCopyLink, kMessagePerson, kCopyPerson, kEditChoice } ContextChoice;  // Edit items follow

static void Offer(MenuHandle menu, unsigned char *choices, ContextChoice choice, ConstStringPtr text, Boolean isEnabled) {
    short item = CountMItems(menu) + 1;
    AppendMenu(menu, text);
    if (isEnabled) EnableItem(menu, item);
    else DisableItem(menu, item);
    choices[item] = choice;
}

static void Copy(const unsigned char *text, short length) {
    ZeroScrap();
    PutScrap(length, 'TEXT', (Ptr)text);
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
    if ((menu = NewMenu(kContextMenu, "\p")) == NULL) return;
    if (person.name[0] != 0) {
        Offer(menu, choices, kMessagePerson, "\pSend Direct Message", CanOpenDirect(chat->window));
        Offer(menu, choices, kCopyPerson, "\pCopy Name", true);
    } else {
        TEHandle text = chat->writes ? chat->input : chat->transcript;
        Boolean hasSelection = (*text)->selStart < (*text)->selEnd;
        if (!chat->writes && GetLinkAt(chat, TEGetOffset(where, text), link)) {
            Offer(menu, choices, kOpenLink, "\pOpen Link", true);
            Offer(menu, choices, kCopyLink, "\pCopy Link", true);
            Offer(menu, choices, kNoChoice, "\p-", false);
        }
        if (chat->writes) Offer(menu, choices, kEditChoice + kCutItem, "\pCut", hasSelection);
        Offer(menu, choices, kEditChoice + kCopyItem, "\pCopy", hasSelection);
        if (chat->writes) {
            scrap = GetScrap(NULL, 'TEXT', &offset) > 0;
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
    if (choice >> 16 != kContextMenu) return;
    SetPort(chat->window);
    switch (choices[choice & 0xFFFF]) {
    case kNoChoice: break;
    case kOpenLink: OpenLink(link + 1, link[0]); break;
    case kCopyLink: Copy(link + 1, link[0]); break;
    case kMessagePerson: OpenDirectWindow(chat->window); break;
    case kCopyPerson: Copy(person.name + 1, person.name[0]); break;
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
        // A click that selected nothing
        if (!extends && (*chat->transcript)->selStart == (*chat->transcript)->selEnd) {
            Str255 link;
            if (GetLinkAt(chat, TEGetOffset(where, chat->transcript), link)) OpenLink(link + 1, link[0]);
        }
    } else if (PtInRect(where, &layout.input)) {
        if (!chat->writes) FocusText(chat, true);
        TEClick(where, extends, chat->input);
    }
}

// Sends what is in the input. `/me waves` is an action, as in other chat programs.
static void Send(Chat *chat) {
    TEPtr input = *chat->input;
    const unsigned char *text;
    short length = input->teLength, i;
    Boolean isAction, sent;
    HLock(input->hText);
    text = (const unsigned char *)*input->hText;
    for (i = 0; i < length && text[i] == ' '; i++) {}
    if (i < length) {
        isAction = length > 4 && text[0] == '/' && text[1] == 'm' && text[2] == 'e' && text[3] == ' ';
        sent = SendText(chat->connection, chat->person, isAction, isAction ? text + 4 : text,
                        isAction ? length - 4 : length);
    } else {
        sent = true;
    }
    HUnlock((*chat->input)->hText);
    if (!sent) {
        SysBeep(5);
        return;
    }
    TESetSelect(0, 32767, chat->input);
    TEDelete(chat->input);
}

void TypeInChatWindow(WindowPtr window, char key) {
    Chat *chat = ChatOf(window);
    Boolean isArrow = key >= 28 && key <= 31, isDelete = key == 8;
    SetPort(window);
    switch (key) {
    case 1: ScrollTo(chat, 0); return;                                       // Home
    case 4: ScrollTo(chat, 32767); return;                                   // End
    case 11: ScrollTo(chat, Position(chat) - VisibleLines(chat) + 1); return;  // Page Up
    case 12: ScrollTo(chat, Position(chat) + VisibleLines(chat) - 1); return;  // Page Down
    }
    if (!chat->writes) FocusText(chat, true);
    if (key == '\r' || key == 3) {
        Send(chat);
    } else if (isArrow || isDelete || (unsigned char)key >= ' ') {
        TEPtr input = *chat->input;
        if (!isArrow && !isDelete && input->teLength - (input->selEnd - input->selStart) >= kMaxText) SysBeep(5);
        else TEKey(key, chat->input);
    }
}

void GetInputFrame(WindowPtr window, Rect *frame) {
    Layout layout;
    MakeLayout(ChatOf(window), &layout);
    *frame = layout.input;
}

Boolean DropInChatWindow(WindowPtr window, Handle text, Point where) {
    Chat *chat = ChatOf(window);
    short offset;
    if (GetHandleSize(text) > kMaxText - (*chat->input)->teLength) return false;
    // Dropped from another program, the window is not active.
    if (gInBackground || window != FrontWindow()) chat->writes = true;
    else if (!chat->writes) FocusText(chat, true);
    offset = TEGetOffset(where, chat->input);
    TESetSelect(offset, offset, chat->input);
    return InsertWords(chat->input, text, kMaxText);
}

void EditChatWindow(WindowPtr window, short item) {
    Chat *chat = ChatOf(window);
    SetPort(window);
    if (item == kPasteItem && !chat->writes) FocusText(chat, true);
    EditText(chat->writes ? chat->input : chat->transcript, item, !chat->writes, kMaxText);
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
    GetMouse(&where);
    MakeLayout(chat, &layout);
    if (PtInRect(where, &layout.transcript) || PtInRect(where, &layout.input)) SetCursor(*GetCursor(iBeamCursor));
    else InitCursor();
}
