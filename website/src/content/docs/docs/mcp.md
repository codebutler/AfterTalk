---
title: "MCP server"
description: "Let an AI assistant find Macs and shared files, starting with read-only access."
---

Try asking an AI assistant which Macs are online. With read-only access, it can look around without changing your files.

AfterTalk’s Model Context Protocol (MCP) server connects the assistant to the desktop app or runs on its own.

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

Use the [guide index](/AfterTalk/llms.txt) for links or [complete guide text](/AfterTalk/llms-full.txt) for a local copy.

## Choose tools for the job

Use only the profiles needed by your client. A useful first task is to list volumes and compare the result to Chooser before enabling any writes.

| Task | Example tools |
| --- | --- |
| Browse and transfer AFP files | `afp_connect`, `afp_volumes`, `afp_transfer` |
| Observe or assist with ANA | `ana_screenshot`, `ana_chat`, `ana_copy_items`, `ana_share_screen`, `ana_announce_audio`, `ana_quit_apps` |
| Connect to Timbuktu Pro | `timbuktu_discover`, `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote` |
| Inspect a dictionary or run AppleScript | `ppc_get_dictionary`, `applescript_run` |
| Inspect printers and send jobs | `print_printers`, `print_send` |
| Review peers and services | `p2p_status`, `p2p_peer`, `service_list`, `service_status` |

Use the desktop bridge to inspect or operate local AfterTalk windows. Standalone mode can run without a desktop session.
