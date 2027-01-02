// Chat.r
// Resources of AfterTalk Chat. The numbers are those in Chat.h. The icons were drawn for this project.
#include "Multiverse.r"

// The memory for a conversation in two rooms and some direct ones. A System 6 Mac without MultiFinder
// ignores this and gives a program all the memory there is.
resource 'SIZE' (-1) {
    reserved,
    acceptSuspendResumeEvents,
    reserved,
    canBackground,
    doesActivateOnFGSwitch,
    backgroundAndForeground,
    dontGetFrontClicks,
    ignoreChildDiedEvents,
    is32BitCompatible,
    isHighLevelEventAware,
    localAndRemoteHLEvents,  // Scripts on other Macs, for people with Program Linking
    notStationeryAware,
    dontUseTextEditServices,
    notDisplayManagerAware,
    reserved,
    reserved,
    512 * 1024,
    384 * 1024
};

resource 'MBAR' (128) { { 128, 129, 130, 132, 131 } };

resource 'MENU' (128) {
    128, textMenuProc, 0x7FFFFFFD, enabled, apple,
    {
        "About AfterTalk Chat\0xC9", noIcon, noKey, noMark, plain;
        "-", noIcon, noKey, noMark, plain
    }
};

resource 'MENU' (129) {
    129, textMenuProc, 0x7FFFFFF5, enabled, "File",
    {
        "Chat Rooms", noIcon, "R", noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Close", noIcon, "W", noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Quit", noIcon, "Q", noMark, plain
    }
};

resource 'MENU' (130) {
    130, textMenuProc, 0x7FFFFFFD, enabled, "Edit",
    {
        "Undo", noIcon, "Z", noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Cut", noIcon, "X", noMark, plain;
        "Copy", noIcon, "C", noMark, plain;
        "Paste", noIcon, "V", noMark, plain;
        "Clear", noIcon, noKey, noMark, plain;
        "Select All", noIcon, "A", noMark, plain
    }
};

resource 'MENU' (131) {
    131, textMenuProc, 0x7FFFFEFF, enabled, "Chat",
    {
        "Send Direct Message", noIcon, "D", noMark, plain;
        "Emoji", noIcon, "E", noMark, plain;
        "Send Picture\0xC9", noIcon, noKey, noMark, plain;
        "Reply", noIcon, "Y", noMark, plain;
        "React", noIcon, noKey, noMark, plain;
        "Send File\0xC9", noIcon, "F", noMark, plain;
        "Save File\0xC9", noIcon, "S", noMark, plain;
        "Stop File", noIcon, noKey, noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Show Who Comes and Leaves", noIcon, noKey, noMark, plain;
        "Play Sound in Background", noIcon, noKey, noMark, plain;
        "Speak Messages", noIcon, noKey, noMark, plain
    }
};

// The numbers at the ends are those of QuickDraw's `Style`: bold, italic, underlined.
resource 'MENU' (132) {
    132, textMenuProc, 0x7FFFFFDD, enabled, "Style",
    {
        "Plain Text", noIcon, noKey, noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Bold", noIcon, "B", noMark, 1;
        "Italic", noIcon, "I", noMark, 2;
        "Underline", noIcon, "U", noMark, 4;
        "-", noIcon, noKey, noMark, plain;
        "Color", noIcon, noKey, noMark, plain
    }
};

// In the order of the numbers in docs/CLASSIC_CHAT_PROTOCOL.md.
resource 'MENU' (133) {
    133, textMenuProc, 0x7FFFFFFD, enabled, "Color",
    {
        "Default", noIcon, noKey, noMark, plain;
        "-", noIcon, noKey, noMark, plain;
        "Red", noIcon, noKey, noMark, plain;
        "Orange", noIcon, noKey, noMark, plain;
        "Green", noIcon, noKey, noMark, plain;
        "Blue", noIcon, noKey, noMark, plain;
        "Purple", noIcon, noKey, noMark, plain;
        "Gray", noIcon, noKey, noMark, plain
    }
};

// In the order of `ReactTo`. Names, as the menus of old systems can't show our fonts.
resource 'MENU' (134) {
    134, textMenuProc, allEnabled, enabled, "React",
    {
        "Thumbs Up", noIcon, noKey, noMark, plain;
        "Thumbs Down", noIcon, noKey, noMark, plain;
        "Laughing", noIcon, noKey, noMark, plain;
        "Party", noIcon, noKey, noMark, plain;
        "Surprised", noIcon, noKey, noMark, plain;
        "Sad", noIcon, noKey, noMark, plain;
        "Looking", noIcon, noKey, noMark, plain;
        "Thanks", noIcon, noKey, noMark, plain
    }
};

resource 'ALRT' (128) {
    { 60, 80, 200, 420 }, 128,
    { OK, visible, silent; OK, visible, silent; OK, visible, silent; OK, visible, silent },
    alertPositionMainScreen
};

resource 'DITL' (128) {
    {
        { 108, 260, 128, 328 }, Button { enabled, "OK" };
        { 12, 14, 44, 46 }, Icon { disabled, 128 };
        { 12, 60, 28, 328 }, StaticText { disabled, "AfterTalk Chat" };
        { 34, 60, 100, 328 }, StaticText { disabled, "Chat with the Macs on your AppleTalk network "
            "and with your trusted peers in AfterTalk.\n\n\0xA9 2027 Eric Butler. MIT License." }
    }
};

resource 'ALRT' (129) {
    { 60, 80, 180, 420 }, 129,
    { OK, visible, sound1; OK, visible, sound1; OK, visible, sound1; OK, visible, sound1 },
    alertPositionMainScreen
};

resource 'DITL' (129) {
    {
        { 88, 260, 108, 328 }, Button { enabled, "OK" };
        { 12, 14, 44, 46 }, Icon { disabled, 128 };
        { 12, 60, 78, 328 }, StaticText { disabled, "^0^1" }
    }
};

resource 'vers' (1) {
    0x00, 0x10, development, 0x01, verUS,
    "0.1",
    "0.1, AfterTalk"
};

// The Finder takes the name of this type and number from the program's creator.
data 'ATch' (0) { $"00" };

resource 'FREF' (128) { 'APPL', 0, "" };
resource 'BNDL' (128) {
    'ATch', 0,
    {
        'ICN#', { 0, 128 };
        'FREF', { 0, 128 }
    }
};

resource 'ICN#' (128) {
    {
        $"00000000 00000000 0003FFF0 00055548"
        $"0008AAA4 00115542 001AAAAA 00155556"
        $"001AAAAA 0FFFFD56 100006AA 20000356"
        $"400001AA 40000142 400001A4 439CE148"
        $"439CE108 439CE188 40000188 40000150"
        $"40000130 20000230 10000410 083FF800"
        $"08400000 08800000 09000000 09000000"
        $"0A000000 0C000000 08000000 00000000",
        $"00000000 00000000 0003FFF0 0007FFF8"
        $"000FFFFC 001FFFFE 001FFFFE 001FFFFE"
        $"001FFFFE 0FFFFFFE 1FFFFFFE 3FFFFFFE"
        $"7FFFFFFE 7FFFFFFE 7FFFFFFC 7FFFFFF8"
        $"7FFFFFF8 7FFFFFF8 7FFFFFF8 7FFFFF70"
        $"7FFFFF30 3FFFFE30 1FFFFC10 0FFFF800"
        $"0FC00000 0F800000 0F000000 0F000000"
        $"0E000000 0C000000 08000000 00000000"
    }
};

// The same picture for the two dialogs.
data 'ICON' (128) {
        $"00000000 00000000 0003FFF0 00055548"
        $"0008AAA4 00115542 001AAAAA 00155556"
        $"001AAAAA 0FFFFD56 100006AA 20000356"
        $"400001AA 40000142 400001A4 439CE148"
        $"439CE108 439CE188 40000188 40000150"
        $"40000130 20000230 10000410 083FF800"
        $"08400000 08800000 09000000 09000000"
        $"0A000000 0C000000 08000000 00000000"
};

// Blinks in the menu bar: a picture and its mask. `SICN` is for System 6 (Processes, p. 5-8). The systems after it
// took this `SICN` without an error and showed nothing, on 7.5.5, 8.1 and 9.0.4. They blink an icon suite.
data 'SICN' (128) {
        $"0000 3FFC 4002 8001 8001 8DB1 8DB1 8001"
        $"8001 4002 31FC 1200 1400 1800 1000 0000"
        $"0000 3FFC 7FFE FFFF FFFF FFFF FFFF FFFF"
        $"FFFF 7FFE 3FFC 1E00 1C00 1800 1000 0000"
};

#include "SmallIcon.r"
#include "PeopleIcons.r"
#include "Glyphs.r"

// How the list of people is drawn: three instructions that jump to the address after them, which the program
// fills in (PeopleList.c): move.l 4(pc),-(sp); rts.
data 'LDEF' (128) {
        $"2F3A 0004 4E75 0000 0000"
};

// The words for the commands of Script.c (Interapplication Communication, p. 8-9). The flags are one number here:
// optional $8000, a list $4000, and for the direct parameter changes something $1000.
type 'aete' {
    hex byte; hex byte;                            // Version
    integer; integer;                              // English, Roman
    integer = $$Countof(Suites);
    array Suites {
        pstring; pstring; align word; literal longint; integer; integer;
        integer = $$Countof(Events);
        array Events {
            pstring; pstring; align word; literal longint; literal longint;
            literal longint; pstring; align word; unsigned hex integer;   // Reply
            literal longint; pstring; align word; unsigned hex integer;   // Direct parameter
            integer;   // How many follow. `$$Countof` is wrong in Retro68 for an empty list
            array OtherParams {
                pstring; align word; literal longint; literal longint; pstring; align word; unsigned hex integer;
            };
        };
        integer = 0; integer = 0; integer = 0;     // No classes, comparisons and enumerations
    };
};

resource 'aete' (0) {
    0x1, 0x0, 0, 0,
    {
        "AfterTalk Chat Suite", "Commands for chat rooms", 'ATch', 1, 1,
        {
            "list rooms", "List the chat rooms on the network", 'ATch', 'LRoo',
            'TEXT', "the names of the rooms", 0x4000,
            'null', "", 0x8000,
            0, {};

            "join room", "Join a chat room", 'ATch', 'Join',
            'null', "", 0x8000,
            'TEXT', "the name of the room", 0x1000,
            1, { "nickname", 'Nick', 'TEXT', "your name in the room", 0x8000 };

            "leave room", "Leave a chat room", 'ATch', 'Leav',
            'null', "", 0x8000,
            'TEXT', "the name of the room", 0x9000,
            0, {};

            "send message", "Send a message", 'ATch', 'Send',
            'null', "", 0x8000,
            'TEXT', "the message, up to 500 characters", 0x1000,
            2, {
                "in room", 'Room', 'TEXT', "the name of the room", 0x8000;
                "to person", 'Pers', 'TEXT', "only to this person", 0x8000
            };

            "list people", "List the people in a room", 'ATch', 'LPeo',
            'TEXT', "the names of the people", 0x4000,
            'TEXT', "the name of the room", 0x8000,
            0, {};

            "read transcript", "Get the text of a room's window", 'ATch', 'Tran',
            'TEXT', "what was said", 0x0000,
            'TEXT', "the name of the room", 0x8000,
            0, {}
        }
    }
};
