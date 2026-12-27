---
title: How AfterTalk is built
description: Trace a disk listing from the command line to the file server and find the Swift libraries behind it.
---

If you want to change how AfterTalk opens a shared disk, start by following one request through the source. Listing the available volumes is a small example you can trace without copying any files.

## Follow a volume request

1. In [the command-line client](https://github.com/codebutler/AfterTalk/blob/main/Sources/AfterTalkCLI/Commands/AFPConnectCommand.swift), find `listVolumes`. After login, the command asks `CLIState` for the volumes the account can see.
2. Follow [CLIState](https://github.com/codebutler/AfterTalk/blob/main/Sources/AfterTalkCLI/Session/CLIState.swift) into [AFPSession](https://github.com/codebutler/AfterTalk/blob/main/Sources/AFPSession/AFPSession.swift). The session tracks login state and open volumes. Its `listVolumes()` method asks the client for names and password requirements.
3. Look in [AFPProtocol](https://github.com/codebutler/AfterTalk/tree/main/Sources/AFPProtocol) for the client and its network transports. If AfterTalk is also hosting the disk, [AFPServer](https://github.com/codebutler/AfterTalk/tree/main/Sources/AFPServer) handles the request at the other end.

## Find the right library

| If you're working on | Start in |
| --- | --- |
| Discovery and AppleTalk addressing | `AppleTalkCore` |
| Server information and file transfers | `AfterTalkClient` |
| System mounts | `AfterTalkFS` and `AfterTalkHelper` on macOS, `AFPFuse` on Linux |
| Tools available to assistants | `AfterTalkMCP` |
| Storage supplied by an emulator | `AfterTalkEmbedKit` |

## Build a local client

With Swift 6.2 or later, run these commands from the [repository](https://github.com/codebutler/AfterTalk) root.

```bash
swift build --product aft
.build/debug/aft afp connect --help
swift test --filter AFPSessionTests
```

To try the request against your own server, follow [Command-line reference (aft)](/AfterTalk/docs/cli/) and add `--list-volumes` to the connection command. Check the [compatibility results](/AfterTalk/test-matrix/) for runs against specific Mac systems.
