// ToolSchemas.swift
// AfterTalkMCP
//
// The parts of a tool's JSON schema that many tools share.

#if !os(WASI)
import MCP

/// The schema of a tool's arguments.
func objSchema(properties: [String: Value], required: [String] = []) -> Value {
    var dict: [String: Value] = [
        "type": "object",
        "properties": .object(properties),
    ]
    if !required.isEmpty {
        dict["required"] = .array(required.map { .string($0) })
    }
    return .object(dict)
}

func transportSchema() -> Value {
    .object([
        "type": "object",
        "description": "Optional TransportSpec: {type: 'tcp'|'udp'|'ethertalk'|'ltoudp'|'aurp'|'tashtalk'|'p2p'|'bonjour'|'slp', host?, port?, interface?, ltoudp_group?, aurp_peer?, serial_device?, peer_id?, local_node?}.",
    ])
}

func credentialSchema() -> Value {
    .object([
        "type": "object",
        "description": "Optional CredentialRef: {mode: 'guest'|'saved'|'env'|'keychain'|'password', username?, password_env?, password?, volume_password_env?, allow_cleartext_password?}. allow_cleartext_password (default false) lets an AFP or Timbuktu login send the password in a form others can read if the server accepts nothing else. Prefer password_env over an inline password; mode 'env' without password_env uses AFTERTALK_PASSWORD. Environment variable names must begin with AFTERTALK_. Read-only clients cannot use stored passwords (password_env, 'env', 'saved', 'keychain'): they pass password or mode 'guest'.",
    ])
}

func fileTargetSchema() -> Value {
    .object([
        "type": "object",
        "description": "Unified FileTarget: {kind:'afp', session_id, volume?, path} | {kind:'local', path} | {kind:'disk_image', source, path} | {kind:'archive', source, path?}.",
    ])
}
#endif
