// Script.c
// Commands for AppleScript, from System 7 on. Their names are in the `aete` resource of Chat.r:
//
//     tell application "AfterTalk Chat"
//         list rooms
//         join room "Lobby" nickname "Ada"
//         send message "Hello" in room "Lobby" to person "Grace"
//         list people "Lobby"
//         read transcript "Lobby"
//         leave room "Lobby"
//     end tell
//
// Nothing that somebody else writes in a room can start a script. Scripts on other Macs need Program Linking,
// which the owner of this Mac turns on and gives to people by name.
//
// References:
// - Inside Macintosh: Interapplication Communication, Chapters 4 "Responding to Apple Events" and 8 "Apple Event
//   Terminology Resources"

#include "Chat.h"

enum {
    kOurEvents = 'ATch',
    kListRooms = 'LRoo', kJoinRoom = 'Join', kLeaveRoom = 'Leav', kSendMessage = 'Send', kListPeople = 'LPeo',
    kReadTranscript = 'Tran',
    kDirect = '----', kInRoom = 'Room', kToPerson = 'Pers', kNickname = 'Nick',
    kFailed = -10000,        // `errAEEventFailed`
    kNoSuchThing = -1728,    // `errAENoSuchObject`
};

static OSErr Fail(AppleEvent *reply, OSErr error, ConstStringPtr text) {
    if (reply->descriptorType != 'null') AEPutParamPtr(reply, 'errs', 'TEXT', text + 1, text[0]);
    return error;
}

// Leaves `text` empty if the script does not give the parameter. An empty or too long one is an error, and not the
// same as none: a message to nobody must not go to everybody.
static OSErr GetText(const AppleEvent *event, AEKeyword keyword, StringPtr text, short limit) {
    DescType type;
    Size length;
    OSErr error = AEGetParamPtr((AppleEvent *)event, keyword, 'TEXT', &type, (Ptr)text + 1, limit, &length);
    text[0] = 0;
    if (error == errAEDescNotFound) return noErr;
    if (error != noErr) return error;
    if (length == 0 || length > limit) return paramErr;
    text[0] = length;
    return noErr;
}

// The rule for every command: a parameter that we did not look at is an error (p. 4-35).
static Boolean HasMissedParameters(const AppleEvent *event) {
    DescType type;
    Size length;
    return AEGetAttributePtr((AppleEvent *)event, 'miss', '****', &type, NULL, 0, &length) == noErr;
}

// In MacRoman, as scripts have it.
static OSErr PutName(AEDescList *list, ConstStringPtr name) { return AEPutPtr(list, 0, 'TEXT', name + 1, name[0]); }

// The window that a script means: by the name of its room, or else the first.
static OSErr GetRoomWindow(const AppleEvent *event, AppleEvent *reply, AEKeyword keyword, WindowPtr *window) {
    Str32 room;
    OSErr error = GetText(event, keyword, room, 32);
    if (error != noErr) return error;
    *window = FindRoomWindow(room);
    return *window != NULL ? noErr : Fail(reply, kNoSuchThing, "\pYou are not in that room.");
}

static pascal OSErr ListRooms(const AppleEvent *event, AppleEvent *reply, long reference) {
    AEDescList list;
    Str32 name;
    ATAddress address;
    short i;
    OSErr error;
    (void)reference;
    if (HasMissedParameters(event)) return errAEParamMissed;
    FindRoomsNow();
    error = AECreateList(NULL, 0, false, &list);
    if (error != noErr) return error;
    for (i = 0; error == noErr && GetRoom(i, name, &address); i++) error = PutName(&list, name);
    if (error == noErr) error = AEPutParamDesc(reply, kDirect, &list);
    AEDisposeDesc(&list);
    return error;
}

// The command ends when the room has let us in and we know who is there, so that a script can write to them next.
static OSErr WaitForRoom(ConstStringPtr room, AppleEvent *reply) {
    long limit = Ticks() + 30 * kTicksPerSecond;  // AppleScript itself waits for a minute
    Boolean isOpen = false;
    do {
        WindowPtr window = FindRoomWindow(room);
        if (window == NULL) return Fail(reply, kFailed, "\pThere is not enough memory for another room.");
        isOpen = false;
        switch (GetRoomState(WindowConnection(window))) {
        case kRoomIsOpen:
            if (!HasNickname(WindowConnection(window), gSettings.nickname)) {
                return Fail(reply, kFailed, "\pThe room does not allow this name, so you keep the old one.");
            }
            if (KnowsPeople(WindowConnection(window))) return noErr;
            isOpen = true;
            RunWhileWaiting();
            break;
        case kRoomRefused: return Fail(reply, kFailed, "\pThe room did not let you in. Its window says why.");
        case kRoomIsAsked: RunWhileWaiting();
        }
    } while (Ticks() < limit);
    return isOpen ? noErr : Fail(reply, kFailed, "\pThe room has not answered yet.");
}

static pascal OSErr JoinRoom(const AppleEvent *event, AppleEvent *reply, long reference) {
    Str32 room, name;
    Str31 nickname, old;
    WindowPtr window;
    ATAddress address;
    short i;
    OSErr error = GetText(event, kDirect, room, 32);
    (void)reference;
    if (error == noErr) error = GetText(event, kNickname, nickname, 31);
    if (error != noErr) return error;
    if (HasMissedParameters(event)) return errAEParamMissed;
    FindRoomsNow();
    for (i = 0; GetRoom(i, name, &address); i++) {
        if (!EqualString(name, room, false, true)) continue;
        CopyString(old, gSettings.nickname, 31);
        if (nickname[0] != 0) SetNickname(nickname);
        if (gSettings.nickname[0] == 0) return Fail(reply, kFailed, "\pGive a nickname.");
        OpenRoomWindow(name, address);
        error = WaitForRoom(name, reply);
        window = FindRoomWindow(name);
        // The name that the room refused is not to be tried again in the next one.
        if (window != NULL && GetRoomState(WindowConnection(window)) == kRoomIsOpen
            && !HasNickname(WindowConnection(window), gSettings.nickname)) SetNickname(old);
        return error;
    }
    return Fail(reply, kNoSuchThing, "\pThere is no such room on the network.");
}

static pascal OSErr LeaveRoomCommand(const AppleEvent *event, AppleEvent *reply, long reference) {
    WindowPtr window;
    OSErr error = GetRoomWindow(event, reply, kDirect, &window);
    (void)reference;
    if (error != noErr) return error;
    if (HasMissedParameters(event)) return errAEParamMissed;
    CloseChatWindow(window);
    return noErr;
}

static pascal OSErr SendMessage(const AppleEvent *event, AppleEvent *reply, long reference) {
    static unsigned char roman[kMaxText], text[kMaxText];
    WindowPtr window;
    Connection *connection;
    Str255 name, other;
    Person person;
    DescType type;
    Size length;
    long to = 0;
    short i;
    OSErr error = AEGetParamPtr((AppleEvent *)event, kDirect, 'TEXT', &type, (Ptr)roman, kMaxText, &length);
    (void)reference;
    if (error == noErr) error = GetText(event, kToPerson, name, 255);
    if (error != noErr) return error;
    error = GetRoomWindow(event, reply, kInRoom, &window);
    if (error != noErr) return error;
    if (HasMissedParameters(event)) return errAEParamMissed;
    if (length == 0) return Fail(reply, kFailed, "\pThe message is empty.");
    if (length <= kMaxText) length = RomanToText(roman, length, text, sizeof text);
    if (length < 0 || length > kMaxText) return Fail(reply, kFailed, "\pThe message is longer than 500 characters.");
    connection = WindowConnection(window);
    if (name[0] != 0) {
        // Nicknames are not unique. Only one who can get the message counts, and it must be clear who is meant.
        Boolean isHere = false, isMe = false;
        for (i = 0; GetPerson(connection, i, &person); i++) {
            NameToRoman(person.name, other);
            if (person.id == 0 || !EqualString(other, name, false, true)) continue;
            isHere = true;
            if ((person.flags & kPersonIsMe) != 0) {
                isMe = true;
            } else if ((person.flags & kPersonTakesDirect) != 0) {
                if (to != 0) return Fail(reply, kFailed, "\pMore than one person has that name.");
                to = person.id;
            }
        }
        if (!isHere) return Fail(reply, kNoSuchThing, "\pThat person is not in the room.");
        if (to == 0 && isMe) return Fail(reply, kFailed, "\pThat person is you.");
        if (to == 0) return Fail(reply, kFailed, "\pThat person does not take direct messages.");
    }
    if (!SendText(connection, to, 0, kPostMessage, text, length, NULL)) {
        return Fail(reply, kFailed, "\pThe last messages are still on their way. Try again later.");
    }
    return noErr;
}

static pascal OSErr ListPeople(const AppleEvent *event, AppleEvent *reply, long reference) {
    WindowPtr window;
    AEDescList list;
    Person person;
    Str255 name;
    short i;
    OSErr error = GetRoomWindow(event, reply, kDirect, &window);
    (void)reference;
    if (error != noErr) return error;
    if (HasMissedParameters(event)) return errAEParamMissed;
    error = AECreateList(NULL, 0, false, &list);
    if (error != noErr) return error;
    for (i = 0; error == noErr && GetPerson(WindowConnection(window), i, &person); i++) {
        NameToRoman(person.name, name);
        if (person.id != 0) error = PutName(&list, name);
    }
    if (error == noErr) error = AEPutParamDesc(reply, kDirect, &list);
    AEDisposeDesc(&list);
    return error;
}

static pascal OSErr ReadTranscript(const AppleEvent *event, AppleEvent *reply, long reference) {
    WindowPtr window;
    TEHandle transcript;
    Handle text, roman;
    OSErr error = GetRoomWindow(event, reply, kDirect, &window);
    (void)reference;
    if (error != noErr) return error;
    if (HasMissedParameters(event)) return errAEParamMissed;
    transcript = WindowTranscript(window);
    if (!GetFieldTexts(transcript, 0, (*transcript)->teLength, &text, &roman)) return memFullErr;
    DisposeHandle(text);
    HLock(roman);
    error = AEPutParamPtr(reply, kDirect, 'TEXT', *roman, GetHandleSize(roman));
    DisposeHandle(roman);
    return error;
}

void InstallScriptCommands(void) {
    AEInstallEventHandler(kOurEvents, kListRooms, NewAEEventHandlerUPP(ListRooms), 0, false);
    AEInstallEventHandler(kOurEvents, kJoinRoom, NewAEEventHandlerUPP(JoinRoom), 0, false);
    AEInstallEventHandler(kOurEvents, kLeaveRoom, NewAEEventHandlerUPP(LeaveRoomCommand), 0, false);
    AEInstallEventHandler(kOurEvents, kSendMessage, NewAEEventHandlerUPP(SendMessage), 0, false);
    AEInstallEventHandler(kOurEvents, kListPeople, NewAEEventHandlerUPP(ListPeople), 0, false);
    AEInstallEventHandler(kOurEvents, kReadTranscript, NewAEEventHandlerUPP(ReadTranscript), 0, false);
}
