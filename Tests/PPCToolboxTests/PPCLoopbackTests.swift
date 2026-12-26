// PPCLoopbackTests.swift
// PPCToolboxTests
//
// End-to-end virtual AppleTalk loopback tests exercising `PPCClient` <-> `PPCResponder`
// over live `ADSPConnection` / `ADSPListener` / `AppleTalkNode` / `QueuedFrameDevice`:
// - NBP `PPCToolBox` discovery
// - `IPCListPorts` application enumeration
// - `PPCStart` Guest and Users & Groups DES challenge-response authentication
// - Remote Finder actions (`quit`, `restart`, `emptyTrash`, `getData`)
// - Live `GetAETE` (`'ascr'` / `'gdte'`) scripting dictionary retrieval & decoding
// - Graceful `PPCEnd` session termination

import Foundation
import Testing
import AppleTalkCore
@testable import PPCToolbox

private typealias AEDesc = PPCToolbox.AEDesc
private typealias AppleEvent = PPCToolbox.AppleEvent

/// In-memory Ethernet switch linking two `AppleTalkNode` instances for deterministic ADSP loopback.
private final class PPCTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []

    func node(_ lastOctet: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0xAA, 0xCC, 0x00, 0x00, lastOctet]
        let device = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock { ports.append((mac, device)) }
        return AppleTalkNode(device: device, mac: mac)
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dest = Array(frame.prefix(6))
        let multicast = (dest[0] & 0x01) != 0
        let targets = lock.withLock {
            ports.filter { $0.mac != source && (multicast || $0.mac == dest) }
        }
        for target in targets {
            target.device.deliver(frame)
        }
    }
}

private let fastLoopbackADSPConfig = ADSPConfiguration(
    probeInterval: .seconds(5),
    maxProbeRetries: 4,
    retransmitInterval: .milliseconds(50),
    openRetryInterval: .milliseconds(60),
    maxOpenRetries: 6,
    attentionRetransmitInterval: .milliseconds(50),
    forwardResetRetransmitInterval: .milliseconds(50),
    closeDrainTimeout: .seconds(1),
    receiveBufferSize: 16384,
    maxSendBufferSize: 16384,
    retransmitAdviceThreshold: 2
)

@Suite("PPC End-to-End ADSP Loopback", .timeLimit(.minutes(1)))
struct PPCLoopbackTests {
    @Test func discoverListAuthenticateSendEventsAndFetchDictionaryOverADSP() async throws {
        let lan = PPCTestSwitch()
        let macNode = lan.node(1)
        let clientNode = lan.node(2)
        defer {
            macNode.close()
            clientNode.close()
        }

        _ = try await macNode.start()
        _ = try await clientNode.start()

        let finderApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: true,
                port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.finder
        )
        let simpleTextApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false,
                port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.simpleText
        )

        let responder = try await PPCResponder.start(
            on: macNode,
            hostName: "Quadra 800",
            zone: "*",
            socket: 210,
            applications: [finderApp, simpleTextApp],
            users: ["eric": "classic9"],
            allowGuest: true,
            configuration: fastLoopbackADSPConfig
        )
        defer {
            Task { await responder.stop() }
        }

        // 1. NBP discovery finds "Quadra 800:PPCToolBox@*"
        let hosts = try await PPCClient.discoverHosts(
            using: clientNode,
            zone: "*",
            timeout: .seconds(2),
            interval: .milliseconds(100)
        )
        let host = try #require(hosts.first)
        #expect(host.name == "Quadra 800")
        #expect(host.address.socket == 210)

        // 2. IPCListPorts lists both Finder (authRequired) and SimpleText (guest OK)
        let ports = try await PPCClient.listPorts(
            on: host.address,
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )
        #expect(ports.count == 2)
        #expect(ports[0].port.name == "Finder" && ports[0].authRequired)
        #expect(ports[1].port.name == "SimpleText" && !ports[1].authRequired)

        // 3. Guest session to SimpleText succeeds and can fetch SimpleText's 'aete' dictionary
        let guestSession = try await PPCClient.connect(
            to: host.address,
            port: ports[1].port,
            auth: .guest,
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )
        let simpleTextDicts = try await guestSession.fetchDictionary()
        #expect(simpleTextDicts == [PPCBuiltinDictionaries.simpleText])
        _ = try await guestSession.quit()
        await guestSession.end()

        // 4. Guest session to Finder (authRequired == true) is rejected with UREJ code 3
        await #expect(throws: PPCError.authenticationRejected(code: 3)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[0].port,
                auth: .guest,
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 5. Wrong password for Finder is rejected with UREJ code 4
        await #expect(throws: PPCError.authenticationRejected(code: 4)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[0].port,
                auth: .registeredUser(username: "eric", password: "wrongpw"),
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 6. Valid Users & Groups DES authentication to Finder succeeds!
        let finderSession = try await PPCClient.connect(
            to: host.address,
            port: ports[0].port,
            auth: .registeredUser(username: "eric", password: "classic9"),
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )

        // Fetch live Finder 'aete' scripting dictionary over ADSP
        let finderDicts = try await finderSession.fetchDictionary()
        #expect(finderDicts == [PPCBuiltinDictionaries.finder])
        #expect(finderDicts[0].suites.count == 2)

        // Query Finder version via Core Suite Get Data ('core'/'getd')
        let versionDesc = try await finderSession.getData(of: .property("vers", of: .null))
        #expect(versionDesc == .text("9.2.2"))

        // Execute Finder Empty Trash and Restart actions
        let emptyReply = try await finderSession.emptyTrash()
        #expect(emptyReply?.errorNumber == 0)

        let restartReply = try await finderSession.restart()
        #expect(restartReply?.errorNumber == 0)

        await finderSession.end()

        // Verify the responder observed all expected Apple Events on the wire
        let logged = await responder.receivedEvents
        let eventPairs = logged.map { "\($0.appName):\($0.event.eventClass)/\($0.event.eventID)" }
        #expect(eventPairs.contains("SimpleText:ascr/gdte"))
        #expect(eventPairs.contains("SimpleText:aevt/quit"))
        #expect(eventPairs.contains("Finder:ascr/gdte"))
        #expect(eventPairs.contains("Finder:core/getd"))
        #expect(eventPairs.contains("Finder:fndr/empt"))
        #expect(eventPairs.contains("Finder:fndr/rest"))
    }
}
