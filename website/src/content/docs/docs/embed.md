---
title: "WebAssembly"
description: "Give a Mac emulator a shared disk and a way to find other Macs."
---

You can build file sharing into a browser-based Mac emulator. A Mac in the browser can offer its own folder and open disks shared by other computers at the same time.

AfterTalkEmbed runs an AppleTalk station inside a WebAssembly host. The host supplies Ethernet frames, storage and a clock.

## Run two stations

1. Install the swift.org Swift 6.4.2 toolchain and matching `swift-6.4.2-RELEASE_wasm` Swift SDK. Check `swift sdk list`. Install Node 22 or newer and Binaryen’s `wasm-opt`.
2. From the repository root, run the build script. It optimizes the module and runs the station tests. To repeat just the first test, pass the resulting file to the Node harness.

```sh
scripts/build-wasm.sh
node scripts/wasm/test/two-stations.mjs .build-wasm/dist/AfterTalkEmbed.wasm
```

3. Inspect [the harness](https://github.com/codebutler/AfterTalk/blob/main/scripts/wasm/test/harness.mjs) for the virtual switch, volume and station setup. The test uses a simulated Ethernet segment.

## Connect an emulator

Follow the [host API and record layouts](https://github.com/codebutler/AfterTalk/blob/main/docs/WASM_EMBED.md). Instantiate the WASI reactor, connect one virtual Ethernet port and supply a persistent volume. Drive the station’s executor when frames and timers arrive.

Start an AFP server on that volume. Attach a Classic Mac emulator to the same virtual Ethernet segment, select EtherTalk and open **Chooser → AppleShare**. Check that you can mount the disk, copy a file and reopen it after restarting the host.

![The AppleShare server list on System 7.5.5, shown here in the native AFP lab](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-chooser-sys755.png)

*The AppleShare server list on System 7.5.5, shown here in the native AFP lab*

The Node tests check station behavior. For results against actual Classic Mac OS guests, see the [test matrix](/AfterTalk/test-matrix/).

## Browser integration

For a browser emulator such as Infinite Mac, Basilisk II or SheepShaver, the integration point is its Ethernet adapter. The host must forward frames in both directions and persist the station’s storage. Loading `AfterTalkEmbed.wasm` alone does not connect an emulator.

The [static P2P example](https://github.com/codebutler/AfterTalk/tree/main/scripts/wasm/web) demonstrates browser discovery, trust requests and WebRTC data channels. Serve the example locally and open two tabs to try pairing.
