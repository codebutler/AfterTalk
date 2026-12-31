# AfterTalkEmbed: AppleTalk and AFP as a WebAssembly module

`AfterTalkEmbed.wasm` is AfterTalk's AppleTalk stack, AFP server and AFP client
built for `wasm32-unknown-wasip1` as a WASI **reactor**. An embedder gives it
one Ethernet port and a storage backend; it becomes a station on that LAN.

- `Sources/AfterTalkEmbed/` — the module: imports, exports, and the executor the
  embedder drives (`Sources/HostPolledExecutor`).
- `Sources/AfterTalkEmbedKit/` — the station, the record format and the host-backed
  AFP volume. Plain Swift, built on every platform.
- `scripts/wasm/test/two-stations.mjs` — two instances on one simulated segment under Node
  (`node:wasi`): server, client, a Chooser-shaped lookup, hostile-LAN cases.
- `scripts/wasm/test/four-stations.mjs` — four stations, one of them a server and a client
  of several servers at once; session loss; forged session packets.
- `scripts/wasm/test/harness.mjs` — what both proofs share (records, volume, station, switch).
- `scripts/build-wasm.sh` — build, `wasm-opt -Oz`, report sizes, run all proofs.

## One station, every role at once

A station is one AppleTalk node, as a Mac is: one MAC, one node address
(acquired once, on first use), and DDP sockets multiplexed underneath:

| Socket | Owner |
|---|---|
| 2 (NIS) | the node's NBP: answers lookups for the names registered on it, sends this station's lookups and collects their replies by NBP id |
| 4 | the node's AEP echoer |
| 250, or a free dynamic one if a session holds 250 | the AFP server's listening socket (SLS; the server also uses it as each session's SSS) |
| one dynamic socket (128–254) per client session | that session's workstation socket (WSS) and ATP requester |

One task reads the port and hands each datagram to the socket it is
addressed to; a datagram for an unbound socket, another node or our own echo
is dropped and counted. Each socket has a bounded queue that drops its
oldest datagram when full (64 per session socket, 256 for the server, 512 for
NBP/AEP), so a slow or dead consumer never grows memory or stalls the others.
The port itself still holds the newest 512 frames.

The server, any number of discoveries and up to 32 client sessions run at the
same time, to different servers or several to one.

- **Discovery lists this station's own server.** NBP checks the node's names
  table before asking the network (Inside AppleTalk, ch. 7), so a station
  running a server finds itself, with its own address.
- **A session to this station's own server works.** DDP delivers a datagram
  addressed to its own node straight to the destination socket (intranode
  delivery) without the wire. Broadcasts are not looped back.
- **ASP session maintenance, both ends:** each client session tickles its
  server every 30 s and is lost after 2 minutes without a packet from it, or
  at once when the server sends CloseSess. The server tickles every session's
  WSS and closes a session it has heard nothing from for its session timeout
  (default 2 minutes; `serverStart` can shorten it), closing its forks
  through the normal path.
- Session requests (CloseSess, Tickle, Attention) are honoured only from the
  server session socket learned at OpenSess, and ATP responses only from the
  server's node; a server honours a session's commands, Tickle and CloseSess
  only from the node that opened it. Network 0 counts as the peer's network.
- **Every session is bound to a hardware address** (see "Security notes").
- A datagram from the wire that claims this station's node, on any network,
  is dropped: the station's own datagrams reach its sockets only by
  intranode delivery.
- AARP (Inside AppleTalk ch. 2): a Probe never creates, updates or displaces
  a mapping; this station defends its own node against one. A mapping is
  fresh for 5 minutes after it was last confirmed; a probe, a frame from a
  different MAC claiming the address, an ATP retry or a session timeout
  makes it suspect, and the next send verifies it with an AARP Request.
  Only an answer to that request moves the address to another MAC; if none
  comes, the old mapping is kept. Data packets are gleaned only when sent
  to this node (never broadcast), and only fill an empty entry. Replies to
  session-less requests (the node's NBP LkUp-Reply and AEP echo reply, the
  server's ASP GetStatus reply and its OpenSess reply) go to the MAC the
  request came from, as that one reply only; they neither read nor write
  the table.

## Security notes

AppleTalk authenticates no station. What the module adds:

- **Session binding.** A server accepts an OpenSess only if the requester's
  protocol address *verifies* as the hardware address the OpenSess came
  from: the server sends an AARP Request and collects every Response for
  that address for a full 300 ms window; it is verified only if at least
  one came and all name that MAC, and no other live trusted binding exists
  for the address. Otherwise the OpenSess gets aspServerBusy (-1071).
  Every later datagram of the session (commands, retransmissions, tickles,
  CloseSess, write data, AttentionReply, TRel) from another MAC is dropped
  and counted: no reply, no handler, no liveness. Everything the server
  sends on a session goes to the bound MAC. A client verifies its server's
  hardware address the same way before GetStatus and OpenSess (connect
  fails with status -4 if it cannot) and accepts every packet of the
  session, every packet of a multi-packet response included, only from it.
- **Binding table, three tiers.** *Pinned* bindings back a live session
  (never evicted; bounded by the session limits). *Unbound trusted*
  bindings were verified but back no session: 512 at most, at most 4 per
  hardware address, expired entries evicted first, then the least recently
  heard. *Untrusted* mappings (gleaned, unsolicited, first answers used for
  sending) have their own table (1024) and evict only each other. Only a
  verification creates trust; a resolution for sending never does; a pin
  only promotes a verified binding.
- **A live trusted binding is never replaced.** While the MAC trusted for
  an address is live — its owner heard (a verified answer from it, or
  session traffic from it) within the trust lifetime, 5 minutes by default
  (`AppleTalkNode.Limits.trustLifetime` for native embedders, floor 30 s; the wasm module uses the default) — any other MAC is
  refused, whoever answers and whether or not the owner is silent. A clean
  session close does not free it early. So a station that comes back with
  the same protocol address but a different hardware address (a hardware
  swap; an emulator that randomizes its MAC each boot) cannot open a
  session until the old binding ages out. Give stations, emulated guests
  included, stable MACs. A hardware address change in the middle of a
  session cannot be told from a hijack: the session ends by timeout and the
  workstation reconnects.
- **Verification is rate-limited**: one pending verification per source
  MAC, round-robin across MACs, four running and 32 queued (the oldest
  evicted); a retransmitted OpenSess attaches to its pending verification;
  a requester already trusted for the frame's MAC needs none. The window
  adds about 300 ms to a client's first OpenSess.
- **Logins.** Only the UAMs the configuration enables are advertised and
  accepted (guest only when allowed; Cleartxt Passwrd, Randnum Exchange and
  2-Way Randnum exchange only with users). Unknown users and wrong passwords
  fail alike (UserNotAuth; the spec answers ParamErr for an unknown user);
  after 5 failures on a session, or 10 from one node in 5 minutes, logins
  are refused with ParamErr. Nothing but FPLogin and FPLoginCont runs
  before login. Passwords and challenges are never logged.
- **Names.** Every pathname and name a client sends is validated once
  (1-31 bytes, 12 for short names; no NUL, no `/`, never `.` or `..`);
  ascent is resolved by directory ID and refused past the volume root.
  A host only ever receives a directory ID and one validated name, never
  a composed path — a host must still not treat names as paths.
- **Residual risk.** A station that can forge both a peer's protocol
  address and its hardware address on a shared segment, or that answers
  AARP for the peer while suppressing the peer's own answers, cannot be
  distinguished from it. Under table pressure an attacker can make an idle,
  session-less address lose its remembered binding; it cannot affect an
  address with a live session, and it cannot skip verification. Deployments
  that need more must not share the segment with untrusted stations.

## Building

Needs the swift.org Swift 6.4.2 toolchain (Xcode's cannot link wasm), the
`swift-6.4.2-RELEASE_wasm` SDK, Node 22+ and binaryen's `wasm-opt`:

    swift sdk install https://download.swift.org/swift-6.4.2-release/wasm-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_wasm.artifactbundle.tar.gz \
      --checksum 83baca83553f8c443cda7b84800912e6e709c3acd2e7ebf277794ca5836c0da5
    scripts/build-wasm.sh     # → .build-wasm/dist/AfterTalkEmbed.wasm

On WASI the libraries import `FoundationEssentials`, never `Foundation`, so
ICU is not linked. SMB, WebDAV, the CLI, NIO and the raw-socket devices are
not built for wasm.

## Driving the module

1. Instantiate with WASI preview 1 and the `aftertalk` imports below, then
   call `_initialize`.
2. `at_open(macPtr, logLevel)` with the station's 6-byte MAC. Pick a locally
   administered unicast address that no other station uses.
3. Loop: hand in frames (`at_receive_frame`), requests (`at_request`) and
   volume replies (`at_volume_reply`), then call `at_poll()`. It returns the
   milliseconds until the next timer, `0` if work remains, or `-1` if nothing
   is scheduled until the next input. Call it again after that long, or as
   soon as there is input.
4. After each `at_poll`, take the responses its `host_event` calls announced
   (`at_take_response`) and answer its `host_volume_call`s.

The port holds the newest 512 frames while nothing reads it (an idle
station, or a burst bigger than one `at_poll` drains); older ones are
dropped, as a NIC's receive ring would.

**Never call into the module from inside an import.** Queue whatever arrives
during an import and hand it in after the import returns. Volume calls may be
answered on any later turn: the server simply waits.

Memory passed in is the caller's: allocate with `at_alloc`, free with
`at_free`. Records returned by `at_take_response` are allocated by the module
and freed by the embedder with `at_free`.

### Imports (`aftertalk` module)

| Import | Signature | Meaning |
|---|---|---|
| `host_send_frame` | `(ptr: i32, len: i32)` | Transmit one Ethernet frame (802.3 + SNAP; AppleTalk multicast is `09:00:07:ff:ff:ff`). |
| `host_log` | `(level: i32, ptr: i32, len: i32)` | One UTF-8 log line. 0 trace, 1 debug, 2 info, 3 warning, 4 error. |
| `host_event` | `(ptr: i32, len: i32)` | One event record; switch on its op. `responseReady` (op 0x80): id = the request's, status = the response's. `sessionLost` (op 0x81): see Events. |
| `host_volume_call` | `(ptr: i32, len: i32)` | One volume call record; answer with `at_volume_reply`. |

WASI preview 1 is also imported; at run time only `clock_time_get`,
`random_get` and `environ_sizes_get` are called.

### Exports

| Export | Signature | Meaning |
|---|---|---|
| `_initialize` | `()` | WASI reactor initialisation. |
| `memory` | | Linear memory. |
| `at_alloc` / `at_free` | `(size: i32) → ptr` / `(ptr)` | Module heap. |
| `at_open` | `(macPtr: i32, logLevel: i32) → i32` | Open the station (0). Opening again closes the previous one as `at_close` does. |
| `at_close` | `() → i32` | Close the station (0). Requests fail with `-3` until `at_open`. On the following `at_poll`s every client session's server gets a CloseSess, and the server stops as a serverStop without a grace period does: each session's command in progress finishes and replies, its forks close, then its CloseSess. The module keeps sending volume calls meanwhile: keep polling and answering them (`at_volume_reply`; frames given to `at_receive_frame` while no station is open reach the closing one) for up to twice the 10 s reply timeout. Then the remaining calls fail, any fork still open gets a `forkClose` with id 0 (its answer is not awaited), and the node and port close. Nothing reports that end: **a host that needs to know its server has finished sends serverStop first (its response is that signal) and then `at_close`.** Volume call IDs are unique across stations, so a reply for a closing station is never taken for one of the station `at_open` made. |
| `at_receive_frame` | `(ptr: i32, len: i32)` | One frame from the LAN. |
| `at_poll` | `() → i32` | Run ready work; ms to next timer, 0, or -1. |
| `at_request` | `(ptr: i32, len: i32) → i32` | Start a request; its id (> 0) or a negative status. |
| `at_take_response` | `(id: i32) → ptr` | The response record (first 4 bytes: its length), or 0. |
| `at_volume_reply` | `(ptr: i32, len: i32) → i32` | Answer a volume call; 0 or a negative status. |

### Records

Every request, response, event, volume call and volume reply is one record:

    offset size field
         0    4 length   whole record, header included
         4    4 id       request id / volume call id (0 in a request)
         8    2 op
        10    2 flags    0
        12    4 status   0 ok; < 0 failure
        16    … payload

Little-endian integers. `str` is a u16 byte count and UTF-8. File data is raw
bytes, never re-encoded. Failure statuses are AFP result codes (`-5000`
access denied, `-5018` object not found, `-5031` volume locked, …) or:
`-1` malformed, `-2` unknown op, `-3` bad state (server already running or
not running, too many sessions, no free socket), `-4` failed (payload: a
UTF-8 message), `-5` timed out, `-6` no session (unknown or released
handle), `-7` session lost.

Requests (the response has the same op):

| Op | Name | Request payload | Response payload |
|---|---|---|---|
| 0x01 | discover | u32 timeout ms, str type | u16 n, n × (str object, str type, str zone, u16 net, u8 node, u8 socket) |
| 0x10 | serverStart | str name, u16 n, n × (u16 volume ID, u8 flags, str name), then optionally the options below | u16 net, u8 node |
| 0x11 | serverStop | optional: u32 grace seconds, str message, u32 reply timeout ms (default 10000, at most 600000) | — |
| 0x12 | serverSessions | — | u16 n, n × session entry |
| 0x13 | serverMessage | str message ("" clears, sends nothing) | u16 sessions that acknowledged |
| 0x20 | clientConnect | u16 net, u8 node, u8 socket, optional: u32 tickle interval ms, u32 session timeout ms | u32 handle, str name, str machine, u8 n + n str versions, u8 n + n str UAMs |
| 0x21 | clientLoginGuest | u32 handle | — |
| 0x22 | clientVolumes | u32 handle | u16 n, n × (u8 flags (bit 0 password), str name) |
| 0x23 | clientOpenVolume | u32 handle, str name | — |
| 0x24 | clientList | u32 handle, str path | u16 n, n × (u8 flags (bit 0 dir), u64 data len, u64 rsrc len, str name) |
| 0x25 | clientRead | u32 handle, str path | data fork bytes (at most 16 MiB; a larger fork fails with -4: read it with `clientForkRead`) |
| 0x26 | clientWrite | u32 handle, str path, bytes | — |
| 0x27 | clientRename | u32 handle, str path, str new name | — |
| 0x28 | clientDelete | u32 handle, str path | — |
| 0x29 | clientDisconnect | u32 handle | — |
| 0x2A | clientOpenFork | u32 handle, str path, u8 rsrc, u16 AFP access mode | u16 fork ref |
| 0x2B | clientWriteFork | u32 handle, u16 fork ref, u32 offset, bytes | u32 end offset |
| 0x2C | clientCloseFork | u32 handle, u16 fork ref | — |
| 0x2D | clientSessions | — | u16 n, n × (u32 handle, u8 state (0 connecting, 1 open, 2 lost), u16 net, u8 node, u8 socket, str server name) |
| 0x2E | clientServerInfo | u16 net, u8 node, u8 socket | str name, str machine, u8 n + n str versions, u8 n + n str UAMs (FPGetSrvrInfo, no session) |
| 0x2F | clientLogin | u32 handle, u8 UAM (0 No User Authent, 1 Cleartxt Passwrd, 2 Randnum Exchange, 3 2-Way Randnum exchange), str user, u8 n + n password bytes (n ≤ 8) | — |
| 0x30 | clientOpenVolumeRef | u32 handle, str volume name, u8 n + n password bytes (0 = none, n ≤ 8) | u16 volume ID, u16 attributes (bit 0 read-only, bit 1 has password), u16 signature, i32 created, i32 modified, i32 backup, u32 bytes free, u32 bytes total, i32 server time |
| 0x31 | clientEnumerate | u32 handle, u16 volume, u32 dir ID, str name ("" = the directory itself), u16 start index (1-based), u16 max count, u16 max reply size (0 or > 4624 = 4624) | u16 n, n × entry |
| 0x32 | clientGetInfo | u32 handle, u16 volume, u32 dir ID, str name | entry |
| 0x33 | clientForkOpen | u32 handle, u16 volume, u32 dir ID, str name, u8 flags (bit 0 resource fork), u16 AFP access mode | u16 fork ref, u32 fork length |
| 0x34 | clientForkRead | u32 handle, u16 fork ref, u32 offset, u32 length | the bytes (fewer at the end of the fork) |
| 0x35 | clientForkWrite | u32 handle, u16 fork ref, u32 offset, bytes | u32 end offset |
| 0x36 | clientForkSetLength | u32 handle, u16 fork ref, u32 length | — |
| 0x37 | clientForkFlush | u32 handle, u16 fork ref | — |
| 0x38 | clientCreateFile | u32 handle, u16 volume, u32 dir ID, str name | — |
| 0x39 | clientCreateDir | u32 handle, u16 volume, u32 dir ID, str name | u32 new dir ID |
| 0x3A | clientDeleteItem | u32 handle, u16 volume, u32 dir ID, str name | — |
| 0x3B | clientRenameItem | u32 handle, u16 volume, u32 dir ID, str name, str new name | — |
| 0x3C | clientMove | u32 handle, u16 volume, u32 source dir ID, str name, u32 destination dir ID, str new name ("" = keep the name) | — |
| 0x3D | clientSetInfo | u32 handle, u16 volume, u32 dir ID, str name, u16 bitmap (bit 0 attributes, 2 created, 3 modified, 4 backup, 5 Finder info), u16 attributes, i32 created, i32 modified, i32 backup, 32 bytes Finder info | — |
| 0x3E | clientGetServerMessage | u32 handle | str message |
| 0x3F | clientCloseVolume | u32 handle, u16 volume | — |

**serverStart.** Volume flags: bit 0 read-only, bit 1 the host keeps a
Desktop database (the dt calls below are sent), bit 2 the host can move
(`volumeMove` is sent). After the volumes, optionally: u16 options (bit 0
guests allowed), u16 n × user (str name 1-31 bytes, u8 n + n password bytes,
n ≤ 8: the exact bytes the UAMs use), u16 n × volume access (u16 volume ID,
u8 flags: bit 0 guests denied, bit 1 read-only for guests; u8 n + n volume
password bytes, n ≤ 8, 0 = none), then optionally u32 tickle interval ms and
u32 session timeout ms (floors 1000 and twice the interval). **A record that
ends after the volumes (as first released) means "guests allowed, no
users"; any longer record allows guests only when bit 0 says so.**

**serverStop.** With a grace period every session first gets the AFP 2.1
attention "shutting down in N minutes": N is the whole minutes of grace
left, rounded down (at most 4094), so a grace period under a minute sends 0
(AFP 2.1 allows 0-4094: "shutting down now", not the ServerCrash code, which
means an internal error with minimal flushing); with a message also the
Server Message bit, and FPGetSrvrMsg returns the message. The server keeps
serving until the grace period ends (new logins get afpServerGoingDown,
-5027). A second serverStop during the grace period ends it at once. Without
a grace period no attention is sent (it could only race the replies the
sessions still owe); the sessions end as below.

Then each session is ended in the order ASP needs. A workstation cancels
everything pending on a session the moment CloseSess arrives (Inside
AppleTalk 11-36), so a reply sent after it is lost, and a Finder would
report a failed copy for a file that is complete:

1. No new command is handled: every command that arrives (or was queued)
   from now on is answered afpServerGoingDown (-5027) at once, a write
   still collecting its data included (it is never carried out).
2. The command in progress finishes and its reply goes out. If the host
   does not answer its volume call within the reply timeout, the client is
   answered afpServerGoingDown instead (the outcome cannot be reported; the
   host's late answer is then dropped).
3. The session's open forks close, one at a time, each awaiting the host's
   `forkClose` answer (all of them within one more reply timeout).
4. Only then CloseSess (the client's `sessionLost`) and the
   serverSessionClosed event (reason 3).

Sessions do this concurrently. **serverStop completes once every session
has done so**: normally when the host has answered every outstanding volume
call, at the latest after twice the reply timeout.

**Session entry** (serverSessions, serverSessionOpened): u32 session ID
(never reused while the server runs), u16 net, u8 node, u8 socket (the
workstation's), u8 flags (bit 0 logged in, bit 1 guest), str user ("" before
login), u16 open forks, u8 n + n str open volumes, u64 connected since (Unix
ms).

`clientConnect` returns a session handle (a u32, never 0); every other client
op starts with one. Requests on one handle run one at a time in the order
they were made; requests on different handles run concurrently. An unknown
or released handle fails with `-6`. When a session is lost, its handle stays
listed (state 2) and every request on it fails with `-7` until
`clientDisconnect` releases it; requests still pending on a handle when it is
lost or released also complete with `-7`. Discovery keeps at most 64
entities, ignores replies whose NBP id is not its lookup's, and runs at most
600 s. As in the first release, names are not refused: an NBP type or a
server name is advertised truncated to NBP's 32 bytes (whole characters),
and the server status block carries at most 31.

The client ops are stable.

### Client ops in detail

Ops 0x2F–0x3F browse a server's volumes the way a Finder does: a volume
opened by reference (its volume ID), objects named by a directory ID and a
single name, forks read and written in ranges. Ops 0x24–0x28 and 0x2A–0x2C
keep working as before; 0x24–0x28 act on the volume opened with 0x23.
`clientRead` (0x25) reads a whole data fork into the module's memory, at
most 16 MiB (a larger one fails with -4); use 0x33/0x34 for large files.

- **Names** are single UTF-8 elements, sent as MacRoman long names: 1–31
  bytes (volume names 1–27), no NUL. A name MacRoman cannot encode is
  refused with ParamErr (-5019), never replaced. Where "" is allowed
  (enumerate, get info, delete, rename, move, set info) it means the
  directory named by the ID itself. Names coming back are decoded from
  MacRoman.
- **Entry** (0x31, 0x32): u32 node ID, u32 parent ID, u8 flags (bit 0
  directory), u16 attributes, i32 created, i32 modified, i32 backup, 32
  bytes Finder info, u32 data fork length, u32 resource fork length, u16
  offspring count, u32 owner ID, u32 group ID, u32 access rights, str name.
  Fork lengths are 0 for a directory; offspring, owner, group and access
  rights are 0 for a file.
- **Dates** are the raw AFP values: signed 32-bit seconds since
  2000-01-01 00:00 in the **server's** clock, with no time zone defined.
  `0x80000000` (i32 min) means "never" (a backup date usually is). The
  spec has the workstation correct for the server's clock: 0x30 returns the
  server's time (FPGetSrvrParms) so a host can compute the offset once and
  apply it to every date it reads or sets.
- **Logins** (0x2F) pass the user name and password bytes through verbatim
  (the password null-padded to 8 bytes as AFP sends it). UAM 0 sends
  neither. The UAM is spelled as the server advertised it; one it did not
  advertise is still sent and the server's answer (BadUAM, -5002) returned.
  Randnum and 2-Way Randnum echo the server's continuation ID; 2-Way checks
  the server's proof, and a server that fails it is logged out again and
  the request fails with -4. A wrong password is UserNotAuth (-5023) (the
  spec says ParamErr, -5019, for an unknown user; servers may answer either).
- **A failed login leaves the handle open** (state 1, not logged in) so the
  host may try again or call `clientDisconnect`. The spec says a
  workstation should close the ASP session after a failed login; this
  module leaves that choice to the host. Servers limit attempts per session
  and per workstation and then refuse with ParamErr.
- **Passwords are never logged** at any level, never put in an event or an
  error message, and the module's buffers holding them (and the DES keys)
  are zeroed after use. Command blocks are never logged, only their command
  code and length.
- **Enumerate** sends one FPEnumerate per call. A page may hold fewer
  entries than asked for (the reply size limits it): continue from the
  start index plus the entries returned; past the last entry the status is
  ObjectNotFound (-5018).
- **Reads and writes** move at most 1 MiB per call, and offset + length may
  not exceed 2^31 − 1 (AFP 2.x fork offsets are signed 32-bit); anything
  else is -5019. Both are split into FPReads/FPWrites of at most one ASP
  quantum (4624 bytes). A read stops at the end of the fork (a final EOF,
  -5009, with data is success with that data; a read starting at the end
  returns no bytes, successfully). A write continues from the offset each
  FPWrite returns (a server may take less than was sent); a reply that does
  not move forward fails with -4.
- **Set length** names the data fork's length bit and retries with the
  resource fork's when the server answers BitmapErr (-5004), so it works on
  either fork without the host saying which.
- **Timeouts**: each AFP command is one ATP transaction retried for about
  11 s (1 + 2 + 3 + 5 s). A request whose server never answers fails with
  -5 (on every client op, 0x20–0x3F, the older ones included; before, an
  unanswered request failed with -4), the session's server address is
  marked suspect (the next send
  verifies its hardware address), and the handle stays usable. A slow or
  hung server holds up only the requests on its own handle.
- **No volume-change notification**: AFP 2.x has none. A host that shows a
  directory must enumerate it again to see changes (compare the
  directory's modification date or offspring count to decide).
- **Byte-range locking** (FPByteRangeLock) is out of scope: forks are
  opened with the access mode given and nothing more.

### Events

| Op | Name | Record |
|---|---|---|
| 0x80 | responseReady | id = the request's, status = the response's, no payload |
| 0x81 | sessionLost | id 0, status `-7`, payload u32 handle, u8 reason (1 the server closed it: CloseSess; 2 nothing heard for the 2-minute session timeout) |
| 0x82 | serverSessionOpened | id 0, status 0, payload one session entry (at ASP OpenSess) |
| 0x83 | serverSessionClosed | id 0, status 0, payload u32 session ID, u8 reason (1 the client closed it, 2 timed out, 3 the server stopped) |
| 0x84 | clientAttention | id 0, status 0, payload u32 handle, u16 raw attention code, u16 minutes (the code's low 12 bits; 0xFFF cancels a shutdown), u8 flags (bit 0 shutdown, bit 1 crash, bit 2 server message — read it with 0x3E, bit 3 disconnect) |

`clientAttention` reports an ASP Attention a session's server sent (AFP
2.1 attention codes: "shutting down in N minutes", "a server message is
available"). The module answers every Attention with an AttentionReply,
accepts one only for that session and from its server session socket (as
it does CloseSess and Tickle), and reports a retransmission (same ATP
transaction ID within 10 s) only once. None is reported for a session that
was lost or released. A server shutting down with a grace period sends the
attention first and CloseSess (then `sessionLost`) when the grace period
ends.

A session the host closes with `clientDisconnect` (or `at_open` replacing the
station) raises no event.

### Not yet

What a host browsing several servers' volumes still lacks:

- The 2-minute session timeout is fixed in the module (natively it is
  configurable and tested short).

Volume calls (module → host; the reply carries the same id and op). Volume
calls start with u16 volume ID; fork calls with the u32 fork handle the host
returned from `forkOpen`:

| Op | Name | Call payload | Reply payload |
|---|---|---|---|
| 0x40 | volumeInfo | u16 volume | u16 attrs, u32 created, u32 modified, u64 free, u64 total, u32 block size |
| 0x41 | volumeEnumerate | u16 volume, u32 dir ID, str path | u16 n, n × file info |
| 0x42 | volumeGetInfo | u16 volume, u32 dir ID, str path | file info |
| 0x43 | volumeCreateFile | u16 volume, u32 dir ID, str name | — |
| 0x44 | volumeCreateDirectory | u16 volume, u32 dir ID, str name | u32 node ID |
| 0x45 | volumeDelete | u16 volume, u32 dir ID, str path | — |
| 0x46 | volumeRename | u16 volume, u32 dir ID, str old path, str new name | — |
| 0x47 | forkOpen | u16 volume, u32 dir ID, str path, u8 rsrc, u16 access mode | u32 handle |
| 0x48 | forkRead | u32 handle, u64 offset, u32 length | bytes (fewer at end of fork) |
| 0x49 | forkWrite | u32 handle, u64 offset, bytes | u64 end offset |
| 0x4A | forkGetLength | u32 handle | u64 length |
| 0x4B | forkSetLength | u32 handle, u64 length | — |
| 0x4C | forkClose | u32 handle, u8 reason (0 client, 1 cleanup) | — |
| 0x4D | volumeSetInfo | u16 volume, u32 dir ID, str path, u16 bitmap, u16 attributes, u32 created, u32 modified, 32 bytes Finder info | — |
| 0x4E | volumeMove (flag bit 2) | u16 volume, u32 source dir ID, str source name, u32 destination dir ID, str new name ("" keeps the name) | — |
| 0x50 | dtGetIcon (flag bit 1) | u16 volume, u32 creator, u32 type, u8 icon type | u32 tag, bitmap bytes (≤ 4096) |
| 0x51 | dtGetIconInfo | u16 volume, u32 creator, u16 index (1-based) | u32 tag, u32 type, u8 icon type, u16 size |
| 0x52 | dtAddIcon | u16 volume, u32 creator, u32 type, u8 icon type, u32 tag, bitmap bytes | — (another size for the same key: -5030) |
| 0x53 | dtAddAppl | u16 volume, u32 creator, u32 tag, u32 dir ID, str name | — |
| 0x54 | dtRemoveAppl | u16 volume, u32 creator, u32 dir ID, str name | — |
| 0x55 | dtGetAppl | u16 volume, u32 creator, u16 index (1-based) | u32 tag, u32 dir ID, str name |
| 0x56 | dtGetComment | u16 volume, u32 node ID | comment bytes (≤ 199) |
| 0x57 | dtSetComment | u16 volume, u32 node ID, comment bytes (none removes it) | — |
| 0x58 | volumeFlush | u16 volume | — |
| 0x59 | forkFlush | u32 handle | — |

**Optional calls.** `volumeMove` and the dt calls are sent only for volumes
whose flags ask for them, so a host built against the first release sees
none. A host must answer every call; one it does not implement it answers
with status -2 (unknown op) or -5024 (not supported). A declined
`volumeMove` is CallNotSupported to the client. A declined `volumeFlush` or
`forkFlush` is treated as success (0) for the client so write-through hosts
that do not implement them need no change, while any other status (such as
`diskFull`, `-5008`) reaches the client. Desktop database calls
the host declines (or a volume without bit 1) are served from a bounded
in-memory database the module keeps per volume while the server runs, so
a Finder's FPOpenDT always succeeds and it never falls back to creating a
"Desktop" file on the volume; dt status -5012 means "none" (FPGetIcon,
FPGetAPPL and FPGetComment then answer ItemNotFound, as the spec says;
dtRemoveAppl and dtSetComment without a comment then answer ItemNotFound).
-5012 from a call that stores something (dtAddIcon, dtAddAppl, dtSetComment
with a comment) is a failure like any other.
The Desktop calls name objects by node ID (comments) or by directory ID +
name (applications), as the module resolved them.

**Names.** In every call, a name is one Mac name element relative to the
directory ID, validated by AFP's rules for a long name (Inside AppleTalk
13-11): 1-31 bytes, no NUL and no `:`; "" names the directory itself.
Multi-element AFP pathnames are walked by the module one `volumeGetInfo` at a
time (an AFP "parent" is an extra NUL in the pathname, resolved by directory
ID, never sent to the host). Everything else is an ordinary name character,
**including `/`** (a Mac file may be called `Notes 1/2`), and `.` and `..`
are names like any other. So a name is opaque: a host must never treat it as
path syntax. A host that stores files in a POSIX directory maps `/` ↔ `:`
at its own boundary, as Mac file systems on POSIX conventionally do (a Mac
`Notes 1/2` is stored as `Notes 1:2`, and a host file `Q3: report.txt` is
listed to the Mac as `Q3/ report.txt`), and refuses (or maps) `.` and `..`
itself; the module's own local-disk volume does exactly that. Names the host
lists (file info) follow the same rules: never a `:`.

**Volume sizes.** `volumeInfo` reports free and total bytes as u64. AFP 2.x
carries them in 4 bytes (the spec calls them unsigned; System 7 is reported
to read them as signed), so the module clamps both to 2^31-1: free space is
kept as far as it fits (a Finder checks it before copying), then the space
used (total - free) as far as it still fits; total = free + used. A host
reporting more than 2 GB free therefore shows a volume with 2 GB free and
used shown as 0. Fork lengths clamp to 2^31-1 the same way.

File info: u32 node ID, u32 parent ID, u8 flags (bit 0 directory), u16
attributes, u32 created, u32 modified (AFP time: seconds from 2000-01-01
UTC), 32 bytes Finder info, u64 data fork length, u64 resource fork length,
u16 offspring count, str name. Node 2 is the volume root; its parent is 1.
A path field is one name element (see Names) relative to the directory ID.

**Statuses.** Reply with an AFP result code (e.g. `-5018`) as the status to
fail a call; the client gets that code. Every status is honoured, for every
call: a status that is no AFP result code (an embed status such as `-4`, or
a positive number) reaches the client as MiscErr (-5014, which any AFP call
may return for an error with no AFP equivalent), and `-2` as CallNotSupported
(-5024). Nothing is ever defaulted: a successful reply too short for its
fields is MiscErr, as is a `forkRead` reply longer than the length asked for,
a `forkWrite` end offset outside the write, or a negative `forkGetLength`.
In particular a refused or short `volumeInfo` makes FPOpenVol fail (with
AccessDenied when that is the status, the one volume error its spec lists;
MiscErr otherwise; the volume is not opened) and FPGetVolParms fail with
MiscErr: the Mac is never shown a volume of zero bytes. (The block size, the
last field, may be left off: 4096.) A refused `forkClose` is the client's
FPCloseFork error (the fork reference is gone either way); `forkClose` also
carries a trailing `u8 reason` (`0` for the client's own `FPCloseFork` or a
completed internal copy, `1` when the engine cleans up an open fork on
session end, server stop, `at_close`, or a rolled-back `FPOpenFork`; older
hosts that read only `u32 handle` remain compatible). A refused `volumeFlush`
or `forkFlush` (other than `-2` / `-5024`) is the client's `FPFlush` or
`FPFlushFork` error. A refused `forkGetLength` fails the FPOpenFork, FPRead,
FPWrite or FPGetForkParms that needed it (a fork FPOpenFork opened is closed
again with reason `1`).

`volumeSetInfo` carries FPSetFileParms, FPSetDirParms and FPSetFileDirParms
(a Finder copying a file in sets its type, creator and flags this way). Its
bitmap says which fields mean anything: bit 0 attributes, 2 creation date, 3
modification date, 5 Finder info; the others are zero. A host that keeps no
Finder info may answer it with success and keep nothing.

The module refuses writes to read-only volumes and to forks opened without
write access before asking the host, so a host may implement a read-only
volume without its own checks.
