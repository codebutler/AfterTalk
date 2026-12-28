// BrowserNetworkAddressClassifierTests.swift
// UtilitiesTests

import Testing
@testable import Utilities

@Suite("BrowserNetworkAddressClassifier Tests")
struct BrowserNetworkAddressClassifierTests {
    @Test("Allows in-browser virtual LAN subnet 10.0.2.0/24 and .internal hostnames")
    func allowsVirtualLAN() {
        let allowed = [
            "10.0.2.0",
            "10.0.2.1",
            "10.0.2.100",
            "10.0.2.254",
            "10.0.2.255",
            "10.0.2.1:548",
            "afp://10.0.2.1:548",
            "aftertalk.internal",
            "gateway.internal",
            "quadra650.internal",
            "AFTERTALK.INTERNAL.",
            "eppc://aftertalk.internal:3031",
        ]
        for host in allowed {
            #expect(BrowserNetworkAddressClassifier.classify(host) == .allowed, "Expected allowed: \(host)")
            #expect(BrowserNetworkAddressClassifier.rejectionMessage(for: host) == nil, "Expected nil message: \(host)")
        }
    }

    @Test("Allows AppleTalk net.node and net.node.socket addresses")
    func allowsAppleTalkAddresses() {
        let allowed = [
            "65280.128",
            "65280.128.250",
            "0.42",
            "0.142.250",
            "200.42.250",
        ]
        for addr in allowed {
            #expect(BrowserNetworkAddressClassifier.classify(addr) == .allowed, "Expected allowed AppleTalk address: \(addr)")
            #expect(BrowserNetworkAddressClassifier.rejectionMessage(for: addr) == nil)
        }
    }

    @Test("Allows public IPv4, IPv6, and public internet hostnames")
    func allowsPublicTargets() {
        let allowed = [
            "example.com",
            "afp.example.com:548",
            "info.cern.ch",
            "8.8.8.8",
            "1.1.1.1",
            "93.184.216.34",
            "172.15.255.255",
            "172.32.0.1",
            "192.167.1.1",
            "192.169.1.1",
            "100.63.255.255",
            "100.128.0.1",
            "169.253.255.255",
            "169.255.0.1",
            "2606:4700:4700::1111",
            "[2606:4700:4700::1111]:548",
            "myserver.localdomain.com",
            "224.0.1.22",
            "239.255.255.253",
        ]
        for host in allowed {
            #expect(BrowserNetworkAddressClassifier.classify(host) == .allowed, "Expected allowed public host: \(host)")
            #expect(BrowserNetworkAddressClassifier.rejectionMessage(for: host) == nil)
        }
    }

    @Test("Rejects RFC 1918 private IPv4 outside 10.0.2.0/24")
    func rejectsRFC1918PrivateIPv4() {
        let blocked = [
            "192.168.1.50",
            "192.168.0.1",
            "192.168.255.254",
            "192.168.1.50:548",
            "afp://192.168.1.50",
            "10.0.0.5",
            "10.0.1.1",
            "10.0.3.1",
            "10.1.2.3",
            "10.255.255.254",
            "172.16.0.1",
            "172.20.10.2",
            "172.31.255.254",
        ]
        for host in blocked {
            #expect(BrowserNetworkAddressClassifier.classify(host) == .blockedPrivateOrLocal, "Expected blocked: \(host)")
            let msg = BrowserNetworkAddressClassifier.rejectionMessage(for: host)
            #expect(msg != nil, "Expected friendly error message for \(host)")
            #expect(msg?.contains("Cannot connect to \"\(host)\" from the web demo.") == true)
            #expect(msg?.contains("10.0.2.0/24") == true)
            #expect(msg?.contains("native AfterTalk app for macOS or Linux") == true)
        }
    }

    @Test("Rejects loopback, link-local, CGNAT, ULA, unspecified, and .local hostnames")
    func rejectsLoopbackLinkLocalCGNATULAAndMDNS() {
        let blocked = [
            "127.0.0.1",
            "127.0.1.1",
            "127.255.255.254",
            "localhost",
            "LOCALHOST",
            "localhost.",
            "mac.localhost",
            "localhost:548",
            "::1",
            "[::1]",
            "[::1]:548",
            "0:0:0:0:0:0:0:1",
            "::",
            "0.0.0.0",
            "0.1.2.3",
            "169.254.1.1",
            "169.254.255.254",
            "100.64.0.1",
            "100.100.100.100",
            "100.127.255.254",
            "fe80::1",
            "fe80::1%en0",
            "[fe80::1%en0]:548",
            "febf::1234",
            "fc00::1",
            "fd12:3456:789a::1",
            "::ffff:192.168.1.50",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.5",
            "mac9.local",
            "quadra.local",
            "Quadra.LOCAL.",
            "eppc://mac9.local:3031",
            "timbuktu://quadra.local:407",
        ]
        for host in blocked {
            #expect(BrowserNetworkAddressClassifier.classify(host) == .blockedPrivateOrLocal, "Expected blocked: \(host)")
            let msg = BrowserNetworkAddressClassifier.rejectionMessage(for: host)
            #expect(msg != nil, "Expected friendly error message for \(host)")
        }
    }

    @Test("Exact user-facing error wording matches specification")
    func exactErrorWording() {
        let msg = BrowserNetworkAddressClassifier.rejectionMessage(for: "192.168.1.50")
        #expect(
            msg == "Cannot connect to \"192.168.1.50\" from the web demo. Web browsers cannot access private or local network addresses outside the in-browser virtual LAN (10.0.2.0/24). To connect to Macs on your home or office network, download the native AfterTalk app for macOS or Linux."
        )
    }
}
