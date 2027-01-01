// Chat.h
// What the parts of AfterTalk Chat, our chat program for classic Macs, share with each other.
//
// Written for this project from docs/CLASSIC_CHAT_PROTOCOL.md and Apple's published documentation. No
// source code of any other chat program was read for it. See ../README.md.
//
// - Main.c          starting, menus and events
// - Connection.c    one chat room, over AppleTalk
// - RoomList.c      the window with the rooms on the network
// - ChatWindow.c    the window with a conversation
// - PeopleList.c    how the people in it are drawn
// - Drag.c          text dragged in and out
// - Links.c         web addresses in messages
// - Script.c        commands for AppleScript
// - Speech.c        messages read aloud
// - Support.c       text, settings and notifications

#ifndef AFTERTALK_CHAT_H
#define AFTERTALK_CHAT_H

#include <Multiverse.h>

#include "../appletalk/AppleTalkDrivers.h"

enum {
    kTicksPerSecond = 60,
    kMaxText = 500,           // Bytes in a message (docs/CLASSIC_CHAT_PROTOCOL.md)
    kGeneva = 3,              // Font numbers (Inside Macintosh, Volume I, p. 219)
    kScrollBarWidth = 15,
};

// Resources, see Chat.r.
enum {
    kAppleMenu = 128, kFileMenu, kEditMenu, kChatMenu,
    kAboutItem = 1,
    kRoomsItem = 1, kCloseItem = 3, kQuitItem = 5,
    kUndoItem = 1, kCutItem = 3, kCopyItem, kPasteItem, kClearItem, kSelectAllItem,
    kDirectItem = 1, kPresenceItem = 3, kSoundItem, kSpeakItem,
    kAboutAlert = 128, kMessageAlert,
    kNoticeIcon = 128, kComputerIcon, kPersonIcon,
    kPeopleList = 128,        // `LDEF`
};

// MARK: - Support.c

typedef struct {
    Str31 nickname;
    Boolean showsPresence;  // Who came and left
    Boolean playsSound;
    Boolean speaks;         // Reads messages aloud
} Settings;

extern Settings gSettings;
extern Boolean gInBackground, gQuit, gHasColor;
extern Boolean gHasIcons;    // Icon Utilities, from System 7
extern Boolean gIsPlatinum;  // Mac OS 8 and later in color: gray dialogs with sunken fields

// `TickCount` as a signed number, so that times can be compared and subtracted.
static inline long Ticks(void) { return TickCount(); }

void CopyString(StringPtr to, ConstStringPtr from, short limit);
void AppendString(StringPtr to, ConstStringPtr more, short limit);
void Clear(void *memory, long size);
// The model of this Mac, such as `Macintosh SE/30`, or an empty string.
void GetMachineName(Str31 name);
// Shows a dialog with one or two sentences.
void Tell(ConstStringPtr text, ConstStringPtr more);
void LoadSettings(void);
void SaveSettings(void);
// Blinks our icon in the menu bar until the program comes to the front.
void Notify(void);
void EndNotice(void);

// MARK: - Links.c

enum { kMaxLink = 240 };  // A Pascal string with `http://` before it

// Whether a click can open a web address on this Mac.
Boolean CanOpenLinks(void);
// Finds the first web address at or after `from`.
Boolean FindLink(const unsigned char *text, short length, short from, short *start, short *end);
void OpenLink(const unsigned char *text, short length);

// MARK: - Main.c

// One turn of the event loop that leaves the events alone: for a script's command that must wait.
void RunWhileWaiting(void);

// MARK: - Script.c

void InstallScriptCommands(void);

// MARK: - Connection.c

typedef struct {
    long id;              // 0 for a computer
    unsigned char level;  // How far it is indented below the computers it is behind
    unsigned char flags;
    Str31 name, machine;  // The Mac that the person uses, for those who use one
} Person;

enum { kPersonIsMe = 1, kPersonTakesDirect = 2 };

enum {
    kEventMessage = 1, kEventAction, kEventCame, kEventLeft, kEventLost, kEventNote,
    kEventIsMine = 1,
};

typedef struct {
    unsigned long number, time;  // Seconds since 1904, as on the Mac's own clock
    unsigned char kind, flags;
    long from, to;               // `to` is 0 for the whole room
    Str31 name;
    const unsigned char *text;   // Not a Pascal string, and only there during the call
    short length;
} ChatEvent;

typedef struct Connection Connection;

Connection *OpenConnection(ConstStringPtr room, ATAddress address);
// Leaves the room. The connection goes away by itself once the drivers are done with its memory.
void LeaveRoom(Connection *connection);
// Sends to one person, or to the room if `to` is 0. Returns false if too much waits to be sent already.
Boolean SendText(Connection *connection, long to, Boolean isAction, const unsigned char *text, short length);
// To be called from the event loop: none of our code runs at interrupt time.
void RunConnections(void);
Boolean HasConnections(void);
// Says so if a room was closed before it took the last message. An alert stops everything else, so this is
// not done while the connections are at work.
void TellLostMessage(void);
ConstStringPtr RoomName(const Connection *connection);
typedef enum { kRoomIsAsked, kRoomIsOpen, kRoomRefused } RoomState;
RoomState GetRoomState(const Connection *connection);
// After a room refused us: with the nickname of now. What waits to be sent stays.
void JoinAgain(Connection *connection, ATAddress address);
short CountPeople(const Connection *connection);
Boolean GetPerson(const Connection *connection, short index, Person *person);

// MARK: - Speech.c

Boolean CanSpeak(void);
// Reads a message aloud after those that wait, if the person wants that.
void Speak(const ChatEvent *event);
// Goes on with the next one. To be called from the event loop.
void RunSpeech(void);
void EndSpeech(void);

// MARK: - Drag.c

// Lets text be dropped in the input of a conversation.
void AcceptDrops(WindowPtr window);
void StopDrops(WindowPtr window);
// Drags the selected text if the mouse went down on it and moves. Otherwise the click is still to be handled.
Boolean DragSelection(TEHandle text, const EventRecord *event);

// MARK: - PeopleList.c

enum { kPersonHeight = 17 };  // Of a row: an icon and a dot

// Makes the list, which draws its rows from `connection`.
ListHandle NewPeopleList(WindowPtr window, const Rect *frame, Connection *connection);
// Shows the people as they are now. The same person stays selected.
void UpdatePeopleList(ListHandle list);

// MARK: - ChatWindow.c, called by Drag.c

void GetInputFrame(WindowPtr window, Rect *frame);
// Returns false if the text is too long.
Boolean DropInChatWindow(WindowPtr window, Handle text, Point where);

// MARK: - ChatWindow.c, called by Connection.c

void ShowEvent(Connection *connection, const ChatEvent *event);
// A gray line from the program itself, not from the room: in the window of a person, or of the room if `person`
// is 0 or has no window.
void ShowNote(Connection *connection, long person, ConstStringPtr text);
void ShowPeople(Connection *connection);

// MARK: - ChatWindow.c and RoomList.c, called by Main.c

void OpenRoomWindow(ConstStringPtr room, ATAddress address);
Boolean IsChatWindow(WindowPtr window);
void CloseChatWindow(WindowPtr window);
// The window of a room, or any room's if the name is empty.
WindowPtr FindRoomWindow(ConstStringPtr room);
Connection *WindowConnection(WindowPtr window);
TEHandle WindowTranscript(WindowPtr window);
void CloseAllChatWindows(void);
void DrawChatWindow(WindowPtr window);
void ActivateChatWindow(WindowPtr window, Boolean active);
void ClickInChatWindow(WindowPtr window, const EventRecord *event);
void TypeInChatWindow(WindowPtr window, char key);
void EditChatWindow(WindowPtr window, short item);
void ResizeChatWindow(WindowPtr window, Point start);
void ZoomChatWindow(WindowPtr window, Point start, short part);
void IdleChatWindow(WindowPtr window);
Boolean CanOpenDirect(WindowPtr window);
void OpenDirectWindow(WindowPtr window);

void ShowRoomList(void);
// A room that was found on the network, by its place in the list.
Boolean GetRoom(short index, StringPtr name, ATAddress *address);
// For scripts, which can also look for rooms while the window is closed. Takes some seconds then.
void FindRoomsNow(void);
void SetNickname(ConstStringPtr name);
void RunRoomList(void);
// Ends the look-up, which uses our memory.
void EndRoomList(void);
Boolean IsRoomList(WindowPtr window);
void HideRoomList(void);
void DrawRoomList(void);
void ActivateRoomList(Boolean active);
void ClickInRoomList(const EventRecord *event);
void TypeInRoomList(char key);
void EditRoomList(short item);
void IdleRoomList(void);

// Puts text in place of the selection, as one line. Beeps and returns false if it is too long.
Boolean InsertWords(TEHandle text, Handle words, short limit);
// Does an item of the Edit menu in a text. Returns whether it changed. With `limit`, a paste that would make
// the text longer than that is refused with a beep.
Boolean EditText(TEHandle text, short item, Boolean isReadOnly, short limit);

#endif
