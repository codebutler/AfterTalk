// RemoteControlHostTests.swift
// AfterTalkClientTests
//
// Unit tests for unified Chooser Remote Control host deduplication, protocol merging
// (ANA/ARD-only, Program-Linking-only, dual-protocol AppleTalk & IP), product labels,
// and address parsing.

import Foundation
import Testing
@testable import AfterTalkClient

@Suite("Remote Control Unified Host Model Tests")
struct RemoteControlHostTests {
    @Test("ANA-only host preserves endpoint metadata and formats capability summary")
    func anaOnlyHost() {
        let ana = RemoteControlANAEndpoint(
            id: "en0|PowerBook G3 Pismo@101.14.39",
            name: "PowerBook G3 Pismo",
            zone: "Faculty",
            network: 101,
            node: 14,
            socket: 39,
            ipAddress: "192.168.10.14",
            interface: "en0",
            addressString: "101.14.39",
            isUDP: false,
            productLabel: RemoteControlHost.shortANAProductLabel(
                fromVersion: "Remote Desktop Classic 1.2",
                isUDP: false
            ),
            statusText: "Available",
            isScreenLocked: false,
            osVersion: "Mac OS 9.2.2"
        )

        let hosts = RemoteControlHost.merged(ana: [ana], programLinking: [])
        #expect(hosts.count == 1)
        let host = hosts[0]
        #expect(host.name == "PowerBook G3 Pismo")
        #expect(host.protocols == [.anaARD])
        #expect(host.supportsANA)
        #expect(!host.supportsProgramLinking)
        #expect(!host.isProgramLinkingOnly)
        #expect(host.addressDisplayString == "101.14.39")
        #expect(host.capabilitiesSummary == "ARD 1.2, Available")
    }

    @Test("Program-Linking-only hosts (AppleTalk ADSP and eppc:// TCP) remain standalone")
    func programLinkingOnlyHosts() {
        let atPPC = RemoteControlProgramLinkingEndpoint(
            id: "vmenet0|Quadra 800@65280.88.251",
            name: "Quadra 800",
            zone: "Studio",
            network: 65280,
            node: 88,
            socket: 251,
            interface: "vmenet0",
            addressString: "65280.88.251",
            isEPPCTCP: false
        )
        let eppc = RemoteControlProgramLinkingEndpoint.eppc(host: "192.168.1.50", port: 3031)

        let hosts = RemoteControlHost.merged(ana: [], programLinking: [atPPC, eppc])
        #expect(hosts.count == 2)

        let ipHost = hosts[0]
        #expect(ipHost.name == "192.168.1.50")
        #expect(ipHost.protocols == [.programLinking])
        #expect(!ipHost.supportsANA)
        #expect(ipHost.supportsProgramLinking)
        #expect(ipHost.isProgramLinkingOnly)
        #expect(ipHost.addressDisplayString == "192.168.1.50:3031")
        #expect(ipHost.capabilitiesSummary == "Program Linking (eppc://)")

        let atHost = hosts[1]
        #expect(atHost.name == "Quadra 800")
        #expect(atHost.protocols == [.programLinking])
        #expect(atHost.isProgramLinkingOnly)
        #expect(atHost.addressDisplayString == "65280.88.251")
        #expect(atHost.capabilitiesSummary == "Program Linking")
    }

    @Test("Dual-protocol AppleTalk host merges ANA (socket 39) and Program Linking (socket 249) by normalized name + net.node")
    func dualProtocolAppleTalkMerge() {
        let ana = RemoteControlANAEndpoint(
            id: "en0|Lab PowerMac G3@100.21.39",
            name: "Lab PowerMac G3",
            zone: "Computer Lab",
            network: 100,
            node: 21,
            socket: 39,
            ipAddress: "192.168.10.21",
            interface: "en0",
            addressString: "100.21.39",
            isUDP: false,
            productLabel: RemoteControlHost.shortANAProductLabel(
                fromVersion: "Network Assistant Client 4.0.3",
                isUDP: false
            ),
            statusText: "Available",
            isScreenLocked: false,
            osVersion: "Mac OS 9.2.2"
        )
        let ppc = RemoteControlProgramLinkingEndpoint(
            id: "en0|lab powermac g3@100.21.249",
            name: "  lab powermac g3 ",
            zone: "Computer Lab",
            network: 100,
            node: 21,
            socket: 249,
            interface: "en0",
            addressString: "100.21.249",
            isEPPCTCP: false
        )

        let hosts = RemoteControlHost.merged(ana: [ana], programLinking: [ppc])
        #expect(hosts.count == 1)
        let host = hosts[0]
        #expect(host.name == "Lab PowerMac G3")
        #expect(host.protocols == [.anaARD, .programLinking])
        #expect(host.supportsANA)
        #expect(host.supportsProgramLinking)
        #expect(!host.isProgramLinkingOnly)
        #expect(host.anaEndpoint == ana)
        #expect(host.programLinkingEndpoint == ppc)
        #expect(host.addressDisplayString == "100.21")
        #expect(host.capabilitiesSummary == "ANA 4.0, Program Linking")
    }

    @Test("Dual-protocol IP host merges UDP 3283 ANA/ARD and eppc:// TCP 3031 by IP address")
    func dualProtocolIPMerge() {
        let anaUDP = RemoteControlANAEndpoint(
            id: "udp|192.168.10.42:3283",
            name: "Power Mac G4",
            zone: "",
            ipAddress: "192.168.10.42",
            port: 3283,
            interface: "udp",
            addressString: "192.168.10.42:3283",
            isUDP: true,
            productLabel: "ARD 1.2",
            statusText: "Available"
        )
        let eppc = RemoteControlProgramLinkingEndpoint.eppc(host: "192.168.10.42", port: 3031)

        let hosts = RemoteControlHost.merged(ana: [anaUDP], programLinking: [eppc])
        #expect(hosts.count == 1)
        let host = hosts[0]
        #expect(host.name == "Power Mac G4")
        #expect(host.protocols == [.anaARD, .programLinking])
        #expect(host.addressDisplayString == "192.168.10.42")
        #expect(host.capabilitiesSummary == "ARD 1.2, Program Linking (eppc://)")
    }

    @Test("Distinct machines sharing a default name on different AppleTalk nodes do not merge")
    func distinctNodesWithSameNameStaySeparate() {
        let ana = RemoteControlANAEndpoint(
            id: "en0|Macintosh@100.21.39",
            name: "Macintosh",
            zone: "*",
            network: 100,
            node: 21,
            socket: 39,
            interface: "en0",
            addressString: "100.21.39",
            isUDP: false,
            productLabel: "ANA 4.0",
            statusText: "Available"
        )
        let ppc = RemoteControlProgramLinkingEndpoint(
            id: "en0|Macintosh@100.88.249",
            name: "Macintosh",
            zone: "*",
            network: 100,
            node: 88,
            socket: 249,
            interface: "en0",
            addressString: "100.88.249",
            isEPPCTCP: false
        )

        let hosts = RemoteControlHost.merged(ana: [ana], programLinking: [ppc])
        #expect(hosts.count == 2)
        #expect(hosts.filter(\.supportsANA).count == 1)
        #expect(hosts.filter(\.isProgramLinkingOnly).count == 1)
    }

    @Test("Locked and observing states surface clearly on both ANA-only and dual-protocol rows")
    func activeAndLockedCapabilitySummaries() {
        let lockedANA = RemoteControlANAEndpoint(
            id: "en0|Performa 6400@100.52.39",
            name: "Performa 6400",
            zone: "Computer Lab",
            network: 100,
            node: 52,
            socket: 39,
            interface: "en0",
            addressString: "100.52.39",
            isUDP: false,
            productLabel: RemoteControlHost.shortANAProductLabel(
                fromVersion: "Network Assistant Client 3.6.1",
                isUDP: false
            ),
            statusText: "Screen Locked",
            isScreenLocked: true
        )
        let observingDual = RemoteControlANAEndpoint(
            id: "en0|Lab PowerMac G3@100.21.39",
            name: "Lab PowerMac G3",
            zone: "Computer Lab",
            network: 100,
            node: 21,
            socket: 39,
            interface: "en0",
            addressString: "100.21.39",
            isUDP: false,
            productLabel: "ANA 4.0",
            statusText: "Observing",
            isScreenLocked: false
        )
        let dualPPC = RemoteControlProgramLinkingEndpoint(
            id: "en0|Lab PowerMac G3@100.21.249",
            name: "Lab PowerMac G3",
            zone: "Computer Lab",
            network: 100,
            node: 21,
            socket: 249,
            interface: "en0",
            addressString: "100.21.249"
        )

        let hosts = RemoteControlHost.merged(ana: [lockedANA, observingDual], programLinking: [dualPPC])
        #expect(hosts.count == 2)
        #expect(hosts[0].name == "Lab PowerMac G3")
        #expect(hosts[0].capabilitiesSummary == "Observing, Program Linking")
        #expect(hosts[1].name == "Performa 6400")
        #expect(hosts[1].capabilitiesSummary == "ANA 3.6, Locked")
    }

    @Test("Address input parser handles eppc:// scheme, inline ports, and protocol defaults")
    func addressInputParsing() {
        let eppcURL = RemoteControlHost.parseAddressInput(
            "eppc://192.168.1.90:3099/Finder",
            portText: "3283",
            selectedProtocol: .anaARD
        )
        #expect(eppcURL.host == "192.168.1.90")
        #expect(eppcURL.port == 3099)
        #expect(eppcURL.resolvedProtocol == .programLinking)

        let udpInline = RemoteControlHost.parseAddressInput(
            "10.0.0.15:3284",
            portText: "3283",
            selectedProtocol: .anaARD
        )
        #expect(udpInline.host == "10.0.0.15")
        #expect(udpInline.port == 3284)
        #expect(udpInline.resolvedProtocol == .anaARD)

        let eppcDefault = RemoteControlHost.parseAddressInput(
            "mac9.local",
            portText: "",
            selectedProtocol: .programLinking
        )
        #expect(eppcDefault.host == "mac9.local")
        #expect(eppcDefault.port == 3031)
        #expect(eppcDefault.resolvedProtocol == .programLinking)

        let tbURL = RemoteControlHost.parseAddressInput(
            "timbuktu://192.168.1.75",
            portText: "",
            selectedProtocol: .anaARD
        )
        #expect(tbURL.host == "192.168.1.75")
        #expect(tbURL.port == 407)
        #expect(tbURL.resolvedProtocol == .timbuktu)

        // The dialog selects the protocol that the address names, and a port that was typed in stays.
        #expect(RemoteControlHost.protocolNamed(in: " EPPC://mac9.local") == .programLinking)
        #expect(RemoteControlHost.protocolNamed(in: "timbuktu://mac9.local") == .timbuktu)
        #expect(RemoteControlHost.protocolNamed(in: "mac9.local") == nil)
        let typedPort = RemoteControlHost.parseAddressInput(
            "eppc://mac9.local", portText: "3283", selectedProtocol: .programLinking
        )
        #expect(typedPort.port == 3283)
    }

    @Test("Timbuktu-only host and Timbuktu + Program Linking merge cleanly for pre-ANA Classic Macs")
    func timbuktuHostMerge() {
        let tb = RemoteControlTimbuktuEndpoint(
            id: "vmenet0|Quadra 800@65280.1.251",
            name: "Quadra 800",
            zone: "Computer Lab",
            network: 65280,
            node: 1,
            socket: 251,
            interface: "vmenet0",
            addressString: "65280.1.251",
            isIP: false,
            nbpType: "Timbuktu Host",
            statusText: "Available"
        )
        let ppc = RemoteControlProgramLinkingEndpoint(
            id: "vmenet0|Quadra 800@65280.1.249",
            name: "Quadra 800",
            zone: "Computer Lab",
            network: 65280,
            node: 1,
            socket: 249,
            interface: "vmenet0",
            addressString: "65280.1.249",
            isEPPCTCP: false
        )
        let tbIP = RemoteControlTimbuktuEndpoint.tcpIP(host: "192.168.1.75", udpPort: 407, displayName: "Macintosh SE/30")

        let hosts = RemoteControlHost.merged(ana: [], timbuktu: [tb, tbIP], programLinking: [ppc])
        #expect(hosts.count == 2)
        #expect(hosts[0].name == "Macintosh SE/30")
        #expect(hosts[0].protocols == [.timbuktu])
        #expect(hosts[0].supportsTimbuktu)
        #expect(hosts[0].supportsScreenControl)
        #expect(!hosts[0].isProgramLinkingOnly)
        #expect(hosts[0].capabilitiesSummary == "Timbuktu (TCP/IP), Available")

        #expect(hosts[1].name == "Quadra 800")
        #expect(hosts[1].protocols == [.timbuktu, .programLinking])
        #expect(hosts[1].addressDisplayString == "65280.1")
        #expect(hosts[1].capabilitiesSummary == "Timbuktu, Program Linking")
    }
}
