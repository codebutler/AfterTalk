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
