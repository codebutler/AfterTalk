// NetBootArchitectureTests.swift
// NetBootServerTests

import Foundation
import Testing
import TestSupport
@testable import NetBootServer
import Utilities

/// Images of Mac OS X can hold a system for PowerPC and for Intel Macs, with a booter for each.
@Suite("NetBoot images for several kinds of Mac")
struct NetBootArchitectureTests {
    private func reply(
        _ type: BSDPMessageType, for architecture: String, image: NetBootAdvertisedImage
    ) -> NetBootResponderReply? {
        var responder = NetBootProtocolResponder(serverIP: NetBootIPv4(10, 0, 0, 1), images: [image])
        let options = [
            DHCPRawOption(code: .dhcpMessageType, value: Data([8])),
            DHCPRawOption(code: .vendorClassIdentifier, value: Data("AAPLBSDPC/\(architecture)/Mac".utf8)),
        ] + BSDPOptions(messageType: type, version: 0x0101, selectedBootImageID: type == .select ? image.id : nil).encodeDHCPOptions()
        return responder.handleRequest(
            BOOTPPacket(op: .bootRequest, xid: 1, ciaddr: NetBootIPv4(10, 0, 0, 9), chaddr: Data([0, 5, 2, 1, 2, 3]), options: options),
            shadowProvider: { _, _ in NetBootShadowReplyInfo(shadowFileRelativePath: "x", machineName: "x") }
        )
    }

    @Test("Each Mac is offered the image, with its own booter", arguments: [["ppc", "i386"], ["i386", "ppc"], ["i386"]])
    func booterForEach(architectures: [String]) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("netboot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("OSX.nbi")
        for name in ["ppc", "i386"] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: bundle.appendingPathComponent("\(name)/booter"))
        }
        try Data("x".utf8).write(to: bundle.appendingPathComponent("NetBoot.dmg"))
        let info: [String: Any] = [
            "Name": "Leopard", "Kind": 1, "Index": 7, "BootFile": "booter", "RootPath": "NetBoot.dmg",
            "IsEnabled": true, "Architectures": architectures,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("NBImageInfo.plist"))

        let image = try #require(await NetBootImageManager(imagesDirectory: folder).discoverImages().first).advertisedImage
        for mac in ["ppc", "i386"] {
            let isOffered = architectures.contains(mac)
            #expect((reply(.list, for: mac, image: image) != nil) == isOffered)
            guard isOffered else { continue }
            #expect(reply(.select, for: mac, image: image)?.packet.file.hasSuffix("\(mac)/booter") == true)
        }
    }
}
