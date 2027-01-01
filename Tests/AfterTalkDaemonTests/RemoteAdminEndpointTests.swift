// RemoteAdminEndpointTests.swift
// AfterTalkDaemonTests
//
// The address of a daemon, as it is typed after --endpoint.

#if !os(WASI)

import Testing
@testable import AfterTalkDaemon

@Suite("Remote admin: address of a daemon")
struct RemoteAdminEndpointTests {
    @Test("Both kinds of address are understood")
    func kinds() throws {
        #expect(try RemoteAdminEndpoint("192.168.1.50:8750") == .tcp(host: "192.168.1.50", port: 8750))
        #expect(try RemoteAdminEndpoint(" [fe80::1]:8750 ") == .tcp(host: "fe80::1", port: 8750))
        #expect(
            try RemoteAdminEndpoint("wss://pi.local:8749/ws", tlsFingerprint: " AA:BB ")
                == .webSocket(url: "wss://pi.local:8749/ws", tlsFingerprint: "AA:BB")
        )
        #expect(
            try RemoteAdminEndpoint("ws://127.0.0.1:8749/ws", tlsFingerprint: "")
                == .webSocket(url: "ws://127.0.0.1:8749/ws", tlsFingerprint: nil)
        )
    }

    @Test("An address that cannot work is refused", arguments: [
        "", "pi.local", "pi.local:0", "pi.local:70000", "pi.local:8750/ws", "fe80::1:8750", "https://pi.local:8749", "wss://",
    ])
    func refused(address: String) {
        #expect(throws: DaemonError.self) { try RemoteAdminEndpoint(address) }
    }

    @Test("A fingerprint needs an address with TLS", arguments: ["pi.local:8750", "ws://pi.local:8749/ws"])
    func fingerprintWithoutTLS(address: String) {
        #expect(throws: DaemonError.self) { try RemoteAdminEndpoint(address, tlsFingerprint: "AA:BB") }
    }
}

#endif
