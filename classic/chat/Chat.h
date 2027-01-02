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
// - Glyphs.c        text in UTF-8, and the fonts for it
// - Pictures.c      pictures in messages
// - Files.c         files for one person
// - Palette.c       emoji to choose from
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
    kMaxText = 500,           // Bytes in a message that we send (docs/CLASSIC_CHAT_PROTOCOL.md)
    kGeneva = 3,              // Font numbers (Inside Macintosh, Volume I, p. 219)
    kScrollBarWidth = 15,
    kFieldLimit = 32000,      // Characters in a field of TextEdit, which counts them up to 32,767
    kForwardDelete = 127,     // The key's character
    kSubmenu = 0x1B,          // In place of an item's key (Toolbox Essentials, p. 3-64)
    kUnknownTrap = 0xA89F,    // `_Unimplemented`, whose address a trap has that isn't there
};

// Resources, see Chat.r.
enum {
    kAppleMenu = 128, kFileMenu, kEditMenu, kChatMenu, kStyleMenu, kColorMenu, kReactMenu,
    kAboutItem = 1,
    kRoomsItem = 1, kCloseItem = 3, kQuitItem = 5,
    kUndoItem = 1, kCutItem = 3, kCopyItem, kPasteItem, kClearItem, kSelectAllItem,
    kDirectItem = 1, kEmojiItem, kPictureItem, kReplyItem, kReactItem, kFileItem, kSaveItem, kStopItem, kPresenceItem = 10, kSoundItem, kSpeakItem,
    kPlainItem = 1, kBoldItem = 3, kItalicItem, kUnderlineItem, kColorItem = 7,
    kDefaultColorItem = 1, kFirstColorItem = 3,
    kAboutAlert = 128, kMessageAlert,
    kNoticeIcon = 128,
    // In the order of glyphs/make_people_icons.py
    kPeerIcon, kCompactIcon, kAllInOneIcon, kPizzaBoxIcon, kDesktopIcon, kTowerIcon, kPowerBookIcon, kIMacIcon, kIBookIcon,
    kG4Icon,
    kPeopleList = 128,        // `LDEF`
};

// MARK: - Support.c

// Asks the Gestalt Manager, if there is one. Use it instead of `Gestalt`.
Boolean Ask(OSType selector, long *answer);
void DeleteForward(TEHandle field);

typedef struct {
    Str31 nickname;         // In MacRoman, as it is typed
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

// MARK: - Glyphs.c

// Messages and names from a room are in UTF-8, which is called text here. What the person types, other programs and
// the system have is MacRoman.

enum {
    kGlyphSize = 9,                   // The size of our fonts
    kEmojiDots = 12, kEmojiAscent = 10,
    kMaxRuns = 24,
    kEmojiGroups = 8,
    kTextFlavor = 'utf8',             // On the clipboard and in a drag, for conversations. Others take `TEXT`
};

// Returns the length. With `isSpoken`, emoji are words without colons. What doesn't fit is left out, and without `to`
// it only counts.
long TextToRoman(const unsigned char *text, long length, unsigned char *to, long limit, Boolean isSpoken);
void NameToRoman(ConstStringPtr name, Str255 to);
// Names of emoji such as `:tada:` become emoji. Returns -1 if it doesn't fit.
long RomanToText(const unsigned char *roman, long length, unsigned char *to, long limit);

// How a letter looks: a byte as the room has it, with the bits of QuickDraw's `Style` and a number for the color
// (docs/CLASSIC_CHAT_PROTOCOL.md, section 2).
typedef unsigned char Look;

enum {
    kFaces = bold | italic | underline,
    kColors = 0x70, kColorStep = 0x10,
    kGrayLook = 0x60,
    kLinkLook = 0x70 | underline,     // Only in the transcript. No message can have this color
    kMaxStretches = 19,               // In one look each, in a message
    kStylesSize = 1 + 3 * kMaxStretches,
};

// The styles of a message are as the room has them: how many stretches, and for each its length in bytes (2) and its
// look. What follows the last one is plain.

// Glyphs on their way into a field: characters of Geneva and of our fonts, with their fonts.
typedef struct {
    TEHandle field;
    Look look;
    short length, runs;
    short names;                // How many emoji without a picture may still come as their names
    unsigned char glyph[240];
    struct { short start, font; Look look; } run[kMaxRuns];
} GlyphLine;

void BeginGlyphs(GlyphLine *line, TEHandle field);
void AddText(GlyphLine *line, const unsigned char *text, short length, Look look);
// Puts it at the selection. The port must have the font of the field.
void EndGlyphs(GlyphLine *line);

// The fields are styled ones, with Geneva and our fonts in them.
// Shows the emoji in color, where that is possible.
void ShowColorEmoji(TEHandle field);
// Returns the length, or -1 if it doesn't fit.
long FieldToText(TEHandle field, short start, short end, unsigned char *to, long limit);
// Makes two handles. Returns false if there is no memory for both.
Boolean GetFieldTexts(TEHandle field, short start, short end, Handle *text, Handle *roman);
// How many bytes of text can still take the place of the selection.
short SpareBytes(TEHandle field, short limit);
short KeyBytes(unsigned char key);
// Names such as `:tada:` become emoji. Returns the new length, or -1 if there is not enough room.
long ReadNames(const unsigned char *text, short length, unsigned char *to, long limit);
void InsertText(TEHandle field, const unsigned char *text, short length, Look look);
// What the letters from `start` to `end` have in common. If these are the same: the look of the letter before.
// Emoji have no look of their own.
Look FieldLook(TEHandle field, short start, short end);
// Changes the selected letters.
void ChangeLook(TEHandle field, Look remove, Look add);
// Returns where the letters end that look like the one at `start`, which starts a field or a stretch. An emoji counts to
// those before it.
short EndOfStretch(TEHandle field, short start, Look *look);
// Types a letter, an arrow or Delete. The last colon of a name such as `:tada:` makes it an emoji.
void TypeGlyph(TEHandle field, unsigned char key, Look look);

// Draws from the pen on, in Geneva, with an ellipsis if there is no room for all of it.
void DrawFitting(const unsigned char *text, short length, short right);
// The width of a text in the current style, as `DrawFitting` draws it.
short FittingWidth(const unsigned char *text, short length);
// Whether the screen shows at least 16 colors.
Boolean DrawsInColor(void);
// Draws a picture of 8 bits, in the system's colors, or of 1 bit. `bounds` is what `dots` holds, and `from` a part of it.
// On a screen with fewer colors, others are mixed from several dots with `mixes`.
Boolean CopyDots(Handle dots, short rowBytes, short depth, const Rect *bounds, const Rect *from, const Rect *to,
                 Boolean mixes);

// The emoji in the order of the palette: the groups follow each other, and the last is followed by the end.
short FirstEmoji(short group);
void DrawEmoji(short index, short left, short top);
short GetEmoji(short index, unsigned char *text);  // At most 4 bytes
void GetEmojiName(short index, Str63 name);

// MARK: - Palette.c

// Opens it above `corner` (of the screen), for the conversation in `window`. Once more closes it.
void TogglePalette(WindowPtr window, Point corner);
void ClosePalette(void);
// For a click outside of the palette, which closes it. Until the next click, `WasPaletteFor` tells whose it was.
void ClosePaletteByClick(void);
Boolean WasPaletteFor(WindowPtr window);
Boolean IsPalette(WindowPtr window);
void DrawPalette(void);
void ClickInPalette(const EventRecord *event);
void IdlePalette(void);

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
// Whether nobody has touched the mouse or the keyboard for five minutes, in any program.
Boolean IsUnattended(void);

// MARK: - Script.c

void InstallScriptCommands(void);

// MARK: - Connection.c

typedef struct {
    long id;              // 0 for a computer at which nobody uses the room
    unsigned char level;  // How far it is indented below the computers it is behind
    unsigned char flags;
    Str63 name;
    Str31 machine;        // The Mac that the person uses, for those who use one
} Person;

enum { kPersonIsMe = 1, kPersonTakesDirect = 2, kPersonIsIdle = 4 };

enum {
    kEventMessage = 1, kEventAction, kEventCame, kEventLeft, kEventLost, kEventNote, kEventReaction, kEventReactionBack,
    kEventPicture, kEventFile, kEventFileStep,
    kEventIsMine = 1, kEventMentionsMe = 2,
};

typedef struct {
    unsigned long number, time;  // Seconds since 1904, as on the Mac's own clock
    unsigned char kind, flags;
    Boolean isOld;               // It was there before we came, so nobody is to be told of it
    long from, to;               // `to` is 0 for the whole room
    Str63 name;
    const unsigned char *text;   // Not a Pascal string, and only there during the call
    short length;
    const unsigned char *styles; // Or NULL. All of them are there
    unsigned long about;         // The event that a reply or a reaction is about, or 0 if it is not in the room any more
    Str63 quote;                 // Who wrote that and how it begins. Empty for all other events
    short width, height;         // Of a picture on this screen, or 0
    long fileSize;               // Of a file, with everything that is sent for it
    OSType fileType;
    short step;                  // What happened to the file in `about`, a `FileStep`
} ChatEvent;

typedef struct Connection Connection;

Connection *OpenConnection(ConstStringPtr room, ATAddress address);
// Leaves the room. The connection goes away by itself once the drivers are done with its memory.
void LeaveRoom(Connection *connection);
// A reaction is an emoji, and the same one again takes it back.
typedef enum { kPostMessage, kPostAction, kPostReaction, kPostPicture, kPostFile } PostKind;
// Sends to one person, or to the room if `to` is 0, with `styles` or NULL. `about` is the event that it answers or reacts
// to, or 0. Returns false if too much waits to be sent already.
Boolean SendText(Connection *connection, long to, unsigned long about, PostKind kind, const unsigned char *text,
                 short length, const unsigned char *styles);
// Sends a picture of 1 or 8 bits, whose rows are whole words, and disposes of `dots` afterwards. Returns false if another
// one is still on its way.
Boolean SendDots(Connection *connection, long to, unsigned long about, Handle dots, short width, short height, short depth);
// Offers a file. `FileWasPosted` gets the same `number`.
Boolean PostFile(Connection *connection, long to, unsigned long number, const unsigned char *name, short length,
                 long size, OSType type, OSType creator);
// The person is writing to somebody, or to the room if `to` is 0, or has stopped. To be called at each change.
void SayTyping(Connection *connection, long to, Boolean isTyping);
// Whether somebody is writing something now that will be seen here, only here if `isDirect`.
Boolean IsTyping(const Connection *connection, long person, Boolean isDirect);
// To be called from the event loop: none of our code runs at interrupt time.
void RunConnections(void);
Boolean HasConnections(void);
// Says so if a room was closed before it took the last message. An alert stops everything else, so this is
// not done while the connections are at work.
void TellLostMessage(void);
ConstStringPtr RoomName(const Connection *connection);
typedef enum { kRoomIsAsked, kRoomIsOpen, kRoomRefused } RoomState;
RoomState GetRoomState(const Connection *connection);
// Whether the room knows us by this nickname, in MacRoman. It keeps the old one if it does not allow another.
Boolean HasNickname(const Connection *connection, ConstStringPtr nickname);
// Whether the list of people is complete. It comes a moment after the room is open.
Boolean KnowsPeople(const Connection *connection);
// With the nickname of now, if the room refused us or knows us by another one. What waits to be sent stays.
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

// MARK: - Pictures.c

enum { kMaxPictureWidth = 200, kMaxPictureHeight = 150 };  // In a conversation (docs/CLASSIC_CHAT_PROTOCOL.md)

// How many lines of text a picture takes.
short PictureLines(TEHandle field, short height);
// The picture of an event, over lines that begin at `start` of `field`.
void AddPicture(Connection *connection, TEHandle field, unsigned long number, short start, short width, short height);
// The first `cut` characters of a transcript are gone.
void MovePictures(TEHandle field, short cut);
void RemovePictures(TEHandle field);
// The room started again and counts from 1. What is there already stays.
void ForgetPictures(Connection *connection);
// To be called after everything that draws in a transcript: TextEdit knows nothing of them.
void DrawPictures(TEHandle field);
// What the connection should ask for: a picture that can be seen, from `offset` on.
Boolean WantedPicture(Connection *connection, unsigned long *number, short *depth, long *offset);
void TakePicture(Connection *connection, unsigned long number, short depth, long offset, long total,
                 const unsigned char *dots, long length);
void LosePicture(Connection *connection, unsigned long number);
// Sends the picture on the clipboard. Returns false if there is none.
Boolean SendScrapPicture(Connection *connection, long to, unsigned long about);
// Asks for a file and sends the picture in it. Returns false if the person chose none or it is none.
Boolean SendPictureFile(Connection *connection, long to, unsigned long about);

// MARK: - Files.c

enum { kFilePiece = 512 };       // Bytes of a file in one request

typedef enum { kFileAccepted = 1, kFileEnded, kFileArrived } FileStep;  // As the room has them

// Asks for a file and offers it to a person.
Boolean ChooseFile(Connection *connection, long to);
Boolean OfferFile(Connection *connection, long to, short volume, long folder, ConstStringPtr name);
// Whether somebody offers a file and waits for an answer.
Boolean HasWaitingFile(const Connection *connection, long person);
// Asks where to save the file of an event, or the oldest one of a person if that is 0.
void SaveFile(Connection *connection, long person, unsigned long event);
// Whether there is any file that can be declined, taken back or stopped.
Boolean HasFile(const Connection *connection, long person);
void StopFile(Connection *connection, long person, unsigned long event);
// How far a file is, or an empty string.
void GetProgress(const Connection *connection, long person, Str255 text);
void GetSizeText(long size, Str31 text);
// Whether the event loop should come around often.
Boolean AreFilesMoving(void);

// For Connection.c. The room has the offer, or didn't take it if `event` is 0.
void FileWasPosted(Connection *connection, unsigned long number, unsigned long event);
typedef enum { kFileIsUnknown, kFileIsKnown, kFileWasAccepted } FileNews;
FileNews NoteFile(Connection *connection, const ChatEvent *event);
// The connection is closed, or the room has started again and knows nothing of them.
void ForgetFiles(Connection *connection, Boolean tells);

// One thing to tell the room or to ask it: a step if there is one, or else the next piece.
typedef struct {
    unsigned long event;
    FileStep step;
    Boolean isMine;              // We send the file
    long offset;
    short length;                // Of the piece in `bytes`
} FileWork;

Boolean WantedFile(Connection *connection, FileWork *work, unsigned char *bytes);
typedef enum { kAnswerIsThere, kAnswerLost, kAnswerRefused } FileAnswer;
void FileAnswered(Connection *connection, const FileWork *work, FileAnswer answer, const unsigned char *bytes, long length);

// MARK: - PeopleList.c

enum { kPersonHeight = 17 };  // Of a row: an icon and a dot

// The icon of AfterTalk's Network Map for a Mac model, by its name. A compact Mac stands for all others.
short IconOfMac(const unsigned char *model);

// Makes the list, which draws its rows from `connection`.
ListHandle NewPeopleList(WindowPtr window, const Rect *frame, Connection *connection);
// Shows the people as they are now. The same person stays selected.
void UpdatePeopleList(ListHandle list);
// Draws one person again, who began or stopped writing.
void UpdatePerson(ListHandle list, long person);

// MARK: - ChatWindow.c, called by Drag.c

void GetInputFrame(WindowPtr window, Rect *frame);
// Returns false if the words are too long. They are in UTF-8 or in MacRoman.
Boolean DropInChatWindow(WindowPtr window, Handle words, Boolean isText, Point where);
Boolean DropFile(WindowPtr window, short volume, long folder, ConstStringPtr name);

// MARK: - ChatWindow.c, called by Connection.c

// `news` is only for events of files.
void ShowEvent(Connection *connection, const ChatEvent *event, FileNews news);
// A gray line from the program itself, not from the room: in the window of a person, or of the room if `person`
// is 0 or has no window.
void ShowNote(Connection *connection, long person, ConstStringPtr text);
// The room started again and counts from 1, so nobody can answer what is in the windows.
void ForgetLines(Connection *connection);
void ShowPeople(Connection *connection);
// Somebody began or stopped writing.
void ShowTyping(Connection *connection, long person);
// A file for or from a person is further than before.
void ShowProgress(Connection *connection, long person);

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
void InsertEmoji(WindowPtr window, short index);
void ToggleChatPalette(WindowPtr window);
// Of the selected text in the input, or of the next letter.
Look ChatWindowLook(WindowPtr window);
void StyleChatWindow(WindowPtr window, Look remove, Look add);
Boolean CanOpenDirect(WindowPtr window);
void OpenDirectWindow(WindowPtr window);
void ChoosePicture(WindowPtr window);
// What a file can be sent to is the window of one person.
Boolean CanSendFile(WindowPtr window);
Boolean CanSaveFile(WindowPtr window);
Boolean CanStopFile(WindowPtr window);
void DoFileItem(WindowPtr window, short item);
// About the message where the person clicked in the transcript, or else the newest one.
Boolean CanAnswer(WindowPtr window);
void Answer(WindowPtr window);
// With an emoji, by its place in the menu.
void React(WindowPtr window, short item);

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
