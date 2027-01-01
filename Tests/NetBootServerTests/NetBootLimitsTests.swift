// NetBootLimitsTests.swift
// NetBootServerTests
//
// Regression tests for resource limits, lease expiry and folder protection of the NetBoot server.

import Foundation
import NIOCore
import NIOPosix
import AFPServer
import Testing
@testable import NetBootServer
import Utilities

@Suite("NetBoot Limits")
struct NetBootLimitsTests {
    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-netboot-limits-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mac(_ last: UInt8) throws -> NetBootMACAddress {
        try #require(NetBootMACAddress(string: "00:0a:95:00:00:" + (last < 16 ? "0" : "") + String(last, radix: 16)))
    }

    // MARK: - Shadow images

    @Test("The number of client folders is limited and only unused images are replaced")
    func shadowLimit() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = NetBootImageManager(imagesDirectory: folder, defaultShadowSizeBytes: 4_096, maxClients: 2)
        let first = try await manager.provisionShadowImage(forClientMAC: mac(1), image: nil)
        let second = try await manager.provisionShadowImage(forClientMAC: mac(2), image: nil)

        // Both are too new to delete.
        await #expect(throws: NetBootImageError.self) {
            try await manager.provisionShadowImage(forClientMAC: mac(3), image: nil)
        }
        #expect(try await !manager.provisionShadowImage(forClientMAC: mac(1), image: nil).freshlyCreated)

        // An hour later, client 1 has written to its image and client 2 has not.
        try Data([1, 2, 3]).write(to: first.fileURL)
        for allocation in [first, second] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-3_600)],
                ofItemAtPath: allocation.fileURL.deletingLastPathComponent().path
            )
        }
        _ = try await manager.provisionShadowImage(forClientMAC: mac(3), image: nil)
        #expect(FileManager.default.fileExists(atPath: first.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: second.fileURL.path))
    }

    @Test("Every client gets its own random login, kept in an owner-only file")
    func clientLogins() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = NetBootImageManager(imagesDirectory: folder, defaultShadowSizeBytes: 4_096)
        let first = try await manager.provisionShadowImage(forClientMAC: mac(1), image: nil)
        let second = try await manager.provisionShadowImage(forClientMAC: mac(2), image: nil)
        #expect(first.afpUsername == "netboot-000a95000001")
        #expect(second.afpUsername == "netboot-000a95000002")
        #expect(first.afpPassword.count == 8)
        #expect(first.afpPassword != second.afpPassword)
        #expect(!"\(first)".contains(first.afpPassword))
        #expect(try await manager.provisionShadowImage(forClientMAC: mac(1), image: nil).afpPassword == first.afpPassword)
        let loginPath = first.clientDirectoryURL.appendingPathComponent(NetBootImageManager.clientLoginFileName).path
        let permissions = try FileManager.default.attributesOfItem(atPath: loginPath)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test("A client volume is hidden from every account but its own")
    func clientVolumeAccess() throws {
        let accounts = NetBootClientAccounts()
        let folder = FileManager.default.temporaryDirectory
        let a = accounts.register(mac: try mac(1), user: AFPServerUser(username: "netboot-a", password: "aaaaaaaa"), directory: folder)
        let b = accounts.register(mac: try mac(2), user: AFPServerUser(username: "netboot-b", password: "bbbbbbbb"), directory: folder)
        #expect(a.isNew && b.isNew)
        #expect(a.volumeID >= 2 && a.volumeID != b.volumeID)
        #expect(accounts.access(volumeID: a.volumeID, username: "NETBOOT-A", isGuest: false) == .readWrite)
        #expect(accounts.access(volumeID: a.volumeID, username: "netboot-b", isGuest: false) == .hidden)
        #expect(accounts.access(volumeID: a.volumeID, username: nil, isGuest: true) == .hidden)
        #expect(accounts.access(volumeID: 1, username: "netboot-b", isGuest: false) == nil)
        let again = accounts.register(mac: try mac(1), user: AFPServerUser(username: "netboot-a", password: "cccccccc"), directory: folder)
        #expect(!again.isNew && again.volumeID == a.volumeID)
    }

    @Test("Client volume names fit in 27 bytes")
    func clientVolumeNames() throws {
        #expect(NetBootServerCoordinator.clientVolumeName(prefix: "NetBootClients", mac: try mac(1)) == "NetBootClients-000a95000001")
        #expect(NetBootServerCoordinator.clientVolumeName(prefix: "A very long shadow volume", mac: try mac(1)).count == 27)
        #expect(NetBootServerCoordinator.clientVolumeName(prefix: " ", mac: try mac(1)) == "NetBootClients-000a95000001")
    }

    @Test("Only listed computers may start up, when there is a list")
    func allowedClients() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = try NetBootServerConfiguration.build(
            imagesDirectoryPath: folder.path, allowedClientMACs: ["00:0a:95:00:00:01", " "]
        )
        #expect(config.allowedClientMACs == [try mac(1)])
        #expect(throws: NetBootConfigError.invalidClientMAC("nope")) {
            try NetBootServerConfiguration.build(imagesDirectoryPath: folder.path, allowedClientMACs: ["nope"])
        }
    }

    @Test("A folder that holds other files is never deleted to make room")
    func shadowLimitKeepsOtherFiles() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = NetBootImageManager(imagesDirectory: folder, defaultShadowSizeBytes: 4_096, maxClients: 1)
        let first = try await manager.provisionShadowImage(forClientMAC: mac(1), image: nil)
        let clientFolder = first.fileURL.deletingLastPathComponent()
        let backup = clientFolder.appendingPathComponent("shadow backup.img")
        func age() throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: clientFolder.path
            )
        }
        try Data([1]).write(to: backup)
        try age()
        await #expect(throws: NetBootImageError.self) {
            try await manager.provisionShadowImage(forClientMAC: mac(2), image: nil)
        }
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(FileManager.default.fileExists(atPath: first.fileURL.path))

        // Without the extra file the unused folder makes room.
        try FileManager.default.removeItem(at: backup)
        try age()
        _ = try await manager.provisionShadowImage(forClientMAC: mac(2), image: nil)
        #expect(!FileManager.default.fileExists(atPath: clientFolder.path))
    }

    @Test("A failed creation keeps the other files of an existing client folder")
    func failedCreationKeepsFolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await NetBootImageManager(imagesDirectory: folder, defaultShadowSizeBytes: 4_096)
            .provisionShadowImage(forClientMAC: mac(1), image: nil)
        let clientFolder = first.fileURL.deletingLastPathComponent()
        let backup = clientFolder.appendingPathComponent("backup.img")
        try FileManager.default.moveItem(at: first.fileURL, to: backup)

        // No file system stores a file of 2^62 bytes, so setting the size fails.
        let failing = NetBootImageManager(imagesDirectory: folder, defaultShadowSizeBytes: 1 << 62)
        for client: UInt8 in [1, 2] {
            await #expect(throws: (any Error).self) {
                try await failing.provisionShadowImage(forClientMAC: mac(client), image: nil)
            }
        }
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(!FileManager.default.fileExists(atPath: clientFolder.appendingPathComponent("shadow.partial").path))
        #expect(!FileManager.default.fileExists(atPath: first.fileURL.path))
        // The folder of client 2 was created by the failed call and is removed again.
        let folders = try FileManager.default.contentsOfDirectory(atPath: clientFolder.deletingLastPathComponent().path)
        #expect(folders == [clientFolder.lastPathComponent])
    }

    // MARK: - NetBoot 1.0 leases

    @Test("Expired NetBoot 1.0 leases are given to other computers")
    func leaseExpiry() throws {
        var responder = NetBootProtocolResponder(
            serverIP: NetBootIPv4(10, 0, 0, 1),
            images: [NetBootAdvertisedImage(
                id: BSDPImageID(index: 1, kind: .macOS9, isInstall: false),
                name: "OS 9",
                booterTFTPPath: "Mac OS ROM",
                systemImageRelativePath: "NetBoot HD.img"
            )],
            netBoot1: NetBoot1Config(
                isEnabled: true,
                ipRange: NetBoot1IPRange(start: NetBootIPv4(10, 0, 0, 10), end: NetBootIPv4(10, 0, 0, 10)),
                leaseTimeSeconds: 3_600
            )
        )
        let start = Date(timeIntervalSince1970: 1_000_000)
        func request(_ last: UInt8, _ type: DHCPMessageType?, after seconds: TimeInterval) throws -> NetBootIPv4? {
            var options = [DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.macNCVendorClass.utf8))]
            if let type {
                options.append(DHCPRawOption(code: .dhcpMessageType, value: Data([type.rawValue])))
            }
            let packet = BOOTPPacket(
                op: .bootRequest, htype: 1, hlen: 6, hops: 0, xid: 1, secs: 0, flags: 0,
                ciaddr: .zero, yiaddr: .zero, siaddr: .zero, giaddr: .zero,
                chaddr: Data([0, 0x0A, 0x95, 0, 0, last] + [UInt8](repeating: 0, count: 10)),
                sname: "", file: "", hasDHCPMagicCookie: true, options: options
            )
            return responder.handleRequest(packet, now: start.addingTimeInterval(seconds)) { _, _ in
                NetBootShadowReplyInfo(shadowFileRelativePath: "client/shadow.img", machineName: "Mac")
            }?.assignedIP
        }
        let address = NetBootIPv4(10, 0, 0, 10)
        #expect(try request(1, .request, after: 0) == address)
        #expect(try request(2, .request, after: 3_599) == nil)
        #expect(try request(1, .request, after: 3_599) == address)
        #expect(try request(2, .discover, after: 3_601) == nil)
        // The renewed lease has ended; an unanswered offer blocks the address for two minutes.
        #expect(try request(2, .discover, after: 7_300) == address)
        #expect(try request(3, .request, after: 7_400) == nil)
        #expect(try request(3, nil, after: 7_421) == address)
        // A plain BOOTP client never renews and keeps its address for a day.
        #expect(try request(1, .request, after: 7_421 + 86_000) == nil)
        #expect(try request(1, .request, after: 7_421 + 86_401) == address)
    }

    // MARK: - Requests meant for other servers, and wrong addresses

    @Test("A request that chose another server is left to it, and a wrong address is refused")
    func otherServers() throws {
        var responder = NetBootProtocolResponder(
            serverIP: NetBootIPv4(10, 0, 0, 1),
            images: [NetBootAdvertisedImage(
                id: BSDPImageID(index: 1, kind: .macOS9, isInstall: false), name: "OS 9",
                booterTFTPPath: "Mac OS ROM", systemImageRelativePath: "NetBoot HD.img"
            )],
            netBoot1: NetBoot1Config(
                isEnabled: true, ipRange: NetBoot1IPRange(start: NetBootIPv4(10, 0, 0, 10), end: NetBootIPv4(10, 0, 0, 20)),
                leaseTimeSeconds: 3_600
            )
        )
        func request(_ last: UInt8, _ type: DHCPMessageType, server: NetBootIPv4? = nil, address: NetBootIPv4? = nil) -> BOOTPPacket? {
            var options = [
                DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.macNCVendorClass.utf8)),
                DHCPRawOption(code: .dhcpMessageType, value: Data([type.rawValue])),
            ]
            if let server { options.append(DHCPRawOption(code: .serverIdentifier, value: Data(server.bytes))) }
            if let address { options.append(DHCPRawOption(code: .requestedIPAddress, value: Data(address.bytes))) }
            let packet = BOOTPPacket(
                op: .bootRequest, xid: 1, chaddr: Data([0, 0x0A, 0x95, 0, 0, last] + [UInt8](repeating: 0, count: 10)), options: options
            )
            return responder.handleRequest(packet) { _, _ in
                NetBootShadowReplyInfo(shadowFileRelativePath: "client/shadow.img", machineName: "Mac")
            }?.packet
        }
        func messageType(_ packet: BOOTPPacket?) -> UInt8? { packet?.optionValue(.dhcpMessageType)?.first }
        let own = NetBootIPv4(10, 0, 0, 1)
        let offered = try #require(request(1, .discover)?.yiaddr)
        #expect(request(1, .request, server: NetBootIPv4(10, 0, 0, 2), address: offered) == nil)
        #expect(messageType(request(1, .request, server: own, address: offered)) == DHCPMessageType.ack.rawValue)
        let refusal = request(1, .request, server: own, address: NetBootIPv4(10, 0, 0, 99))
        #expect(messageType(refusal) == DHCPMessageType.nak.rawValue)
        #expect(refusal?.yiaddr == .zero)
        // A computer that another server gave an address.
        #expect(request(7, .request, address: NetBootIPv4(10, 0, 0, 99)) == nil)
    }

    @Test("Names in a NetBoot path are Mac Roman")
    func macRomanPath() throws {
        let path = MacNCAFPPath(
            serverIP: NetBootIPv4(10, 0, 0, 1), serverPort: 548, volumeName: "Caf\u{E9}", directoryID: 2, pathComponents: ["\u{DC}ben"]
        )
        let bytes = path.encode()
        #expect(bytes.range(of: Data([4, 0x43, 0x61, 0x66, 0x8E])) != nil)
        #expect(MacNCAFPPath.parse(bytes) == path)
    }

    @Test("The user name and password in a NetBoot answer are Mac Roman")
    func macRomanLogin() throws {
        var options = MacNCOptions()
        options.userName = "Jos\u{E9}"
        options.password = "\u{E9}t\u{E9}12345"
        let encoded = options.encodeOptions()
        #expect(encoded.first { $0.code == MacNCTag.userName.rawValue }?.value == Data([0x4A, 0x6F, 0x73, 0x8E]))
        #expect(encoded.first { $0.code == MacNCTag.password.rawValue }?.value.count == 8)
        #expect(MacNCOptions.parse(from: encoded) == options)

        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func build(_ user: String, _ password: String) throws {
            _ = try NetBootServerConfiguration.build(
                imagesDirectoryPath: folder.path, afpUsername: user, afpPassword: password
            )
        }
        try build("Jos\u{E9}", "\u{E9}t\u{E9}")
        #expect(throws: NetBootConfigError.afpLoginNotMacRoman) { try build("\u{5C71}", "pw") }
        #expect(throws: NetBootConfigError.afpLoginNotMacRoman) { try build("user", "\u{5C71}") }
    }

    // MARK: - TFTP

    @Test("Failed and short reads end a transfer with an ERROR")
    func readFailure() {
        var isReadable = true
        func read(_ offset: UInt64, _ length: Int) -> Data { Data(count: isReadable ? length : 0) }
        var (transfer, first) = TFTPReadTransfer.start(requestedOptions: [], fileSize: 2_000, readChunk: read)
        #expect(first == .data(blockNumber: 1, payload: Data(count: 512)))
        isReadable = false
        guard case .sendError = transfer.handleAck(blockNumber: 1, readChunk: read) else {
            Issue.record("Expected an ERROR")
            return
        }
        #expect(transfer.phase == .failed)

        (transfer, first) = TFTPReadTransfer.start(requestedOptions: [], fileSize: 2_000, readChunk: read)
        guard case .error = first else {
            Issue.record("Expected an ERROR")
            return
        }
    }

    @Test("A timeout option above 30 seconds is declined")
    func longTimeout() {
        func negotiate(_ value: String) -> TFTPNegotiatedOptions {
            .negotiate(requested: [TFTPOption(name: "timeout", value: value)], fileSize: 1)
        }
        #expect(negotiate("30").oackOptions.count == 1)
        #expect(negotiate("255").oackOptions.isEmpty)
        #expect(negotiate("255").timeoutSeconds == TFTPConstants.defaultTimeoutSeconds)
    }

    /// Counts datagrams a UDP socket receives.
    private final class PacketCounter: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) { lock.withLock { value += 1 } }
    }

    @Test("Repeated read requests share one transfer and each host is limited", .timeLimit(.minutes(2)))
    func duplicateRequests() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<10 {
            try Data(count: 2_000).write(to: folder.appendingPathComponent("file\(index)"))
        }
        // Long enough that no transfer gives up while a busy test machine stands still.
        let server = TFTPServer(configuration: TFTPServerConfiguration(
            host: "127.0.0.1", port: 0, rootDirectory: folder, defaultTimeoutSeconds: 4
        ))
        let port = try await server.start()
        let counter = PacketCounter()
        let client = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(counter) }
            .bind(host: "127.0.0.1", port: 0).get()
        let target = try SocketAddress(ipAddress: "127.0.0.1", port: Int(port))
        func request(_ name: String) async throws {
            let packet = TFTPPacket.rrq(filename: name, mode: .octet, options: []).encode()
            try await client.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: ByteBuffer(bytes: packet))).get()
        }
        func waitForTransfers(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while await server.snapshot().activeTransfers < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        for _ in 0..<5 { try await request("file0") }
        try await waitForTransfers(1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await server.snapshot().activeTransfers == 1)

        for index in 1..<10 { try await request("file\(index)") }
        try await waitForTransfers(8)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await server.snapshot().activeTransfers == 8)

        // Without any acknowledgement, each transfer sends its first packet three times in all.
        while await server.snapshot().activeTransfers > 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(counter.count == 24)
        try await client.close().get()
        await server.stop()
    }

    @Test("Only requests are answered on the request port")
    func onlyRequestsAreAnswered() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TFTPServer(configuration: TFTPServerConfiguration(host: "127.0.0.1", port: 0, rootDirectory: folder))
        let port = try await server.start()
        let counter = PacketCounter()
        let client = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(counter) }
            .bind(host: "127.0.0.1", port: 0).get()
        let target = try SocketAddress(ipAddress: "127.0.0.1", port: Int(port))
        func send(_ bytes: Data) async throws {
            try await client.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: ByteBuffer(bytes: bytes))).get()
        }
        try await send(TFTPPacket.error(code: .fileNotFound, message: "no").encode())
        try await send(TFTPPacket.ack(blockNumber: 1).encode())
        try await send(TFTPPacket.data(blockNumber: 1, payload: Data([1])).encode())
        for bytes in [Data(), Data([0]), Data([0, 5]), Data([0, 9, 1])] { try await send(bytes) }
        // A request with no mode is refused, so the packets before it have been read.
        try await send(Data([0, 1, 0x61]))
        let deadline = ContinuousClock.now + .seconds(20)
        while counter.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(counter.count == 1)
        try await client.close().get()
        await server.stop()
    }

    @Test("Excluded folders are not served, whatever the case of the path")
    func excludedFolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clients = folder.appendingPathComponent("NetBootClients", isDirectory: true)
        try FileManager.default.createDirectory(at: clients, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: clients.appendingPathComponent("shadow.img"))
        try Data("public".utf8).write(to: folder.appendingPathComponent("NetBootClients.txt"))
        let server = TFTPServer(configuration: TFTPServerConfiguration(
            host: "127.0.0.1", port: 0, rootDirectory: folder, excludedDirectories: [clients]
        ))
        let port = try await server.start()
        await #expect(throws: TFTPClientError.self) {
            try await TFTPClient.download(host: "127.0.0.1", port: port, filename: "NetBootClients/shadow.img")
        }
        let allowed = try await TFTPClient.download(host: "127.0.0.1", port: port, filename: "NetBootClients.txt")
        #expect(allowed.data == Data("public".utf8))
        await server.stop()
    }

    // MARK: - Apple II

    @Test("The boot folder is shared read-only when there is no A2FILES folder")
    func appleIIVolume() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = A2BootConfiguration(isEnabled: true)
        #expect(NetBootServerCoordinator.resolveApple2AFPVolumeDirectory(configuration, fallback: folder).isReadOnly)

        try FileManager.default.createDirectory(at: folder.appendingPathComponent("A2FILES"), withIntermediateDirectories: true)
        let paired = NetBootServerCoordinator.resolveApple2AFPVolumeDirectory(configuration, fallback: folder)
        #expect(!paired.isReadOnly)
        #expect(paired.url.lastPathComponent == "A2FILES")

        configuration.afpVolumeDirectory = folder
        #expect(!NetBootServerCoordinator.resolveApple2AFPVolumeDirectory(configuration, fallback: folder).isReadOnly)

        // Everybody on the network is a guest, and other computers start up from these files.
        #expect(NetBootServerCoordinator.apple2VolumeAccess(configuration).guestReadOnly)
    }
}

@Suite("NetBoot image numbers")
struct NetBootImageNumberTests {
    /// A Mac stores the number of its image, so another image must not take it over.
    @Test("An image without a number keeps its automatic one when others are added")
    func stableIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("netboot-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func addImage(_ name: String) throws {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 1024).write(to: folder.appendingPathComponent("Mac OS ROM"))
            try Data(repeating: 2, count: 4096).write(to: folder.appendingPathComponent("NetBoot HD.img"))
        }
        try addImage("Music Lab")
        let manager = NetBootImageManager(imagesDirectory: root)
        let before = try #require(await manager.discoverImages().first).id
        #expect((1...4095).contains(before.index))
        try addImage("Art Room")
        let images = await manager.discoverImages()
        #expect(images.first { $0.folderName == "Music Lab" }?.id == before)
        #expect(Set(images.map(\.id)).count == 2)
    }
}
