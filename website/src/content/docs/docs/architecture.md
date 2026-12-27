---
title: "Project layout"
description: "Find the Swift libraries, desktop components, packaging scripts and compatibility evidence."
---

The [Swift sources](https://github.com/codebutler/AfterTalk/tree/main/Sources) contain shared libraries used by the desktop app, the CLI and the MCP server. Start with the library for the task you want to change.

| Area | Under `Sources/` |
| --- | --- |
| Networking | AppleTalkCore, AppleTalkRouter, AppleTalkP2P, ARAPServer, MacIPGateway |
| Files | AFPProtocol, AFPSession, AFPServer, ClassicMacArchives |
| Filesystem integration | AfterTalkFS, AfterTalkHelper, AFPFuse |
| Remote administration | AppleNetworkAssistant, TimbuktuProtocol, PPCToolbox, AppleScriptEngine |
| Services | PAPProtocol, RetroProxy, NetBootServer, TimeServer |
| Browser integration | AfterTalkEmbed, AfterTalkEmbedKit |

[Packages/SwiftImGui](https://github.com/codebutler/AfterTalk/tree/main/Packages/SwiftImGui) supplies the Platinum controls and window definitions. Edit `project.yml` and regenerate the Xcode project with XcodeGen for native target changes.

## Build and verification

- [scripts/](https://github.com/codebutler/AfterTalk/tree/main/scripts) contains packaging, native Wayland testing, the [WASM harness](/AfterTalk/docs/embed/) and VM lab tools.
- [docs/](https://github.com/codebutler/AfterTalk/tree/main/docs) contains protocol references, reverse engineering notes, screenshots and the [test matrix](/AfterTalk/test-matrix/).
- The [technical reference](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md) covers CLI options, REPL commands, supported protocols and release packaging.
