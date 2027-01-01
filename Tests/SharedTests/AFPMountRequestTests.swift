// AFPMountRequestTests.swift
// SharedTests
//
// The address that the Finder extension gets, as `AFPFileSystem.loadResource` reads it.

import Foundation
import Shared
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
            network: .etherTalk(interface: "en0"), address: "65280.12.250", volumeName: "Disk", username: nil,
            readOnly: false
        )
        #expect(etherTalk.url.absoluteString == "aft+at://en0/65280.12.250/Disk")
        #expect(etherTalk.keychainKey == "65280.12.250")
    }

    @Test("The extension learns that the password may be sent unencrypted only if the user allowed it")
    func cleartextPassword() throws {
        for readOnly in [false, true] {
            var request = try AFPMountRequest(
                network: .tcp(host: "fd00::5", port: 548), address: nil, volumeName: "A B", username: "Anna",
                readOnly: readOnly
            )
            #expect(!AFPMountRequest.allowsCleartextPassword(request.url))
            request.allowCleartextPassword()
            let url = try #require(URL(string: request.url.absoluteString))
            #expect(AFPMountRequest.allowsCleartextPassword(url))
            #expect(url.query == (readOnly ? "readonly=1&cleartext=1" : "cleartext=1"))
            #expect(url.pathComponents == ["/", "A B"])
        }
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
                network: .etherTalk(interface: "en0"), address: nil, volumeName: "D", username: nil, readOnly: false
            )
        }
    }
}
