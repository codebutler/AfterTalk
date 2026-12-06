// XPCNetworkTransportTests.swift
// Tests
//
// Unit tests for XPCNetworkTransport NSSecureCoding wrapper

import Testing
import Foundation
@testable import Shared

#if os(macOS)
@Suite(.serialized) struct XPCNetworkTransportTests {

    // MARK: - Initialization Tests

    @Test func initializationWithTCPTransport() {
        let transport = NetworkTransport.tcp(host: "192.168.1.100", port: 548)
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.transport == transport)
    }

    @Test func initializationWithEtherTalkTransport() {
        let transport = NetworkTransport.etherTalk(interface: "vmenet0")
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.transport == transport)
    }

    @Test func initializationWithUDPTransport() {
        let transport = NetworkTransport.udp(bindAddress: "0.0.0.0", port: 8888)
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.transport == transport)
    }

    // MARK: - NSSecureCoding Tests

    @Test func supportsSecureCoding() {
        #expect(XPCNetworkTransport.supportsSecureCoding == true)
    }

    @Test func encodeAndDecodeTCPTransport() throws {
        let transport = NetworkTransport.tcp(host: "server.example.com", port: 548)
        let original = XPCNetworkTransport(transport)

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded != nil)
        if case .tcp(let host, let port) = decoded?.transport {
            #expect(host == "server.example.com")
            #expect(port == 548)
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func encodeAndDecodeEtherTalkTransport() throws {
        let transport = NetworkTransport.etherTalk(interface: "en0")
        let original = XPCNetworkTransport(transport)

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded != nil)
        if case .etherTalk(let interface) = decoded?.transport {
            #expect(interface == "en0")
        } else {
            Issue.record("Expected etherTalk transport")
        }
    }

    @Test func encodeAndDecodeUDPTransport() throws {
        let transport = NetworkTransport.udp(bindAddress: "192.168.0.1", port: 12345)
        let original = XPCNetworkTransport(transport)

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded != nil)
        if case .udp(let bindAddress, let port) = decoded?.transport {
            #expect(bindAddress == "192.168.0.1")
            #expect(port == 12345)
        } else {
            Issue.record("Expected udp transport")
        }
    }

    @Test func decodeFailsWithInvalidCaseID() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(99, forKey: "case")  // Invalid case ID
        archiver.encode("host" as NSString, forKey: "host")
        archiver.encode(548, forKey: "port")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingHostForTCP() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(0, forKey: "case")  // TCP
        // Don't encode host
        archiver.encode(548, forKey: "port")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingInterfaceForEtherTalk() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(1, forKey: "case")  // EtherTalk
        // Don't encode interface
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingBindAddressForUDP() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(2, forKey: "case")  // UDP
        // Don't encode bindAddress
        archiver.encode(8888, forKey: "port")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        #expect(decoded == nil)
    }

    // MARK: - Description Tests

    @Test func descriptionForTCPTransport() {
        let transport = NetworkTransport.tcp(host: "localhost", port: 548)
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.description == "tcp://localhost:548")
    }

    @Test func descriptionForEtherTalkTransport() {
        let transport = NetworkTransport.etherTalk(interface: "vmenet0")
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.description == "ethertalk://vmenet0")
    }

    @Test func descriptionForUDPTransport() {
        let transport = NetworkTransport.udp(bindAddress: "0.0.0.0", port: 8888)
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.description == "udp://0.0.0.0:8888")
    }

    // MARK: - NSObject Inheritance Tests

    @Test func inheritsFromNSObject() {
        let transport = NetworkTransport.tcp(host: "localhost", port: 548)
        let wrapper = XPCNetworkTransport(transport)

        #expect(wrapper.isKind(of: NSObject.self))
    }

    // MARK: - Edge Cases

    @Test func tcpWithDefaultPort() throws {
        let transport = NetworkTransport.tcp(host: "server", port: 548)
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .tcp(_, let port) = decoded?.transport {
            #expect(port == 548)
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func tcpWithNonStandardPort() throws {
        let transport = NetworkTransport.tcp(host: "server", port: 8548)
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .tcp(_, let port) = decoded?.transport {
            #expect(port == 8548)
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func tcpWithMaxPort() throws {
        let transport = NetworkTransport.tcp(host: "server", port: 65535)
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .tcp(_, let port) = decoded?.transport {
            #expect(port == 65535)
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func tcpWithIPv6Address() throws {
        let transport = NetworkTransport.tcp(host: "::1", port: 548)
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .tcp(let host, _) = decoded?.transport {
            #expect(host == "::1")
        } else {
            Issue.record("Expected tcp transport")
        }
    }

    @Test func etherTalkWithVirtualInterface() throws {
        let transport = NetworkTransport.etherTalk(interface: "vmenet0")
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .etherTalk(let interface) = decoded?.transport {
            #expect(interface == "vmenet0")
        } else {
            Issue.record("Expected etherTalk transport")
        }
    }

    @Test func udpWithZeroPort() throws {
        let transport = NetworkTransport.udp(bindAddress: "0.0.0.0", port: 0)
        let original = XPCNetworkTransport(transport)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCNetworkTransport(coder: unarchiver)

        if case .udp(_, let port) = decoded?.transport {
            #expect(port == 0)
        } else {
            Issue.record("Expected udp transport")
        }
    }

    @Test func transportEquality() {
        let transport1 = NetworkTransport.tcp(host: "server", port: 548)
        let transport2 = NetworkTransport.tcp(host: "server", port: 548)
        let wrapper1 = XPCNetworkTransport(transport1)
        let wrapper2 = XPCNetworkTransport(transport2)

        #expect(wrapper1.transport == wrapper2.transport)
    }

    @Test func transportInequality() {
        let transport1 = NetworkTransport.tcp(host: "server1", port: 548)
        let transport2 = NetworkTransport.tcp(host: "server2", port: 548)
        let wrapper1 = XPCNetworkTransport(transport1)
        let wrapper2 = XPCNetworkTransport(transport2)

        #expect(wrapper1.transport != wrapper2.transport)
    }
}
#endif
