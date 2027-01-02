# AfterTalk Chat's protocol, version 1

How AfterTalk Chat, our chat program for classic Macs (`classic/chat/`), talks to a chat room of AfterTalk
(`Sources/AfterTalkChat/RoomWire.swift` and `ChatServer+Room.swift`). Written for this project from *Inside
AppleTalk*, 2nd edition, and our own tests (`classic/chat-probe/`). The same rooms also let in Macs with
GlobalTalk Chat, which speak another protocol and find a room by another type of name.

## 1. Basics

- A room is the NBP name `<room>:AfterTalk Room@<zone>` (Inside AppleTalk ch. 7). One name per room.
- The Mac asks with ATP requests, the room answers (ch. 9). The room never asks the Mac anything.
- Numbers are big-endian and packed. Text is UTF-8 with the number of bytes in front, in one byte (`pstr`) or two
  (`text`). Only the NBP name is MacRoman, as all AppleTalk names are.
- ATP user bytes of a request: operation (1), version = 1 (1), zero (2).
  Of an answer: result (1), version (1), zero (2). Result 0 is success.
- A request fits in one packet (578 bytes). An answer uses only as many packets as the request's bitmap asks for.
- A `pstr` holds up to 63 bytes. A message from a Mac holds up to 500 bytes, so that it fits in one packet. One to a Mac
  holds up to 500 characters, which can be 2,000 bytes. It still fits in the four packets of an answer.
- The room sends accents joined with their letters (Unicode's form NFC), and never half a character. It refuses text
  that is not UTF-8 with result 8.
- Unknown bytes at the end of a request or an answer are ignored, so that fields can be added.

## 2. Operations

| # | Name | ATP | Request | Answer |
|---|------|-----|---------|--------|
| 1 | Info | ALO | nothing | kind (1: 1 Lobby, 2 room), people (2), name (`pstr`), note (`text`) |
| 2 | Join | XO | nonce (4), nickname (`pstr`), Mac model (`pstr`, may be empty) | session (4), me (4), run (4), start (4), note (`text`), newest (4) |
| 3 | Poll | ALO | session (4), run (4), after (4), people version (4), wait (1, seconds, at most 20), flags (1, bit 0 = idle), typing mark (4) | run (4), people version (4), more (1), count (1), events, typing mark (4), writers (1, at most 8), then for each person (4), to me (1) |
| 4 | Post | XO | session (4), number (4), to (4, 0 = the room), about (4, an event or 0), kind (1: 0 message, 1 action, 2 reaction, 3 picture, 4 file), text (`text`), styles, for a picture its number (4), for a file its size (4), type (4) and creator (4) | event (4) |
| 5 | People | ALO | session (4), version (4), from (2) | version (4), total (2), count (2), entries |
| 6 | Leave | XO | session (4) | nothing |
| 7 | Typing | ALO | session (4), to (4, 0 = the room), typing (1) | nothing |
| 8 | Get picture | ALO | session (4), event (4), depth (1), offset (4) | size of all dots in bytes (4), dots from the offset on |
| 9 | Put picture | ALO | session (4), number (4), width (2), height (2), depth (1), offset (4), dots | bytes received (4) |
| 10 | File step | ALO | session (4), event (4), step (1: 1 accept, 2 end, 3 arrived) | nothing |
| 11 | Put file | ALO | session (4), event (4), offset (4), bytes | the offset that the room wants next (4) |
| 12 | Get file | ALO | session (4), event (4), offset (4) | bytes from the offset on, or nothing if there are none yet |

An event: number (4), time (4, seconds since 1904, local), kind (1: 1 message, 2 action, 3 came, 4 left,
5 connection lost, 6 note, 7 reaction, 8 reaction taken back, 9 picture, 10 file, 11 step of a file), flags (1, bit 0 = mine, bit 1 = mentions me), from (4), to (4), nickname (`pstr`),
text (`text`), styles, about (4, an event or 0), quote (`pstr`, empty if it is about nothing),
for a picture its width (2) and height (2) on the Mac's screen, for a file its size (4), type (4) and creator (4), for a step
of a file which one (1). A step has the offer in `about`.

The styles of a text: count (1, at most 19), then for each stretch its length in bytes (2, not 0) and its look (1). The
stretches follow each other from the start of the text, plain ones included, and what comes after the last one is plain. So
the longest message with the most styles takes 577 bytes, and still fits in a request. Bits 0 to 2 of a look are those of
QuickDraw's `Style`: bold, italic, underline (Inside Macintosh, Volume I, p. 171). Bits 4 to 6 are the color: 0 usual, 1 red,
2 orange, 3 green, 4 blue, 5 purple, 6 gray. 7 and the other bits are ignored. A stretch that ends inside a character or after
the text makes a bad request.

An entry of the people list: person (4), 0 for a computer at which nobody uses the room; level (1); flags (1,
bit 0 = me, bit 1 = can get direct messages, bit 2 = idle); name (`pstr`); Mac model (`pstr`), empty for a computer and
for someone who uses the room at it. The people after a computer with a higher level are behind it. Every computer has its entry, at level 0.
It also stands for the one who uses AfterTalk there and has its name: then it has the number and the flags of that
person, who has no other entry. The one that hosts the room comes first, then the others by name.

Results: 1 wrong version, 2 no such session, 3 nickname not allowed, 4 too fast, 5 full, 6 text empty or too long,
7 no such person, 8 bad request, 9 no such message or picture,
10 no pictures here, or the picture is not complete.

## 3. Nothing twice, nothing lost

- **Poll** names the last event that the Mac has shown. The same poll can be repeated at will: this is why it
  needs no exactly-once transaction. The room holds it until there is news or `wait` is over.
- **Post** carries a number that the Mac raises by one for each message. If no answer comes,
  the Mac sends the same number again in a new transaction. The room has kept the last number and its event,
  and answers with these instead of posting again. ATP's exactly-once alone ends with the transaction
  (ch. 9, release timer), so it can't do this.
- **Join** has a random number (`nonce`) that stays the same while the program is connected to the room. With
  the same one, the same Mac gets its session back, if it is still open. Otherwise it gets a new one, and the
  room still knows the Mac's last `number` for ten minutes, so a message can also be repeated in the new session.
  With the same one and another nickname, the room ends the open session and the Mac gets a new one. So a person
  changes their name by joining again. If the room does not allow the new name, the open session stays.
- A Mac that is new to the room, or to this `run`, polls `after` the event `start`. That gives it the last 30
  events that it may see.
- After a lost session the Mac joins again and polls `after` its last event. If `run` is the same, it goes
  on without a gap.
- `newest` is the last event that this Mac may see at the time of the join. What a new Mac gets up to there was
  said before it came, so it shows that without a sound or a notice.
- `run` is random at each start of the room. If it differs, the Mac clears its list of event numbers.

## 4. Messages to one person

- `to` in a Post is the number of a person from the list. Only people with AfterTalk Chat have the flag for it.
- Each running AfterTalk Chat has its own number and its own entry in the list, also when two use the same nickname.
  The number is random and belongs to the `nonce`, so a number from before a restart of the room reaches nobody.
- The message takes the next event number, so that one `after` is enough for everything. Nobody else sees more
  of it than the gap in the numbers.
- It goes to that one program, and back to the one that sent it. Someone else under the same nickname doesn't get it.
  But nicknames are not protected: the list can't tell who a new person with a known name really is.
- If that person is not in the room any more, the answer is result 7 and nothing is kept.

## 5. Replies and reactions

- **A reply** is a message or an action with the number of another event in `about`. The room puts who wrote that and how
  it begins into the quote, such as `Ada: Lunch?`, cut to 63 bytes, because a Mac may not have shown it. If the room does
  not have that event any more, the message goes out without a quote.
- **A reaction** is a Post of kind 2 whose text is one emoji, without what only changes its look. The same one by
  the same person again takes it back, so the Mac needs no list of its own. A message takes at most 8 different ones.
- Only messages, actions and pictures can be answered. In messages to one person, both must belong to the same two people:
  for anything else the answer is result 9, so nobody can use `about` to read what was not meant for them.
- `about` in an event is 0 if the room does not have the other one, for example after it expired in the Lobby.
- The Mac shows a reaction as a line of its own. Macs with GlobalTalk Chat get words, such as `(to Ada: "Lunch?") Sure`.

## 6. Pictures

- A Mac never opens a picture file that somebody else made. The room draws each picture for it, in the size and the
  colors that the Mac can show. So the Mac only copies dots to its screen, and a bad file can do it no harm.
- **Dots** are what QuickDraw's `CopyBits` takes, row by row from the top. Each row is a whole number of words. Depth 1
  has a bit for each dot, and a set one is black (Inside Macintosh, Volume I, p. 143). Depth 8 has a byte for each, an
  entry in the system's table of 256 colors. Other depths make a bad request.
- **Getting one.** The event has kind 9, a text such as `[Picture, 400 x 300]` and the size on the Mac, at most 200 by
  150 dots. The Mac asks for the dots when the picture comes onto the screen, one answer after the other, and can throw
  them away at any time to ask again. The size in bytes must fit width, height and depth. Otherwise the Mac drops them.
- **Sending one.** The Mac makes it at most 320 by 240 dots large and sends the dots in pieces, in order, under a number
  that it chose. The answer says how much the room has, and that is where the next piece starts. So any piece can be
  repeated. Then it posts a message of kind 3 with that number. Each Mac has one picture on its way: a new number ends
  the one before.
- The room keeps the last 50 pictures of a conversation and at most 32 MB, none larger than 640 by 480 dots. For older
  ones Get picture has result 9, and the Mac leaves the empty frame. Pictures of messages to one person go to these two only.
- In the Lobby a picture has at most 320 by 240 dots (docs/P2P_PROTOCOL.md section 11.10). Pictures of trusted peers
  come with their event like any other. One that is not there, such as one of a stranger, comes as a message (kind 1)
  with the text, because nobody at the Mac can choose to open it.
- Macs with GlobalTalk Chat get the text.

## 7. Files

- **The offer** is a message to one person of kind 4. Its text is the file's name. So nobody can send a file to everyone, or to
  someone who doesn't have AfterTalk Chat. A Mac can have 4 offers open, and gets result 5 for more.
- Nothing of the file leaves the Mac before the other person accepts it with step 1. Step 2 declines it, takes it back or stops
  it, and both Macs can send it. Each step of one Mac reaches the other as an event of kind 11. Only the two Macs of an offer can
  say or ask something about it: the others get result 9.
- **What is sent** is a MacBinary II file, with the resource fork, type, creator, Finder flags and dates, and after it the
  CRC-32 of all that (4 bytes). `size` counts both. The other Mac compares it with the header, so a damaged
  file is never kept. It keeps only the Finder flags that say something about the file, and never an invisible one.
- **On the way.** The sending Mac puts pieces in order, and each answer says where the next one starts. The other Mac gets them
  from the place where its copy ends. The room holds at most 16 KB in between, and answers with an older offset while it is
  full. So any piece can be repeated, and a file can be larger than the memory of all three.
- The Mac saves the file where its user said, and then sends step 3. If not all of it comes, the Mac deletes what it has. It
  never opens a file by itself.
- A file ends when one of the two leaves the room or is silent for 90 seconds. The room says so with step 2 in their name. Neither the room nor another Mac keeps any of it.

## 8. Signals that are not kept

- **Typing.** A Mac says when somebody starts to write, again every 4 seconds while they go on, and when the field is
  empty. The room forgets it after 8 seconds without a word, when the message is there, and when they leave. A new
  start counts at most once a second. The list in a Poll's answer is always whole, and has only what this Mac may
  know: who writes to the room, and who writes to this one person. The Mac sends back the mark of the list it shows,
  0 for nobody. When the list changes, the room answers a waiting Poll at once. The Mac treats the mark as a number
  without a meaning.
- In the Lobby the room ignores Typing with `to` 0, because strangers would see it.
- **Idle.** A Mac sets the flag in its Polls when nobody has touched the mouse or the keyboard for 5 minutes, in any
  program. The people list then has bit 2 for them, and gets a new version. Somebody who came back counts as idle
  again after a minute at the earliest, so that the list doesn't change all the time.
- **Mentions.** `@` and a nickname, whole and in any case, mention that person: `@Grace`, and for people at other
  computers in the Lobby also `@Anna/Ben`. The room looks for them and sets bit 1 of the event for that Mac. The Mac
  shows the message in bold, and calls for attention if the window isn't in front.
- Macs with GlobalTalk Chat neither send nor get any of this.

## 9. Limits and safety

- A session belongs to the node and network that opened it. It ends after 90 seconds without a request.
- The room removes control characters, and limits messages, joins and sessions for each Mac.
- Both sides check every length against the packet. A Mac drops an answer that doesn't add up.
- Everything is sent in the clear on the local network, direct messages too. The app says so.

## 10. Characters on the Mac

- The Mac has glyphs for what MacRoman has, for about 1,500 more characters (Central European, Turkish, Greek, Cyrillic,
  Vietnamese, symbols) and for 1,368 emoji. It shows `?` for others, such as Chinese.
- It leaves out what only changes an emoji, such as the color of a hand, and shows a family as its people. A flag is
  `:flag_ca:`, and an emoji without a picture has its name, such as `:fingerprint:`. A line shows up to 20 such names,
  and `?` for the rest, because hundreds of them keep a slow Mac busy for more than a minute.
- Colors have names and not numbers, because each side shows its own shades: darker ones on white, lighter ones in a
  dark window. Those of the Mac are so dark that a black and white screen shows them in black. Emoji have no look.
- The Mac underlines web addresses in a blue that no message can have. That is how it finds the one that was clicked.
- Macs with GlobalTalk Chat take MacRoman only, and no styles. The room sends them the names of emoji, such as `:tada:`.

## 11. The Lobby

- Peers share one room, the Lobby (docs/P2P_PROTOCOL.md section 11.6). Info has kind 1 for it. Only Macs on the same
  cable find it and get answers.
- Info and Join have a note that says who can read along. It is empty for other rooms.
- The people list has an entry for each computer that shares the Lobby and has people in it, then those people.
- Events name people from other computers with both names, as in `eric/bob`, and who uses AfterTalk there with the
  name of the computer alone. If that is also the name of the computer that hosts the room, it is `eric/AfterTalk`.

## 12. Not done yet

- Files go between two Macs in one room, and between two computers with the AfterTalk app (docs/P2P_PROTOCOL.md section 11.9),
  but not from a Mac to another computer yet.
- Nobody can write to one person at another computer that shares the Lobby.
