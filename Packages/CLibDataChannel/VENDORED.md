# Vendored libraries

The revisions below were last checked on 2026-12-31 by comparing the Git blob hash of every vendored
file with the upstream histories.

| Library | Upstream | Revision | License |
|---|---|---|---|
| libdatachannel | <https://github.com/paullouisageneau/libdatachannel> | v0.25.1, `a4baabcb729bad013abf4770aa0863d17a014f4e` | MPL-2.0 |
| libjuice | <https://github.com/paullouisageneau/libjuice> | v1.7.7, `637a61398cd6461f9870dfefd0c21a6c545292e9` | MPL-2.0 |
| usrsctp | <https://github.com/paullouisageneau/usrsctp> (fork of <https://github.com/sctplab/usrsctp>) | `b80710d09ae9e5921d32fa23d1f9db22fa851c83`, plus the change below | BSD-3-Clause |
| plog | <https://github.com/SergiusTheBest/plog> | `94899e0b926ac1b0f4750bfbd495167b4a6ae9ef` (1.1.10 + 15 commits) | MIT |

DTLS and other cryptography come from `CNIOBoringSSL` in swift-nio-ssl, whose version is in the
repository's `Package.resolved`. Media and WebSocket support are switched off in `Package.swift`
(`RTC_ENABLE_MEDIA=0`, `RTC_ENABLE_WEBSOCKET=0`), and so is libjuice's server (`NO_SERVER=1`).

## usrsctp

The files come from the fork that libdatachannel uses, at the revision that v0.25.1 pins. Apart from
the local change below, all 61 are identical to it.

The fork has memory-safety fixes that sctplab does not have, in `user_socket.c`, `user_socketvar.h`,
`netinet/sctputil.c`, `netinet/sctp_input.c`, `netinet/sctp_indata.c` and `netinet/sctp_output.c`:
**do not replace the files with sctplab's**.

## Local changes

- libdatachannel
  - `include/rtc/rtc.h`: the standard headers are included before `extern "C"`.
  - `src/impl/icetransport.cpp`: passes `TransportPolicy::Relay` on to libjuice as `relay_only`.
  - `include/CLibDataChannel.h`, `include/module.modulemap`: added, for the Swift import.
  - `priv_include/openssl/`: added; forwards `<openssl/...>` to `CNIOBoringSSL`.
- usrsctp
  - `usrsctplib/netinet/sctp_input.c`: `sctp_process_cookie_existing()` drops pending stream resets and
    the data waiting for them before it replaces the incoming streams (#473). This is a memory-safety
    fix that Mozilla made in its own copy (bug 2029734). Neither the fork nor sctplab has it, so
    **apply it again after every update**.
- libjuice
  - `include/juice/juice.h`, `src/agent.c`: `relay_only` in `juice_config_t`. With it, the agent makes only
    candidate pairs that go through a TURN server, and ignores connectivity checks from anywhere else.
    **Apply it again after every update**, or Relay Only shows peers this computer's address.
- plog: none.

Tests, examples and unused sources are left out, and headers are moved to where SwiftPM expects them.

## Updating

1. Take a libdatachannel release and the submodule revisions it pins (`git ls-tree <tag> deps/`).
2. Copy the sources over the vendored ones, keeping the layout, and apply "Local changes" again.
   Drop a backport that the release contains.
3. Compare the files with the `sources` lists and defines in `Package.swift`.
4. Run the `AppleTalkP2PTests`; they connect real peers over loopback.
5. Update this file.
