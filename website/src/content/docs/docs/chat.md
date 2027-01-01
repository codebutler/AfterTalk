---
title: Chat Rooms
description: Open a chat room that vintage Macs join over AppleTalk with AfterTalk Chat or GlobalTalk Chat.
---

AfterTalk can open a chat room for the vintage Macs on your network. People join it with AfterTalk Chat, our own program for System 6 through Mac OS 9, or with [GlobalTalk Chat](https://github.com/kalleboo/GlobalTalk-Chat/releases), a free program by Karl Baron for System 7 through Mac OS 9. You can take part from the AfterTalk app or from Terminal.

## Open a room

1. Open **Settings** and select **Chat**.
2. Give the room a name and enter your nickname.
3. Click **Start**. AfterTalk opens the room again the next time you start it, until you click **Stop**. Macs on every network that AfterTalk uses find the same room, also on networks you connect later.

![Chat settings in AfterTalk with the room name and the nickname](/AfterTalk/gui/light/settings-chat.png)
![Chat settings in AfterTalk with the room name and the nickname](/AfterTalk/gui/dark/settings-chat.png)

*Chat settings in AfterTalk*

Choose **Open Chat Window** in **Activity…** or from the Chat button in the toolbar to take part. The room stays open when you close its window, but you leave it.

![A chat room in AfterTalk with messages from two vintage Macs and the list of people](/AfterTalk/gui/light/chat-room.png)
![A chat room in AfterTalk with messages from two vintage Macs and the list of people](/AfterTalk/gui/dark/chat-room.png)

*A chat room with two vintage Macs*

**Activity…** also shows who is in the room, from which Mac and with which system version.

## Join a room

Select **Chat** in the Chooser to see the rooms on your network, whether AfterTalk or a Mac hosts them. Double-click one to join it.

![The Chooser in AfterTalk with the chat rooms on the network](/AfterTalk/gui/light/chooser-chat.png)
![The Chooser in AfterTalk with the chat rooms on the network](/AfterTalk/gui/dark/chooser-chat.png)

*Chat rooms in the Chooser*

## Join from a vintage Mac

### With AfterTalk Chat

1. Download **AfterTalkChat** from the [releases](https://github.com/codebutler/AfterTalk/releases) and unpack it on this computer.
2. Copy `AfterTalkChat.bin` to the Mac, for example with [AfterTalk's file sharing](/AfterTalk/docs/file-sharing/). `AfterTalkChat.dsk` is the same program on a floppy disk image.
3. Open it. The rooms on your network appear by themselves.
4. Select a room, enter your name and click **Join**.

Its icon blinks in the menu bar when somebody writes while you use another program. The rest depends on the Mac:

| Feature | Needs |
| --- | --- |
| Click a web address to open it | Internet Config with a browser |
| Messages read aloud, with a voice for each person (**Speak Messages** in the **Chat** menu) | Speech Manager |
| Drag text in and out | Drag Manager |
| Control-click for a menu | Mac OS 8 |
| AppleScript commands | AppleScript |
| Number of new messages in the Control Strip | `AfterTalkChatStrip.bin` in the Control Strip Modules folder |

### With GlobalTalk Chat

1. Download GlobalTalk Chat, copy it to the Mac and open it.
2. Choose **Join…** from the **File** menu.
3. Select the room, enter a nickname and click **Join**.

People who join later see the last 500 lines of the conversation.

## Open a room from Terminal

```bash
aft chat serve --name "Lounge" --nickname Ada
```

Type a message and press Return to send it. A message such as `/me waves` tells what you do. The room closes when you press Control-C.

The room is open on every Ethernet network and on LocalTalk over UDP. Add `--interface en0` to open it on one network only.

Leave out `--nickname` if this computer should only host the room. To keep a room open in the background, add it to the [AfterTalk service](/AfterTalk/docs/remote-daemon/):

```bash
aft daemon config add-service chat --config-json '{"room":"Lounge"}'
```

## Join from Terminal

List the rooms on the network and join one:

```bash
aft chat rooms --interface en0
aft chat join "Lounge" --nickname Ben --interface en0
```

## Chat with friends over the internet

The Lobby is a chat room that computers [linked as peers](/AfterTalk/docs/peers/) share. It reaches your friends, their friends and so on. To enter it from Terminal:

```bash
aft p2p run --lobby-name Ada
```

Type a message and press Return to send it. Everyone in the Lobby can see that you are there and read what you write, also people you don't know. They see your name and the name of your computer, but not your Peer Code, and can't reach your folders, printers or Macs.

You see what was said while you were away, for up to seven days. Nobody runs the Lobby: each computer keeps the last 2,000 messages and passes them on, also when nobody there is in the room. To leave your computer out of it, use `aft p2p run --no-lobby`, or set `"lobby": false` for the `p2p` service of `aft daemon`.

The Lobby is not in the desktop app, in the browser or in rooms for vintage Macs yet.

## Who can read along

For the rooms on your own network:


These rooms have no passwords and no encryption. Everyone who can reach your AppleTalk network can join the room and read what is said, under any nickname except yours. That includes people whose networks you have linked to your own.

See [`aft chat`](/AfterTalk/docs/cli/#aft-chat--chat-rooms-for-classic-macs) in the [CLI reference](/AfterTalk/docs/cli/) for all options.
