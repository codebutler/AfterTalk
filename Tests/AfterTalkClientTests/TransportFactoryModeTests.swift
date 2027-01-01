// TransportFactoryModeTests.swift
// AfterTalkClientTests
//
// Verifies shared AppleTalkDatagramOpener server/client XPC vs standalone transport selection.

#if !os(WASI)
import AFPProtocol
import AFPSession
import AppleTalkCore
import Shared
import Testing

@Suite("AppleTalk Transport Factory Mode Selection")
struct TransportFactoryModeTests {
    @Test("EtherTalk server IO factory switches cleanly between standalone and XPC modes")
    func etherTalkServerFactoryModes() throws {
        // Standalone EtherTalk returns nil so ASPServer keeps its NIO AppleTalkIOAdapter.
        let standalone = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        )
        #expect(standalone == nil)

        #if os(macOS)
        let xpcFactory = try #require(try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc,
            replySocket: 250
        ))
        let xpcIO = try xpcFactory()
        #expect(xpcIO is XPCDDPDatagramIO)
        #expect(xpcIO.isSingleSocketBound)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc
            )
        }
        #endif
    }

    @Test("Non-EtherTalk transports select direct services in both standalone and XPC modes")
    func nonEtherTalkServerFactories() throws {
        for mode in RuntimeMode.allCases {
            let ltoudpFactory = try #require(try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .ltoUDP(group: "239.192.76.84", port: 1954),
                mode: mode
            ))
            #expect(try ltoudpFactory() is LToUDPService)

            let tashFactory = try #require(try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .tashTalk(device: "auto"),
                mode: mode
            ))
            #expect(try tashFactory() is TashTalkService)

            let aurpFactory = try #require(try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .aurp(peerHost: "router.example", peerPort: 387, localPort: 387),
                mode: mode
            ))
            #expect(try aurpFactory() is AURPTunnelService)
        }
    }

    @Test("Per-socket server IO factory is enabled only for macOS EtherTalk XPC")
    func perSocketServerFactoryModes() throws {
        #expect(try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        ) == nil)
        #expect(try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .ltoUDP(),
            mode: .xpc
        ) == nil)

        #if os(macOS)
        let makeSocketIO = try #require(try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc
        ))
        let sockIO = makeSocketIO(205)
        #expect(sockIO is XPCDDPDatagramIO)
        #expect(sockIO.isSingleSocketBound)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc
            )
        }
        #endif
    }

    @Test("validateFixedAddress rejects explicit EtherTalk node/network in XPC mode only")
    func validateFixedAddressInXPCMode() throws {
        // Dynamic (nil / 0) EtherTalk address is allowed in XPC mode.
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc,
            fixedNode: nil,
            fixedNetwork: nil
        )
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc,
            fixedNode: 0,
            fixedNetwork: nil
        )

        // Explicit fixed node or network on EtherTalk in XPC mode is rejected.
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.validateFixedAddress(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc,
                fixedNode: 42
            )
        }
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.validateFixedAddress(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc,
                fixedNetwork: 100
            )
        }

        // Standalone EtherTalk and non-EtherTalk transports allow explicit node/network.
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone,
            fixedNode: 42,
            fixedNetwork: 100
        )
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: .ltoUDP(),
            mode: .xpc,
            fixedNode: 130,
            fixedNetwork: 0
        )
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: .tashTalk(device: "auto"),
            mode: .xpc,
            fixedNode: 131
        )
    }

    @Test("validatePromiscuousCapture rejects EtherTalk in XPC mode while allowing standalone and non-EtherTalk")
    func validatePromiscuousCaptureInXPCMode() throws {
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.validatePromiscuousCapture(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc
            )
        }

        try AppleTalkDatagramOpener.validatePromiscuousCapture(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        )
        try AppleTalkDatagramOpener.validatePromiscuousCapture(
            transport: .ltoUDP(),
            mode: .xpc
        )
        try AppleTalkDatagramOpener.validatePromiscuousCapture(
            transport: .tashTalk(device: "auto"),
            mode: .xpc
        )
        try AppleTalkDatagramOpener.validatePromiscuousCapture(
            transport: .aurp(peerHost: "router.example"),
            mode: .xpc
        )
    }
}
#endif
