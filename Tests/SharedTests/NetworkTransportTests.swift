// NetworkTransportTests.swift
// Tests
//
// Unit tests for NetworkTransport enum and ServiceFactoryError

import Testing
import Foundation
@testable import Shared

@Suite(.serialized) struct NetworkTransportTests {

    // MARK: - NetworkTransport Initialization Tests

    @Test func tcpTransportInit() {
        let transport = NetworkTransport.tcp(host: "192.168.1.1", port: 548)

        if case .tcp(let host, let port) = transport {
            #expect(host == "192.168.1.1")
            #expect(port == 548)
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func etherTalkTransportInit() {
        let transport = NetworkTransport.etherTalk(interface: "en0")

        if case .etherTalk(let interface) = transport {
            #expect(interface == "en0")
        } else {
            Issue.record("Expected etherTalk transport")
        }
    }

    @Test func ltoUDPTransportInit() {
        let transport = NetworkTransport.ltoUDP()

        if case .ltoUDP(let group, let port) = transport {
            #expect(group == "239.192.76.84")
            #expect(port == 1954)
        } else {
            Issue.record("Expected ltoUDP transport")
        }
    }

    @Test func aurpTransportInit() {
        let transport = NetworkTransport.aurp(peerHost: "air.example.com")

        if case .aurp(let peerHost, let peerPort, let localPort) = transport {
            #expect(peerHost == "air.example.com")
            #expect(peerPort == 387)
            #expect(localPort == 387)
        } else {
            Issue.record("Expected aurp transport")
        }
    }

    @Test func tashTalkTransportInit() {
        let transport = NetworkTransport.tashTalk(device: "/dev/cu.usbserial-FT1234")

        if case .tashTalk(let device) = transport {
            #expect(device == "/dev/cu.usbserial-FT1234")
        } else {
            Issue.record("Expected tashTalk transport")
        }
    }

    // MARK: - Description Tests

    @Test func tcpDescription() {
        let transport = NetworkTransport.tcp(host: "example.com", port: 548)
        #expect(transport.description == "tcp://example.com:548")
    }

    @Test func tcpDescriptionWithIPv4() {
        let transport = NetworkTransport.tcp(host: "192.168.180.103", port: 548)
        #expect(transport.description == "tcp://192.168.180.103:548")
    }

    @Test func tcpDescriptionCustomPort() {
        let transport = NetworkTransport.tcp(host: "localhost", port: 9999)
        #expect(transport.description == "tcp://localhost:9999")
    }

    @Test func etherTalkDescription() {
        let transport = NetworkTransport.etherTalk(interface: "vmenet0")
        #expect(transport.description == "ethertalk://vmenet0")
    }

    @Test func etherTalkDescriptionDifferentInterface() {
        let transport = NetworkTransport.etherTalk(interface: "en0")
        #expect(transport.description == "ethertalk://en0")
    }

    @Test func ltoUDPDescription() {
        let transport = NetworkTransport.ltoUDP(group: "239.192.76.84", port: 1954)
        #expect(transport.description == "ltoudp://239.192.76.84:1954")
    }

    @Test func aurpDescription() {
        let transport = NetworkTransport.aurp(peerHost: "192.168.1.9", peerPort: 387, localPort: 387)
        #expect(transport.description == "aurp://192.168.1.9:387")
    }

    @Test func tashTalkDescription() {
        let transport = NetworkTransport.tashTalk(device: "/dev/cu.usbserial-FT1234")
        #expect(transport.description == "tashtalk:///dev/cu.usbserial-FT1234")
    }

    // MARK: - supportsDiscovery Tests

    @Test func tcpDoesNotSupportDiscovery() {
        let transport = NetworkTransport.tcp(host: "example.com", port: 548)
        #expect(transport.supportsDiscovery == false)
    }

    @Test func etherTalkSupportsDiscovery() {
        let transport = NetworkTransport.etherTalk(interface: "en0")
        #expect(transport.supportsDiscovery == true)
    }

    @Test func ltoUDPSupportsDiscovery() {
        let transport = NetworkTransport.ltoUDP()
        #expect(transport.supportsDiscovery == true)
    }

    @Test func aurpSupportsDiscovery() {
        let transport = NetworkTransport.aurp(peerHost: "192.168.1.9")
        #expect(transport.supportsDiscovery == true)
    }

    @Test func tashTalkSupportsDiscovery() {
        let transport = NetworkTransport.tashTalk(device: "/dev/ttyUSB0")
        #expect(transport.supportsDiscovery == true)
    }

    // MARK: - Equatable Tests

    @Test func tcpEquality() {
        let transport1 = NetworkTransport.tcp(host: "example.com", port: 548)
        let transport2 = NetworkTransport.tcp(host: "example.com", port: 548)
        #expect(transport1 == transport2)
    }

    @Test func tcpInequalityHost() {
        let transport1 = NetworkTransport.tcp(host: "example.com", port: 548)
        let transport2 = NetworkTransport.tcp(host: "other.com", port: 548)
        #expect(transport1 != transport2)
    }

    @Test func tcpInequalityPort() {
        let transport1 = NetworkTransport.tcp(host: "example.com", port: 548)
        let transport2 = NetworkTransport.tcp(host: "example.com", port: 549)
        #expect(transport1 != transport2)
    }

    @Test func etherTalkEquality() {
        let transport1 = NetworkTransport.etherTalk(interface: "en0")
        let transport2 = NetworkTransport.etherTalk(interface: "en0")
        #expect(transport1 == transport2)
    }

    @Test func etherTalkInequality() {
        let transport1 = NetworkTransport.etherTalk(interface: "en0")
        let transport2 = NetworkTransport.etherTalk(interface: "en1")
        #expect(transport1 != transport2)
    }

    @Test func differentTransportTypesNotEqual() {
        let tcp = NetworkTransport.tcp(host: "example.com", port: 548)
        let etherTalk = NetworkTransport.etherTalk(interface: "en0")

        #expect(tcp != etherTalk)
    }

    // MARK: - Hashable Tests

    @Test func tcpHashable() {
        let transport1 = NetworkTransport.tcp(host: "example.com", port: 548)
        let transport2 = NetworkTransport.tcp(host: "example.com", port: 548)

        var set = Set<NetworkTransport>()
        set.insert(transport1)
        set.insert(transport2)

        #expect(set.count == 1)
    }

    @Test func etherTalkHashable() {
        let transport1 = NetworkTransport.etherTalk(interface: "en0")
        let transport2 = NetworkTransport.etherTalk(interface: "en0")

        var set = Set<NetworkTransport>()
        set.insert(transport1)
        set.insert(transport2)

        #expect(set.count == 1)
    }

    @Test func differentTransportsHashToDifferentValues() {
        let tcp = NetworkTransport.tcp(host: "example.com", port: 548)
        let etherTalk = NetworkTransport.etherTalk(interface: "en0")

        var set = Set<NetworkTransport>()
        set.insert(tcp)
        set.insert(etherTalk)

        #expect(set.count == 2)
    }

    @Test func transportAsDictionaryKey() {
        let tcp = NetworkTransport.tcp(host: "example.com", port: 548)
        let etherTalk = NetworkTransport.etherTalk(interface: "en0")

        var dict = [NetworkTransport: String]()
        dict[tcp] = "TCP Connection"
        dict[etherTalk] = "EtherTalk Connection"

        #expect(dict[tcp] == "TCP Connection")
        #expect(dict[etherTalk] == "EtherTalk Connection")
    }

    // MARK: - Codable Tests

    @Test func tcpCodable() throws {
        let original = NetworkTransport.tcp(host: "example.com", port: 548)

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(NetworkTransport.self, from: data)

        #expect(original == decoded)
    }

    @Test func etherTalkCodable() throws {
        let original = NetworkTransport.etherTalk(interface: "vmenet0")

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(NetworkTransport.self, from: data)

        #expect(original == decoded)
    }

    @Test func ltoUDPCodable() throws {
        let original = NetworkTransport.ltoUDP(group: "239.192.76.84", port: 1954)

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(NetworkTransport.self, from: data)

        #expect(original == decoded)
    }

    @Test func aurpCodable() throws {
        let original = NetworkTransport.aurp(peerHost: "air.example.com", peerPort: 387, localPort: 1387)

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(NetworkTransport.self, from: data)

        #expect(original == decoded)
    }

    @Test func tashTalkCodable() throws {
        let original = NetworkTransport.tashTalk(device: "/dev/cu.usbserial-FT1234")

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(NetworkTransport.self, from: data)

        #expect(original == decoded)
    }

    // MARK: - Sendable Tests

    @Test func transportIsSendable() async {
        let transport = NetworkTransport.tcp(host: "example.com", port: 548)

        await withCheckedContinuation { continuation in
            Task {
                let _ = transport  // Use in another task (requires Sendable)
                continuation.resume()
            }
        }
    }

    @Test func etherTalkIsSendable() async {
        let transport = NetworkTransport.etherTalk(interface: "en0")

        await withCheckedContinuation { continuation in
            Task {
                let _ = transport
                continuation.resume()
            }
        }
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
