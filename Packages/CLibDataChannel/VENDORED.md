# Vendored libraries

The revisions were found on 2026-12-30 by comparing the Git blob hash of every vendored file with
the upstream histories. "Upstream since" lists what the default branches had on that day.

| Library | Upstream | Revision | License |
|---|---|---|---|
| libdatachannel | <https://github.com/paullouisageneau/libdatachannel> | v0.25.0, `af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc` | MPL-2.0 |
| libjuice | <https://github.com/paullouisageneau/libjuice> | v1.7.6, `9924b454794e00237192c799b7d07d9c7b00af2e` | MPL-2.0 |
| usrsctp | <https://github.com/sctplab/usrsctp> | **nearest** `c8aebc95f877c7d506942d84b40e3ae6e5cfc9c7` (0.9.5.0 + 257 commits), see below | BSD-3-Clause |
| plog | <https://github.com/SergiusTheBest/plog> | `94899e0b926ac1b0f4750bfbd495167b4a6ae9ef` (1.1.10 + 15 commits) | MIT |

DTLS and other cryptography come from `CNIOBoringSSL` in swift-nio-ssl, whose version is in the
repository's `Package.resolved`. Media and WebSocket support are switched off in `Package.swift`
(`RTC_ENABLE_MEDIA=0`, `RTC_ENABLE_WEBSOCKET=0`), and so is libjuice's server (`NO_SERVER=1`).

## usrsctp

No sctplab revision matches exactly: 54 of 61 files are identical to `c8aebc95`, the newest commit
there. The other seven contain changes that sctplab does not have:

- `user_socket.c`, `user_socketvar.h`, `netinet/sctputil.c`, `netinet/sctp_input.c`: `sotryref()`
  takes a socket reference for an upcall only if the socket is not already being freed.
- `netinet/sctp_indata.c`: keeps the read queue locked while a message on it is completed, because
  the reader may free it.
- `netinet/sctp_output.c`: frees the pending message when the association is aborted during a send.
- `include/usrsctp.h`: defines `SCTP_INTERLEAVING_SUPPORTED`.

These are memory-safety fixes: **do not replace the files with sctplab's**. libdatachannel takes
usrsctp from a fork, <https://github.com/paullouisageneau/usrsctp>, so they probably come from there.
v0.25.0 pins the fork's `6a768c4618ca2442cfda21064075f84ff94c1863` (2026-11-22), and its commit
`8daeb91b` (2026-12-07) moves on to `b80710d09ae9e5921d32fa23d1f9db22fa851c83`. The vendored files
contain a change from 2026-11-23, so the second is more likely. The fork was not compared.

## Local changes

- libdatachannel
  - `include/rtc/rtc.h`: the standard headers are included before `extern "C"`.
  - `include/CLibDataChannel.h`, `include/module.modulemap`: added, for the Swift import.
  - `priv_include/openssl/`: added; forwards `<openssl/...>` to `CNIOBoringSSL`.
  - `src/description.cpp`: backport of upstream `c8cf9ecd2191400b134673b1b591c29ebd9d08c9`. Parsing the
    attributes of an `a=rid` line took quadratic time, so a peer's SDP of 1 MB could block all WebRTC
    work for a long time.
- libjuice, plog: none.

Tests, examples and unused sources are left out, and headers are moved to where SwiftPM expects them.

## Upstream since

Not applied, since they are not clearly security fixes, are larger, or do not concern this build:

| Commit | Library | Subject | Relevance here |
|---|---|---|---|
| `e92c8bd0` | libdatachannel | `SctpTransport::start()` deadlock on a buffered remote INIT | An offerer can hang in `rtcSetRemoteDescription()` if the peer connects before the answer is applied. Timing dependent. **First candidate for the next update.** |
| `87ccdaf6` | libdatachannel | DTLS retransmission timers pile up under packet loss | CPU use during the handshake |
| `eb2daec0` | libdatachannel | Race when closing during a buffered-amount callback | Possible crash on close |
| `1d518802`, `30d2f12c` | libdatachannel | Race when assigning a stored callback | Possible crash |
| `36ea24e4`, `37ef7120` | libdatachannel | `close()` with a full receive queue blocks a thread | Only without a message callback; AfterTalk always sets one |
| `0d145c6c` | libdatachannel | `rtcCleanup()` deadlock and exit order | Exit of the process |
| `09809ecd` | libjuice | `EHOSTUNREACH` from `recvfrom()` fails the whole agent | macOS: a peer that names an unreachable candidate can prevent the connection |
| `a43ea5c3`, `5e995aa2`, `7ffd3c25` | libdatachannel | Bounds checks in RTCP, RTP and WebSocket code | None: media and WebSocket are off |

sctplab/usrsctp has nothing newer than `c8aebc95`.

## Updating

1. Take a libdatachannel release and the submodule revisions it pins (`git ls-tree <tag> deps/`).
2. Copy the sources over the vendored ones, keeping the layout, and apply "Local changes" again.
   Drop a backport that the release contains.
3. Compare the files with the `sources` lists and defines in `Package.swift`.
4. Run the `AppleTalkP2PTests`; they connect real peers over loopback.
5. Update this file.
