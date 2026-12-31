// MCPAgentSetupInstructions.swift
// AfterTalkClient
//
// Pure, platform-aware generators for the per-agent MCP setup instructions shown in
// AfterTalk's "Agent Setup Instructions" window (Settings → MCP and the Setup Assistant).
//
// Every generator takes the resolved full path to the `aft` executable (GUI MCP hosts
// such as Claude Desktop, Cursor, and VS Code do not inherit a login shell `PATH`), the
// host platform (config file locations differ between macOS and Linux), and an optional
// local Streamable HTTP endpoint URL with its bearer token. Output is deterministic so it can be unit-tested
// and shared verbatim by the desktop app, CLI, and MCP frontends.
//
// Formats produced (and the authoritative grammar each one follows):
// - JSON snippets: RFC 8259 §7 string escaping, `mcpServers` (Claude Desktop / Cursor /
//   generic MCP hosts) and VS Code's `servers` + `"type": "stdio"` schema.
// - TOML snippets: TOML v1.0.0 "Basic strings" escaping for Codex `~/.codex/config.toml`
//   `[mcp_servers.<name>]` tables.
// - Shell commands: POSIX.1-2017 Shell Command Language §2.2.3 single-quote quoting so
//   paths containing spaces or metacharacters paste safely into Terminal.

import Foundation

/// AI agent (MCP host) families with dedicated setup instructions.
///
/// The order of `allCases` is the left-to-right tab order of the Agent Setup Instructions window.
public enum MCPAgentKind: String, CaseIterable, Sendable, Codable, Identifiable {
    case claudeCode
    case claudeDesktop
    case codex
    case cursor
    case vsCode
    case other

    public var id: String { rawValue }

    /// Short, human-readable tab title.
    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .claudeDesktop: return "Claude Desktop"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code"
        case .other: return "Other"
        }
    }
}

/// Syntax of a copyable snippet (drives the copy button label).
public enum MCPAgentSnippetFormat: String, Sendable, Codable {
    /// A single Terminal command line.
    case shell
    /// A JSON document.
    case json
    /// A TOML table.
    case toml
}

/// One copyable code block inside an agent's instructions.
public struct MCPAgentSnippet: Sendable, Codable, Equatable, Identifiable {
    /// Stable identifier (`"<agent>.<block>"`) used to track per-button "Copied!" state.
    public let id: String
    /// Short label rendered above the code block (e.g. `"Run in Terminal:"`).
    public let title: String
    /// One or two words that name the snippet where the user picks one of several.
    public let choiceTitle: String
    /// Snippet syntax.
    public let format: MCPAgentSnippetFormat
    /// Exact text placed on the clipboard.
    public let text: String

    public init(id: String, title: String, choiceTitle: String = "", format: MCPAgentSnippetFormat, text: String) {
        self.id = id
        self.title = title
        self.choiceTitle = choiceTitle
        self.format = format
        self.text = text
    }

    /// Copy button label matching the snippet format (`"Copy Command"`, `"Copy JSON"`, ...).
    public var copyLabel: String {
        switch format {
        case .shell: return "Copy Command"
        case .json: return "Copy JSON"
        case .toml: return "Copy TOML"
        }
    }

    /// Number of text lines (used to size read-only code wells).
    public var lineCount: Int {
        max(1, text.split(separator: "\n", omittingEmptySubsequences: false).count)
    }
}

/// Complete setup instructions for one agent tab.
public struct MCPAgentInstructions: Sendable, Codable, Equatable {
    public let agent: MCPAgentKind
    /// Concise 1–2 sentence plain-English instructions.
    public let summary: String
    /// Config file the snippet belongs in, when the agent uses one (displayed in monospace).
    public let configFilePath: String?
    /// Ordered copyable code blocks.
    public let snippets: [MCPAgentSnippet]
    /// Optional trailing one-line note (e.g. how to enable the local HTTP endpoint).
    public let note: String?

    public init(
        agent: MCPAgentKind,
        summary: String,
        configFilePath: String?,
        snippets: [MCPAgentSnippet],
        note: String? = nil
    ) {
        self.agent = agent
        self.summary = summary
        self.configFilePath = configFilePath
        self.snippets = snippets
        self.note = note
    }
}

/// Inputs shared by every agent's instruction generator.
public struct MCPAgentSetupContext: Sendable, Equatable {
    /// Resolved full path to the `aft` executable.
    public var command: String
    /// Host platform (selects macOS vs Linux config file locations).
    public var platform: MountPlatformKind
    /// Local Streamable HTTP MCP endpoint, or `nil` when the HTTP endpoint is disabled.
    public var httpURL: String?
    /// Bearer token that the HTTP endpoint requires.
    public var httpToken: String

    public init(
        command: String,
        platform: MountPlatformKind = .current,
        httpURL: String? = nil,
        httpToken: String = ""
    ) {
        self.command = command
        self.platform = platform
        self.httpURL = httpURL
        self.httpToken = httpToken
    }
}

/// Pure generators for per-agent MCP setup commands, config paths, and snippets.
public enum MCPAgentSetupInstructions {
    /// MCP server name registered with every agent.
    public static let serverName = "aftertalk"

    /// `aft` subcommand that speaks MCP over stdio.
    public static let stdioArgs = ["mcp"]

    /// Default local Streamable HTTP MCP port (mirrors `LocalMCPHTTPServer.defaultPort`).
    public static let defaultLocalHTTPPort = 8748

    /// Codex user configuration file (same location on macOS and Linux).
    public static let codexConfigPath = "~/.codex/config.toml"

    /// Cursor global MCP configuration file.
    public static let cursorGlobalConfigPath = "~/.cursor/mcp.json"

    /// Cursor per-project MCP configuration file.
    public static let cursorProjectConfigPath = ".cursor/mcp.json"

    /// VS Code per-workspace MCP configuration file.
    public static let vsCodeWorkspaceConfigPath = ".vscode/mcp.json"

    // MARK: - Instructions per Agent

    /// Full instructions (summary, config path, and copyable snippets) for one agent tab.
    public static func instructions(for agent: MCPAgentKind, context: MCPAgentSetupContext) -> MCPAgentInstructions {
        let cmd = context.command
        switch agent {
        case .claudeCode:
            return MCPAgentInstructions(
                agent: agent,
                summary: "Run this command in Terminal, then start Claude Code. "
                    + "The first time it connects, approve it in Settings > MCP.",
                configFilePath: nil,
                snippets: [
                    MCPAgentSnippet(
                        id: "claude_code.command",
                        title: "Run in Terminal:",
                        format: .shell,
                        text: claudeCodeCommand(command: cmd)
                    ),
                ]
            )

        case .claudeDesktop:
            return MCPAgentInstructions(
                agent: agent,
                summary: "In Claude Desktop, open Settings > Developer and click Edit Config, then add this to the "
                    + "file (if it already lists servers, add just the \u{201C}aftertalk\u{201D} entry). "
                    + "Restart Claude Desktop, then approve it in Settings > MCP.",
                configFilePath: claudeDesktopConfigPath(platform: context.platform),
                snippets: [
                    MCPAgentSnippet(
                        id: "claude_desktop.json",
                        title: "Add to claude_desktop_config.json:",
                        format: .json,
                        text: standardConfigJSON(command: cmd)
                    ),
                ]
            )

        case .codex:
            return MCPAgentInstructions(
                agent: agent,
                summary: "Run this command in Terminal to add AfterTalk to Codex. "
                    + "Restart Codex, then approve it in Settings > MCP.",
                configFilePath: nil,
                snippets: [
                    MCPAgentSnippet(
                        id: "codex.command",
                        title: "Run in Terminal:",
                        format: .shell,
                        text: codexCommand(command: cmd)
                    ),
                ]
            )

        case .cursor:
            return MCPAgentInstructions(
                agent: agent,
                summary: "Add this to Cursor\u{2019}s MCP file (or to \(cursorProjectConfigPath) inside a single project). "
                    + "Restart Cursor, then approve it in Settings > MCP.",
                configFilePath: cursorGlobalConfigPath,
                snippets: [
                    MCPAgentSnippet(
                        id: "cursor.json",
                        title: "Add to mcp.json:",
                        format: .json,
                        text: standardConfigJSON(command: cmd)
                    ),
                ]
            )

        case .vsCode:
            return MCPAgentInstructions(
                agent: agent,
                summary: "Add this to \(vsCodeWorkspaceConfigPath) in your workspace, or run \u{201C}MCP: Open User "
                    + "Configuration\u{201D} to use it everywhere. Then approve it in Settings > MCP.",
                configFilePath: vsCodeWorkspaceConfigPath,
                snippets: [
                    MCPAgentSnippet(
                        id: "vscode.json",
                        title: "Add to mcp.json:",
                        format: .json,
                        text: vsCodeConfigJSON(command: cmd)
                    ),
                ]
            )

        case .other:
            var snippets = [
                MCPAgentSnippet(
                    id: "other.json",
                    title: "Standard MCP config:",
                    choiceTitle: "Standard",
                    format: .json,
                    text: standardConfigJSON(command: cmd)
                ),
                MCPAgentSnippet(
                    id: "other.command",
                    title: "Command (stdio):",
                    choiceTitle: "Command",
                    format: .shell,
                    text: stdioCommand(command: cmd)
                ),
            ]
            var note: String?
            if let url = context.httpURL, !url.isEmpty {
                snippets.append(
                    MCPAgentSnippet(
                        id: "other.http",
                        title: "Local HTTP config:",
                        choiceTitle: "HTTP",
                        format: .json,
                        text: httpConfigJSON(url: url, token: context.httpToken)
                    )
                )
            } else {
                note = "To connect over HTTP, turn on the Local HTTP Endpoint in Settings > MCP."
            }
            return MCPAgentInstructions(
                agent: agent,
                summary: "Most MCP apps accept this standard config. Apps that ask for a command can run it "
                    + "directly. Approve each new app in Settings > MCP.",
                configFilePath: nil,
                snippets: snippets,
                note: note
            )
        }
    }

    /// Instructions for every agent in tab order.
    public static func allInstructions(context: MCPAgentSetupContext) -> [MCPAgentInstructions] {
        MCPAgentKind.allCases.map { instructions(for: $0, context: context) }
    }

    // MARK: - Individual Generators

    /// `claude mcp add aftertalk -- <command> mcp` (Claude Code CLI; the `--` separates the
    /// server's own argv from `claude` options).
    public static func claudeCodeCommand(command: String) -> String {
        "claude mcp add \(serverName) -- \(stdioCommand(command: command))"
    }

    /// `codex mcp add aftertalk -- <command> mcp` (OpenAI Codex CLI).
    public static func codexCommand(command: String) -> String {
        "codex mcp add \(serverName) -- \(stdioCommand(command: command))"
    }

    /// Shell-quoted stdio launch command (`<command> mcp`).
    public static func stdioCommand(command: String) -> String {
        ([command] + stdioArgs).map(shellQuoted).joined(separator: " ")
    }

    /// Claude Desktop config file location for the given platform.
    public static func claudeDesktopConfigPath(platform: MountPlatformKind) -> String {
        switch platform {
        // A browser cannot tell which host OS runs Claude Desktop, so it shows the macOS path.
        case .macOS, .web: return "~/Library/Application Support/Claude/claude_desktop_config.json"
        case .linux: return "~/.config/Claude/claude_desktop_config.json"
        }
    }

    /// Standard `mcpServers` JSON used by Claude Desktop, Cursor, and most stdio MCP hosts.
    public static func standardConfigJSON(command: String, args: [String] = stdioArgs) -> String {
        let argsJSON = args.map(jsonStringLiteral).joined(separator: ", ")
        return """
        {
          "mcpServers": {
            "\(serverName)": {
              "command": \(jsonStringLiteral(command)),
              "args": [\(argsJSON)]
            }
          }
        }
        """
    }

    /// `mcpServers` JSON for clients that connect over Streamable HTTP. The endpoint refuses requests
    /// without the token (RFC 6750 §2.1).
    public static func httpConfigJSON(url: String, token: String) -> String {
        """
        {
          "mcpServers": {
            "\(serverName)": {
              "type": "http",
              "url": \(jsonStringLiteral(url)),
              "headers": {
                "Authorization": \(jsonStringLiteral("Bearer \(token)"))
              }
            }
          }
        }
        """
    }

    /// VS Code `mcp.json` document (top-level `servers` with an explicit `"type": "stdio"`).
    public static func vsCodeConfigJSON(command: String) -> String {
        let argsJSON = stdioArgs.map(jsonStringLiteral).joined(separator: ", ")
        return """
        {
          "servers": {
            "\(serverName)": {
              "type": "stdio",
              "command": \(jsonStringLiteral(command)),
              "args": [\(argsJSON)]
            }
          }
        }
        """
    }

    /// Codex `~/.codex/config.toml` table.
    public static func codexConfigTOML(command: String) -> String {
        let argsTOML = stdioArgs.map(tomlBasicString).joined(separator: ", ")
        return """
        [mcp_servers.\(serverName)]
        command = \(tomlBasicString(command))
        args = [\(argsTOML)]
        """
    }

    /// Local Streamable HTTP MCP endpoint URL, or `nil` when the endpoint is disabled.
    /// Empty or out-of-range ports fall back to `defaultLocalHTTPPort`.
    public static func localHTTPURL(enabled: Bool, port: String) -> String? {
        guard enabled else { return nil }
        let trimmed = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: Int
        if let value = Int(trimmed), (1...65535).contains(value) {
            resolved = value
        } else {
            resolved = defaultLocalHTTPPort
        }
        return "http://127.0.0.1:\(resolved)/mcp"
    }

    // MARK: - Quoting & Escaping

    /// Characters that never need quoting in a POSIX shell word.
    private static let shellSafeScalars = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./-_".unicodeScalars)

    /// POSIX shell-quotes one argument (POSIX.1-2017 XCU §2.2.3): words made only of safe
    /// characters are returned unchanged; anything else is wrapped in single quotes, with
    /// embedded `'` written as `'\''` (close quote, escaped quote, reopen quote).
    public static func shellQuoted(_ word: String) -> String {
        if !word.isEmpty, word.unicodeScalars.allSatisfy({ shellSafeScalars.contains($0) }) {
            return word
        }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Encodes a JSON string literal (RFC 8259 §7): escapes `"`, `\`, and U+0000–U+001F.
    public static func jsonStringLiteral(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Encodes a TOML basic string (TOML v1.0.0 "Basic strings"): escapes `"`, `\`,
    /// U+0000–U+001F, and U+007F.
    public static func tomlBasicString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
