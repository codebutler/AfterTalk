# AfterTalk's programs for classic Macs

These run on the old Mac itself, from System 6 to Mac OS 9. They are written in C and built with
[Retro68](https://github.com/autc04/Retro68), and like the rest of AfterTalk they are under the
[MIT License](../LICENSE).

| Folder | What it is |
| --- | --- |
| `appletalk/` | Our own small interface to the Mac's `.MPP` and `.ATP` drivers |
| `chat-probe/` | A test program that stays in a chat room and checks that nothing gets lost |

## Building

```bash
docker run --rm -v "$PWD/classic:/src" -w /src ghcr.io/autc04/retro68 bash -c '
  cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE=/Retro68-build/toolchain/m68k-apple-macos/cmake/retro68.toolchain.cmake &&
  cmake --build build'
```

`classic/build/ChatProbe.bin` is the program as MacBinary, and `ChatProbe.dsk` is a floppy disk with it.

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
| `newlib`, the C library | BSD and similar licenses | Keep its notices |

One file of `libretro`, `atomic.c`, is under the GPL without the exception. The linker only takes it if our
code uses C atomics, so it must not.

Apple's own "Universal Interfaces" headers may not be passed on and are not used. Retro68 uses its free
headers unless someone installs Apple's.
