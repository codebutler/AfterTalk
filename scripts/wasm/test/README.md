# Station proofs

`two-stations.mjs` instantiates `AfterTalkEmbed.wasm` twice under Node's WASI
and joins the two instances with a small Ethernet switch:

- **S** runs the AFP server. Its volumes ("Shared", and "Locked", read-only)
  live in memory in this script, which answers the module's volume calls.
- **C** runs the AFP client: NBP discover, FPGetSrvrInfo, guest login, list
  volumes, open, enumerate, read (one ATP packet and many), write, rename,
  delete, a missing file, writes refused by a read-only fork and volume.
- A fake classic Mac then sends a Chooser-shaped `=:AFPServer@*` lookup and S
  must answer by unicast; a hostile station floods C's discovery; S takes a
  20 000-frame flood while idle and a 600-lookup burst while serving; the
  server restarts and a reopened C finds it again.

`four-stations.mjs` puts every role on one station: A ("Alpha") and B
("Beta") serve; C serves "Gamma" and at the same time holds sessions to
Alpha (two), Beta and itself, with requests in flight on several at once
while A mounts Gamma; D, a fake classic Mac, makes a Chooser lookup and
forges CloseSess and AFP commands against C's session. B stops mid-request (its disk held): the
stop waits for the held call and answers the command in progress before CloseSess, then C
sees `sessionLost` for that handle only; repeated discovery, stale handles,
an idle `at_poll`, and C reopening are checked too. Each station reports its
`at_poll` count, the longest call and how often it returned 0.

`server-ops.mjs` drives the server from F, a fake classic Mac speaking ASP
and AFP in raw frames (it answers AARP for its own address, as the server
verifies every OpenSess): the Finder's mount sequence with the Desktop
database calls, against a volume whose host keeps the database and one whose
host declines it; a graceful stop (attention, FPGetSrvrMsg, CloseSess after
the grace) with F alone and with an embed client C; names with `/` (a Mac
name character) opened, read and created, `:` refused; `serverSessions`
plus the session events, including a session timed out after going silent;
and the order a stop ends a session in: with the host holding a `forkClose`
answer, serverStop (and, separately, `at_close`) sends the FPCloseFork reply
before CloseSess, and with a 500 ms reply timeout and a host that never
answers, F gets ServerGoingDown within the bound, then CloseSess; a write
still waiting for its data when the stop begins is answered ServerGoingDown
(never carried out), then CloseSess.

`mac-responder.mjs` runs the client against a server whose ATP answers the
way a classic Mac's does: a filter on the link clears EOM on S's
OpenSessReply (System 7.5 sends `80 00 <TID> <SSS> <session> 00 00`, no
EOM, even to a request for eight packets) and on any response that fills
its request's bitmap. The full client flow (connect, guest login, volumes,
open, enumerate, a one-packet and a multi-packet read, disconnect) must pass
with that, and again with EOM left as S sends it; the frames are checked
(OpenSess `60 01`, its reply `80 00`, TRel, CloseSess `40 01`). Then S's
OpenSessReply is lost on every try and delivered after C gave up: C must
release it and close that session, and S must hold none.

`p2p-ops.mjs` puts two `AfterTalkEmbed.wasm` stations (Alice and Bob) on two
completely isolated Ethernet LANs that both occupy the colliding AppleTalk
startup range `65280..65534`, bridged solely through a simple
encrypted tunnel that exists only in this test (ephemeral X25519 ECDH punch handshake,
directional HKDF-SHA256 keys, AES-256-GCM framing with 64-bit `ReplayWindow`,
tamper and replay rejection, and RFC 1504-style bidirectional
`NetworkNumberRemapper` allocating `40000..40254`). Both stations learn their
local P2P gateway via passive RTMP Data, then Alice discovers Bob via NBP
`BrRq`→`LkUp`→`LkUp-Reply` at Bob's remapped alias network and completes a
full AFP session (login, enumerate, 10 KB read, 7 KB write, rename, delete,
read-only refusal, and clean teardown) over the encrypted tunnel.

Each asserts the module's exact import and export lists first
(`harness.mjs`). Run them through `scripts/build-wasm.sh`, or directly:

    node scripts/wasm/test/two-stations.mjs AfterTalkEmbed.wasm   # AT_LOG=0..4
    node scripts/wasm/test/four-stations.mjs AfterTalkEmbed.wasm
    node scripts/wasm/test/server-ops.mjs AfterTalkEmbed.wasm
    node scripts/wasm/test/p2p-ops.mjs AfterTalkEmbed.wasm

The script never calls into a module from inside one of its imports, and
answers volume calls on a later turn, as an asynchronous host would.
