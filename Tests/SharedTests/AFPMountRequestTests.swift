// AFPMountRequestTests.swift
// SharedTests
//
// The address that the Finder extension gets, as `AFPFileSystem.loadResource` reads it.

import Foundation
import AppleTalkCore
@testable import Shared
import Testing

@Suite("Mounting a volume in the Finder")
struct AFPMountRequestTests {
    @Test("TCP and EtherTalk addresses")
    func addresses() throws {
        let tcp = try AFPMountRequest(
            network: .tcp(host: "10.0.0.7", port: 548), address: nil, volumeName: "My Disk", username: "Anna B",
            readOnly: true
        )
        #expect(tcp.url.absoluteString == "aft://Anna%20B@10.0.0.7/My%20Disk?readonly=1")
        #expect(tcp.keychainKey == "10.0.0.7:548")
        let etherTalk = try AFPMountRequest(
            network: .appleTalk(EtherTalkLink(interface: "en0")), address: "65280.12.250", volumeName: "Disk", username: nil,
            readOnly: false
        )
        #expect(etherTalk.url.absoluteString == "aft+at://en0/65280.12.250/Disk")
        #expect(etherTalk.keychainKey == "65280.12.250")
    }

    @Test("An address names a permission of its own to send the password unencrypted")
    func approvalName() throws {
        for readOnly in [false, true] {
            var request = try AFPMountRequest(
                network: .tcp(host: "fd00::5", port: 548), address: nil, volumeName: "A B", username: "Anna",
                readOnly: readOnly
            )
            #expect(AFPMountRequest.approval(in: request.url) == nil)
            var other = request
            request.allowCleartextPassword()
            other.allowCleartextPassword()
            let url = try #require(URL(string: request.url.absoluteString))
            #expect(AFPMountRequest.approval(in: url) == request.approval)
            #expect(request.approval != nil)
            #expect(request.approval != other.approval)
            #expect(url.query?.hasPrefix("readonly=1&") == readOnly)
            #expect(url.pathComponents == ["/", "A B"])
        }
    }

    @Test("The permission is for one server, and ends by itself")
    func approvalEnds() throws {
        let now = Date()
        let saved = try #require(AFPMountApproval(AFPMountApproval(serverKey: "fd00::5:548", now: now).text))
        #expect(saved.isValid(for: "fd00::5:548", now: now.addingTimeInterval(60)))
        #expect(!saved.isValid(for: "10.0.0.7:548", now: now))
        #expect(!saved.isValid(for: "fd00::5:548", now: now.addingTimeInterval(400)))
        #expect(AFPMountApproval("1") == nil)
    }

    @Test("The extension gets the host back as it was given", arguments: [
        "fd00::5", "::1", "fe80::1%en0", "10.0.0.7", "mac.local",
    ])
    func hostRoundTrip(host: String) throws {
        let request = try AFPMountRequest(
            network: .tcp(host: host, port: 5480), address: nil, volumeName: "A B", username: "Anna", readOnly: false
        )
        // As `mount` passes it on.
        let url = try #require(URL(string: request.url.absoluteString))
        #expect(AFPMountRequest.tcpHost(of: url) == host)
        #expect(url.port == 5480)
        #expect(url.pathComponents == ["/", "A B"])
        #expect(request.keychainKey == "\(host):5480")
    }

    @Test("An EtherTalk server needs an address, because the extension can't look up names")
    func missingAddress() {
        #expect(throws: AFPMountRequest.Failure.missingAddress) {
            try AFPMountRequest(
                network: .appleTalk(EtherTalkLink(interface: "en0")), address: nil, volumeName: "D", username: nil, readOnly: false
            )
        }
    }
}
