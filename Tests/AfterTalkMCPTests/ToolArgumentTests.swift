// ToolArgumentTests.swift
// AfterTalkMCPTests
//
// Arguments and files that MCP tools must pass on unchanged, or refuse.

#if !os(WASI)

import Shared
import AppleTalkCore
import AFPProtocol
import AfterTalkClient
import AfterTalkDaemon
import AppleTalkP2P
import Foundation
import MCP
import PPCToolbox
import TestSupport
import Testing
import ClassicMacFormats
import Utilities
@testable import AfterTalkMCP

@Suite("MCP tool arguments")
struct ToolArgumentTests {
    private func backend(_ folder: URL? = nil) -> StandaloneMCPBackend {
        StandaloneMCPBackend(configuration: MCPConfiguration(
            mode: .standalone, allowedLocalRoots: folder.map { [$0.path] } ?? []
        ))
    }

    @Test("An unknown peer setting changes nothing", arguments: [["privacy_policy": "invite_only"], ["visibility": "hidden"]])
    func unknownPeerSetting(setting: [String: String]) async throws {
        let backend = backend()
        let before = try await backend.p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
        var params = setting.mapValues { Value.string($0) }
        params["display_name"] = "Changed"
        await #expect(throws: PeerSettingError.self) { try await backend.p2pConfigure(params: params) }
        let after = try await backend.p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
        #expect(!"\(after)".contains("Changed") && !"\(before)".contains("Changed"))
        for policy in RequestPrivacyPolicy.allCases {
            let status = try await backend.p2pConfigure(params: ["privacy_policy": .string(policy.rawValue)])
            #expect(status.objectValue?["privacy_policy"]?.stringValue == policy.rawValue)
        }
        await backend.shutdown()
    }

    @Test("The list of calls shows what a call acted on, and no content or passwords")
    func callSummary() {
        let target: Value = .object([
            "kind": .string("afp"), "volume": .string("Disk"), "path": .string("/Notes"), "password": .string("sesame"),
        ])
        let summary = MCPToolRegistrar.summarizeArgs([
            "content": .string("private words"), "new_password": .string("sesame"), "credentials": .object(["password": .string("sesame")]),
            "text": .string("private words"), "action": .string("rename"), "path": .string("/a\n\u{1B}b"), "target": target,
        ])
        #expect(summary.hasPrefix("action=rename, path=/a "))
        #expect(summary.contains("target=afp:Disk:/Notes"))
        #expect(!summary.contains("private") && !summary.contains("sesame") && !summary.contains("\u{1B}"))
        #expect(MCPToolRegistrar.summarizeArgs(["path": .string(String(repeating: "x", count: 5000))]).count < 100)
    }

    @Test("Numbers reach an Apple event unchanged", arguments: [0, -1, 2_147_483_647, 2_147_483_648, -2_147_483_649, 3_000_000_000])
    func numbers(number: Int) throws {
        let desc = try StandaloneMCPBackend.valueToAEDesc(.int(number))
        switch desc {
        case .int32(let value): #expect(Int(value) == number)
        case .int64(let value): #expect(Int(value) == number && Int32(exactly: number) == nil)
        default: Issue.record("\(desc)")
        }
        #expect(try StandaloneMCPBackend.valueToAEDesc(.double(0.5)) == .float64(0.5))
    }

    @Test("A code for an Apple event that has the wrong length is an error, not another value")
    func appleEventCodes() throws {
        #expect(try StandaloneMCPBackend.valueToAEDesc(["type": "type", "value": "snd "]) == .type("snd "))
        // Four characters, which are four bytes only in MacRoman.
        #expect(try StandaloneMCPBackend.valueToAEDesc(["type": "enum", "value": "caf\u{E9}"]) == .enumerated("caf\u{E9}"))
        #expect(try StandaloneMCPBackend.valueToAEDesc(["type": "data", "value": "AQI="]) == .raw(type: "data", data: Data([1, 2])))
        for wrong: Value in [
            ["type": "type", "value": "snd"], ["type": "type", "value": 5], ["type": "data", "value": "no base64"],
            ["name": "Pat", "lastname": "Lee"],
        ] {
            #expect(throws: AfterTalkMCPError.self, "\(wrong)") { try StandaloneMCPBackend.valueToAEDesc(wrong) }
        }
    }

    @Test("The clipboard gets a picture without the header of its file", arguments: [0, 512])
    func pictureFile(header: Int) throws {
        // Version 1, 8 by 8 pixels, and the end of the picture.
        let picture = Data([0, 12, 0, 0, 0, 0, 0, 8, 0, 8, 0x11, 0x01, 0xFF, 0xFF])
        let file = Data(count: header) + picture
        let content = try StandaloneMCPBackend.buildMCPClipboardContent(
            text: nil, imagePath: nil, imageBase64: file.base64EncodedString()
        )
        #expect(content.rawFlavors.first?.data == picture)
    }

    @Test("IPv4 addresses are told from AppleTalk addresses and names", arguments: [
        ("10.0.0.5", true), ("10.0.0.5:407", true), ("65280.12.130", false), ("Quadra", false), ("10.0.0.5:x", false),
    ])
    func ipv4(target: String, expected: Bool) {
        #expect(StandaloneMCPBackend.isIPv4Target(target) == expected)
    }

    @Test("The minutes until a shutdown are gone once it is called off")
    func shutdownMinutes() {
        func minutes(_ kinds: AFPServerEventKind...) -> Int? {
            StandaloneMCPBackend.minutesUntilShutdown(kinds.map { AFPServerNotice(kind: $0) })
        }
        let warning = AFPServerEventKind.shutdownWarning(minutes: 5, isUserDisconnect: false, message: nil)
        let off = AFPServerEventKind.shutdownCancelled(isUserDisconnect: false, message: nil)
        #expect(minutes() == nil)
        #expect(minutes(warning, .serverMessage("Hi")) == 5)
        #expect(minutes(warning, off) == nil)
        #expect(minutes(off, warning) == 5)
    }

    @Test("A whole file is read, and one that is too large is an error")
    func wholeFile() async throws {
        let folder = try makeTempDir("whole-file")
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = backend(folder)
        let file = folder.appendingPathComponent("long.txt")
        let size = 700 * 1024
        try Data(repeating: 0x61, count: size).write(to: file)
        #expect(try await backend.readWholeFile(.local(path: file.path)).text?.count == size)
        let part = try await backend.readFile(
            target: .local(path: file.path), fork: "data", encoding: "auto", offset: 10, length: 5
        )
        #expect(part.objectValue?["total_bytes"]?.intValue == size && part.objectValue?["bytes_read"]?.intValue == 5)
        try Data(count: StandaloneMCPBackend.maxResourceBytes + 1).write(to: file)
        await #expect(throws: AfterTalkMCPError.self) { try await backend.readWholeFile(.local(path: file.path)) }
    }

    @Test("Only an argument that may be empty is accepted empty")
    func emptyArgument() throws {
        #expect(try reqString(["content": ""], "content", allowingEmpty: true) == "")
        #expect(throws: AfterTalkMCPError.self) { try reqString(["path": ""], "path") }
        #expect(throws: AfterTalkMCPError.self) { try reqString([:], "content", allowingEmpty: true) }
    }
}


@Suite("MCP tools: wrong arguments")
struct MCPWrongArgumentTests {
    /// What a client gets back from a tool.
    private func answer(_ tool: String, _ json: String, readOnly: Bool) async throws -> String {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, readOnly: readOnly))
        let (server, events) = await MCPServerFactory.makeServer(backend: backend)
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        let client = Client(name: "Agent", version: "1")
        _ = try await client.connect(transport: clientSide)
        let arguments = try JSONDecoder().decode([String: Value].self, from: Data(json.utf8))
        let result = try await client.callTool(name: tool, arguments: arguments)
        await client.disconnect()
        events.cancel()
        await backend.shutdown()
        #expect(result.isError == true)
        return "\(result.content)"
    }

    @Test("Numbers and names that are not possible are errors, not replaced by a default", arguments: [
        ("ana_discover", #"{"port": 70000, "timeout_seconds": 0.1}"#, "port"),
        ("ana_discover", #"{"port": 0, "timeout_seconds": 0.1}"#, "port"),
        ("time_query", #"{"target": "127.0.0.1", "port": -1, "timeout_seconds": 0.1}"#, "port"),
        ("time_query", #"{"target": "127.0.0.1", "ntp_version": 300, "timeout_seconds": 0.1}"#, "ntp_version"),
        ("talk_sniff", #"{"protocols": ["nope"], "duration_seconds": 0.1}"#, "nope"),
        ("talk_packets", #"{"action": "list", "protocols": ["nope"]}"#, "nope"),
        ("mac_metadata", #"{"action": "set_type_creator", "path": "/none", "file_type": "TEXTX", "creator": "ttxt"}"#, "file_type"),
        ("mac_metadata", #"{"action": "set_type_creator", "path": "/none", "file_type": "TEXT", "creator": "ab"}"#, "creator"),
        ("mac_metadata", #"{"action": "set_type_creator", "path": "/none", "file_type": "TE日T", "creator": "ttxt"}"#, "file_type"),
    ])
    func refused(tool: String, json: String, named: String) async throws {
        let text = try await answer(tool, json, readOnly: false)
        #expect(text.contains("'\(named)'") || text.contains(named), "\(text)")
        #expect(text.contains("must be") || text.contains("nknown"), "\(text)")
    }

    @Test("A destination of null means that there is none, so read-only mode allows it")
    func nullDestination() async throws {
        let json = #"{"source": {"kind": "local", "path": "/none.hqx"}, "destination": null}"#
        let refusal = #"{"source": {"kind": "local", "path": "/none.hqx"}, "destination": {"kind": "local", "path": "/out"}}"#
        #expect(try await !answer("mac_unpack_archive", json, readOnly: true).lowercased().contains("read-only"))
        #expect(try await answer("mac_unpack_archive", refusal, readOnly: true).lowercased().contains("read-only"))
    }

    @Test("The wait for a remote picture has a limit")
    func settleTime() {
        #expect(MCPArgument.settleMilliseconds(nil, default: 400) == 400)
        #expect(MCPArgument.settleMilliseconds(.max, default: 400) == 5000)
        #expect(MCPArgument.settleMilliseconds(-1, default: 400) == 50)
    }

    @Test("A saved AURP server is looked for through its router")
    func savedTunnel() throws {
        let spec = StandaloneMCPBackend.transportSpec(of: SavedServer(
            name: "Quadra", transportType: "aurp", host: "5.10.250", port: 0,
            interface: "aurp://192.0.2.1:3870?localPort=4387", isGuest: true, username: "", password: "", lastVolume: "", volumePassword: "",
            lastConnected: Date()))
        let (network, address) = try spec.resolveNetworkTransport()
        #expect(network == .appleTalk(AURPLink(peerHost: "192.0.2.1", peerPort: 3870, localPort: 4387)))
        #expect(address == AppleTalkAddress(network: 5, node: 10, socket: 250))
    }
}
#endif
