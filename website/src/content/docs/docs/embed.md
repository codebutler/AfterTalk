---
title: WebAssembly
description: Run AfterTalk’s AppleTalk and file sharing engine in a web browser, for web apps and in-browser Classic Mac emulators.
---

`AfterTalkEmbed.wasm` is AfterTalk’s AppleTalk networking and file sharing engine, compiled to WebAssembly so it runs inside a web browser. A web page that loads it can find AppleTalk file servers, open their disks and share a disk of its own, using the same code as the AfterTalk desktop app.

## What you can build with it

- **Classic Mac emulators in the browser.** An emulator such as [Infinite Mac](https://infinitemac.org) can connect its virtual Ethernet port to the module. The emulated Mac then sees an AppleShare server in its Chooser, backed by storage that the web page provides.
- **Web apps that browse Mac disks.** A page can list the AppleTalk file servers it can reach and copy files to and from their shared disks.
- **Browser-to-browser networks & Web Demo `wasm0` peering:** With the [sample web client](https://github.com/codebutler/AfterTalk/tree/main/scripts/wasm/web) or the interactive [Web Demo](/AfterTalk/demo/) (which bridges its booted System 6.0.8 / System 7.5.5 virtual Macs on `wasm0` directly across WebRTC and `BroadcastChannel` tabs with deterministic `AfterTalk-<4HEX>` display names), two browsers — or a browser and native AfterTalk — connect over WebRTC as [Trusted Peers](/AfterTalk/docs/peers/). JavaScript handles discovery and the connection, and the module handles AppleTalk and file sharing.
- **Resizable Classic Mac windows:** In the [Web Demo](/AfterTalk/demo/), drag the grow box in the bottom-right corner of any Classic Mac window to scale its screen. The aspect ratio stays locked, and the size snaps to 1x and 2x for sharp pixels. The zoom box returns the window to actual size (click again for your previous size), and the collapse box rolls it up to its title bar.

The web page supplies the network connection and the storage. The module doesn’t open network connections of its own.

![Live browser page running AfterTalkEmbed.wasm in Google Chrome with two WebAssembly AppleTalk stations completing NBP discovery, AFP login, volume listing, and file reads](/AfterTalk/gui/light/wasm-embed.png)
![Live browser page running AfterTalkEmbed.wasm in Google Chrome with two WebAssembly AppleTalk stations completing NBP discovery, AFP login, volume listing, and file reads](/AfterTalk/gui/dark/wasm-embed.png)

*Two `AfterTalkEmbed.wasm` stations exchanging AppleTalk and AFP frames in Google Chrome*

## Get the module

Download `AfterTalkEmbed-<version>.wasm` from [GitHub Releases](https://github.com/codebutler/AfterTalk/releases). Serve it as `AfterTalkEmbed.wasm` alongside your page with the content type `application/wasm`.

To build from source, install the Swift.org 6.4.4 toolchain, its [WebAssembly SDK](https://github.com/codebutler/AfterTalk/blob/main/docs/WASM_EMBED.md#building), Node.js 22 or later and Binaryen’s `wasm-opt`. Then run this from the repository root:

```bash
./scripts/build-wasm.sh
```

The script builds and tests the module. Copy `.build-wasm/dist/AfterTalkEmbed.wasm` into your web app.

## Exchange frames over WebRTC

This example uses a dedicated WebRTC DataChannel. Both ends send one complete Ethernet frame per binary message, including the headers that carry AppleTalk. For a local emulator, pass the same bytes through its virtual switch.

Supply an open channel, a unique six-byte Ethernet address as a `Uint8Array` and a WASI Preview 1 browser adapter with `wasiImport` and `initialize(instance)`. The adapter initializes the reactor by calling `_initialize` once.

```js title="station.js"
export async function openStation(channel, mac, wasi) {
  let api, timer
  const events = []
  const calls = []
  const copy = (p, n) => new Uint8Array(api.memory.buffer, p, n).slice()

  const { instance } = await WebAssembly.instantiateStreaming(
    fetch('./AfterTalkEmbed.wasm'),
    {
      wasi_snapshot_preview1: wasi.wasiImport,
      aftertalk: {
        host_send_frame: (p, n) => channel.send(copy(p, n)),
        host_event: (p, n) => events.push(copy(p, n)),
        host_volume_call: (p, n) => calls.push(copy(p, n)),
        host_log: (_, p, n) => console.debug(new TextDecoder().decode(copy(p, n)))
      }
    }
  )
  api = instance.exports
  wasi.initialize(instance)

  function pass(bytes, receive) {
    const p = api.at_alloc(bytes.length)
    try {
      new Uint8Array(api.memory.buffer, p, bytes.length).set(bytes)
      return receive(p, bytes.length)
    } finally {
      api.at_free(p)
    }
  }

  function poll() {
    clearTimeout(timer)
    const delay = api.at_poll()
    if (delay >= 0) timer = setTimeout(poll, delay)
  }

  pass(mac, p => api.at_open(p, 3))
  channel.binaryType = 'arraybuffer'
  channel.onmessage = ({ data }) => {
    pass(new Uint8Array(data), api.at_receive_frame)
    poll()
  }
  poll()
  return { api, pass, poll, events, calls }
}
```

The sample web client's `ddp` channel carries only AppleTalk datagrams. Its `window.afterTalkWasmStation.deliverDDP` hook needs a router that converts between datagrams and Ethernet frames before calling `at_receive_frame`. Keep control messages on the separate `ctrl` channel.

## Browse or share a disk

1. Build a [request record](https://github.com/codebutler/AfterTalk/blob/main/docs/WASM_EMBED.md#records). Use `discover` with type `AFPServer` to find servers or `serverStart` to advertise your own volume.
2. Send the bytes with `pass(record, api.at_request)` and call `poll()`. Drain the queues after each poll, outside the WebAssembly callbacks.
3. For a `responseReady` event, use `api.at_take_response(id)` to get the response. Copy the record before freeing its pointer with `api.at_free`.
4. If you're hosting a disk, handle each storage call in `calls`. Return its matching reply with `pass(reply, api.at_volume_reply)` and poll again.

See the [JavaScript test host](https://github.com/codebutler/AfterTalk/blob/main/scripts/wasm/test/harness.mjs) for a working in-memory disk and the [peer networking test](https://github.com/codebutler/AfterTalk/blob/main/scripts/wasm/test/p2p-ops.mjs) for routing between two virtual networks.
