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
