# AfterTalk P2P Web Client (`scripts/wasm/web/`)

A zero-backend static web client combining [`trystero/nostr`](https://github.com/dmotz/trystero) with `AfterTalkEmbed.wasm` (built by `scripts/build-wasm.sh`) for serverless browser-to-browser and browser-to-AfterTalk AppleTalk networking.

## Quick Start

```bash
# Build the WASM station (optional; enables full in-browser AppleTalk/AFP)
./scripts/build-wasm.sh

# Serve statically from any HTTP server (no backend required!)
python3 -m http.server 8080 --directory scripts/wasm/web
```

Open `http://localhost:8080` in two browser tabs to test Directory discovery, Trust Request/Approval, and pairwise WebRTC DataChannels (`ddp` + `ctrl`).

This is a small sample for trying the transport between two of its own tabs. It does not sign or verify presence cards and trust messages, so do not use it with peers you do not know, and expect other AfterTalk versions to ignore it. The [Web Demo](../demo/) implements [`docs/P2P_PROTOCOL.md`](../../../docs/P2P_PROTOCOL.md) in full.
