---
title: "MCP server"
description: "Connect an MCP client in read-only mode or attach it to the running GUI."
---

The Model Context Protocol server exposes AfterTalk operations to a local client. Start with a read-only session to inspect the network.

![AfterTalk’s MCP settings and client approvals](/AfterTalk/gui/light/07-mcp.png)
![AfterTalk’s MCP settings and client approvals](/AfterTalk/gui/dark/07-mcp.png)

*AfterTalk’s MCP settings and client approvals*

## Start a read-only client

1. Run `command -v aft` and copy the full path. GUI applications may have a different PATH from your terminal.
2. In a client that accepts `mcpServers` configuration, use the entry below. Replace `/usr/bin/aft` with the path you found and `en0` with your network interface.
3. Restart the client. Check that it lists AfterTalk tools and ask it to list AppleShare servers on that interface. Compare with `aft talk discover --interface en0`.

```json
{
  "mcpServers": {
    "aftertalk": {
      "command": "/usr/bin/aft",
      "args": ["mcp", "--standalone", "--read-only", "--default-interface", "en0"]
    }
  }
}
```

## Attach to the desktop

Enable the bridge under **Settings → MCP** and copy the client configuration. Use `aft mcp --require-gui` to fail if the GUI is unavailable. Plain `aft mcp` can fall back to standalone mode.

Check the requesting application before approving it. Inspect calls in **MCP Activity** and revoke access when finished. Write-enabled profiles can change files, control services and send events to other Macs.

For a client that needs Streamable HTTP, run `aft mcp --standalone --read-only --transport http --port 8748` and connect to `http://127.0.0.1:8748/mcp`.

## Read the guides programmatically

Use the [guide index](/AfterTalk/llms.txt) for links or [all guides and reference text](/AfterTalk/llms-full.txt) for a local copy.
