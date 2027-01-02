// NetworkChoiceTests.swift
// AfterTalkCLITests
//
// Which network a command uses, and what it says about archives and disk images that it can't read whole.

#if !os(WASI)

import AppleTalkCore
import AppleTalkRouter
import ClassicMacArchives
import Foundation
import Shared
import TestSupport
import Testing
import Utilities
@testable import AfterTalkCLI

@Suite("aft: the network that a person means")
struct NetworkChoiceTests {
    @Test("Names and addresses of Macs mean AppleTalk", arguments: [
        "Mac9", "Mac9:AFPServer", "Mac9:AFPServer@*", "Mac9:AFPServer:Sales", "Mac OS 8.1 Server", "old.mac@*",
        "65280.128", "65280.128.250",
    ])
    func appleTalk(target: String) {
        #expect(NetworkInterfaces.isAppleTalkTarget(target))
    }

    @Test("Host names and IP addresses mean TCP/IP", arguments: [
        "localhost", "mac9.local", "mac9:548", "192.168.1.5", "192.168.1.5:548", "::1", "fe80::1%en0", "[::1]:548",
        "afp://mac9", "",
    ])
    func tcp(target: String) {
        #expect(!NetworkInterfaces.isAppleTalkTarget(target))
    }

    @Test("Dial-in callers are bridged to the network that the options name")
    func dialInBridge() throws {
        func port(_ transport: NetworkTransport) -> RouterPortConfig? { DialInCLIOptions.bridgePortConfig(for: transport) }
        #expect(port(.tcp(host: "mac", port: 548)) == nil)
        #expect(port(.appleTalk(EtherTalkLink(interface: "en0")))?.kind == .etherTalk)
        #expect(port(.appleTalk(EtherTalkLink(interface: "udp://127.0.0.1:15000")))?.kind == .udpEthernet)
        let multicast = try #require(port(.appleTalk(LToUDPLink(group: "239.1.2.3", port: 1999))))
        #expect(multicast.kind == .ltoUDP)
        #expect(multicast.interface == "239.1.2.3:1999")
        #expect(port(.appleTalk(TashTalkLink(device: "/dev/ttyUSB0")))?.interface == "/dev/ttyUSB0")
        let tunnel = try #require(port(.appleTalk(AURPLink(peerHost: "10.0.0.1", peerPort: 388, localPort: 389))))
        #expect(tunnel.interface == "10.0.0.1:388")
        #expect(tunnel.localPort == 389)
        #expect([multicast, tunnel].allSatisfy { $0.seedMode == .nonSeed })
    }

    @Test("Dial-in callers can't be bridged to TCP")
    func dialInOverTCP() async throws {
        let computer = try AftComputer("dial-in")
        defer { computer.remove() }
        let refused = try await computer.aft(
            ["talk", "--transport", "tcp", "arap", "--tcp-port", "\(try unusedPort())"], timeout: .seconds(20)
        )
        #expect(refused.exitCode == 64, "\(refused)")
    }
}

@Suite("aft: incomplete archives and images with a hidden volume", .timeLimit(.minutes(3)))
struct IncompleteArchiveTests {
    private static func bytes(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// A StuffIt 5 archive of uncompressed files, as docs/reverse-engineering/08-archives-media.md describes it.
    private static func stuffIt5(_ names: [String]) -> Data {
        func put(_ data: inout Data, _ offset: Int, _ bytes: [UInt8]) {
            data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        var archive = Data("StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n".utf8)
        archive.append(contentsOf: [0x1A, 0, 5, 0] + bytes(0, 4) + bytes(100, 4))
        archive.append(contentsOf: [0, UInt8(names.count)] + bytes(100, 4) + [0, 0])
        for (index, name) in names.enumerated() {
            let content = Data(repeating: 0x41, count: 200), headerSize = 48 + name.utf8.count
            var header = Data(count: headerSize)
            put(&header, 0, bytes(0xA5A5_A5A5, 4))
            header[4] = 1
            header[7] = UInt8(headerSize)
            if index + 1 < names.count { put(&header, 22, bytes(archive.count + headerSize + 36 + 200, 4)) }
            header[31] = UInt8(name.utf8.count)
            put(&header, 34, bytes(200, 4) + bytes(200, 4))
            put(&header, 42, bytes(Int(ClassicMacCRC.ibm(content)), 2))
            put(&header, 48, Array(name.utf8))
            put(&header, 32, bytes(Int(ClassicMacCRC.ibm(header)), 2))
            archive.append(header + Data(count: 36) + content)
        }
        put(&archive, 84, bytes(archive.count, 4))
        put(&archive, 98, bytes(Int(ClassicMacCRC.ibm(archive.subdata(in: 0..<100))), 2))
        return archive
    }

    @Test("An archive that was cut off is unpacked as far as possible, and reported as incomplete")
    func cutArchive() async throws {
        let computer = try AftComputer("cut-archive")
        defer { computer.remove() }
        let archive = Self.stuffIt5(["one", "two", "three"])
        try archive.write(to: computer.home.appendingPathComponent("whole.sit"))
        // The first file, and the second one's header.
        try archive.prefix(387).write(to: computer.home.appendingPathComponent("cut.sit"))

        let whole = try await computer.aft(["mac", "decode", "whole.sit", "--output-dir", "Whole"])
        #expect(whole.exitCode == 0, "\(whole)")
        let cut = try await computer.aft(["mac", "decode", "cut.sit", "--output-dir", "Cut"])
        #expect(cut.exitCode != 0, "\(cut)")
        #expect(cut.errorOutput.contains("files are missing"), "\(cut)")
        #expect(FileManager.default.fileExists(atPath: computer.home.appendingPathComponent("Cut/one").path))
        let listing = try await computer.aft(["mac", "inspect", "cut.sit"])
        #expect(listing.output.contains("files are missing"), "\(listing)")
    }

    @Test("`mac decode` takes the files out of a disk image, but not of one that only surrounds an HFS Plus volume")
    func diskImage() async throws {
        let computer = try AftComputer("decode-image")
        defer { computer.remove() }
        var disk = HFSImageBuilder(volumeName: "Games")
        _ = disk.addFile("Read Me", type: "TEXT", creator: "ttxt", dataFork: Data("hello".utf8))
        var image = disk.build()
        try image.write(to: computer.home.appendingPathComponent("games.dsk"))
        let decoded = try await computer.aft(["mac", "decode", "games.dsk", "--output-dir", "Out"])
        #expect(decoded.exitCode == 0, "\(decoded)")
        let files = FileManager.default.enumerator(atPath: computer.home.appendingPathComponent("Out").path)?.allObjects as? [String]
        #expect(files?.contains { $0.hasSuffix("Read Me") } == true, "\(files ?? [])")

        // drEmbedSigWord, which the volumes of Mac OS 8.1 and later have (Apple Technical Note TN1150, "HFS Wrapper").
        image.replaceSubrange((1024 + 124)..<(1024 + 126), with: [0x48, 0x2B])
        try image.write(to: computer.home.appendingPathComponent("plus.dsk"))
        let refused = try await computer.aft(["mac", "diskimage", "list", "plus.dsk"])
        #expect(refused.exitCode != 0, "\(refused)")
        #expect(refused.errorOutput.contains("HFS+"), "\(refused)")
    }
}

#endif
