// UDPTunnelBindSpecTests.swift
// AppleTalkCoreTests

#if !os(WASI)
import Foundation
import Testing
@testable import AppleTalkCore

@Suite struct UDPTunnelBindSpecTests {
    @Test func validIPv4BindSpecs() {
        #expect(AppleTalkUDPTunnelService.isBindSpec("0.0.0.0:1029"))
        #expect(AppleTalkUDPTunnelService.isBindSpec("127.0.0.1:1029"))
        #expect(AppleTalkUDPTunnelService.isBindSpec("192.168.1.10:65535"))
        #expect(AppleTalkUDPTunnelService.isBindSpec(" 10.0.0.1:1 "))
    }

    @Test func etherTalkInterfacesAreNotUDPBindSpecs() {
        #expect(!AppleTalkUDPTunnelService.isBindSpec("en0"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("vmenet0"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("en0:en1"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("bridge100:vmenet0"))
    }

    @Test func invalidUDPBindSpecs() {
        #expect(!AppleTalkUDPTunnelService.isBindSpec(""))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("0.0.0.0"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("0.0.0.0:0"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("0.0.0.0:70000"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("0.0.0.0:abc"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec(":1029"))
        #expect(!AppleTalkUDPTunnelService.isBindSpec("999.0.0.1:1029"))
    }
}
#endif
