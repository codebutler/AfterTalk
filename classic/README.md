# AfterTalk's programs for classic Macs

These run on the old Mac itself, from System 6 to Mac OS 9. They are written in C and built with
[Retro68](https://github.com/autc04/Retro68), and like the rest of AfterTalk they are under the
[MIT License](../LICENSE).

| Folder | What it is |
| --- | --- |
| `appletalk/` | Our own small interface to the Mac's `.MPP` and `.ATP` drivers |
| `chat/` | AfterTalk Chat, the program for people |
| `strip/` | Its module for the Control Strip, which shows how many messages are new |
| `chat-probe/` | A test program that stays in a chat room and checks that nothing gets lost |

## Building

```bash
docker run --rm -v "$PWD/classic:/src" -w /src ghcr.io/autc04/retro68 bash -c '
  cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE=/Retro68-build/toolchain/m68k-apple-macos/cmake/retro68.toolchain.cmake &&
  cmake --build build'
```

`classic/build/AfterTalkChat.bin` is the program as MacBinary, and `AfterTalkChat.dsk` is a floppy disk with it. The
same goes for `ChatProbe`. `AfterTalkChatStrip.bin` belongs in the Control Strip Modules folder of the System Folder.

## AfterTalk Chat

One program for every system. It looks at the start what the Mac has, and leaves out the rest:

| Feature | Needs |
| --- | --- |
| Rooms, a list of the people under their computers with an icon of each Mac, messages to one person, a blinking icon in the menu bar for new messages | System 6 |
| Emoji and the letters of most European languages, in fonts inside the program | System 6. Emoji in color need a color screen |
| Replies with a quote, and reactions with an emoji | System 6 |
| Pictures in the conversation, sent from a PICT file or the clipboard | System 6. 256 colors need a color screen, and to send them 32-Bit QuickDraw |
| AppleScript commands | AppleScript, from System 7 on |
| Messages read aloud, with a voice for each person | Speech Manager |
| Text dragged in and out | Drag Manager |
| Files to one person, with both forks, as MacBinary II | System 6. Dropping one needs the Drag Manager |
| Web addresses that open with a click | Internet Config, part of Mac OS 8 |
| Number of new messages in the Control Strip | Control Strip |

## How this was written

Other chat programs for classic Macs exist, and GlobalTalk Chat is under the GPL. None of its code may end
up here, so these rules hold for everyone who works in this folder, people and AI assistants alike:

- Don't open, search or copy the source of GlobalTalk Chat, its protocol header included. Don't take over
  its layout, texts or icons either.
- Use AfterTalk's own code and documents, Apple's published documentation and your own packet captures. If
  they don't answer a question, ask someone who knows that program for a description in plain words.
- Say in each file which documents it was written from.

The code here was written by Claude, an AI assistant, at Eric Butler's request, in a working session that
followed these rules from the start. Its sources are named at the top of each file. `chat-probe/` speaks
the room's protocol from the description in `Sources/AfterTalkChat/GlobalTalkChatWire.swift`. That file is
AfterTalk's own implementation, written from the message layouts that were published with GlobalTalk Chat.

## What ends up in a built program

| Part | License | Effect on the program |
| --- | --- | --- |
| Our code | MIT | |
| Retro68's "multiversal" headers and glue code | MIT, from the Executor project | Keep its notice |
| Retro68's start-up code (`libretro`) | GPL 3 with the GCC Runtime Library Exception | None, the exception allows any license |
| `libgcc` | GPL 3 with the GCC Runtime Library Exception | None, the same |
| Pictures of the emoji | MIT, Microsoft's [Fluent emoji](https://github.com/microsoft/fluentui-emoji) | Keep its notice |
| Names of the emoji | MIT, [gemoji](https://github.com/github/gemoji) | Keep its notice |
| Letters that Geneva lacks | Public domain, the font 6x12 of X11 | None |
| `newlib`, the C library | BSD and similar licenses | Keep its notices |

One file of `libretro`, `atomic.c`, is under the GPL without the exception. The linker only takes it if our
code uses C atomics, so it must not.

`chat/Glyphs.r` holds the emoji and letters. `chat/glyphs/make_glyphs.py` made it and says from what.
`chat/PeopleIcons.r` holds the icons in the list of people. `chat/glyphs/make_people_icons.py` makes it from the
desktop app's icons.

`NOTICES.txt` has these notices and goes into the download with the program.

Apple's own "Universal Interfaces" headers may not be passed on and are not used. Retro68 uses its free
headers unless someone installs Apple's.
