# AfterTalkEmbed: AppleTalk and AFP as a WebAssembly module

`AfterTalkEmbed.wasm` is AfterTalk's AppleTalk stack, AFP server and AFP client
built for `wasm32-unknown-wasip1` as a WASI **reactor**. An embedder gives it
one Ethernet port and a storage backend; it becomes a station on that LAN.

- `AfterTalkEmbed/` — the module: imports, exports, and the executor the
  embedder drives (`Reactor.swift`).
- `AfterTalkEmbedKit/` — the station, the record format and the host-backed
  AFP volume. Plain Swift, built on every platform.
- `test/two-stations.mjs` — two instances on one simulated segment under Node
  (`node:wasi`): server, client, a Chooser-shaped lookup, hostile-LAN cases.
- `test/four-stations.mjs` — four stations, one of them a server and a client
  of several servers at once; session loss; forged session packets.
- `test/harness.mjs` — what both proofs share (records, volume, station, switch).
- `build.sh` — build, `wasm-opt -Oz`, report sizes, run both proofs.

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
- **ASP session maintenance per session:** each session tickles its server
  every 30 s and is lost after 2 minutes without a packet from it, or at once
  when the server sends CloseSess (a server stopping sends one to every
  session's WSS).
- Session requests (CloseSess, Tickle) are honoured only from the server
  session socket learned at OpenSess, and ATP responses only from the
  server's node; a server honours a session's commands, Tickle and CloseSess
  only from the node that opened it. Network 0 counts as the peer's network.
- A datagram from the wire that claims this station's node, on any network,
  is dropped: the station's own datagrams reach its sockets only by
  intranode delivery.
- AARP (Inside AppleTalk ch. 2): a Probe never creates, updates or displaces
  a mapping; this station defends its own node against one. A mapping is
  trusted for 5 minutes after it was last confirmed; a probe, a frame from a
  different MAC claiming the address, an ATP retry or a session timeout
  makes it suspect, and the next send verifies it with an AARP Request.
  Only an answer to that request moves the address to another MAC; if none
  comes, the old mapping is kept. Data packets are gleaned only when sent
  to this node (never broadcast), and only fill an empty entry. The node's
  NBP LkUp-Reply and AEP echo reply go to the MAC the request came from,
  as that one reply only; it neither reads nor writes the table.
- None of this is authentication: AppleTalk has none, and a station that
  forges a peer's full address and socket is indistinguishable from it.

## Building

Needs the swift.org Swift 6.4.2 toolchain (Xcode's cannot link wasm), the
`swift-6.4.2-RELEASE_wasm` SDK, Node 22+ and binaryen's `wasm-opt`:

    swift sdk install https://download.swift.org/swift-6.4.2-release/wasm-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_wasm.artifactbundle.tar.gz \
      --checksum 83baca83553f8c443cda7b84800912e6e709c3acd2e7ebf277794ca5836c0da5
    Embed/build.sh            # → .build-wasm/dist/AfterTalkEmbed.wasm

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
| `at_open` | `(macPtr: i32, logLevel: i32) → i32` | Open the station (0). Opening again replaces it. |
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
| 0x10 | serverStart | str name, u16 n, n × (u16 volume ID, u8 flags (bit 0 read-only), str name) | u16 net, u8 node |
| 0x11 | serverStop | — | — |
| 0x20 | clientConnect | u16 net, u8 node, u8 socket | u32 handle, str name, str machine, u8 n + n str versions, u8 n + n str UAMs |
| 0x21 | clientLoginGuest | u32 handle | — |
| 0x22 | clientVolumes | u32 handle | u16 n, n × (u8 flags (bit 0 password), str name) |
| 0x23 | clientOpenVolume | u32 handle, str name | — |
| 0x24 | clientList | u32 handle, str path | u16 n, n × (u8 flags (bit 0 dir), u64 data len, u64 rsrc len, str name) |
| 0x25 | clientRead | u32 handle, str path | data fork bytes |
| 0x26 | clientWrite | u32 handle, str path, bytes | — |
| 0x27 | clientRename | u32 handle, str path, str new name | — |
| 0x28 | clientDelete | u32 handle, str path | — |
| 0x29 | clientDisconnect | u32 handle | — |
| 0x2A | clientOpenFork | u32 handle, str path, u8 rsrc, u16 AFP access mode | u16 fork ref |
| 0x2B | clientWriteFork | u32 handle, u16 fork ref, u32 offset, bytes | u32 end offset |
| 0x2C | clientCloseFork | u32 handle, u16 fork ref | — |
| 0x2D | clientSessions | — | u16 n, n × (u32 handle, u8 state (0 connecting, 1 open, 2 lost), u16 net, u8 node, u8 socket, str server name) |
| 0x2E | clientServerInfo | u16 net, u8 node, u8 socket | str name, str machine, u8 n + n str versions, u8 n + n str UAMs (FPGetSrvrInfo, no session) |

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

The client ops are still provisional: see "Not yet" below.

### Events

| Op | Name | Record |
|---|---|---|
| 0x80 | responseReady | id = the request's, status = the response's, no payload |
| 0x81 | sessionLost | id 0, status `-7`, payload u32 handle, u8 reason (1 the server closed it: CloseSess; 2 nothing heard for the 2-minute session timeout) |

A session the host closes with `clientDisconnect` (or `at_open` replacing the
station) raises no event.

### Not yet

What a host browsing several servers' volumes still lacks:

- Logins other than guest (user name and password UAMs) over the ABI.
- A volume's file/directory info and ranged reads (`clientRead` reads a
  whole data fork; there is no read-fork op with offset and length).
- Server attention (AFP "shutting down in N minutes", server messages) is not
  surfaced; a server going away is seen only as CloseSess or the 2-minute
  timeout.
- The 2-minute timeout is fixed in the module (natively it is configurable
  and tested short).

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
| 0x4C | forkClose | u32 handle | — |
| 0x4D | volumeSetInfo | u16 volume, u32 dir ID, str path, u16 bitmap, u16 attributes, u32 created, u32 modified, 32 bytes Finder info | — |

File info: u32 node ID, u32 parent ID, u8 flags (bit 0 directory), u16
attributes, u32 created, u32 modified (AFP time: seconds from 2000-01-01
UTC), 32 bytes Finder info, u64 data fork length, u64 resource fork length,
u16 offspring count, str name. Node 2 is the volume root; its parent is 1.
Paths are `/`-separated and relative to the directory ID. Reply with an AFP
result code (e.g. `-5018`) as the status to fail a call.

`volumeSetInfo` carries FPSetFileParms, FPSetDirParms and FPSetFileDirParms
(a Finder copying a file in sets its type, creator and flags this way). Its
bitmap says which fields mean anything: bit 0 attributes, 2 creation date, 3
modification date, 5 Finder info; the others are zero. A host that keeps no
Finder info may answer it with success and keep nothing.

The module refuses writes to read-only volumes and to forks opened without
write access before asking the host, so a host may implement a read-only
volume without its own checks.
