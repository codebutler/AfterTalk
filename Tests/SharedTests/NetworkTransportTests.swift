// NetworkTransportTests.swift
// Tests
//
// Unit tests for NetworkTransport enum and ServiceFactoryError

import AppleTalkCore
import Foundation
import Testing
@testable import Shared

@Suite struct NetworkTransportTests {
    @Test("Logs name the network", arguments: [
        (NetworkTransport.tcp(host: "example.com", port: 9999), "tcp://example.com:9999"),
        (.appleTalk(EtherTalkLink(interface: "vmenet0")), "ethertalk://vmenet0"),
        (.appleTalk(LToUDPLink()), "ltoudp://239.192.76.84:1954"),
        (.appleTalk(AURPLink(peerHost: "192.168.1.9")), "aurp://192.168.1.9:387"),
        (.appleTalk(TashTalkLink(device: "/dev/cu.usbserial-FT1234")), "tashtalk:///dev/cu.usbserial-FT1234"),
    ])
    func description(network: NetworkTransport, text: String) {
        #expect(network.description == text)
    }

    @Test("Networks are equal when kind and settings are")
    func equality() {
        let networks: [NetworkTransport] = [
            .tcp(host: "example.com", port: 548), .tcp(host: "example.com", port: 549), .tcp(host: "other.com", port: 548),
            .appleTalk(EtherTalkLink(interface: "en0")), .appleTalk(EtherTalkLink(interface: "en1")),
            .appleTalk(LToUDPLink()), .appleTalk(LToUDPLink(port: 2000)),
            .appleTalk(AURPLink(peerHost: "router")), .appleTalk(AURPLink(peerHost: "router", localPort: 1387)),
            .appleTalk(TashTalkLink(device: "/dev/ttyUSB0")),
        ]
        #expect(Set(networks).count == networks.count)
        #expect(Set(networks + networks).count == networks.count)
        #expect(networks.allSatisfy { $0 == $0 })
    }

    @Test("Only TCP has no AppleTalk network")
    func link() {
        #expect(NetworkTransport.tcp(host: "example.com", port: 548).link == nil)
        #expect(NetworkTransport.tcp(host: "example.com", port: 548).typeName == "tcp")
        #expect(NetworkTransport.appleTalk(LToUDPLink()).typeName == "ltoudp")
        #expect(NetworkTransport.typeNames == ["tcp", "ethertalk", "ltoudp", "tashtalk", "aurp"])
    }
}

// MARK: - ServiceFactoryError Tests

@Suite(.serialized) struct ServiceFactoryErrorTests {

    // MARK: - Error Construction Tests

    @Test func discoveryNotSupportedError() {
        let error = ServiceFactoryError.discoveryNotSupported
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Discovery") ?? false)
        #expect(error.errorDescription?.contains("TCP") ?? false)
    }

    @Test func watchNotSupportedError() {
        let error = ServiceFactoryError.watchNotSupported
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Watch") ?? false)
        #expect(error.errorDescription?.contains("XPC") ?? false)
    }

    @Test func transportCreationFailedError() {
        let reason = "Network interface not found"
        let error = ServiceFactoryError.transportCreationFailed(reason)
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Failed to create transport") ?? false)
        #expect(error.errorDescription?.contains(reason) ?? false)
    }

    @Test func transportCreationFailedWithEmptyReason() {
        let error = ServiceFactoryError.transportCreationFailed("")
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Failed to create transport") ?? false)
    }

    // MARK: - LocalizedError Conformance Tests

    @Test func discoveryNotSupportedIsLocalizedError() {
        let error: any LocalizedError = ServiceFactoryError.discoveryNotSupported
        #expect(error.errorDescription != nil)
    }

    @Test func watchNotSupportedIsLocalizedError() {
        let error: any LocalizedError = ServiceFactoryError.watchNotSupported
        #expect(error.errorDescription != nil)
    }

    @Test func transportCreationFailedIsLocalizedError() {
        let error: any LocalizedError = ServiceFactoryError.transportCreationFailed("test")
        #expect(error.errorDescription != nil)
    }

    // MARK: - Error as Any Error

    @Test func discoveryNotSupportedAsError() {
        let error: any Error = ServiceFactoryError.discoveryNotSupported
        let localizedError = error as? any LocalizedError
        #expect(localizedError?.errorDescription != nil)
    }

    @Test func watchNotSupportedAsError() {
        let error: any Error = ServiceFactoryError.watchNotSupported
        let localizedError = error as? any LocalizedError
        #expect(localizedError?.errorDescription != nil)
    }

    @Test func transportCreationFailedAsError() {
        let error: any Error = ServiceFactoryError.transportCreationFailed("interface en0 not found")
        let localizedError = error as? any LocalizedError
        #expect(localizedError?.errorDescription?.contains("en0") ?? false)
    }
}
