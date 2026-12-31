---
title: Chat Rooms
description: Open a chat room that vintage Macs join over AppleTalk with GlobalTalk Chat.
---

AfterTalk can open a chat room for the vintage Macs on your network. People join it with [GlobalTalk Chat](https://github.com/kalleboo/GlobalTalk-Chat/releases), a free program by Karl Baron for System 7 through Mac OS 9, and you can take part from Terminal.

## Open a room

Run this on the computer with AfterTalk, with the interface that your Macs are connected to:

```bash
aft chat serve --interface en0 --name "Lounge" --nickname Ada
```

Type a message and press Return to send it. A message such as `/me waves` tells what you do. The room closes when you press Control-C.

Leave out `--nickname` if this computer should only host the room. To keep a room open in the background, add it to the [AfterTalk service](/AfterTalk/docs/remote-daemon/):

```bash
aft daemon config add-service chat --config-json '{"room":"Lounge","transport":{"type":"ethertalk","interface":"en0"}}'
```

## Join from a vintage Mac

1. Download GlobalTalk Chat, copy it to the Mac and open it.
2. Choose **Join…** from the **File** menu.
3. Select the room, enter a nickname and click **Join**.

People who join later see the last 500 lines of the conversation.

## Join from Terminal

You can also join rooms from another computer with AfterTalk, whether AfterTalk or a Mac hosts them:

```bash
aft chat rooms --interface en0
aft chat join "Lounge" --nickname Ben --interface en0
```

## Who can read along

GlobalTalk Chat has no passwords and no encryption. Everyone who can reach your AppleTalk network can join the room and read what is said, under any nickname except yours. That includes people whose networks you have linked to your own.

See [`aft chat`](/AfterTalk/docs/cli/#aft-chat--chat-rooms-for-classic-macs) in the [CLI reference](/AfterTalk/docs/cli/) for all options.
