---
title: Connect an assistant with MCP
description: Let an assistant discover Macs, review its activity and control access from AfterTalk.
---

An assistant that supports the Model Context Protocol (MCP) can use AfterTalk to find computers and explore shared files. Try asking which Macs offer file sharing before giving it permission to make changes.

## Connect through the desktop app

1. Open **Settings → MCP**. Select **Read-Only Mode** and click **Start** if the server is off.
2. Click **Agent Instructions…** to open the guided setup window for Claude Code, Claude Desktop, Codex, Cursor, VS Code, or other MCP clients, and copy the command or JSON snippet for your assistant.
3. To require the desktop app's approval and access settings, add `"--require-gui"` after `"mcp"` in the `args` array. Without that flag, the command can run independently if the app is unavailable.
4. Reload the client. In AfterTalk's **Clients** list, select the pending request from your client and click **Approve**.
5. Ask “Which file servers can you find on my network?” Click **Activity…** to see what the assistant called. To withdraw access, select the client and click **Revoke**.

![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/light/mcp.png)
![MCP settings in AfterTalk showing the running server, local HTTP endpoint, and approved and pending AI clients](/AfterTalk/gui/dark/mcp.png)

*MCP settings and client approval in AfterTalk*

![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP URL](/AfterTalk/gui/light/mcp-agent-instructions.png)
![Agent Setup Instructions window in AfterTalk showing syntax-highlighted MCP JSON configuration, stdio command, and local HTTP URL](/AfterTalk/gui/dark/mcp-agent-instructions.png)

*Agent Setup Instructions in AfterTalk*

## Run without the desktop app

On a headless computer, have the client launch `aft` with its own access limits. This example for Cursor enables the core tools in read-only mode. If Cursor can't find `aft`, replace it with the full path to the executable.

```json title=".cursor/mcp.json"
{
  "mcpServers": {
    "aftertalk": {
      "command": "aft",
      "args": ["mcp", "--standalone", "--profile", "core", "--read-only"]
    }
  }
}
```

The standalone server communicates over standard input and output. It runs outside the desktop app's **Clients** list.
