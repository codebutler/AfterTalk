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
        let standaloneIsNil = (standalone == nil)
        #expect(standaloneIsNil)

        #if os(macOS)
        guard let xpcFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc,
            replySocket: 250
        ) else {
            Issue.record("Expected XPC server IO factory on macOS")
            return
        }
        let xpcIO = try xpcFactory()
        let xpcIsHelper = (xpcIO is XPCDDPDatagramIO)
        let xpcIsSingleSocket = xpcIO.isSingleSocketBound
        #expect(xpcIsHelper)
        #expect(xpcIsSingleSocket)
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
            guard let ltoudpFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .ltoUDP(group: "239.192.76.84", port: 1954),
                mode: mode
            ) else {
                Issue.record("Expected LToUDP factory for mode \(mode)")
                return
            }
            let isLToUDP = (try ltoudpFactory() is LToUDPService)
            #expect(isLToUDP)

            guard let tashFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .tashTalk(device: "auto"),
                mode: mode
            ) else {
                Issue.record("Expected TashTalk factory for mode \(mode)")
                return
            }
            let isTashTalk = (try tashFactory() is TashTalkService)
            #expect(isTashTalk)

            guard let aurpFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .aurp(peerHost: "router.example", peerPort: 387, localPort: 387),
                mode: mode
            ) else {
                Issue.record("Expected AURP factory for mode \(mode)")
                return
            }
            let isAURP = (try aurpFactory() is AURPTunnelService)
            #expect(isAURP)
        }
    }

    @Test("Per-socket server IO factory is enabled only for macOS EtherTalk XPC")
    func perSocketServerFactoryModes() throws {
        let standaloneIsNil = (try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        ) == nil)
        let ltoudpIsNil = (try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .ltoUDP(),
            mode: .xpc
        ) == nil)
        #expect(standaloneIsNil)
        #expect(ltoudpIsNil)

        #if os(macOS)
        guard let makeSocketIO = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc
        ) else {
            Issue.record("Expected per-socket XPC IO factory on macOS")
            return
        }
        let sockIO = makeSocketIO(205)
        let sockIsXPC = (sockIO is XPCDDPDatagramIO)
        let sockIsSingleSocket = sockIO.isSingleSocketBound
        #expect(sockIsXPC)
        #expect(sockIsSingleSocket)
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
