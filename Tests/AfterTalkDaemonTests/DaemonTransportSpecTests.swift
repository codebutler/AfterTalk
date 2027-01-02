// DaemonTransportSpecTests.swift
// AfterTalkDaemonTests

import AppleTalkCore
import Shared
import Testing
@testable import AfterTalkDaemon

@Suite("Transport settings of the daemon and MCP")
struct DaemonTransportSpecTests {
    @Test("Settings name the network they are meant for", arguments: [
        (DaemonTransportSpec(), NetworkTransport.appleTalk(EtherTalkLink(interface: "eth9"))),
        (DaemonTransportSpec(interface: "eth1"), .appleTalk(EtherTalkLink(interface: "eth1"))),
        (DaemonTransportSpec(type: " EtherTalk ", ltoudpGroup: "239.1.2.3"), .appleTalk(EtherTalkLink(interface: "eth9"))),
        (DaemonTransportSpec(host: "files.example"), .tcp(host: "files.example", port: 548)),
        (DaemonTransportSpec(ltoudpGroup: "239.1.2.3:2000"), .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (DaemonTransportSpec(type: "ltoudp", interface: "eth1"), .appleTalk(LToUDPLink())),
        (DaemonTransportSpec(aurpPeer: "10.0.0.1:400", aurpLocalPort: 401),
         .appleTalk(AURPLink(peerHost: "10.0.0.1", peerPort: 400, localPort: 401))),
        (DaemonTransportSpec(type: "aurp", interface: "aurp://10.0.0.1"),
         .appleTalk(AURPLink(peerHost: "10.0.0.1", peerPort: 387, localPort: 387))),
        (DaemonTransportSpec(interface: "ltoudp://239.1.2.3"), .appleTalk(LToUDPLink(group: "239.1.2.3"))),
        (DaemonTransportSpec(type: "aurp", interface: "aurp://10.0.0.1", aurpLocalPort: 401),
         .appleTalk(AURPLink(peerHost: "10.0.0.1", peerPort: 387, localPort: 401))),
        (DaemonTransportSpec(type: "tashtalk", interface: "eth1"), .appleTalk(TashTalkLink(device: "auto"))),
        (DaemonTransportSpec(serialDevice: "/dev/ttyUSB0"), .appleTalk(TashTalkLink(device: "/dev/ttyUSB0"))),
    ])
    func network(settings: DaemonTransportSpec, expected: NetworkTransport) throws {
        #expect(try settings.resolveNetworkTransport(defaultInterface: "eth9").transport == expected)
    }

    @Test("The type of a transport can stand alone, and other values are refused")
    func typeAlone() throws {
        #expect(try DaemonTransportSpec.decodeChecked(from: .string("ltoudp")) == DaemonTransportSpec(type: "ltoudp"))
        #expect(try DaemonTransportSpec.decodeChecked(from: nil) == nil)
        #expect(try DaemonTransportSpec.decodeChecked(from: .null) == nil)
        #expect(throws: DaemonError.self) { try DaemonTransportSpec.decodeChecked(from: .int(5)) }
    }

    @Test("The default type applies only when no setting names a network")
    func defaultType() throws {
        #expect(try DaemonTransportSpec().resolveNetworkTransport(defaultTransportType: "ltoudp").transport == .appleTalk(LToUDPLink()))
        let settings = DaemonTransportSpec(host: "65280.12.250")
        let (transport, address) = try settings.resolveNetworkTransport(defaultInterface: "eth9", defaultTransportType: "ltoudp")
        // An AppleTalk address doesn't say which AppleTalk network it is on.
        #expect(transport == .appleTalk(LToUDPLink()))
        #expect(address == AppleTalkAddress(network: 65280, node: 12, socket: 250))
        for host in ["65280.12.250", nil] {
            let onEthernet = DaemonTransportSpec(host: host, interface: "eth0.100")
            #expect(try onEthernet.resolveNetworkTransport(defaultTransportType: "ltoudp").transport
                == .appleTalk(EtherTalkLink(interface: "eth0.100")))
            let inGroup = DaemonTransportSpec(host: host, interface: "239.1.2.3")
            #expect(try inGroup.resolveNetworkTransport(defaultTransportType: "ltoudp").transport
                == .appleTalk(LToUDPLink(group: "239.1.2.3")))
        }
    }

    @Test("The default interface is used only for its own network")
    func defaultInterface() throws {
        let tunnel = "aurp://10.0.0.1"
        #expect(try DaemonTransportSpec().resolveNetworkTransport(defaultInterface: tunnel).transport == .appleTalk(AURPLink(peerHost: "10.0.0.1")))
        #expect(try DaemonTransportSpec(host: "65280.12.250").resolveNetworkTransport(defaultInterface: tunnel).transport
            == .appleTalk(AURPLink(peerHost: "10.0.0.1")))
        #expect(try DaemonTransportSpec(type: "ltoudp").resolveNetworkTransport(defaultInterface: tunnel).transport == .appleTalk(LToUDPLink()))
        let explicit = try DaemonTransportSpec(type: "ethertalk").resolveNetworkTransport(defaultInterface: tunnel).transport
        #expect(explicit == .appleTalk(EtherTalkLink(interface: NetworkInterfaces.defaultEthernetInterface())))
    }

    @Test("A setting that can't be read is an error, never the default network", arguments: [
        DaemonTransportSpec(ltoudpGroup: "239.1.2.3:port"),
        DaemonTransportSpec(type: "aurp"),
        DaemonTransportSpec(type: "aurp", interface: "eth1"),
        DaemonTransportSpec(type: "ltoudp", interface: "aurp://10.0.0.1"),
        DaemonTransportSpec(interface: "ltoudp://:"),
        DaemonTransportSpec(type: "aurp", interface: "aurp://:"),
        DaemonTransportSpec(type: "tcp"),
        DaemonTransportSpec(type: "carrier pigeon"),
    ])
    func mistakes(settings: DaemonTransportSpec) {
        #expect(throws: DaemonError.self) { try settings.resolveNetworkTransport() }
    }
}
