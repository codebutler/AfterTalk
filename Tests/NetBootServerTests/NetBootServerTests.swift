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
import ClassicMacFormats
import Utilities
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
        // A combining mark after "/" or ":" does not hide it: the file system still sees the plain character.
        #expect(TFTPPathValidator.sanitizeRelativeComponents("a/../\u{301}b") == nil)
        #expect(TFTPPathValidator.sanitizeRelativeComponents("C:\u{301}boot.bin") == nil)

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
            architectures: ["ppc"],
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

        // 4. Apple BSDP SELECT targeting our server (Classic Mac OS 9 `kind == 0`)
        // Verified against `Mac OS ROM 9.6.1` (`FUN_0020d234` + `FUN_0020c980`):
        // Classic Mac OS 9 BSDP SELECT ACK emits TOP-LEVEL DHCP options `230, 232, 233, 234, [235], 237, 238, [239]`
        // alongside Option 43 (`messageType=SELECT`, `serverIdentifier`, `selectedBootImageID`) — NOT Option 17!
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
        #expect(selectReply.packet.rootPath == nil) // Option 17 is Mac OS X only!
        let parsedSelectBSDP = try BSDPOptions.parse(try #require(selectReply.packet.optionValue(.vendorSpecificInformation)))
        #expect(parsedSelectBSDP.messageType == .select)
        #expect(parsedSelectBSDP.serverIdentifier == serverIP)
        #expect(parsedSelectBSDP.selectedBootImageID == img1.id)
        #expect(parsedSelectBSDP.shadowMountPath == nil)
        #expect(parsedSelectBSDP.shadowFilePath == nil)
        #expect(parsedSelectBSDP.machineName == nil)

        // Verify top-level DHCP options 230, 232, 233, 234, 237, 238 on wire round-trip
        let reparsedSelectPkt = try BOOTPPacket.parse(selectReply.packet.encode())
        let selectMacNC = reparsedSelectPkt.macNCOptions
        #expect(selectMacNC.serverVersion == 0)
        #expect(selectMacNC.userName == BOOTPConstants.defaultNetBootAFPUsername)
        #expect(selectMacNC.password == BOOTPConstants.defaultNetBootAFPPassword)
        #expect(selectMacNC.bootImagePath == MacNCAFPPath(
            serverIP: serverIP,
            serverPort: 548,
            volumeName: "NetBootImages",
            directoryID: 2,
            pathType: 0x02,
            pathComponents: ["MacOS922.nbi", "NetBoot HD.img"]
        ))
        #expect(selectMacNC.privateImagePath == nil)
        #expect(selectMacNC.machineName == "NetBoot-4218F0")
        #expect(selectMacNC.shadowBootImagePath == MacNCAFPPath(
            serverIP: serverIP,
            serverPort: 548,
            volumeName: "NetBootClients",
            directoryID: 2,
            pathType: 0x02,
            pathComponents: ["client-000a954218f0", "shadow.img"]
        ))
        #expect(selectMacNC.shadowPrivateImagePath == nil)

        // 4b. Classic Mac OS 9 BSDP SELECT with PrivateImage (tag 235) and PrivateShadow (tag 239)
        let imgWithPrivate = NetBootAdvertisedImage(
            id: BSDPImageID(index: 100, kind: .macOS9, isInstall: false),
            name: "Mac OS 9.2.2 Default",
            booterTFTPPath: "MacOS92Default.nbi/Mac OS ROM",
            systemImageRelativePath: "MacOS92Default.nbi/NetBoot HD.img",
            privateImageRelativePath: "MacOS92Default.nbi/Applications HD.img",
            architectures: ["ppc"],
            isDefault: false
        )
        responder.images.append(imgWithPrivate)
        let selectPrivateReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0xAABB_CCE0,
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
                        selectedBootImageID: imgWithPrivate.id
                    ).encode()
                ),
            ]
        )
        let privateReply = try #require(responder.handleRequest(selectPrivateReq) { m, _ in
            NetBootShadowReplyInfo(
                sharedVolumeName: "NetBootImages",
                shadowVolumeName: "NetBootClients",
                shadowFileRelativePath: "client-\(m.compactHex)/shadow.img",
                privateShadowFileRelativePath: "client-\(m.compactHex)/private-shadow.img",
                machineName: "Mac NC #1",
                afpUsername: "macnc000",
                afpPassword: "testing2"
            )
        })
        let privateMacNC = try BOOTPPacket.parse(privateReply.packet.encode()).macNCOptions
        #expect(privateMacNC.userName == "macnc000")
        #expect(privateMacNC.password == "testing2")
        #expect(privateMacNC.privateImagePath?.pathComponents == ["MacOS92Default.nbi", "Applications HD.img"])
        #expect(privateMacNC.shadowPrivateImagePath?.pathComponents == ["client-000a954218f0", "private-shadow.img"])
        #expect(privateMacNC.machineName == "Mac NC #1")

        // 4c. Mac OS X BSDP SELECT (`kind == 1`) continues to emit Option 17 + Option 43 sub-options 128/129/130
        let osxImg = NetBootAdvertisedImage(
            id: BSDPImageID(index: 2, kind: .macOSX, isInstall: false),
            name: "Mac OS X 10.2",
            booterTFTPPath: "MacOSX.nbi/ppc/booter",
            systemImageRelativePath: "MacOSX.nbi/NetBoot.dmg",
            architectures: ["ppc"],
            isDefault: false
        )
        responder.images.append(osxImg)
        let osxSelectReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0xAABB_CCE1,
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
                        selectedBootImageID: osxImg.id
                    ).encode()
                ),
            ]
        )
        let osxReply = try #require(responder.handleRequest(osxSelectReq) { m, _ in
            NetBootShadowReplyInfo(
                sharedVolumeName: "NetBootImages",
                shadowVolumeName: "NetBootClients",
                shadowFileRelativePath: "client-\(m.compactHex)/shadow.img",
                machineName: "NetBoot-\(m.shortSuffix)",
                afpUsername: "",
                afpPassword: ""
            )
        })
        #expect(osxReply.packet.rootPath == "afp://192.168.1.42/NetBootImages/MacOSX.nbi/NetBoot.dmg")
        #expect(!osxReply.packet.macNCOptions.hasAnyOption)
        let osxBSDP = try BSDPOptions.parse(try #require(osxReply.packet.optionValue(.vendorSpecificInformation)))
        #expect(osxBSDP.shadowMountPath == "afp://192.168.1.42/NetBootClients")
        #expect(osxBSDP.shadowFilePath == "client-000a954218f0/shadow.img")
        #expect(osxBSDP.machineName == "NetBoot-4218F0")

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

    @Test("MacNCAFPPath matches Apple NetBoot Desktop Admin reference packet @ 0xB0CF0 byte-for-byte")
    func testMacNCAFPPathReferenceVector() throws {
        // Hardcoded Apple reference BOOTP packet inside `NetBoot Desktop Admin 1.2` `@ 0xB0CF0`:
        // tag=0xEA (234), len=0x19 (25):
        //   11 c9 16 58          IP = 17.201.22.88 (NO leading 0x00!)
        //   02 24                Port = 548
        //   06 4e 43 52 6f 6f 74 VolName = "NCRoot" (len 6)
        //   00 00 00 02          DirID = 2
        //   02                   PathType = 0x02 (kFPLongName)
        //   06 53 68 61 72 65 64 Path = "Shared" (len 6)
        let appleReferenceBytes = Data([
            0x11, 0xC9, 0x16, 0x58,
            0x02, 0x24,
            0x06, 0x4E, 0x43, 0x52, 0x6F, 0x6F, 0x74,
            0x00, 0x00, 0x00, 0x02,
            0x02,
            0x06, 0x53, 0x68, 0x61, 0x72, 0x65, 0x64,
        ])

        let parsed = try #require(MacNCAFPPath.parse(appleReferenceBytes))
        #expect(parsed.serverIP == NetBootIPv4(17, 201, 22, 88))
        #expect(parsed.serverPort == 548)
        #expect(parsed.volumeName == "NCRoot")
        #expect(parsed.directoryID == 2)
        #expect(parsed.pathType == 0x02)
        #expect(parsed.pathComponents == ["Shared"])

        // Re-encoding MUST match Apple's exact reference bytes bit-for-bit!
        #expect(parsed.encode() == appleReferenceBytes)

        // Multi-component path encodes with NUL separator and 0x02 kFPLongName after dirID
        let multi = MacNCAFPPath(
            serverIP: NetBootIPv4(192, 168, 1, 42),
            serverPort: 548,
            volumeName: "NetBootSP0",
            directoryID: 2,
            pathComponents: ["Images", "NetBoot HD.img"]
        )
        let encodedMulti = multi.encode()
        #expect(encodedMulti[0] == 192 && encodedMulti[1] == 168 && encodedMulti[2] == 1 && encodedMulti[3] == 42)
        #expect(encodedMulti[4] == 0x02 && encodedMulti[5] == 0x24)
        #expect(encodedMulti[6] == 10) // "NetBootSP0"
        #expect(encodedMulti[7 + 10 + 4] == 0x02) // mandatory kFPLongName after 4B dirID
        #expect(MacNCAFPPath.parse(encodedMulti) == multi)
    }

    @Test("Multi-chunk BSDP Option 43 replies (>255B) split strictly on complete sub-option boundaries for Startup Disk 9.2.6")
    func testMultiChunkOption43BoundarySplitting() throws {
        // 15 images with 24-byte names -> ~450 bytes of sub-option 9 data (requires multiple Option 43 chunks)
        let images = (1...15).map { idx in
            NetBootAdvertisedImage(
                id: BSDPImageID(index: UInt16(idx), kind: .macOS9),
                name: "Mac OS 9.2.2 Lab Image \(idx < 10 ? "0\(idx)" : "\(idx)")",
                booterTFTPPath: "Img\(idx).nbi/Mac OS ROM",
                systemImageRelativePath: "Img\(idx).nbi/NetBoot HD.img",
                isDefault: idx == 1
            )
        }
        var responder = NetBootProtocolResponder(
            serverIP: NetBootIPv4(192, 168, 1, 42),
            images: images
        )
        let mac = NetBootMACAddress(string: "00:0a:95:42:18:f0")!
        let listReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0x5566_7788,
            ciaddr: NetBootIPv4(192, 168, 1, 118),
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.inform.rawValue])),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/ppc/PowerMac3,1".utf8)),
                DHCPRawOption(
                    code: .vendorSpecificInformation,
                    value: BSDPOptions(messageType: .list, version: BOOTPConstants.bsdpVersion1_1).encode()
                ),
            ]
        )
        let reply = try #require(responder.handleRequest(listReq) { m, _ in
            NetBootShadowReplyInfo(shadowFileRelativePath: "client-\(m.compactHex)/shadow.img", machineName: "Mac")
        })

        // Encode to wire bytes and re-parse, inspecting EACH raw Option 43 TLV independently
        let wire = reply.packet.encode()
        let reparsed = try BOOTPPacket.parse(wire)
        let rawOpt43Chunks = reparsed.options.filter { $0.code == DHCPOptionCode.vendorSpecificInformation.rawValue }
        #expect(rawOpt43Chunks.count >= 2)

        // Simulate Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174` line 77 -> `FUN_1001a278`):
        // EVERY individual Option 43 chunk MUST be <= 255B and parse cleanly WITHOUT pre-concatenation!
        var collectedIndependently: [BSDPImageListEntry] = []
        for chunk in rawOpt43Chunks {
            #expect(chunk.value.count <= 255)
            let parsedChunk = try BSDPOptions.parse(chunk.value)
            collectedIndependently.append(contentsOf: parsedChunk.bootImageList)
        }
        let expectedEntries = images.map { BSDPImageListEntry(imageID: $0.id, name: $0.name) }
        #expect(collectedIndependently == expectedEntries)

        // RFC 3396 concatenation MUST also yield the exact same complete list
        let combinedBSDP = try BSDPOptions.parse(try #require(reparsed.optionValue(.vendorSpecificInformation)))
        #expect(combinedBSDP.bootImageList == expectedEntries)

        // A client that takes 576 bytes at most gets fewer images, and the default one first.
        var small = listReq
        small.options.append(DHCPRawOption(code: .maxMessageSize, value: Data([0x02, 0x40])))
        let smallReply = try #require(responder.handleRequest(small) { _, _ in
            NetBootShadowReplyInfo(shadowFileRelativePath: "client/shadow.img", machineName: "Mac")
        })
        #expect(smallReply.packet.encode().count <= 576 - 28)
        let smallList = try BSDPOptions.parse(try #require(smallReply.packet.optionValue(.vendorSpecificInformation))).bootImageList
        #expect(smallList.first == expectedEntries.first)
        #expect((2..<15).contains(smallList.count))

        // Also verify BOOTPPacket.encode() splits a single manually constructed >255B Option 43 TLV on sub-option boundaries
        let manualPacket = BOOTPPacket(
            op: .bootReply,
            xid: 0x9999_0001,
            chaddr: Data(mac.bytes),
            options: [
                DHCPRawOption(
                    code: .vendorSpecificInformation,
                    value: BSDPOptions(messageType: .list, bootImageList: expectedEntries).encode()
                )
            ]
        )
        let reparsedManual = try BOOTPPacket.parse(manualPacket.encode())
        let manualChunks = reparsedManual.options.filter { $0.code == DHCPOptionCode.vendorSpecificInformation.rawValue }
        #expect(manualChunks.count >= 2)
        var manualCollected: [BSDPImageListEntry] = []
        for chunk in manualChunks {
            #expect(chunk.value.count <= 255)
            manualCollected.append(contentsOf: try BSDPOptions.parse(chunk.value).bootImageList)
        }
        #expect(manualCollected == expectedEntries)
    }

    @Test("NetBoot 1.0 macnc TOP-LEVEL DHCP options 230–239 round-trip and MAC reservation filtering")
    func testNetBoot1MacNCAndReservations() throws {
        // 1. Round-trip ALL top-level DHCP options 230..239 through BOOTPPacket (NEVER inside Option 43!)
        let macNCOpts = MacNCOptions(
            serverVersion: 0x0000_0000,
            serverInfo: "AfterTalk NetBoot",
            userName: "macnc000",
            password: "testing2",
            bootImagePath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootImages",
                directoryID: 2,
                pathComponents: ["MacOS86.nbi", "NetBoot HD.img"]
            ),
            privateImagePath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootImages",
                directoryID: 2,
                pathComponents: ["MacOS86.nbi", "Applications HD.img"]
            ),
            vmFilePath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootClients",
                directoryID: 2,
                pathComponents: ["client-0005028a14c2", "vm.img"]
            ),
            machineName: "NetBoot-8A14C2",
            shadowBootImagePath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootClients",
                directoryID: 2,
                pathComponents: ["client-0005028a14c2", "shadow.img"]
            ),
            shadowPrivateImagePath: MacNCAFPPath(
                serverIP: NetBootIPv4(192, 168, 1, 42),
                serverPort: 548,
                volumeName: "NetBootClients",
                directoryID: 2,
                pathComponents: ["client-0005028a14c2", "private-shadow.img"]
            )
        )
        let reservedMAC = NetBootMACAddress(string: "00:05:02:8a:14:c2")!
        let roundTripPkt = BOOTPPacket(
            op: .bootReply,
            xid: 0x0102_0300,
            chaddr: Data(reservedMAC.bytes),
            options: macNCOpts.encodeOptions()
        )
        let decodedRoundTripPkt = try BOOTPPacket.parse(roundTripPkt.encode())
        #expect(decodedRoundTripPkt.optionValue(.vendorSpecificInformation) == nil) // NEVER inside Option 43!
        for tag in MacNCTag.allCases {
            #expect(decodedRoundTripPkt.optionValue(tag) != nil)
        }
        #expect(decodedRoundTripPkt.macNCOptions == macNCOpts)

        // 2. Responder filtering: NetBoot 1.0 disabled by default
        let unreservedMAC = NetBootMACAddress(string: "00:05:02:8a:14:c3")!
        let img = NetBootAdvertisedImage(
            id: BSDPImageID(index: 1, kind: .macOS9),
            name: "Mac OS 8.6",
            booterTFTPPath: "MacOS86.nbi/Mac OS ROM",
            systemImageRelativePath: "MacOS86.nbi/NetBoot HD.img",
            privateImageRelativePath: "MacOS86.nbi/Applications HD.img",
            isDefault: true
        )
        let shadowProvider: (NetBootMACAddress, NetBootAdvertisedImage) -> NetBootShadowReplyInfo = { m, _ in
            NetBootShadowReplyInfo(
                shadowFileRelativePath: "client-\(m.compactHex)/shadow.img",
                machineName: "NetBoot-\(m.shortSuffix)",
                afpUsername: "netboot",
                afpPassword: "netboot"
            )
        }

        // NetBoot 1.0 client sends Option 60 "macnc" and top-level tag 230 (`DHCP_TAG_SERVER_VERS`)
        let bootpReq = BOOTPPacket(
            op: .bootRequest,
            xid: 0x0102_0304,
            chaddr: Data(reservedMAC.bytes),
            options: [DHCPRawOption(code: .vendorClassIdentifier, value: Data("macnc".utf8))]
                + MacNCOptions(serverVersion: 0).encodeOptions()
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
        // CRITICAL: tags 230–239 are TOP-LEVEL DHCP options, NEVER inside Option 43!
        #expect(reply.packet.optionValue(.vendorSpecificInformation) == nil)
        let replyMacNC = try BOOTPPacket.parse(reply.packet.encode()).macNCOptions
        #expect(replyMacNC.serverVersion == 0)
        #expect(replyMacNC.serverInfo == "AfterTalk")
        #expect(replyMacNC.userName == "netboot")
        #expect(replyMacNC.password == "netboot")
        #expect(replyMacNC.bootImagePath?.volumeName == "NetBootImages")
        #expect(replyMacNC.bootImagePath?.pathComponents == ["MacOS86.nbi", "NetBoot HD.img"])
        #expect(replyMacNC.privateImagePath?.pathComponents == ["MacOS86.nbi", "Applications HD.img"])
        #expect(replyMacNC.machineName == "NetBoot-8A14C2")
        #expect(replyMacNC.shadowBootImagePath?.volumeName == "NetBootClients")
        #expect(replyMacNC.shadowBootImagePath?.pathComponents == ["client-0005028a14c2", "shadow.img"])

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

    @Test("NetBoot 1.0 CIDR mask conversion, range split/join, and reservation list serialization")
    func testNetBoot1CIDRRangeAndReservationHelpers() {
        #expect(NetBootIPv4(cidrPrefixLength: 24) == NetBootIPv4(255, 255, 255, 0))
        #expect(NetBootIPv4(cidrPrefixLength: 16) == NetBootIPv4(255, 255, 0, 0))
        #expect(NetBootIPv4(cidrPrefixLength: 8) == NetBootIPv4(255, 0, 0, 0))
        #expect(NetBootIPv4(cidrPrefixLength: 30) == NetBootIPv4(255, 255, 255, 252))
        #expect(NetBootIPv4(cidrPrefixLength: 33) == nil)
        #expect(NetBootIPv4(255, 255, 255, 0).cidrPrefixLength == 24)
        #expect(NetBootIPv4(255, 255, 254, 0).cidrPrefixLength == 23)
        #expect(NetBootIPv4(255, 0, 255, 0).cidrPrefixLength == nil)

        let split = NetBoot1IPRange.splitRangeText("172.29.84.200-172.29.84.219")
        #expect(split.start == "172.29.84.200")
        #expect(split.end == "172.29.84.219")
        #expect(NetBoot1IPRange.joinRangeText(start: split.start, end: split.end) == "172.29.84.200-172.29.84.219")
        #expect(NetBoot1IPRange.joinRangeText(start: "", end: "") == "")

        let parsed = NetBoot1StaticReservationEntry.parseList(
            "00:05:02:8A:14:C2=172.29.84.201, 00:0a:95:42:18:f0=172.29.84.202"
        )
        #expect(parsed == [
            NetBoot1StaticReservationEntry(mac: "00:05:02:8a:14:c2", ip: "172.29.84.201"),
            NetBoot1StaticReservationEntry(mac: "00:0a:95:42:18:f0", ip: "172.29.84.202"),
        ])
        #expect(NetBoot1StaticReservationEntry.pairs(in: " a=b ;\r\n, c ") == ["a=b", "c"])
        #expect(NetBoot1StaticReservationEntry.reservation(from: "00:05:02:8a:14:c2") == nil)
        #expect(
            NetBoot1StaticReservationEntry.formatList(parsed)
                == "00:05:02:8a:14:c2=172.29.84.201, 00:0a:95:42:18:f0=172.29.84.202"
        )
    }
}

// MARK: - 4. BSDPServer Loopback UDP, Image Discovery & Shadow Provisioning Tests

private final class LoopbackUDPBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?
    private var timeoutTask: Scheduled<Void>?
    init(_ continuation: CheckedContinuation<Data, any Error>) { self.continuation = continuation }
    func setTimeoutTask(_ task: Scheduled<Void>) {
        lock.lock()
        if continuation == nil {
            lock.unlock()
            task.cancel()
        } else {
            timeoutTask = task
            lock.unlock()
        }
    }
    func finish(_ result: Result<Data, any Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        let t = timeoutTask
        timeoutTask = nil
        lock.unlock()
        t?.cancel()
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
            context.close(promise: nil)
        }
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        box.finish(.failure(error))
        context.close(promise: nil)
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

        // Provision sparse shadow when no template exists and verify HFS type `'dimg'` is stamped
        let mac2 = NetBootMACAddress(string: "00:0a:95:dd:ee:ff")!
        let alloc2 = try await manager.provisionShadowImage(forClientMAC: mac2, image: nil)
        #expect(alloc2.freshlyCreated)
        let attrs = try FileManager.default.attributesOfItem(atPath: alloc2.fileURL.path)
        #expect((attrs[.size] as? NSNumber)?.uint64Value == 8192)
        let shadowFinderInfo = try #require(MetadataPreserver.getFinderInfo(at: alloc2.fileURL.path))
        #expect(shadowFinderInfo.fileType == ClassicMacFormats.FourCharCode("dimg"))
        #expect(shadowFinderInfo.creator == ClassicMacFormats.FourCharCode("ddsk"))

        // Verify AFP LocalFilesystemVolume reports HFS File Type `'dimg'` (0x64696D67) for BOTH
        // a shared read-only `.img` (without on-disk xattrs) AND a per-client shadow `.img`!
        let roVol = LocalFilesystemVolume(
            name: "NetBootImages",
            volumeID: 1,
            rootPath: tmpRoot,
            readOnly: true,
            synthesizeDiskImageFinderInfo: true
        )
        let nbiInfo = try await roVol.getFileDirParams(directoryID: 2, path: "MacOS922.nbi")
        let sharedImgInfo = try await roVol.getFileDirParams(directoryID: nbiInfo.nodeID, path: "NetBoot HD.img")
        #expect(FinderInfo(data: sharedImgInfo.finderInfo).fileType == ClassicMacFormats.FourCharCode("dimg"))

        let rwVol = LocalFilesystemVolume(
            name: "NetBootClients",
            volumeID: 2,
            rootPath: await manager.clientsDirectory,
            readOnly: false,
            synthesizeDiskImageFinderInfo: true
        )
        let clientDirInfo = try await rwVol.getFileDirParams(directoryID: 2, path: "client-000a95ddeeff")
        let shadowImgInfo = try await rwVol.getFileDirParams(directoryID: clientDirInfo.nodeID, path: "shadow.img")
        #expect(FinderInfo(data: shadowImgInfo.finderInfo).fileType == ClassicMacFormats.FourCharCode("dimg"))
    }

    @Test("Official MacOS92Default.nbi (SharedImage, PrivateImage, Type=Classic) and alphabetical fallback never pick Applications HD.img")
    func testClassicNBISharedPrivateImageAndFallback() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-nbi-classic-\(UUID().uuidString)", isDirectory: true)
        let officialNBI = tmpRoot.appendingPathComponent("MacOS92Default.nbi", isDirectory: true)
        let plainFolder = tmpRoot.appendingPathComponent("MacOS9Plain", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        try FileManager.default.createDirectory(at: officialNBI, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plainFolder, withIntermediateDirectories: true)

        // 1. Official Apple MacOS92Default.nbi schema (`NetBoot9.dmg` SHA-256 61dc1823...):
        // Uses `Type = "Classic"`, `SharedImage`, `PrivateImage`, `BootFile`, `Index = 100` — NO `RootPath`, NO `Kind`!
        try Data(repeating: 0x52, count: 1024).write(to: officialNBI.appendingPathComponent("Mac OS ROM"))
        try Data(repeating: 0x41, count: 2048).write(to: officialNBI.appendingPathComponent("Applications HD.img"))
        try Data(repeating: 0x4E, count: 4096).write(to: officialNBI.appendingPathComponent("NetBoot HD.img"))
        let classicPlist: [String: Any] = [
            "Name": "Mac OS 9.2.2 Default",
            "Type": "Classic",
            "Index": 100,
            "IsEnabled": true,
            "IsDefault": true,
            "BootFile": "Mac OS ROM",
            "SharedImage": "NetBoot HD.img",
            "PrivateImage": "Applications HD.img",
            "Architectures": ["ppc"],
        ]
        try PropertyListSerialization.data(fromPropertyList: classicPlist, format: .xml, options: 0)
            .write(to: officialNBI.appendingPathComponent("NBImageInfo.plist"))

        // 2. Plain folder without NBImageInfo.plist containing both "Applications HD.img" and "NetBoot HD.img"
        // ("Applications HD.img" sorts alphabetically BEFORE "NetBoot HD.img"!)
        try Data(repeating: 0x52, count: 1024).write(to: plainFolder.appendingPathComponent("Mac OS ROM"))
        try Data(repeating: 0x41, count: 2048).write(to: plainFolder.appendingPathComponent("Applications HD.img"))
        try Data(repeating: 0x4E, count: 4096).write(to: plainFolder.appendingPathComponent("NetBoot HD.img"))

        let manager = NetBootImageManager(imagesDirectory: tmpRoot)
        let discovered = await manager.discoverImages()
        #expect(discovered.count == 2)

        let official = try #require(discovered.first(where: { $0.folderName == "MacOS92Default.nbi" }))
        #expect(official.id == BSDPImageID(index: 100, kind: .macOS9, isInstall: false))
        #expect(official.systemImageRelativePath == "MacOS92Default.nbi/NetBoot HD.img")
        #expect(official.privateImageRelativePath == "MacOS92Default.nbi/Applications HD.img")
        #expect(official.advertisedImage.privateImageRelativePath == "MacOS92Default.nbi/Applications HD.img")

        let plain = try #require(discovered.first(where: { $0.folderName == "MacOS9Plain" }))
        #expect(plain.systemImageRelativePath == "MacOS9Plain/NetBoot HD.img")
        #expect(plain.privateImageRelativePath == "MacOS9Plain/Applications HD.img")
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

        let firstImage = try #require(snap.images.first)

        // A second server on the same port is refused, and does not take requests away from this one.
        let rival = TFTPServer(configuration: TFTPServerConfiguration(host: "127.0.0.1", port: tftpPort, rootDirectory: tmpRoot))
        await #expect(throws: (any Error).self) { _ = try await rival.start() }

        // 1. Send real UDP BSDP packets with sub-option 5 replyPort to an ephemeral client UDP socket
        func ask(_ type: BSDPMessageType, _ mac: NetBootMACAddress) async throws -> BOOTPPacket {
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
                                            messageType: type,
                                            version: BOOTPConstants.bsdpVersion1_1,
                                            serverIdentifier: serverIP,
                                            replyPort: clientPort,
                                            selectedBootImageID: type == .select ? firstImage.id : nil
                                        ).encode()
                                    ),
                                ]
                            )
                            let wire = req.encode()
                            var buf = ch.allocator.buffer(capacity: wire.count)
                            buf.writeBytes(wire)
                            let target = try! SocketAddress(ipAddress: "127.0.0.1", port: Int(bsdpPort))
                            ch.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: buf), promise: nil)

                            let timeout = ch.eventLoop.scheduleTask(in: .seconds(10)) {
                                box.finish(.failure(TFTPClientError.timeout))
                                ch.close(promise: nil)
                            }
                            box.setTimeoutTask(timeout)
                        }
                    }
            }
            try? await group.shutdownGracefully()
            return try BOOTPPacket.parse(replyData)
        }
        let mac = try #require(NetBootMACAddress(string: "00:0a:95:12:34:56"))
        // Asking for the list of images makes nothing on disk.
        #expect(try await ask(.list, mac).op == .bootReply)
        #expect(!FileManager.default.fileExists(atPath: tmpRoot.appendingPathComponent("NetBootClients/client-000a95123456").path))
        let bsdpReply = try await ask(.select, mac)
        #expect(bsdpReply.op == .bootReply)
        #expect(bsdpReply.xid == 0xCAFE_BABE)
        #expect(bsdpReply.yiaddr == .zero) // ProxyDHCP invariant!
        #expect(bsdpReply.file == "MacOS9/Mac OS ROM")
        #expect(bsdpReply.rootPath == nil) // Classic Mac OS 9 uses top-level tags 230–239, NOT Option 17!

        // Verify Classic Mac OS 9 top-level DHCP options `230, 232, 233, 234, 237, 238` in BSDP SELECT ACK
        let replyMacNC = bsdpReply.macNCOptions
        #expect(replyMacNC.serverVersion == 0)
        // Each client gets its own random login, never the shared default.
        #expect(replyMacNC.userName == "netboot-000a95123456")
        #expect(replyMacNC.password?.count == 8)
        #expect(replyMacNC.password != BOOTPConstants.defaultNetBootAFPPassword)
        #expect(replyMacNC.bootImagePath == MacNCAFPPath(
            serverIP: serverIP,
            serverPort: afpPort,
            volumeName: "NetBootImages",
            directoryID: 2,
            pathType: 0x02,
            pathComponents: ["MacOS9", "System.img"]
        ))
        #expect(replyMacNC.machineName == "NetBoot-123456")
        #expect(replyMacNC.shadowBootImagePath == MacNCAFPPath(
            serverIP: serverIP,
            serverPort: afpPort,
            volumeName: "NetBootClients-000a95123456",
            directoryID: 2,
            pathType: 0x02,
            pathComponents: ["shadow.img"]
        ))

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

        // 3. Verify per-client shadow image was provisioned automatically on disk with HFS type `'dimg'`!
        let shadowPath = tmpRoot
            .appendingPathComponent("NetBootClients/client-000a95123456/shadow.img")
        #expect(FileManager.default.fileExists(atPath: shadowPath.path))
        let shadowFI = try #require(MetadataPreserver.getFinderInfo(at: shadowPath.path))
        #expect(shadowFI.fileType == ClassicMacFormats.FourCharCode("dimg"))

        // 4. Perform a real TCP/DSI `.LANDisk`-style AFP handshake against the live NetBoot AFPServer:
        //    DSIOpenSession -> FPLogin("AFP2.2", "Cleartxt Passwrd", tag232, tag233) ->
        //    FPOpenVol + FPOpenFork + FPGetForkParms(0x0020) on BOTH shared `System.img` AND `shadow.img`!
        let afpCheck = try await verifyLANDiskAFPLoginAndDimgType(
            host: "127.0.0.1",
            port: afpPort,
            username: try #require(replyMacNC.userName),
            password: try #require(replyMacNC.password),
            sharedVolume: try #require(replyMacNC.bootImagePath?.volumeName),
            sharedPath: try #require(replyMacNC.bootImagePath?.pathComponents),
            shadowVolume: try #require(replyMacNC.shadowBootImagePath?.volumeName),
            shadowPath: try #require(replyMacNC.shadowBootImagePath?.pathComponents)
        )
        #expect(afpCheck.sharedFileType == ClassicMacFormats.FourCharCode("dimg"))
        #expect(afpCheck.shadowFileType == ClassicMacFormats.FourCharCode("dimg"))

        // 5. A second client gets another login, and the first client's login cannot open its
        //    shadow image, nor reach the clients folder through the boot images volume.
        let otherMacNC = try await ask(.select, try #require(NetBootMACAddress(string: "00:0a:95:65:43:21"))).macNCOptions
        #expect(otherMacNC.userName == "netboot-000a95654321")
        #expect(otherMacNC.password != replyMacNC.password)
        let otherShadow = try #require(otherMacNC.shadowBootImagePath)
        let sharedVolume = try #require(replyMacNC.bootImagePath?.volumeName)
        let sharedPath = try #require(replyMacNC.bootImagePath?.pathComponents)
        await #expect(throws: (any Error).self) {
            try await verifyLANDiskAFPLoginAndDimgType(
                host: "127.0.0.1", port: afpPort,
                username: try #require(replyMacNC.userName), password: try #require(replyMacNC.password),
                sharedVolume: sharedVolume, sharedPath: sharedPath,
                shadowVolume: otherShadow.volumeName, shadowPath: otherShadow.pathComponents
            )
        }
        await #expect(throws: (any Error).self) {
            try await verifyLANDiskAFPLoginAndDimgType(
                host: "127.0.0.1", port: afpPort,
                username: try #require(replyMacNC.userName), password: try #require(replyMacNC.password),
                sharedVolume: sharedVolume, sharedPath: sharedPath,
                shadowVolume: sharedVolume, shadowPath: ["NetBootClients", "client-000a95654321", "shadow.img"]
            )
        }
        // The old shared login no longer opens anything.
        await #expect(throws: (any Error).self) {
            try await verifyLANDiskAFPLoginAndDimgType(
                host: "127.0.0.1", port: afpPort,
                username: BOOTPConstants.defaultNetBootAFPUsername, password: BOOTPConstants.defaultNetBootAFPPassword,
                sharedVolume: sharedVolume, sharedPath: sharedPath,
                shadowVolume: otherShadow.volumeName, shadowPath: otherShadow.pathComponents
            )
        }

        await coordinator.stop()
    }
}

// MARK: - Minimal `.LANDisk`-style DSI/AFP Probe Helper for End-to-End Verification

private final class DSITCPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var waiter: CheckedContinuation<Data, any Error>?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        var toResume: (CheckedContinuation<Data, any Error>, Data)?
        lock.lock()
        buffer.append(contentsOf: bytes)
        if buffer.count >= 16 {
            let bodyLen = Int(buffer[8]) << 24 | Int(buffer[9]) << 16 | Int(buffer[10]) << 8 | Int(buffer[11])
            if buffer.count >= 16 + bodyLen, let cont = waiter {
                let frame = Data(buffer[0..<(16 + bodyLen)])
                buffer.removeFirst(16 + bodyLen)
                waiter = nil
                toResume = (cont, frame)
            }
        }
        lock.unlock()
        toResume?.0.resume(returning: toResume!.1)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        lock.lock()
        let cont = waiter
        waiter = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }

    func nextFrame() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if buffer.count >= 16 {
                let bodyLen = Int(buffer[8]) << 24 | Int(buffer[9]) << 16 | Int(buffer[10]) << 8 | Int(buffer[11])
                if buffer.count >= 16 + bodyLen {
                    let frame = Data(buffer[0..<(16 + bodyLen)])
                    buffer.removeFirst(16 + bodyLen)
                    lock.unlock()
                    cont.resume(returning: frame)
                    return
                }
            }
            waiter = cont
            lock.unlock()
        }
    }
}

/// An AFP command of the probe was refused with `code`.
private struct AFPProbeError: Error {
    let code: Int32
}

/// Exercise the exact `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`, `.OpenImageFile @ 0x10001f08`,
/// `.afp_get_filetype @ 0x1000318c`) TCP/DSI AFP sequence against the live NetBoot AFP server.
private func verifyLANDiskAFPLoginAndDimgType(
    host: String,
    port: UInt16,
    username: String,
    password: String,
    sharedVolume: String,
    sharedPath: [String],
    shadowVolume: String,
    shadowPath: [String]
) async throws -> (sharedFileType: ClassicMacFormats.FourCharCode, shadowFileType: ClassicMacFormats.FourCharCode) {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    let handler = DSITCPClientHandler()
    let channel: any Channel
    do {
        channel = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(handler) }
            .connect(host: host, port: Int(port))
            .get()
    } catch {
        try? await group.shutdownGracefully()
        throw error
    }

    var reqID: UInt16 = 1
    func sendDSI(command: UInt8, payload: Data) async throws -> (errorCode: Int32, payload: Data) {
        let id = reqID
        reqID &+= 1
        var frame = Data(capacity: 16 + payload.count)
        frame.append(0x00) // DSI Request
        frame.append(command)
        frame.append(UInt8((id >> 8) & 0xFF))
        frame.append(UInt8(id & 0xFF))
        frame.append(contentsOf: [0, 0, 0, 0]) // errorCode / dataOffset = 0
        let len = UInt32(payload.count)
        frame.append(UInt8((len >> 24) & 0xFF))
        frame.append(UInt8((len >> 16) & 0xFF))
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
        frame.append(contentsOf: [0, 0, 0, 0]) // reserved
        frame.append(payload)

        var buf = channel.allocator.buffer(capacity: frame.count)
        buf.writeBytes(frame)
        try await channel.writeAndFlush(buf).get()

        let reply = try await handler.nextFrame()
        let err = Int32(bitPattern:
            (UInt32(reply[4]) << 24) | (UInt32(reply[5]) << 16) | (UInt32(reply[6]) << 8) | UInt32(reply[7])
        )
        return (err, Data(reply.dropFirst(16)))
    }

    func pascal(_ str: String) -> Data {
        let b = Array(str.utf8.prefix(255))
        return Data([UInt8(b.count)] + b)
    }

    do {
        // 1. DSIOpenSession (cmd=4)
        let openSess = try await sendDSI(command: 4, payload: Data([0x01, 0x04, 0x00, 0x00, 0x80, 0x00]))
        guard openSess.errorCode == 0 else { throw AFPProbeError(code: openSess.errorCode) }

        // 2. FPLogin (0x12): AFP2.2 + "Cleartxt Passwrd" + user + even pad + 8B zero-padded password
        var loginCmd = Data([0x12])
        loginCmd.append(pascal("AFP2.2"))
        loginCmd.append(pascal("Cleartxt Passwrd"))
        loginCmd.append(pascal(username))
        if loginCmd.count % 2 != 0 { loginCmd.append(0x00) }
        var pass8 = Array(password.utf8.prefix(8))
        while pass8.count < 8 { pass8.append(0x00) }
        loginCmd.append(contentsOf: pass8)
        let loginReply = try await sendDSI(command: 2, payload: loginCmd)
        guard loginReply.errorCode == 0 else { throw AFPProbeError(code: loginReply.errorCode) }

        func openAndCheckFileType(volume: String, pathComponents: [String], accessMode: UInt16) async throws -> ClassicMacFormats.FourCharCode {
            // FPOpenVol (0x18): pad + bitmap(0x0020 = volID) + volName Pascal string
            var openVolCmd = Data([0x18, 0x00, 0x00, 0x20])
            openVolCmd.append(pascal(volume))
            let volReply = try await sendDSI(command: 2, payload: openVolCmd)
            guard volReply.errorCode == 0 else { throw AFPProbeError(code: volReply.errorCode) }
            try #require(volReply.payload.count >= 4)
            // Reply: bitmap(2B) + volID(2B)
            let volBytes = Array(volReply.payload)
            let volID = (UInt16(volBytes[2]) << 8) | UInt16(volBytes[3])

            // FPOpenFork (0x1A): flag(0x00 data fork) + volID(2) + dirID(4=2) + bitmap(2=0) + mode(2) + pathType(0x02) + NUL-sep path
            var openForkCmd = Data([0x1A, 0x00])
            openForkCmd.append(UInt8((volID >> 8) & 0xFF))
            openForkCmd.append(UInt8(volID & 0xFF))
            openForkCmd.append(contentsOf: [0x00, 0x00, 0x00, 0x02]) // dirID = 2
            openForkCmd.append(contentsOf: [0x00, 0x00])             // bitmap = 0
            openForkCmd.append(UInt8((accessMode >> 8) & 0xFF))
            openForkCmd.append(UInt8(accessMode & 0xFF))
            openForkCmd.append(0x02)                                 // kFPLongName
            var pathBytes: [UInt8] = []
            for (idx, comp) in pathComponents.enumerated() {
                if idx > 0 { pathBytes.append(0x00) }
                pathBytes.append(contentsOf: comp.utf8)
            }
            openForkCmd.append(UInt8(pathBytes.count))
            openForkCmd.append(contentsOf: pathBytes)
            let forkReply = try await sendDSI(command: 2, payload: openForkCmd)
            guard forkReply.errorCode == 0 else { throw AFPProbeError(code: forkReply.errorCode) }
            try #require(forkReply.payload.count >= 4)
            let forkBytes = Array(forkReply.payload)
            let forkRef = (UInt16(forkBytes[2]) << 8) | UInt16(forkBytes[3])

            // FPGetForkParms (0x0E): pad + forkRef(2) + bitmap(0x0020 = FinderInfo)
            let getParmsCmd = Data([
                0x0E, 0x00,
                UInt8((forkRef >> 8) & 0xFF), UInt8(forkRef & 0xFF),
                0x00, 0x20,
            ])
            let parmsReply = try await sendDSI(command: 2, payload: getParmsCmd)
            guard parmsReply.errorCode == 0 else { throw AFPProbeError(code: parmsReply.errorCode) }
            try #require(parmsReply.payload.count >= 34)
            // Reply: bitmap(2B) + FinderInfo(32B); first 4 bytes of FinderInfo are HFS File Type!
            let finderInfo = Data(Array(parmsReply.payload)[2..<34])
            return FinderInfo(data: finderInfo).fileType
        }

        let sharedType = try await openAndCheckFileType(volume: sharedVolume, pathComponents: sharedPath, accessMode: 0x0001)
        let shadowType = try await openAndCheckFileType(volume: shadowVolume, pathComponents: shadowPath, accessMode: 0x0003)
        try? await channel.close().get()
        try? await group.shutdownGracefully()
        return (sharedType, shadowType)
    } catch {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
        throw error
    }
}
