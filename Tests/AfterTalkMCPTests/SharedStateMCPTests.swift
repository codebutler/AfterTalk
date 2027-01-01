import AfterTalkDaemon
import Foundation
import MCP
import Shared
import Testing
import TestSupport
import Utilities
@testable import AfterTalkMCP
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("MCP: default network, replaced files and parallel clients", .serialized)
struct SharedStateMCPTests {
    private func network(_ json: String, default type: String?) throws -> String {
        let spec = try JSONDecoder().decode(DaemonTransportSpec.self, from: Data(json.utf8))
        return try spec.resolveNetworkTransport(defaultInterface: nil, defaultTransportType: type).transport.typeName
    }

    @Test("An AppleTalk address is looked for on the default network")
    func defaultNetwork() throws {
        #expect(try network(#"{"host":"65280.12.128"}"#, default: "ltoudp") == "ltoudp")
        #expect(try network(#"{"host":"65280.12.128"}"#, default: "tcp") == "ethertalk")
        #expect(try network(#"{"host":"65280.12.128"}"#, default: nil) == "ethertalk")
        #expect(try network(#"{"host":"mac.example"}"#, default: "ltoudp") == "tcp")
        #expect(try network(#"{"host":"65280.12.128","interface":"en0"}"#, default: nil) == "ethertalk")
    }

    @Test("An error without a localized text is reported with its description")
    func errorText() {
        struct Silent: Error, CustomStringConvertible { let description = "no answer after 4 attempts" }
        #expect((MCPToolRegistrar.withText(Silent()) as? any LocalizedError)?.errorDescription == "no answer after 4 attempts")
        #expect(MCPToolRegistrar.withText(AfterTalkMCPError.operationFailed("x")) is AfterTalkMCPError)
        #expect(MCPToolRegistrar.withText(CancellationError()) is CancellationError)
    }

    @Test("talk_probe looks for names and addresses on the default AppleTalk network", arguments: ["Mac7", "65280.226", "65280.226.254"])
    func probe(target: String) async throws {
        var configuration = MCPConfiguration()
        configuration.defaultTransportType = "ltoudp"
        let backend = StandaloneMCPBackend(configuration: configuration)
        // No check that sends anything.
        let reply = try await backend.probeTarget(
            target: target, transport: nil, checks: ["session"], pingCount: 1, payloadSize: 32, deep: false,
            username: nil, password: nil
        )
        let text = MCPValueCodec.encodePrettyJSON(reply)
        #expect(!text.contains("TCP/IP"), "\(text)")
        #expect(text.contains("ltoudp"), "\(text)")
        await backend.shutdown()
    }

    @Test("A replaced file doesn't keep the old one's resource fork and type", arguments: [true, false])
    func replacedFile(preserveMetadata: Bool) async throws {
        let folder = try makeTempDir("mcp-replace")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("plain"), target = folder.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target)
        #if os(Linux)
        var info = FinderInfo()
        info.fileType = FourCharCode("APPL")
        try MetadataPreserver.writeResourceFork(Data("OLD RESOURCE".utf8), at: target.path, finderInfo: info)
        #endif
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())
        _ = try await backend.transferFile(
            source: .local(path: source.path), destination: .local(path: target.path), preserveMetadata: preserveMetadata,
            overwrite: true, createParents: true, clearHasBeenInited: true
        )
        #expect(try Data(contentsOf: target) == Data("new".utf8))
        #expect(MetadataPreserver.readResourceFork(at: target.path) == nil)
        #expect(MetadataPreserver.getFinderInfo(at: target.path)?.fileType != FourCharCode("APPL"))
        await backend.shutdown()
    }

    @Test("Approving a session answers all its waiting requests, and none from another with the same name")
    func parallelApproval() async throws {
        let store = MCPApprovalStore(storageURL: nil)
        let session = UUID()
        func request(_ name: String, session: UUID) -> Task<Bool, Never> {
            Task { await store.admitClient(name: name, version: "1", transportDescription: "t", sessionKey: session) != nil }
        }
        let first = request("X", session: session), second = request("X", session: session)
        while await store.snapshot().pendingApprovals.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await store.approve(requestID: try #require(await store.snapshot().pendingApprovals.first).id)
        let firstAnswer = await first.value
        let secondAnswer = await second.value
        #expect(firstAnswer && secondAnswer)
        #expect(await store.snapshot().pendingApprovals.isEmpty)

        let other = request("X", session: UUID())
        while await store.snapshot().pendingApprovals.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await store.deny(requestID: try #require(await store.snapshot().pendingApprovals.first).id)
        #expect(await !other.value)
    }

    @Test("After a message that could not be sent whole, nothing more is sent")
    func stalledClient() async throws {
        var sockets: [Int32] = [0, 0]
        #if canImport(Darwin)
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        #else
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &sockets) == 0)
        #endif
        defer { close(sockets[1]) }
        let transport = UnixSocketTransport(fd: sockets[0])
        try await transport.connect()
        // Nobody reads, so this gives up after 5 seconds.
        await #expect(throws: (any Error).self) { try await transport.send(Data(repeating: 0x41, count: 4_000_000), options: .init()) }
        await #expect(throws: (any Error).self) { try await transport.send(Data("{}".utf8), options: .init()) }
        await transport.disconnect()
    }
}
