# Building and testing a classic Mac app with AfterTalk

How to write a program for System 6 to Mac OS 9, put it on an emulated Mac, use it and check the result, without
touching the Mac by hand. An AI assistant can do all of it through AfterTalk's MCP server. The examples come from
AfterTalk Chat ([`classic/`](../../classic/README.md)), and every step here has been run against emulated Macs.

## 1. Build

The programs in `classic/` are C, compiled by [Retro68](https://github.com/autc04/Retro68) for the 68000. One such
program runs on every Mac from System 6 to Mac OS 9, because PowerPC Macs run 68k code too. The command is in
[`classic/README.md`](../../classic/README.md#building). Two of the files it writes matter:

| File | Use |
| --- | --- |
| `.bin` | MacBinary: both forks, type and creator in one file. This is the one to copy to a Mac |
| `.dsk` | A floppy disk image with the program on it |

Ask the Mac what it has at the start (`Gestalt`, and whether a trap exists), and leave out what is missing.

Things that cost us time:

- From System 7 on, the Notification Manager blinks an icon suite (`ics#`) in the menu bar. With only a `SICN` it
  shows nothing and reports no error.
- Retro68's free headers have no `.MPP` and `.ATP` calls, no Control Strip and no `NewGestaltValue`. Write these
  from Apple's documentation. Apple's own headers may not be passed on.
- The Control Strip redraws a module only when its width changes.
- Fonts in the program's own resources (`FOND` and `NFNT`) work from System 6 on without installing anything, also in
  TextEdit. In an `NFNT` with 4 or 8 bits for each dot, `rowWords` still counts as if it had one. With the real length
  the Mac crashes.
- Fonts with colors show wrong colors on 7.5.5 and 8.1 with thousands of colors. AfterTalk Chat has black and white
  fonts only, and a draw hook (`TECustomHook`) that copies color pictures where TextEdit would draw these characters.

## 2. Get a Mac

| Emulator | Systems we test | Network |
| --- | --- | --- |
| Snow | 6.0.8 | Ethernet card on SCSI |
| Basilisk II | 7.5.5 and 8.1 | Ethernet |
| SheepShaver | 9.0.4 | Ethernet |

On Linux, `scripts/vm-lab/live_mac.py` starts Basilisk II and SheepShaver, and `live_snow.py` starts Snow. They
fetch what they need, join the Macs to a private network that has no way to the internet, and offer `click`,
`type`, `key`, `drag`, `choose_menu` and `screenshot`. [VM Lab Setup](VM_LAB_SETUP.md) has the packages to install, and the Macs
to use on a Mac.

## 3. Work on the Mac through the MCP server

Start `aft mcp`, or add it to your assistant as described in the
[MCP guide](../../website/src/content/docs/docs/mcp.md). Every call takes the network it should use, for example
`"transport": {"type": "ethertalk", "interface": "eth0"}`.

Our Mac OS 8.1 disk has the Apple Network Assistant client, and that is enough for the whole cycle:

| Step | Tool | Arguments that matter |
| --- | --- | --- |
| Find the Mac | `ana_discover` | |
| Copy the program and open it | `ana_copy_items` | `local_paths` with the `.bin`, `destination: "desktop"`, `copy_and_open: true` |
| Copy the next build over it | `ana_copy_items` | the same, with `conflict_policy: "replace"`. Quit the program first |
| Look | `ana_screenshot` | |
| Type a text or a key | `ana_input` | `action: "type"` with `text`, or `action: "key"` with `key` and `modifiers` |
| Type and look in one call | `ana_input` | `capture_screenshot: true`, and `settle_ms` for the time the Mac needs to draw |

`target` can be the Mac's name or its AppleTalk address. Use the address that `ana_discover` shows when you make
many calls: with a name, each call first spends its whole `timeout_seconds` on the search.

## 4. Use the program through scripts

Keys and clicks depend on where things are on the screen. From System 7 on a program can also take commands over the
network, which is called Program Linking. AfterTalk sends them with AppleTalk, without any script on the Mac.

Someone has to turn it on at the Mac once. `live_mcp_script.py` does this with clicks:

1. Open the File Sharing control panel. Give the Mac an owner name and a password. Mac OS 8.1 takes at most
   8 characters.
2. Start Program Linking in the same panel, and wait until it says that it is on.
3. Open Users & Groups, then the owner, then Sharing, and tick "Allow user to link to programs on this computer".
   On our disk not even the owner had this. Without it every command ends with session error 7.

Then, with the `credentials` of the owner:

| Step | Tool | Arguments that matter |
| --- | --- | --- |
| See which programs take commands | `ppc_list_ports` | |
| Read a program's own commands | `ppc_get_dictionary` | `port_name`, the name of the program |
| Send one command | `ppc_send_event` | `port_name`, `event_class`, `event_id`, `parameters`, `wait_reply: true` |
| Run a script | `applescript_run` | `script`, `default_target` |

The dictionary has the four-letter codes that `ppc_send_event` wants. The main parameter is called `----`:

```json
{"port_name": "AfterTalk Chat", "event_class": "ATch", "event_id": "Send",
 "parameters": {"----": "Hello from a script", "Room": "Test Room"}, "wait_reply": true}
```

`applescript_run` knows the standard commands, such as `quit`. It can't read a program's own words yet, such as
`list people`. Use `ppc_send_event` for these.

To offer such commands, a program needs an `aete` resource with the words, the "high-level event aware" bit in its
`SIZE` resource, and a handler for each event (`classic/chat/Script.c`). Answer a command that can't be done with an
error number and a sentence, so that whoever sent it learns why.

## 5. Check the result

Look in two places. The screenshot shows what a person would see, and the log of the other side shows what really
arrived. For the chat app that is `aft --log-level debug chat serve`, whose log has a line for everyone who
joins, leaves or says something. A test that only looks at the screen misses a message that was never sent.

## 6. System 6

System 6 has no Program Linking, no AppleScript and no Network Assistant client in our tests, so the MCP tools
can't reach it. `live_snow.py` puts the program on the disk before the start and lets it run in place of the Finder, and
the test then presses keys in the emulator's window. What the program did is read from the server's log.

## 7. Automatic tests

| Test | What it does |
| --- | --- |
| `scripts/vm-lab/live_chat_app.py` | Four Macs, from 6.0.8 to 9.0.4, talk in one room, and try menus, links and dragging |
| `scripts/vm-lab/live_mcp_script.py` | Mac OS 8.1, used only through `aft mcp` where that is possible. Installs the app in the three ways that AfterTalk explains to AI assistants (`ClassicChatInstallGuide.swift`) |
| `scripts/vm-lab/live_mcp_chat.py` | The same for the small test program, with a second build copied over the first |

```bash
sudo python3 scripts/vm-lab/live_chat_app.py --aft aft-bin/aft
```

They need no assistant, so they can run for every change. Lessons for new ones:

- Wait for something you can see or read in a log, never for a fixed time if you can avoid it.
- In Snow the Windows key (`super` in xdotool) is Command, and the left Alt key is Option.
- Basilisk II handles the mouse button before the keys that came with it. Hold Control for half a second before a
  Control-click.
- Snow only takes keys while its window has the focus.
- SheepShaver can't play sound: it ends at the first one, and without sound a program that speaks waits for ever.
  Test sound in Basilisk II. With `SDL_AUDIODRIVER=disk` it writes what it plays to a file.
- Empty the Startup Items folder, or other windows lie on top of yours.
