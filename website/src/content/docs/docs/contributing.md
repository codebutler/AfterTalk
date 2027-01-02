---
title: Contributing
description: How AfterTalk is structured, how to build and test locally with SwiftPM and XcodeGen, and how to submit a pull request.
---

AfterTalk is written in Swift 6.4+ as a modular SwiftPM package so the desktop app, the `aft` CLI, the MCP server, and the WebAssembly module share the same protocol and codec libraries without duplicating logic.

## Project layout

| Area | Start in |
| --- | --- |
| AppleTalk stack (ELAP, LLAP, AARP, DDP, NBP, ZIP, RTMP, ATP, ASP, ADSP) | `Sources/AppleTalkCore`, `Sources/AppleTalkRouter` |
| File sharing client & server (AFP 1.1–3.2, UAMs, session state) | `Sources/AFPProtocol`, `Sources/AFPSession`, `Sources/AFPServer` |
| Classic printing, remote control, scripting & services | `Sources/PAPProtocol`, `Sources/AppleNetworkAssistant`, `Sources/TimbuktuProtocol`, `Sources/PPCToolbox`, `Sources/AppleScriptEngine`, `Sources/RetroProxy`, `Sources/MacIPGateway`, `Sources/ARAPServer`, `Sources/TimeServer`, `Sources/NetBootServer`, `Sources/AppleTalkP2P` |
| Archives, HFS disk images, resource forks & media codecs | `Sources/ClassicMacArchives`, `Sources/ClassicMacFormats` |
| Shared frontend client models & update/MCP helpers | `Sources/AfterTalkClient` |
| Native OS mounts | `Sources/AfterTalkFS` & `Sources/AfterTalkHelper` (macOS), `Sources/AFPFuse` (Linux) |
| Frontends | Desktop app, `Sources/AfterTalkCLI`, `Sources/AfterTalkMCP`, `Sources/AfterTalkEmbed` |

For example, tracing `aft afp connect --list-volumes` starts in [`AFPConnectCommand.swift`](https://github.com/codebutler/AfterTalk/blob/main/Sources/AfterTalkCLI/Commands/AFPConnectCommand.swift), flows through [`CLIState.swift`](https://github.com/codebutler/AfterTalk/blob/main/Sources/AfterTalkCLI/Session/CLIState.swift) into [`AFPSession.swift`](https://github.com/codebutler/AfterTalk/blob/main/Sources/AFPSession/AFPSession.swift), and sends AFP commands via [`AFPProtocol`](https://github.com/codebutler/AfterTalk/tree/main/Sources/AFPProtocol) (handled on the server side by [`AFPServer`](https://github.com/codebutler/AfterTalk/tree/main/Sources/AFPServer)).

## Build & test locally

Building requires **Swift 6.4 or later** on macOS 15+ or Linux:

```bash
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk

# Build the aft CLI and run unit tests
swift build --product aft
.build/debug/aft afp connect --help
swift test --filter AFPSessionTests
```

- **Full macOS app with Finder FSKit & Helper (macOS 26+):** Edit `project.yml` (never commit `AfterTalk.xcodeproj/`), install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), run `xcodegen generate`, and build the `AfterTalk` scheme in Xcode.
- **Linux desktop app:** Install development libraries for SDL3, OpenGL, `libpng`, and `fuse3`, then run `swift build`.
- **Website & documentation:** Run `cd website && bun install --frozen-lockfile && bun run build && bun run check`.
- **Live vintage Mac testing:** Check the [Compatibility Test Matrix](/AfterTalk/test-matrix/) or run the QEMU test lab locally with [VM Lab Setup](https://github.com/codebutler/AfterTalk/blob/main/docs/testing/VM_LAB_SETUP.md).

## Opening a pull request

- **Conventional Commits:** Use `<type>(<scope>): <lowercase summary>` for both commit messages and PR titles (for example `fix(afp): handle empty resource fork reads` or `docs(website): clarify AURP setup`).
- **Keep shared logic in libraries:** Put protocol, codec, and service logic in shared targets under `Sources/` rather than duplicating it across CLI, desktop app, and MCP.
- **Verify against specs or real Classic Mac OS:** Protocol changes should cite the relevant specification or reverse-engineering notes in `docs/reverse-engineering/` and be verified against real Classic Mac OS in QEMU where applicable.
- **Keep documentation in sync:** Update the website docs and [CLI reference](/AfterTalk/docs/cli/) whenever you add or change user-facing features or flags.
