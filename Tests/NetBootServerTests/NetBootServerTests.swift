// NetBootServerTests.swift
// NetBootServerTests
//
// Comprehensive unit and loopback UDP integration tests for Classic Mac NetBoot:
// - RFC 1350 + RFC 2347/2348/2349 TFTP wire codec, option negotiation, path-traversal safety,
//   lock-step transfer state machine, and loopback UDP download
// - RFC 2131/2132 BOOTP/DHCP + Apple BSDP ProxyDHCP (`AAPLBSDPC`) + NetBoot 1.0 (`macnc`)
//   Option 43 TLV codecs, non-Apple packet filtering, and loopback UDP BSDP LIST/SELECT
// - `.nbi` / `NBImageInfo.plist` image discovery, per-client shadow `.img` provisioning,
//   and full `NetBootServerCoordinator` (TFTP + BSDP + AFPServerCore) lifecycle.

import Foundation
import Testing
import NetBootServer
import AFPServer
import NIOCore
import NIOPosix

// MARK: - 1. TFTP Wire Codec, Option Negotiation & Path Safety

@Suite("TFTP Wire & Path Safety Tests")
struct TFTPWireTests {

    @Test("RFC 1350 + RFC 2347 packet round-trip encoding & decoding")
    func testPacketRoundTrip() throws {
        let rrq = TFTPPacket.rrq(
            filename: "MacOS9.nbi/Mac OS ROM",
            mode: .octet,
            options: [
                TFTPOption(name: "blksize", value: "1468"),
                TFTPOption(name: "tsize", value: "0"),
                TFTPOption(name: "timeout", value: "3"),
            ]
        )
        #expect(try TFTPPacket.parse(rrq.encode()) == rrq)

        let wrq = TFTPPacket.wrq(filename: "upload.bin", mode: .octet, options: [])
        #expect(try TFTPPacket.parse(wrq.encode()) == wrq)

        let dataPkt = TFTPPacket.data(blockNumber: 42, payload: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(try TFTPPacket.parse(dataPkt.encode()) == dataPkt)

        let ackPkt = TFTPPacket.ack(blockNumber: 42)
        let ackBytes = ackPkt.encode()
        #expect(ackBytes.count == 4)
        #expect(try TFTPPacket.parse(ackBytes) == ackPkt)

        let errPkt = TFTPPacket.error(code: .accessViolation, message: "Access violation")
        #expect(try TFTPPacket.parse(errPkt.encode()) == errPkt)

        let oackPkt = TFTPPacket.oack(options: [
            TFTPOption(name: "blksize", value: "1468"),
            TFTPOption(name: "tsize", value: "1966080"),
        ])
        #expect(try TFTPPacket.parse(oackPkt.encode()) == oackPkt)
    }

    @Test("RFC 2348/2349 option negotiation clamps blksize and reports tsize")
    func testOptionNegotiation() {
        let negotiated = TFTPNegotiatedOptions.negotiate(
            requested: [
                TFTPOption(name: "BLKSIZE", value: "4096"),
                TFTPOption(name: "tsize", value: "0"),
                TFTPOption(name: "timeout", value: "5"),
                TFTPOption(name: "unknown_opt", value: "abc"),
            ],
            fileSize: 1_966_080,
            maxBlockSize: 1468
        )
        #expect(negotiated.blockSize == 1468)
        #expect(negotiated.transferSize == 1_966_080)
        #expect(negotiated.timeoutSeconds == 5)
        #expect(negotiated.oackOptions == [
            TFTPOption(name: "blksize", value: "1468"),
            TFTPOption(name: "tsize", value: "1966080"),
            TFTPOption(name: "timeout", value: "5"),
        ])
    }

    @Test("TFTP path validator rejects traversal, backslashes, NULs, and escaping symlinks")
    func testPathTraversalSafety() throws {
        // Safe relative and leading-slash Open Firmware paths
        #expect(TFTPPathValidator.sanitizeRelativeComponents("Mac OS ROM") == ["Mac OS ROM"])
        #expect(TFTPPathValidator.sanitizeRelativeComponents("/MacOS9.nbi/Mac OS ROM") == ["MacOS9.nbi", "Mac OS ROM"])

        // Unsafe lexical inputs
        #expect(TFTPPathValidator.sanitizeRelativeComponents("") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("/") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("../etc/passwd") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("/MacOS9.nbi/../../etc/passwd") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("MacOS9\\Mac OS ROM") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("Mac\0ROM") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("C:boot.bin") == nil)

        // Symlink escape containment check
        let tmpBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tftp-safe-\(UUID().uuidString)", isDirectory: true)
        let rootDir = tmpBase.appendingPathComponent("tftp-root", isDirectory: true)
        let outsideFile = tmpBase.appendingPathComponent("secret.txt")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outsideFile)

        let insideFile = rootDir.appendingPathComponent("Mac OS ROM")
        try Data("ROM".utf8).write(to: insideFile)

        let escapeLink = rootDir.appendingPathComponent("escape.rom")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

        #expect(TFTPPathValidator.resolveSafePath(requested: "Mac OS ROM", rootDirectory: rootDir) != nil)
        #expect(TFTPPathValidator.resolveSafePath(requested: "/Mac OS ROM", rootDirectory: rootDir) != nil)
        #expect(TFTPPathValidator.resolveSafePath(requested: "escape.rom", rootDirectory: rootDir) == nil)
        #expect(TFTPPathValidator.resolveSafePath(requested: "../secret.txt", rootDirectory: rootDir) == nil)
    }

    @Test("TFTP transfer state machine: exact multiple zero-length terminator, duplicate ACK ignore, retries")
    func testTransferStateMachine() {
        // Exact multiple of blksize (1024 bytes @ blksize=512 -> DATA(1)=512B, DATA(2)=512B, DATA(3)=0B)
        let content = Data((0..<1024).map { UInt8($0 & 0xFF) })
        let reader: (UInt64, Int) -> Data = { offset, length in
            let start = Int(offset)
            let end = min(content.count, start + length)
            return content.subdata(in: start..<end)
        }

        var (transfer, initial) = TFTPReadTransfer.start(
            requestedOptions: [TFTPOption(name: "tsize", value: "0")],
            fileSize: UInt64(content.count),
            maxRetries: 2,
            readChunk: reader
        )
        #expect(initial == .oack(options: [TFTPOption(name: "tsize", value: "1024")]))

        // ACK(0) -> DATA(1)
        let a1 = transfer.handleAck(blockNumber: 0, readChunk: reader)
        #expect(a1 == .send(.data(blockNumber: 1, payload: content.subdata(in: 0..<512))))

        // Duplicate ACK(0) -> ignored per RFC 1123 §4.2.3.1
        let dupAck = transfer.handleAck(blockNumber: 0, readChunk: reader)
        #expect(dupAck == .ignore)

        // Timeout retransmits DATA(1)
        let timeoutAction = transfer.handleTimeout()
        #expect(timeoutAction == .send(.data(blockNumber: 1, payload: content.subdata(in: 0..<512))))

        // ACK(1) -> DATA(2)
        let a2 = transfer.handleAck(blockNumber: 1, readChunk: reader)
        #expect(a2 == .send(.data(blockNumber: 2, payload: content.subdata(in: 512..<1024))))

        // ACK(2) -> zero-length final DATA(3) per RFC 1350 §6
        let a3 = transfer.handleAck(blockNumber: 2, readChunk: reader)
        #expect(a3 == .send(.data(blockNumber: 3, payload: Data())))

        // ACK(3) -> completed!
        let a4 = transfer.handleAck(blockNumber: 3, readChunk: reader)
        #expect(a4 == .completed)
        #expect(transfer.phase == .completed)
        #expect(transfer.bytesAcknowledged == 1024)
    }

    @Test("TFTP transfer state machine aborts after maxRetries timeouts")
    func testTransferRetryExhaustion() {
        let data = Data(repeating: 0xAA, count: 100)
        var (transfer, _) = TFTPReadTransfer.start(
            requestedOptions: [],
            fileSize: 100,
            maxRetries: 2
        ) { _, _ in data }

        if case .send(.data(1, _)) = transfer.handleTimeout() {} else {
            Issue.record("Expected retry 1")
        }
        if case .send(.data(1, _)) = transfer.handleTimeout() {} else {
            Issue.record("Expected retry 2")
        }
        let abortAction = transfer.handleTimeout()
        #expect(abortAction == .aborted)
        #expect(transfer.phase == .failed)
    }
}

// MARK: - 2. TFTPServer Loopback UDP Tests

@Suite("TFTPServer Loopback UDP Tests")
struct TFTPServerLoopbackTests {

    @Test("Loopback UDP TFTP download with default 512B blocks and RFC 2348/2349 blksize+tsize")
    func testLoopbackDownloadAndSecurity() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tftp-loopback-\(UUID().uuidString)", isDirectory: true)
        let bundleDir = rootDir.appendingPathComponent("MacOS9.nbi", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        // 4,500-byte synthetic "Mac OS ROM" payload spanning multiple blocks
        let romData = Data((0..<4500).map { UInt8(($0 * 13 + 7) & 0xFF) })
        try romData.write(to: bundleDir.appendingPathComponent("Mac OS ROM"))

        let server = TFTPServer(configuration: TFTPServerConfiguration(
            host: "127.0.0.1",
            port: 0,
            rootDirectory: rootDir
        ))
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // 1. Standard RFC 1350 512-byte download
        let plain = try await TFTPClient.download(
            host: "127.0.0.1",
            port: port,
            filename: "MacOS9.nbi/Mac OS ROM"
        )
        #expect(plain.data == romData)
        #expect(plain.negotiatedBlockSize == 512)
        #expect(plain.announcedTransferSize == nil)

        // 2. Open Firmware style download with leading "/" + blksize=1468 + tsize=0
        let negotiated = try await TFTPClient.download(
            host: "127.0.0.1",
            port: port,
            filename: "/MacOS9.nbi/Mac OS ROM",
            blockSize: 1468,
            requestTransferSize: true
        )
        #expect(negotiated.data == romData)
        #expect(negotiated.negotiatedBlockSize == 1468)
        #expect(negotiated.announcedTransferSize == UInt64(romData.count))

        // 3. Path traversal rejection returns ERROR(accessViolation)
        do {
            _ = try await TFTPClient.download(host: "127.0.0.1", port: port, filename: "../../etc/passwd")
            Issue.record("Expected accessViolation for path traversal")
        } catch let err as TFTPClientError {
            if case .serverError(let code, _) = err {
                #expect(code == .accessViolation)
            } else {
                Issue.record("Unexpected TFTPClientError: \(err)")
            }
        }

        // 4. Missing file returns ERROR(fileNotFound)
        do {
            _ = try await TFTPClient.download(host: "127.0.0.1", port: port, filename: "MacOS9.nbi/NoSuchFile")
            Issue.record("Expected fileNotFound")
        } catch let err as TFTPClientError {
            if case .serverError(let code, _) = err {
                #expect(code == .fileNotFound)
            } else {
                Issue.record("Unexpected TFTPClientError: \(err)")
            }
        }

        await server.stop()
    }
}

// MARK: - 3. BOOTP / BSDP ProxyDHCP & NetBoot 1.0 (`macnc`) Wire Tests

@Suite("BOOTP, BSDP ProxyDHCP & NetBoot 1.0 Wire Tests")
struct BOOTPAndBSDPWireTests {

    @Test("BSDPImageID 32-bit bitfield layout matches Apple bsdp.h")
    func testBSDPImageIDLayout() {
        let os9Local = BSDPImageID(index: 1, kind: .macOS9, isInstall: false)
        #expect(os9Local.rawValue == 0x0000_0001)
        #expect(!os9Local.isInstall)
        #expect(os9Local.kind == .macOS9)
        #expect(os9Local.index == 1)
        #expect(!os9Local.isGlobal)

        let osxInstallGlobal = BSDPImageID(index: 4096, kind: .macOSX, isInstall: true)
        #expect(osxInstallGlobal.rawValue == 0x8100_1000)
        #expect(osxInstallGlobal.isInstall)
        #expect(osxInstallGlobal.kind == .macOSX)
        #expect(osxInstallGlobal.index == 4096)
        #expect(osxInstallGlobal.isGlobal)
    }

    @Test("BSDP Option 43 sub-options 1–11 and 128–130 round-trip cleanly")
    func testBSDPOptionsRoundTrip() throws {
        let opts = BSDPOptions(
            messageType: .list,
            version: BOOTPConstants.bsdpVersion1_1,
            serverIdentifier: NetBootIPv4(192, 168, 1, 10),
            serverPriority: 32_768,
            replyPort: 1068,
            bootImageListPath: "/list",
            defaultBootImageID: BSDPImageID(index: 1, kind: .macOS9, isInstall: false),
            selectedBootImageID: BSDPImageID(index: 2, kind: .macOS9, isInstall: false),
            bootImageList: [
                BSDPImageListEntry(imageID: BSDPImageID(index: 1, kind: .macOS9), name: "Mac OS 9.2.2"),
                BSDPImageListEntry(imageID: BSDPImageID(index: 2, kind: .macOS9), name: "Mac OS 8.6"),
            ],
            hasNetBoot1Firmware: true,
            attributesFilterList: [0x0000, 0x0100],
            shadowMountPath: "afp://192.168.1.10/NetBootClients",
            shadowFilePath: "client-000a95112233/shadow.img",
            machineName: "NetBoot-112233"
        )

        let encoded = opts.encode()
        let decoded = try BSDPOptions.parse(encoded)
        #expect(decoded == opts)
    }

    @Test("ProxyDHCP BSDP LIST and SELECT never assign yiaddr and strictly ignore non-Apple packets")
    func testBSDPProxyDHCPAndNonAppleFiltering() throws {
        let serverIP = NetBootIPv4(192, 168, 1, 42)
        let img1 = NetBootAdvertisedImage(
            id: BSDPImageID(index: 1, kind: .macOS9, isInstall: false),
            name: "Mac OS 9.2.2 Universal",
            booterTFTPPath: "MacOS922.nbi/Mac OS ROM",
            systemImageRelativePath: "MacOS922.nbi/NetBoot HD.img",
            architecture: "ppc",
            isDefault: true
        )
        var responder = NetBootProtocolResponder(
            serverIP: serverIP,
            afpPort: 548,
            serverName: "AfterTalk",
            images: [img1]
        )

        let mac = NetBootMACAddress(string: "00:0a:95:42:18:f0")!
        let shadowProvider: (NetBootMACAddress, NetBootAdvertisedImage) -> NetBootShadowReplyInfo = { m, _ in
            NetBootShadowReplyInfo(
                sharedVolumeName: "NetBootImages",
                shadowVolumeName: "NetBootClients",
                shadowFileRelativePath: "client-\(m.compactHex)/shadow.img",
                machineName: "NetBoot-\(m.shortSuffix)"
            )
        }

        // 1. Non-Apple DHCPDISCOVER -> strictly ignored (nil)
        let windowsDiscover = BOOTPPacket(
            op: .bootRequest,
            xid: 0x1111_2222,
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.discover.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("MSFT 5.0".utf8)),
            ]
        )
        let windowsReply = responder.handleRequest(windowsDiscover, shadowProvider: shadowProvider)
        #expect(windowsReply == nil)

        // 2. Non-Apple DHCPINFORM -> strictly ignored (nil)
        let genericInform = BOOTPPacket(
            op: .bootRequest,
            xid: 0x1111_2223,
            ciaddr: NetBootIPv4(192, 168, 1, 99),
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("dhcpcd-9.4.1".utf8)),
            ]
        )
        let genericReply = responder.handleRequest(genericInform, shadowProvider: shadowProvider)
        #expect(genericReply == nil)

        // 3. Apple BSDP LIST (DHCPINFORM + Option 60 AAPLBSDPC/ppc/PowerMac3,1)
        let listReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0xAABB_CCDD,
            ciaddr: NetBootIPv4(192, 168, 1, 118),
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/ppc/PowerMac3,1".utf8)),
                DHCPRawOption(
                    code: .vendorSpecificInformation,
                    value: BSDPOptions(messageType: .list, version: BOOTPConstants.bsdpVersion1_1, replyPort: 1068).encode()
                ),
            ]
        )
        let rawListReply = responder.handleRequest(listReq, shadowProvider: shadowProvider)
        let listReply = try #require(rawListReply)
        #expect(listReply.kind == .bsdpList)
        #expect(listReply.destinationPort == 1068)
        #expect(listReply.packet.op == .bootReply)
        #expect(listReply.packet.yiaddr == .zero) // CRITICAL ProxyDHCP invariant!
        #expect(listReply.packet.dhcpMessageType == .ack)
        let parsedListBSDP = try BSDPOptions.parse(try #require(listReply.packet.optionValue(.vendorSpecificInformation)))
        #expect(parsedListBSDP.messageType == .list)
        #expect(parsedListBSDP.serverIdentifier == serverIP)
        #expect(parsedListBSDP.defaultBootImageID == img1.id)
        #expect(parsedListBSDP.bootImageList == [BSDPImageListEntry(imageID: img1.id, name: img1.name)])

        // 4. Apple BSDP SELECT targeting our server
        let selectReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0xAABB_CCDE,
            ciaddr: NetBootIPv4(192, 168, 1, 118),
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/ppc/PowerMac3,1".utf8)),
                DHCPRawOption(
                    code: .vendorSpecificInformation,
                    value: BSDPOptions(
                        messageType: .select,
                        version: BOOTPConstants.bsdpVersion1_1,
                        serverIdentifier: serverIP,
                        selectedBootImageID: img1.id
                    ).encode()
                ),
            ]
        )
        let rawSelectReply = responder.handleRequest(selectReq, shadowProvider: shadowProvider)
        let selectReply = try #require(rawSelectReply)
        #expect(selectReply.kind == .bsdpSelect)
        #expect(selectReply.packet.yiaddr == .zero) // CRITICAL ProxyDHCP invariant!
        #expect(selectReply.packet.siaddr == serverIP)
        #expect(selectReply.packet.file == "MacOS922.nbi/Mac OS ROM")
        #expect(selectReply.packet.rootPath == "afp://192.168.1.42/NetBootImages/MacOS922.nbi/NetBoot%20HD.img")
        let parsedSelectBSDP = try BSDPOptions.parse(try #require(selectReply.packet.optionValue(.vendorSpecificInformation)))
        #expect(parsedSelectBSDP.messageType == .select)
        #expect(parsedSelectBSDP.selectedBootImageID == img1.id)
        #expect(parsedSelectBSDP.shadowMountPath == "afp://192.168.1.42/NetBootClients")
        #expect(parsedSelectBSDP.shadowFilePath == "client-000a954218f0/shadow.img")
        #expect(parsedSelectBSDP.machineName == "NetBoot-4218F0")

        // 5. Apple BSDP SELECT targeting a DIFFERENT server IP -> silently ignored!
        let otherServerSelect = BOOTPPacket(
            op: .bootRequest,
            xid: 0xAABB_CCDF,
            ciaddr: NetBootIPv4(192, 168, 1, 118),
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/ppc/PowerMac3,1".utf8)),
                DHCPRawOption(
                    code: .vendorSpecificInformation,
                    value: BSDPOptions(
                        messageType: .select,
                        serverIdentifier: NetBootIPv4(192, 168, 1, 99),
                        selectedBootImageID: img1.id
                    ).encode()
                ),
            ]
        )
        let otherSelectReply = responder.handleRequest(otherServerSelect, shadowProvider: shadowProvider)
        #expect(otherSelectReply == nil)
    }

    @Test("NetBoot 1.0 macnc Option 43 sub-options 230 & 232–239 round-trip and MAC reservation filtering")
    func testNetBoot1MacNCAndReservations() throws {
        // 1. Round-trip all NetBoot 1.0 macnc Option 43 sub-options (230, 232..239)
        let macNCOpts = MacNCOptions(
            clientVersion: 0x0000_0000,
            serverVersion: 0x0000_0001,
            serverInfo: "AfterTalk NetBoot",
            sharedSystemImageAFPPath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootImages",
                directoryID: 2,
                pathComponents: ["MacOS86.nbi", "NetBoot HD.img"]
            ),
            privateImageAFPPath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootClients",
                directoryID: 2,
                pathComponents: ["client-0005028a14c2", "shadow.img"]
            ),
            clientName: "NetBoot-8A14C2",
            afpCredentials: MacNCAFPAuth(username: "netboot", password: "secret"),
            sharedSystemImageFilename: "NetBoot HD.img",
            privateImageFilename: "shadow.img"
        )
        let parsedMacNC = try MacNCOptions.parse(macNCOpts.encode())
        #expect(parsedMacNC == macNCOpts)

        // 2. Responder filtering: NetBoot 1.0 disabled by default
        let reservedMAC = NetBootMACAddress(string: "00:05:02:8a:14:c2")!
        let unreservedMAC = NetBootMACAddress(string: "00:05:02:8a:14:c3")!
        let img = NetBootAdvertisedImage(
            id: BSDPImageID(index: 1, kind: .macOS9),
            name: "Mac OS 8.6",
            booterTFTPPath: "MacOS86.nbi/Mac OS ROM",
            systemImageRelativePath: "MacOS86.nbi/NetBoot HD.img",
            isDefault: true
        )
        let shadowProvider: (NetBootMACAddress, NetBootAdvertisedImage) -> NetBootShadowReplyInfo = { m, _ in
            NetBootShadowReplyInfo(
                shadowFileRelativePath: "client-\(m.compactHex)/shadow.img",
                machineName: "NetBoot-\(m.shortSuffix)"
            )
        }

        let bootpReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0x0102_0304,
            chaddr: Data(reservedMAC.bytes),
            options: [
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("macnc".utf8)),
                DHCPRawOption(code: .vendorSpecificInformation, value: MacNCOptions(clientVersion: 0).encode()),
            ]
        )

        var defaultResponder = NetBootProtocolResponder(
            serverIP: NetBootIPv4(192, 168, 1, 42),
            images: [img]
        )
        #expect(defaultResponder.netBoot1.isEnabled == false)
        let defaultNB1Reply = defaultResponder.handleRequest(bootpReq, shadowProvider: shadowProvider)
        #expect(defaultNB1Reply == nil)

        // 3. Enable NetBoot 1.0 with reservation ONLY (no pool): reserved MAC gets IP, unreserved MAC & non-Apple ignored!
        var nb1Responder = NetBootProtocolResponder(
            serverIP: NetBootIPv4(192, 168, 1, 42),
            images: [img],
            netBoot1: NetBoot1Config(
                isEnabled: true,
                ipRange: nil,
                reservations: [reservedMAC: NetBootIPv4(192, 168, 1, 241)]
            )
        )

        let rawNB1Reply = nb1Responder.handleRequest(bootpReq, shadowProvider: shadowProvider)
        let reply = try #require(rawNB1Reply)
        #expect(reply.kind == .netBoot1BOOTP)
        #expect(reply.packet.yiaddr == NetBootIPv4(192, 168, 1, 241))
        #expect(reply.packet.file == "MacOS86.nbi/Mac OS ROM")
        let replyMacNC = try MacNCOptions.parse(try #require(reply.packet.optionValue(.vendorSpecificInformation)))
        #expect(replyMacNC.sharedSystemImageAFPPath?.volumeName == "NetBootImages")
        #expect(replyMacNC.privateImageAFPPath?.volumeName == "NetBootClients")
        #expect(replyMacNC.sharedSystemImageFilename == "NetBoot HD.img")
        #expect(replyMacNC.privateImageFilename == "shadow.img")

        // Unreserved Apple MAC with no pool -> ignored!
        let unreservedReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0x0102_0305,
            chaddr: Data(unreservedMAC.bytes),
            options: [DHCPRawOption(code: .vendorClassIdentifier, value: Data("macnc".utf8))]
        )
        let unreservedReply = nb1Responder.handleRequest(unreservedReq, shadowProvider: shadowProvider)
        #expect(unreservedReply == nil)

        // Non-Apple DHCPDISCOVER even for reserved MAC -> strictly ignored!
        let nonAppleReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0x0102_0306,
            chaddr: Data(reservedMAC.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.discover.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("PXEClient:Arch:00000".utf8)),
            ]
        )
        let nonAppleReply = nb1Responder.handleRequest(nonAppleReq, shadowProvider: shadowProvider)
        #expect(nonAppleReply == nil)
    }
}

// MARK: - 4. BSDPServer Loopback UDP, Image Discovery & Shadow Provisioning Tests

private final class LoopbackUDPBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }
}

private final class LoopbackUDPReceiver: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let box: LoopbackUDPBox
    init(box: LoopbackUDPBox) { self.box = box }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var buf = env.data
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            box.finish(.success(Data(bytes)))
        }
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        box.finish(.failure(error))
    }
}

@Suite("BSDPServer Loopback, Image Discovery & Coordinator Tests")
struct NetBootIntegrationTests {

    @Test("Image manager discovers .nbi bundle with NBImageInfo.plist and provisions per-client shadows")
    func testImageDiscoveryAndShadowProvisioning() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-nbi-\(UUID().uuidString)", isDirectory: true)
        let nbiDir = tmpRoot.appendingPathComponent("MacOS922.nbi", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        try FileManager.default.createDirectory(at: nbiDir, withIntermediateDirectories: true)
        try Data(repeating: 0x52, count: 2048).write(to: nbiDir.appendingPathComponent("Mac OS ROM"))
        try Data(repeating: 0x49, count: 4096).write(to: nbiDir.appendingPathComponent("NetBoot HD.img"))
        try Data(repeating: 0x53, count: 1024).write(to: nbiDir.appendingPathComponent("NetBoot Scratch.img"))

        let plistObj: [String: Any] = [
            "Name": "Mac OS 9.2.2 Lab",
            "Index": 7,
            "Kind": 0,
            "IsInstall": false,
            "IsDefault": true,
            "IsEnabled": true,
            "Architectures": ["ppc"],
            "BootFile": "Mac OS ROM",
            "RootPath": "NetBoot HD.img",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistObj, format: .xml, options: 0)
        try plistData.write(to: nbiDir.appendingPathComponent("NBImageInfo.plist"))

        let manager = NetBootImageManager(imagesDirectory: tmpRoot, defaultShadowSizeBytes: 8192)
        let images = await manager.discoverImages()
        #expect(images.count == 1)
        let img = try #require(images.first)
        #expect(img.name == "Mac OS 9.2.2 Lab")
        #expect(img.id == BSDPImageID(index: 7, kind: .macOS9, isInstall: false))
        #expect(img.booterRelativePath == "MacOS922.nbi/Mac OS ROM")
        #expect(img.systemImageRelativePath == "MacOS922.nbi/NetBoot HD.img")
        #expect(img.shadowTemplateRelativePath == "MacOS922.nbi/NetBoot Scratch.img")
        #expect(img.isDefault)

        // Provision shadow from template (first time creates, second time reuses)
        let mac1 = NetBootMACAddress(string: "00:0a:95:aa:bb:cc")!
        let alloc1 = try await manager.provisionShadowImage(forClientMAC: mac1, image: img)
        #expect(alloc1.freshlyCreated)
        #expect(alloc1.relativePath == "client-000a95aabbcc/shadow.img")
        #expect(try Data(contentsOf: alloc1.fileURL).count == 1024)

        let alloc1Again = try await manager.provisionShadowImage(forClientMAC: mac1, image: img)
        #expect(!alloc1Again.freshlyCreated)
        #expect(alloc1Again.fileURL == alloc1.fileURL)

        // Provision sparse shadow when no template exists
        let mac2 = NetBootMACAddress(string: "00:0a:95:dd:ee:ff")!
        let alloc2 = try await manager.provisionShadowImage(forClientMAC: mac2, image: nil)
        #expect(alloc2.freshlyCreated)
        let attrs = try FileManager.default.attributesOfItem(atPath: alloc2.fileURL.path)
        #expect((attrs[.size] as? NSNumber)?.uint64Value == 8192)
    }

    @Test("Full NetBootServerCoordinator loopback UDP BSDP LIST/SELECT + TFTP + AFPServer")
    func testFullCoordinatorLoopback() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-nb-coord-\(UUID().uuidString)", isDirectory: true)
        let folder = tmpRoot.appendingPathComponent("MacOS9", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let romPayload = Data((0..<2048).map { UInt8($0 & 0xFF) })
        try romPayload.write(to: folder.appendingPathComponent("Mac OS ROM"))
        try Data(repeating: 0x00, count: 4096).write(to: folder.appendingPathComponent("System.img"))

        let serverIP = NetBootIPv4(127, 0, 0, 1)
        let config = NetBootServerConfiguration(
            imagesDirectory: tmpRoot,
            serverIP: serverIP,
            bindHost: "127.0.0.1",
            tftpPort: 0,
            bsdpPort: 0,
            startAFPServer: true,
            afpPort: 0,
            serverName: "TestNetBoot",
            defaultShadowSizeBytes: 16_384
        )

        let coordinator = NetBootServerCoordinator(configuration: config)
        let snap = try await coordinator.start()
        defer { Task { await coordinator.stop() } }

        let tftpPort = try #require(snap.tftp?.boundPort)
        let bsdpPort = try #require(snap.bsdp?.boundPort)
        let afpPort = try #require(snap.afpPort)
        #expect(snap.isRunning)
        #expect(snap.afpRunning)
        #expect(tftpPort > 0 && bsdpPort > 0 && afpPort > 0)
        #expect(snap.images.count == 1)

        // 1. Send real UDP BSDP SELECT packet with sub-option 5 replyPort to an ephemeral client UDP socket
        let mac = NetBootMACAddress(string: "00:0a:95:12:34:56")!
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let replyData: Data = try await withCheckedThrowingContinuation { continuation in
            let box = LoopbackUDPBox(continuation)
            let handler = LoopbackUDPReceiver(box: box)
            DatagramBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(handler) }
                .bind(host: "127.0.0.1", port: 0)
                .whenComplete { res in
                    switch res {
                    case .failure(let err):
                        box.finish(.failure(err))
                    case .success(let ch):
                        let clientPort = UInt16(ch.localAddress?.port ?? 0)
                        let req = BOOTPPacket(
                            op: .bootRequest,
                            xid: 0xCAFE_BABE,
                            ciaddr: serverIP,
                            chaddr: Data(mac.bytes),
                            options: [
                                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                                DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/ppc/PowerMac3,1".utf8)),
                                DHCPRawOption(
                                    code: .vendorSpecificInformation,
                                    value: BSDPOptions(
                                        messageType: .select,
                                        version: BOOTPConstants.bsdpVersion1_1,
                                        serverIdentifier: serverIP,
                                        replyPort: clientPort,
                                        selectedBootImageID: snap.images[0].id
                                    ).encode()
                                ),
                            ]
                        )
                        let wire = req.encode()
                        var buf = ch.allocator.buffer(capacity: wire.count)
                        buf.writeBytes(wire)
                        let target = try! SocketAddress(ipAddress: "127.0.0.1", port: Int(bsdpPort))
                        ch.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: buf), promise: nil)

                        ch.eventLoop.scheduleTask(in: .seconds(3)) {
                            box.finish(.failure(TFTPClientError.timeout))
                            ch.close(promise: nil)
                        }
                    }
                }
        }
        try? await group.shutdownGracefully()

        let bsdpReply = try BOOTPPacket.parse(replyData)
        #expect(bsdpReply.op == .bootReply)
        #expect(bsdpReply.xid == 0xCAFE_BABE)
        #expect(bsdpReply.yiaddr == .zero) // ProxyDHCP invariant!
        #expect(bsdpReply.file == "MacOS9/Mac OS ROM")
        #expect(bsdpReply.rootPath == "afp://127.0.0.1:\(afpPort)/NetBootImages/MacOS9/System.img")

        // 2. Download the advertised booter file via loopback TFTP with blksize+tsize!
        let downloaded = try await TFTPClient.download(
            host: "127.0.0.1",
            port: tftpPort,
            filename: bsdpReply.file,
            blockSize: 1024,
            requestTransferSize: true
        )
        #expect(downloaded.data == romPayload)
        #expect(downloaded.negotiatedBlockSize == 1024)
        #expect(downloaded.announcedTransferSize == UInt64(romPayload.count))

        // Verify per-client shadow image was provisioned automatically on disk!
        let shadowPath = tmpRoot
            .appendingPathComponent("NetBootClients/client-000a95123456/shadow.img")
        #expect(FileManager.default.fileExists(atPath: shadowPath.path))

        await coordinator.stop()
    }
}
