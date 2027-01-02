---
title: Chat Rooms
description: Host a chat room for the vintage Macs on your network, and join in from AfterTalk or Terminal.
---

AfterTalk can host a chat room for the vintage Macs on your network. They connect with AfterTalk Chat, our own program for System 6 through Mac OS 9, or with [GlobalTalk Chat](https://github.com/kalleboo/GlobalTalk-Chat/releases), a free program by Karl Baron for System 7 through Mac OS 9. You can join in from AfterTalk or from Terminal.

To try it without a vintage Mac, open the [Web Demo](/AfterTalk/demo/). AfterTalk Chat is on the desktop of all its Macs, and a room is already open.

## Your room

AfterTalk opens a chat room for you from the start, unless you turn it off in Setup Assistant. It appears on every network AfterTalk uses, including any you connect later, and has the name of your computer.

![Setup Assistant with the switches for the chat room and the Lobby](/AfterTalk/gui/light/wizard-chat.png)
![Setup Assistant with the switches for the chat room and the Lobby](/AfterTalk/gui/dark/wizard-chat.png)

*Chat in Setup Assistant*

To give it another name, open **Settings → Chat**, click **Stop**, enter a **Room Name** and click **Start**.

![Chat settings in AfterTalk with the room name](/AfterTalk/gui/light/settings-chat.png)
![Chat settings in AfterTalk with the room name](/AfterTalk/gui/dark/settings-chat.png)

*Chat settings in AfterTalk*

To start chatting, click **Activity…**, then **Open Chat Window**. Others see you under your [Computer Name](/AfterTalk/docs/transports/#computer-name), here and in every other room. Closing the window takes you out of the room, but the room stays open for everyone else. If you don’t want a room, click **Stop** in **Settings → Chat**. It stays closed until you click **Start** again.

![A chat room in AfterTalk with messages from two vintage Macs and the list of people](/AfterTalk/gui/light/chat-room.png)
![A chat room in AfterTalk with messages from two vintage Macs and the list of people](/AfterTalk/gui/dark/chat-room.png)

*Chatting with two vintage Macs*

To add an emoji, click the smiley next to the text field. Pick one from the groups, or type a word such as “pizza” to find it. You can also type its name between colons, so `:tada:` turns into 🎉.

![The palette of emoji in AfterTalk](/AfterTalk/gui/light/chat-emoji.png)
![The palette of emoji in AfterTalk](/AfterTalk/gui/dark/chat-emoji.png)

*Picking an emoji*

To make a word stand out, select it and click **B**, **I** or **U** next to the text field, or pick a color from the **A** menu. The **Style** menu has the same choices, with the usual shortcuts such as ⌘B on a Mac or Ctrl+B on Linux. Rooms hosted by GlobalTalk Chat only take plain text.

To get someone’s attention, type `@` and their name, such as `@Grace`, or right-click them in the list and choose **Mention in Message**. They see their name in bold and are alerted if they’re doing something else.

To answer one message in particular, right-click it and choose **Reply**. Your message then starts with a short quote, so everyone can tell what it’s about. For a quick thumbs-up, pick an emoji from **React** in the same menu. It appears below the message with your name next to it. Choose the same emoji again to take it back.

To send a picture, click the button with the document next to the text field, or drop a file on the window. You can also copy a picture in another program and paste it. AfterTalk shows it to you first, so you can check that it’s the right one before everyone sees it. Large photos are made smaller, and anything else in the file, such as where the photo was taken, is left out.

![A picture in a chat room in AfterTalk](/AfterTalk/gui/light/chat-picture.png)
![A picture in a chat room in AfterTalk](/AfterTalk/gui/dark/chat-picture.png)

*A picture in the room*

Pictures work in the rooms you host with AfterTalk and in the Lobby. On vintage Macs, they appear in AfterTalk Chat. People who use GlobalTalk Chat see only that there is a picture.

While someone is typing, you see it below the messages. Anyone who hasn’t touched their mouse or keyboard for five minutes is marked “idle” in the list. Neither is saved, and people who use GlobalTalk Chat don’t take part in either.

The **Chat Activity** window lists everyone in the room, along with their Mac and its system version.

## Join a room from AfterTalk

Open the [Chooser](/AfterTalk/docs/chooser/) and select **Chat** to see the rooms on your network, including rooms hosted by a vintage Mac. Double-click one to join.

![The Chooser in AfterTalk with the chat rooms on the network](/AfterTalk/gui/light/chooser-chat.png)
![The Chooser in AfterTalk with the chat rooms on the network](/AfterTalk/gui/dark/chooser-chat.png)

*Chat rooms in the Chooser*

## Join from a vintage Mac

### With AfterTalk Chat

1. Download **AfterTalkChat** from [Releases](https://github.com/codebutler/AfterTalk/releases) and unzip it.
2. Copy `AfterTalkChat.bin` to the Mac, for example with [file sharing](/AfterTalk/docs/file-sharing/). If you’d rather use a floppy disk, `AfterTalkChat.dsk` is an image of one with the program on it.
3. Open it. The rooms on your network show up in a few seconds.
4. Select a room, enter your name and click **Join**.

If you use an [AI assistant with AfterTalk](/AfterTalk/docs/mcp/), you can also ask it to “install AfterTalk Chat on my Mac”. It finds the Mac, gets the program and copies it there. That works best if the Mac has File Sharing or Apple Network Assistant turned on. Otherwise it tells you what to do on the Mac.

The list on the right shows who’s in the room, each with a small picture of their Mac. The gray bars are computers that run AfterTalk, and the people below one are connected through it. A green dot means online, orange means idle, and gray means that nobody is using AfterTalk there. On a black and white screen, the dot is solid for online, striped for idle, and empty for nobody. To talk to one person in private, double-click their name. This works with anyone who also uses AfterTalk Chat. The list also shows who is typing, and you can mention people with `@` here too.

Emoji work too, even on System 6. Click the smiley next to the text field to pick one, or type a name between colons: `:tada:` turns into 🎉. Letters such as ł, й and λ also show up correctly. Only GlobalTalk Chat shows the name of an emoji instead of its picture.

You can write in bold, italics, underlined or in color with the **Style** menu or the **B**, **I** and **U** buttons. A black-and-white Mac shows colored text in black, and GlobalTalk Chat shows all of it as plain text.

To reply or react, click a message and choose **Reply** or **React** from the **Chat** menu, or hold down Control while you click it. The title of the window shows who you’re replying to, and Esc cancels the reply.

You can send a file to one person. Double-click their name to open a private conversation, then drop the file on the text field, or choose **Send File…** from the **Chat** menu. They click **Save** in the conversation to choose where it goes, or **Decline**. Both of you need AfterTalk Chat and have to stay in the room until the file has arrived. The title of the window shows how far it is.

Pictures from others show up in the conversation, in black and white on a Mac without color. To send one, choose **Send Picture…** from the **Chat** menu and pick a PICT file, or copy a picture in another program and paste it. It goes out right away.

When someone writes while you’re busy in another program, the AfterTalk Chat icon blinks in the menu bar. Newer Macs can do more:

| Feature | What the Mac needs |
| --- | --- |
| Click a web address to open it | Internet Config and a browser |
| Hear messages read aloud, in a different voice for each person (**Chat → Speak Messages**) | Speech Manager |
| Drag text in and out of the window | Drag Manager |
| Control it with scripts | AppleScript |
| See the number of new messages in the Control Strip | `AfterTalkChatStrip.bin` in the Control Strip Modules folder |

### With GlobalTalk Chat

1. Download GlobalTalk Chat, copy it to the Mac and open it.
2. Choose **File → Join…**.
3. Select the room, enter a nickname and click **Join**. To change your nickname later, enter the new one and click **Join** again.

Latecomers can catch up: the room keeps its last 500 lines and shows them to anyone who joins.

## Chat from Terminal

Open a room and chat in it:

```bash
aft chat serve --name "Lounge" --join
```

Type a message and press Return to send it. Typing `/me waves` shows up as “Studio waves” if your computer is called Studio. To use another name, add `--computer-name Attic`. To send a picture, type `/picture` and the path of the file, such as `/picture photo.png`. Press Control-C to close the room.

Leave out `--join` to host the room without joining it. The room is open on all your Ethernet networks and LocalTalk over UDP; add `--interface en0` to limit it to one.

To find and join someone else’s room, name the network to look on:

```bash
aft chat rooms --interface en0
aft chat join "Lounge" --interface en0
```

The [AfterTalk daemon](/AfterTalk/docs/remote-daemon/) keeps a room open in the background. A new one has the name of its computer. To change the name, or to close the room for good, use one of these and restart the daemon:

```bash
aft daemon config add-service chat --config-json '{"room":"Lounge"}'
aft daemon config remove-service chat
```

See [`aft chat`](/AfterTalk/docs/cli/#aft-chat--chat-rooms-for-classic-macs) in the [CLI reference](/AfterTalk/docs/cli/) for all options.

## Who can join your room

Anyone who can reach your AppleTalk network can join the room and read the conversation, including people on networks you’ve linked to yours. These rooms have no passwords or encryption, and people on vintage Macs can pick any nickname except the name of your computer while you’re in the room. Private messages in AfterTalk Chat aren’t encrypted either.

## Meet other AfterTalk users in the Lobby

The Lobby is a single chat room shared over the internet by [trusted peers](/AfterTalk/docs/peers/): you, your friends, their friends, and so on.

1. The Lobby comes with [Peer Sharing](/AfterTalk/docs/peers/), which Setup Assistant turns on. If you turned it off, click **Start** in **Settings → Peers**.
2. Select **Chat** in the Chooser and double-click **Lobby**.

![The Lobby in AfterTalk](/AfterTalk/gui/light/chat-lobby.png)
![The Lobby in AfterTalk](/AfterTalk/gui/dark/chat-lobby.png)

*The Lobby*

Others see you only while the window is open. The list on the right shows each computer that runs AfterTalk. Its name also stands for the person using it. People on vintage Macs are listed below the computer they’re connected through. Messages from the last seven days that you missed arrive once you’re connected to a friend.

Expect to meet people you don’t know. Everyone in the Lobby can see your computer’s name and what you write. If you don’t want strangers to know your own name, leave it out of your [Computer Name](/AfterTalk/docs/transports/#computer-name). They can’t see your peer code, and being in the Lobby together doesn’t give them access to your folders, printers or Macs.

### Pictures in the Lobby

You send pictures the same way as in [your own room](#your-room). In the Lobby they are small, and in the colors of a vintage Mac.

Pictures from your trusted peers show up right away. Because anyone can be in the Lobby, AfterTalk doesn’t show you pictures from other people until you ask for them: right-click the message and choose **Show Picture**. Until then, your computer doesn’t even download them.

![The Lobby in AfterTalk with a picture from a trusted peer and one from someone else](/AfterTalk/gui/light/chat-lobby-picture.png)
![The Lobby in AfterTalk with a picture from a trusted peer and one from someone else](/AfterTalk/gui/dark/chat-lobby-picture.png)

*A picture from a trusted peer, and one from someone else*

You can open the last ten pictures from each computer, as long as somebody who has the picture is still running AfterTalk. If you’d rather not see anything from a computer, [block it](#write-to-one-person).

### Trust someone you meet

To share files and printers with someone, right-click their computer, choose **Trust…**, then click **Trust**. They have to agree first: only they see your request, in **Settings → Peers → Requests**, and click **Trust** there. This works even if neither of you is listed in the Directory.

### Check who someone is

Anyone can give a computer any name. To see whether a computer really is your friend’s, right-click it or someone at it in the list and choose **Get Info**. The window shows whether the computer is one of your trusted peers, and its ID. Ask your friend to choose **Get Info** for the first computer in the list, which is their own, and read the ID to you, for example on the phone. If the two match, it’s the right computer.

For your trusted peers you see the Peer ID. Everyone else has a separate Lobby ID there, because the Lobby doesn’t tell strangers your Peer ID. You can select and copy both.

![Get Info for a computer that is not a trusted peer](/AfterTalk/gui/light/chat-info.png)
![Get Info for a computer that is not a trusted peer](/AfterTalk/gui/dark/chat-info.png)

*Get Info for a computer in the Lobby*

For someone on a vintage Mac, the window also shows the Mac’s model and the AfterTalk computer it’s connected to. If that’s your own computer, you see the Mac’s system version and AppleTalk address too. **Get Info** also works in other chat rooms.

### Write to one person

Double-click someone in the list, or right-click them and choose **Message…**. Only that person can read what you write, and they don’t have to be your peer. Others can tell that you wrote to someone, but not to whom. If their computer is off, the message waits for up to seven days.

While you write to one of your peers, they can see that you’re typing, as long as your computers are connected directly. Nobody sees when you type in the Lobby itself.

#### Send a file

You can send files to your trusted peers. Drop one on the conversation, or click the button with the document next to the text field. A small window asks the other person whether to **Save** or **Decline** it. Nothing is sent until they click **Save**.

![A window in AfterTalk that asks whether to save a file from a trusted peer](/AfterTalk/gui/light/chat-file-offer.png)
![A window in AfterTalk that asks whether to save a file from a trusted peer](/AfterTalk/gui/dark/chat-file-offer.png)

*Basement offers a file*

Each file has its own window, which shows you how far it is. If you close it before the file has arrived, AfterTalk asks whether to stop the transfer. Save as many files as you like: four arrive at a time, and the others wait for their turn.

![A window in AfterTalk that shows how much of a file has arrived](/AfterTalk/gui/light/chat-file-progress.png)
![A window in AfterTalk that shows how much of a file has arrived](/AfterTalk/gui/dark/chat-file-progress.png)

*Another one is on its way*

Files you save go to your Downloads folder. Vintage Mac files arrive complete, with their icon and resource fork. If the connection drops or one of you quits AfterTalk, the transfer picks up where it left off the next time you’re both connected. An offer is good for seven days, and you can stop a transfer at any time.

AfterTalk never opens a file for you. On a Mac, macOS checks a program you received before you open it for the first time, just like one from the web. To send a folder, make an archive of it first.

People you have written with stay in the list for seven days, marked “away” when they aren’t in the Lobby. Double-click them to read the conversation again or write more.

If their computer isn’t one of your trusted peers, a banner at the top of the conversation says so.

![A conversation in AfterTalk with someone who is not a peer](/AfterTalk/gui/light/chat-message.png)
![A conversation in AfterTalk with someone who is not a peer](/AfterTalk/gui/dark/chat-message.png)

*A conversation with someone who isn’t a peer*

You can only write to people who use AfterTalk. Those on vintage Macs see just the room.

To hide everything from a computer, click **Block** in the conversation, or right-click the computer in the list. People who wrote in the Lobby stay in the list for a day after they leave, so you can still block them. Its user isn’t told. To unblock it, open **Settings → Chat** and click **Blocked Computers…**. Private messages and trust requests it sent in the meantime stay hidden. To hear only from your peers, turn off **Accept messages from people who are not my peers** there; people you wrote to first can still answer.

### Vintage Macs in the Lobby

While Peer Sharing is on, vintage Macs on your network can join too: the room **Lobby** shows up in AfterTalk Chat and GlobalTalk Chat. AfterTalk Chat shows the same list of computers as AfterTalk. In GlobalTalk Chat, someone on a vintage Mac called Ben, connected through the computer Studio, appears as “Studio/Ben”, and the person at Studio itself as “Studio/AfterTalk”. AfterTalk Chat can send pictures here too, and shows those from your trusted peers. Of other pictures it says only that there is one. Only Macs on the same network as your computer see your Lobby, not those behind a router.

### Use the Lobby from Terminal

```bash
aft p2p run --join-lobby
```

Others see the name of your computer; add `--name Attic` to use another one. Type `/trust Studio` to make the computer Studio a trusted peer. The person there has to agree first.

To send a picture to everyone, type `/picture` and the path of the file. To write to one person, type their computer’s name after `/msg`. To send a file to a trusted peer, use `/send`. When somebody offers you one, `/save` puts it in your Downloads folder, or in another one that you name, and `/stop` declines it. `/block` and `/unblock` hide and show what comes from a computer. Put names with spaces in quotes:

```text
/msg Studio Are you there?
/msg "Ben's Mac" Hello
/send Studio ~/Documents/Read Me
/save Studio
/block Noisy
```

Add `--no-lobby-messages-from-anyone` to let only your peers, and people you wrote to first, write to you directly.

### Turn off the Lobby

No central server runs the Lobby. Every computer that takes part stores the messages of the last week (up to 2,000) and passes them along, even if nobody there is chatting. To opt out, turn off **Show the Lobby** in **Settings → Chat**. In Terminal, run `aft p2p run --no-lobby`, or set `"lobby": false` for the `p2p` service in `aft daemon`.

The Lobby isn’t available in the browser yet.
