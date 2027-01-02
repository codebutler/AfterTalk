// MCPToolCorrectnessTests.swift
// AfterTalkMCPTests
//
// Tools that must do what their answer says: sign in as the right user, mount for real, print in the
// printer's language, and leave nothing open after an error.

#if !os(WASI)

import AFPProtocol
import AFPServer
import AFPSession
import AppleNetworkAssistant
import AppleTalkP2P
import ClassicMacArchives
import Foundation
import Logging
import MCP
import PAPProtocol
import Shared
import TestSupport
import Testing
import ClassicMacFormats
import Utilities
import AfterTalkClient
import AfterTalkDaemon
@testable import AfterTalkMCP

@Suite("MCP tools: signing in")
struct MCPSignInTests {
    @Test("A stored password without a user name is an error, not a guest login", arguments: ["saved", "keychain", "env"])
    func missingUserName(mode: String) throws {
        let credentials = CredentialRef(mode: mode)
        #expect(throws: AfterTalkMCPError.self) { try credentials.requireUsername(savedUsername: nil) }
        try credentials.requireUsername(savedUsername: "anna")
        let login = credentials.resolve(serverKey: nil, savedUsername: "anna")
        #expect(login.username == "anna")
        #expect(!login.isGuest)
    }

    @Test("A password without a user name is an error too, and a guest needs neither")
    func passwordOnly() throws {
        #expect(throws: AfterTalkMCPError.self) { try CredentialRef(password: "x").requireUsername(savedUsername: " ") }
        try CredentialRef(mode: "guest").requireUsername(savedUsername: nil)
        try CredentialRef(volumePassword: "x").requireUsername(savedUsername: nil)
        #expect(CredentialRef(mode: "guest").resolve(savedUsername: "anna").isGuest)
        #expect(CredentialRef(username: "ben").resolve(savedUsername: "anna").username == "ben")
    }

    @Test("A volume with a password can be used again after another one")
    func backToProtectedVolume() async throws {
        let first = try makeTempDir("mcp-first"), second = try makeTempDir("mcp-second")
        defer { for folder in [first, second] { try? FileManager.default.removeItem(at: folder) } }
        try Data("hello".utf8).write(to: first.appendingPathComponent("Notes"))
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Volumes", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false,
                volumeAccess: [1: AFPVolumeAccess(password: Array("sesame".utf8)), 2: AFPVolumeAccess()]
            ),
            volumes: [
                LocalFilesystemVolume(name: "First", volumeID: 1, rootPath: first),
                LocalFilesystemVolume(name: "Second", volumeID: 2, rootPath: second),
            ]
        )
        let running = Task { try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let connected = try await backend.connectAFP(
            savedServer: nil,
            transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: port),
            credentials: CredentialRef(mode: "guest", volumePassword: "sesame"), volume: "First", readOnly: true,
            openInGUI: false, uam: nil
        )
        let session = try #require(connected.objectValue?["session_id"]?.stringValue)
        for volume in ["Second", "First", "Second", "First"] {
            let names = try await backend.withAFPVolume(session, volume: volume) { session, _ in
                try await session.listDirectory().items.map(\.name)
            }
            #expect(names.contains("Notes") == (volume == "First"))
        }
        await backend.shutdown()
        await server.stop()
        running.cancel()
    }
}

@Suite("MCP tools: printing, mounts and remote control", .timeLimit(.minutes(2)))
struct MCPToolCorrectnessTests {
    @Test("Text is sent in the language of the printer that was found")
    func printerLanguage() async throws {
        let laser = try await StandaloneMCPBackend.preparePrintJob(.text("hello"), for: .laserWriter, color: false)
        #expect(laser.starts(with: Data("%!".utf8)))
        let dotMatrix = try await StandaloneMCPBackend.preparePrintJob(.text("hello"), for: .imageWriterII, color: false)
        #expect(!dotMatrix.starts(with: Data("%!".utf8)))
        await #expect(throws: AfterTalkMCPError.self) {
            _ = try await StandaloneMCPBackend.preparePrintJob(.postScript("%!"), for: .imageWriterII, color: false)
        }
    }

    @Test("Mounting and showing pictures stays within the allowed folders")
    func allowedFolders() async throws {
        let allowed = try makeTempDir("mcp-allowed"), other = try makeTempDir("mcp-other")
        defer { for folder in [allowed, other] { try? FileManager.default.removeItem(at: folder) } }
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, allowedLocalRoots: [allowed.path]))
        let target = other.appendingPathComponent("Volume").path
        await #expect(throws: AfterTalkMCPError.self) {
            _ = try await backend.mountVolume(
                mountPoint: target, savedServer: nil, transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: 1),
                credentials: nil, volume: nil, readOnly: true
            )
        }
        #expect(!FileManager.default.fileExists(atPath: target))
        let picture = other.appendingPathComponent("private.png")
        try Data("secret".utf8).write(to: picture)
        await #expect {
            _ = try await backend.anaShareScreen(ANAShareScreenRequest([
                "source": .string("image"), "image_path": .string(picture.path), "target": .string("127.0.0.1:1"),
            ]))
        } throws: { "\($0)".contains("outside the folders") }
    }

    #if os(Linux)
    @Test("A mount that fails is reported and leaves nothing behind")
    func failedMount() async throws {
        let folder = try makeTempDir("mcp-mount")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Mounts", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, volumeAccess: [1: AFPVolumeAccess()]
            ),
            volumes: [LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: folder)]
        )
        let running = Task { try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        // No volume can be mounted on a file system that refuses new folders, whatever the computer has.
        let mountPoint = folder.appendingPathComponent("file").path
        try Data().write(to: URL(fileURLWithPath: mountPoint))
        await #expect(throws: (any Error).self) {
            _ = try await backend.mountVolume(
                mountPoint: mountPoint, savedServer: nil,
                transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: port),
                credentials: nil, volume: "V", readOnly: true
            )
        }
        #expect(await backend.listMounts().objectValue?["mounts"]?.arrayValue == [])
        #expect(await backend.sessionsSnapshot().objectValue?["count"]?.intValue == 0)
        await backend.shutdown()
        await server.stop()
        running.cancel()
    }
    #endif

    @Test("A failed input leaves no Mac under control")
    func failedInput() async throws {
        let agent = ANAMockClientAgent(configuration: .init(
            computerName: "Lab Mac", username: "admin", password: "xyzzy", authProfile: .classicANA4
        ))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        await #expect(throws: (any Error).self) {
            _ = try await backend.anaInput(ANAInputRequest([
                "target": .string("127.0.0.1:\(port)"), "action": .string("somersault"),
                "transport": .object(["type": .string("udp")]), "credentials": .object(["password": .string("xyzzy")]),
                "timeout_seconds": .double(5),
            ]))
        }
        #expect(await backend.anaSessions.isEmpty)
        await backend.shutdown()
        await agent.stop()
    }

    @Test("An event with a keyword that is no four-character code is refused")
    func eventKeywords() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        await #expect {
            _ = try await backend.ppcSendEvent(
                target: "eppc://127.0.0.1:1/Finder", portName: "Finder", eventClass: "aevt", eventID: "odoc",
                parameters: ["kfil ": .string("x")], waitReply: false, transport: nil, credentials: nil
            )
        } throws: { "\($0)".contains("kfil ") }
    }

    @Test("A piece of UTF-8 text is decoded without its cut characters", arguments: [
        (Array("aé".utf8), "aé"), (Array("aé".utf8.dropLast()), "a"), (Array("é!".utf8.dropFirst()), "!"),
        (Array("x😀".utf8.dropLast()), "x"), (Array("😀y".utf8.dropFirst()), "y"), ([], ""),
    ])
    func cutText(bytes: [UInt8], text: String) {
        #expect(MCPArgument.utf8Text(inWindow: Data(bytes))?.text == text)
    }

    @Test("Text read piece by piece is complete", arguments: [1, 4, 5, 7])
    func pagedText(length: Int) async throws {
        let text = "aéz x😀y ünï√"
        let folder = try makeTempDir("paged-text")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("text.txt")
        // The last character is MacRoman. It looks like the start of a UTF-8 one.
        let bytes = Data(text.dropLast().utf8) + [0xC3]
        try bytes.write(to: file)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, allowedLocalRoots: [folder.path]))
        var read = "", offset = 0
        while offset < bytes.count {
            let piece = try await backend.readFile(
                target: .local(path: file.path), fork: "data", encoding: "utf8", offset: offset, length: length
            )
            read += piece.objectValue?["text"]?.stringValue ?? ""
            let count = try #require(piece.objectValue?["bytes_read"]?.intValue)
            try #require(count > 0)
            offset += count
        }
        #expect(read == text)
    }

    @Test("MacRoman bytes are not taken for cut UTF-8", arguments: [[0x8E], [0x61, 0x8E, 0x62], [0x61, 0xFF], [0x61, 0xC9, 0x20]])
    func notUTF8(bytes: [UInt8]) {
        #expect(MCPArgument.utf8Text(inWindow: Data(bytes))?.text.contains { !$0.isASCII } != true)
    }

    @Test("Settings apply before the node starts")
    func settingsBeforeStart() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        // Nothing listens on this port of this computer. The default relays are on the internet.
        _ = try await backend.p2pConfigure(params: ["relays": .array([.string("ws://127.0.0.1:9")]), "relay_only": .bool(true)])
        let status = try await backend.p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
        #expect("\(status)".contains("ws://127.0.0.1:9"))
        await backend.shutdown()
    }
}

@Suite("MCP: the end of the input")
struct ReplyDrainingTests {
    /// Input and output that the test controls.
    private actor ScriptedTransport: Transport {
        nonisolated let logger = Logger(label: "test")
        private(set) var sent: [Data] = []
        private let input: AsyncThrowingStream<Data, any Error>

        init(_ messages: [String]) {
            input = AsyncThrowingStream { continuation in
                for message in messages { continuation.yield(Data(message.utf8)) }
                continuation.finish()
            }
        }

        func connect() async throws {}
        func disconnect() async {}
        func send(_ data: Data, options _: TransportSendOptions) async throws { sent.append(data) }
        func receive() async -> AsyncThrowingStream<Data, any Error> { input }
    }

    @Test("A slow tool call is answered although the input has ended", .timeLimit(.minutes(1)))
    func slowTool() async throws {
        let script = ScriptedTransport([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{}}}"#,
        ])
        let server = Server(name: "t", version: "1", capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            try await Task.sleep(for: .milliseconds(300))
            return CallTool.Result(content: [.text("done", annotations: nil, meta: nil)])
        }
        try await server.start(transport: ReplyDrainingTransport(script))
        try await server.waitUntilFinished()
        let replies = await script.sent.map { String(decoding: $0, as: UTF8.self) }
        #expect(replies.count == 2)
        #expect(replies.last?.contains("done") == true)
        await server.stop()
    }

    @Test("A cancelled request holds nothing back")
    func cancelledRequest() {
        let replies = OutstandingReplies()
        replies.sent(Data("{\"id\":5,\"method\":\"tools/call\"}\n".utf8))
        replies.sent(Data("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":5}}\n".utf8))
        #expect(replies.endInput())
    }

    @Test("Without a protocol, a host is asked with SNTP and a Mac with TimeLord", arguments: [
        ("pool.ntp.org", "sntp"), ("127.0.0.1", "sntp"), ("localhost", "sntp"), ("fe80::1", "sntp"),
        ("Clock Server", "timelord"), ("Clock:TimeLord@Zone 1.5", "timelord"), ("Clock:TimeLord:Office", "timelord"), (nil, "timelord"),
    ])
    func timeProtocol(target: String?, expected: String) {
        #expect(StandaloneMCPBackend.defaultTimeProtocol(target: target, transport: nil) == expected)
    }

    @Test("An AppleTalk transport means TimeLord, whatever the target looks like")
    func timeProtocolByTransport() {
        let ltoUDP = TransportSpec(type: "ltoudp"), tcp = TransportSpec(type: "tcp", host: "127.0.0.1")
        #expect(StandaloneMCPBackend.defaultTimeProtocol(target: "a.b", transport: ltoUDP) == "timelord")
        #expect(StandaloneMCPBackend.defaultTimeProtocol(target: nil, transport: tcp) == "sntp")
        // The host is in the target then.
        #expect(StandaloneMCPBackend.defaultTimeProtocol(target: "127.0.0.1", transport: TransportSpec(type: "tcp")) == "sntp")
    }

    @Test("A Finder mount has the user, volume and network of the call")
    func finderMountRequest() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let tcp = try await backend.finderMount(
            savedServer: nil, transport: TransportSpec(type: "tcp", host: "10.0.0.7", port: 5480),
            credentials: CredentialRef(username: "ann", password: "secret", volumePassword: "sesame"),
            volume: "My Disk", readOnly: true
        )
        #expect(tcp.request.url.absoluteString == "aft://ann@10.0.0.7:5480/My%20Disk?readonly=1")
        #expect(tcp.login.password == "secret" && tcp.login.volumePassword == "sesame")
        // The extension looks for the password under the name of the volume.
        await #expect(throws: AfterTalkMCPError.self) {
            _ = try await backend.finderMount(
                savedServer: nil, transport: TransportSpec(type: "tcp", host: "10.0.0.7"),
                credentials: CredentialRef(mode: "guest", volumePassword: "sesame"), volume: nil, readOnly: false
            )
        }
        // This was tried over TCP.
        await #expect(throws: AfterTalkMCPError.self) {
            _ = try await backend.finderMount(
                savedServer: nil, transport: TransportSpec(type: "ltoudp", host: "65280.12.250"),
                credentials: CredentialRef(mode: "guest"), volume: "Disk", readOnly: false
            )
        }
    }
}

@Suite("MCP tools: writing files on a server", .timeLimit(.minutes(1)))
struct AFPWriteFileTests {
    /// Runs `body` with a session on a server that shares an application with a resource fork.
    private func withApplication(
        _ body: (StandaloneMCPBackend, String, _ file: URL) async throws -> Void
    ) async throws {
        let folder = try makeTempDir("mcp-write")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("App")
        try Data("old".utf8).write(to: file)
        var info = FinderInfo()
        info.fileType = ClassicMacFormats.FourCharCode("APPL")
        info.creator = ClassicMacFormats.FourCharCode("TeSt")
        try MetadataWriter.writeFinderInfo(info.data, to: file)
        try MetadataWriter.writeResourceFork(Data("resources".utf8), to: file)
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Write", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: folder)]
        )
        let running = Task { try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let connected = try await backend.connectAFP(
            savedServer: nil, transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: port),
            credentials: CredentialRef(mode: "guest"), volume: "Disk", readOnly: false, openInGUI: false, uam: nil
        )
        try await body(backend, try #require(connected.objectValue?["session_id"]?.stringValue), file)
        await backend.shutdown()
        await server.stop()
        running.cancel()
    }

    private func write(
        _ content: String, to path: String, _ backend: StandaloneMCPBackend, _ session: String,
        encoding: String = "utf8", type: String? = nil
    ) async throws -> [String: Value] {
        try #require(try await backend.writeFile(
            sessionID: session, volume: nil, path: path, content: content, encoding: encoding, fileType: type,
            creator: nil, overwrite: true, createParents: false
        ).objectValue)
    }

    @Test("Overwriting a file keeps its resource fork, type and creator", arguments: ["utf8", "base64"])
    func overwriteKeepsForks(encoding: String) async throws {
        try await withApplication { backend, session, file in
            let content = encoding == "utf8" ? "new" : Data("new".utf8).base64EncodedString()
            let result = try await write(content, to: "/App", backend, session, encoding: encoding)
            #expect(try Data(contentsOf: file) == Data("new".utf8))
            #expect(MetadataPreserver.readResourceFork(at: file.path) == Data("resources".utf8))
            let info = MetadataPreserver.getFinderInfo(at: file.path)
            #expect(info?.fileType.stringValue == "APPL" && info?.creator.stringValue == "TeSt")
            #expect(result["file_type"]?.stringValue == "APPL" && result["resource_fork_bytes"]?.intValue == 9)
        }
    }

    @Test("A given type replaces only the type, and a new text file is a SimpleText document")
    func types() async throws {
        try await withApplication { backend, session, file in
            _ = try await write("new", to: "/App", backend, session, type: "TEXT")
            let info = MetadataPreserver.getFinderInfo(at: file.path)
            #expect(info?.fileType.stringValue == "TEXT" && info?.creator.stringValue == "TeSt")
            #expect(MetadataPreserver.readResourceFork(at: file.path) == Data("resources".utf8))

            _ = try await write("hello", to: "/Notes", backend, session)
            let notes = file.deletingLastPathComponent().appendingPathComponent("Notes").path
            let notesInfo = MetadataPreserver.getFinderInfo(at: notes)
            #expect(notesInfo?.fileType.stringValue == "TEXT" && notesInfo?.creator.stringValue == "ttxt")
        }
    }

    @Test("Text that MacRoman does not have is refused, and a file can be made empty")
    func macRomanText() async throws {
        try await withApplication { backend, session, file in
            _ = try await write("caf\u{E9}\n", to: "/App", backend, session, encoding: "macroman")
            #expect(try Data(contentsOf: file) == Data([0x63, 0x61, 0x66, 0x8E, 0x0D]))
            let error = await #expect(throws: AfterTalkMCPError.self) {
                _ = try await write("price \u{65E5}", to: "/App", backend, session, encoding: "macroman")
            }
            #expect(error?.localizedDescription.contains("'\u{65E5}'") == true)
            #expect(try Data(contentsOf: file).count == 5)
            _ = try await write("", to: "/App", backend, session, encoding: "macroman")
            #expect(try Data(contentsOf: file).isEmpty)
        }
    }

    @Test("An item that is renamed stays in its folder")
    func renameInFolder() async throws {
        try await withApplication { backend, session, file in
            let folder = file.deletingLastPathComponent().appendingPathComponent("Games")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("maze".utf8).write(to: folder.appendingPathComponent("Maze"))
            _ = try await backend.manageEntry(
                sessionID: session, action: "rename", path: "/Games/Maze", destination: "Labyrinth", volume: nil, recursive: false
            )
            #expect(try Data(contentsOf: folder.appendingPathComponent("Labyrinth")) == Data("maze".utf8))
        }
    }

    @Test("A rename stays in a folder with a slash in its name, also below one that is called like the volume")
    func renameBelowNamesake() async throws {
        try await withApplication { backend, session, file in
            // The host's name for "Reports/2026" has a colon, as on a Mac.
            let folder = file.deletingLastPathComponent().appendingPathComponent("Disk/Reports:2026")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("sums".utf8).write(to: folder.appendingPathComponent("Old"))
            _ = try await backend.manageEntry(
                sessionID: session, action: "rename", path: "/Disk/Disk/Reports:2026/Old", destination: "New",
                volume: nil, recursive: false
            )
            #expect(try Data(contentsOf: folder.appendingPathComponent("New")) == Data("sums".utf8))
        }
    }

    @Test("The volume's own name stands for its top folder", arguments: ["/", "Disk:", "/Disk"])
    func volumeAsPath(path: String) async throws {
        try await withApplication { backend, session, _ in
            let stat = try await backend.statFile(
                target: .afp(sessionID: session, volume: nil, path: path), includeRecursiveSize: false
            )
            #expect(stat.objectValue?["volume_bytes_total"] != nil)
        }
    }

    @Test("A session that nobody uses is closed, and one that is used stays open")
    func idleSession() async throws {
        try await withApplication { backend, session, _ in
            let limit = backend.configuration.sessionIdleTimeoutSeconds
            await backend.closeIdleSessions(now: Date(timeIntervalSinceNow: limit / 2))
            #expect(await backend.sessions[session] != nil)
            await backend.closeIdleSessions(now: Date(timeIntervalSinceNow: limit + 1))
            #expect(await backend.sessions[session] == nil)
        }
    }

    @Test("The checks of an open session go to its own server")
    func probeSession() async throws {
        try await withApplication { backend, session, _ in
            let result = try await backend.probeTarget(
                target: session, transport: nil, checks: ["session", "afp"], pingCount: 1, payloadSize: 8
            )
            let answer = "\(result)"
            #expect(answer.contains("Write"), "\(answer)")
        }
    }
}

@Suite("MCP tools: files of this computer")
struct MCPLocalFileTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The header of a file or folder in a classic StuffIt archive (`StuffItArchive`), for stored data.
    private func header(_ kind: UInt8, _ name: String, _ data: Data = Data()) -> Data {
        var header = Data(count: 112)
        header[0] = kind
        header[1] = kind
        header[2] = UInt8(name.utf8.count)
        header.replaceSubrange(3..<(3 + name.utf8.count), with: Data(name.utf8))
        header.replaceSubrange(66..<74, with: Data("TEXTttxt".utf8))
        for offset in [88, 96] { header.replaceSubrange(offset..<(offset + 4), with: bytes(UInt32(data.count))) }
        header.replaceSubrange(102..<104, with: bytes(UInt32(ClassicMacCRC.ibm(data))).suffix(2))
        header.replaceSubrange(110..<112, with: bytes(UInt32(ClassicMacCRC.ibm(header.prefix(110)))).suffix(2))
        return header + data
    }

    private func bytes(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    @Test("A path in an archive names one file, and a name that fits several is an error")
    func archivePaths() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let body = header(32, "One") + header(0, "ReadMe", Data("in One".utf8)) + header(0, "Notes", Data("1".utf8)) + header(33, "")
            + header(32, "Two") + header(0, "Notes", Data("2".utf8)) + header(0, "Single", Data("single".utf8)) + header(33, "")
            + header(0, "ReadMe", Data("at the top".utf8))
        let archive = Data("SIT!".utf8) + [0, 3] + bytes(UInt32(22 + body.count)) + Data("rLau".utf8) + [2] + Data(count: 7) + body
        let file = folder.appendingPathComponent("test.sit")
        try archive.write(to: file)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())
        func text(_ path: String) async throws -> String {
            let found = try await backend.extractClassicMacFile(target: .archive(source: .local(path: file.path), path: path))
            return String(decoding: found.dataFork, as: UTF8.self)
        }
        #expect(try await text("ReadMe") == "at the top")
        #expect(try await text("/ReadMe") == "at the top")
        #expect(try await text("One/ReadMe") == "in One")
        #expect(try await text("Single") == "single")
        await #expect(throws: AfterTalkMCPError.self) { _ = try await text("Notes") }
    }

    @Test("afp_stat adds up the files below a folder")
    func recursiveSize() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let inner = folder.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data(count: 70_000).write(to: folder.appendingPathComponent("a"))
        try Data(count: 30_000).write(to: inner.appendingPathComponent("b"))
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())
        let stat = try await backend.statFile(target: .local(path: folder.path), includeRecursiveSize: true).objectValue
        #expect(stat?["recursive_total_bytes"] == .int(100_000))
        #expect(stat?["data_fork_bytes"] == .int(0))
        #expect(stat?["recursive_total_is_partial"] == nil)

        var configuration = MCPConfiguration()
        configuration.privateLocalPaths = [inner.resolvingExistingSymlinks.path]
        let limited = try await StandaloneMCPBackend(configuration: configuration)
            .statFile(target: .local(path: folder.path), includeRecursiveSize: true).objectValue
        #expect(limited?["recursive_total_bytes"] == .int(70_000))
        #expect(limited?["recursive_total_is_partial"] == .bool(true))
    }
}

#endif
