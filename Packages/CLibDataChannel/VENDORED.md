# Vendored libraries

The revisions were found on 2026-12-30 by comparing the Git blob hash of every vendored file with
the upstream histories. "Upstream since" lists what the default branches had on that day.

| Library | Upstream | Revision | License |
|---|---|---|---|
| libdatachannel | <https://github.com/paullouisageneau/libdatachannel> | v0.25.0, `af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc` | MPL-2.0 |
| libjuice | <https://github.com/paullouisageneau/libjuice> | v1.7.6, `9924b454794e00237192c799b7d07d9c7b00af2e` | MPL-2.0 |
| usrsctp | <https://github.com/paullouisageneau/usrsctp> (fork of <https://github.com/sctplab/usrsctp>) | `6a768c4618ca2442cfda21064075f84ff94c1863`, plus the change below | BSD-3-Clause |
| plog | <https://github.com/SergiusTheBest/plog> | `94899e0b926ac1b0f4750bfbd495167b4a6ae9ef` (1.1.10 + 15 commits) | MIT |

DTLS and other cryptography come from `CNIOBoringSSL` in swift-nio-ssl, whose version is in the
repository's `Package.resolved`. Media and WebSocket support are switched off in `Package.swift`
(`RTC_ENABLE_MEDIA=0`, `RTC_ENABLE_WEBSOCKET=0`), and so is libjuice's server (`NO_SERVER=1`).

## usrsctp

The files come from the fork that libdatachannel uses, at the revision that v0.25.0 pins. Apart from
the local change below, all 61 are identical to it.

The fork has memory-safety fixes that sctplab does not have, in `user_socket.c`, `user_socketvar.h`,
`netinet/sctputil.c`, `netinet/sctp_input.c`, `netinet/sctp_indata.c` and `netinet/sctp_output.c`:
**do not replace the files with sctplab's**.

## Local changes

- libdatachannel
  - `include/rtc/rtc.h`: the standard headers are included before `extern "C"`.
  - `include/CLibDataChannel.h`, `include/module.modulemap`: added, for the Swift import.
  - `priv_include/openssl/`: added; forwards `<openssl/...>` to `CNIOBoringSSL`.
  - `src/description.cpp`: backport of upstream `c8cf9ecd2191400b134673b1b591c29ebd9d08c9`. Parsing the
    attributes of an `a=rid` line took quadratic time, so a peer's SDP of 1 MB could block all WebRTC
    work for a long time.
- usrsctp
  - `usrsctplib/netinet/sctp_input.c`: `sctp_process_cookie_existing()` drops pending stream resets and
    the data waiting for them before it replaces the incoming streams (#473). This is a memory-safety
    fix that Mozilla made in its own copy (bug 2029734). Neither the fork nor sctplab has it, so
    **apply it again after every update**.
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

The usrsctp fork has moved on to `b80710d09ae9e5921d32fa23d1f9db22fa851c83`, which libdatachannel uses
since `8daeb91b`. It fixes timers that run slow under load and the accounting of unordered I-DATA.

## Updating

1. Take a libdatachannel release and the submodule revisions it pins (`git ls-tree <tag> deps/`).
2. Copy the sources over the vendored ones, keeping the layout, and apply "Local changes" again.
   Drop a backport that the release contains.
3. Compare the files with the `sources` lists and defines in `Package.swift`.
4. Run the `AppleTalkP2PTests`; they connect real peers over loopback.
5. Update this file.
