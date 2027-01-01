// LinuxInterfacesTests.swift
// AppleTalkCoreTests
//
// Which network interfaces of a Linux computer AppleTalk uses.

#if os(Linux)
import Foundation
import Testing
@testable import AppleTalkCore

@Suite("Linux network interfaces")
struct LinuxInterfacesTests {
    @Test("Every active Ethernet interface is used, whatever its name, except parts of a bridge and Docker's")
    func activeInterfaces() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("net-\(UUID().uuidString)")
        defer { try? files.removeItem(at: folder) }
        func add(_ name: String, type: Int = 1, state: String = "up", part: String? = nil) throws {
            let interface = folder.appendingPathComponent(name)
            try files.createDirectory(at: interface.appendingPathComponent(part ?? "queues"), withIntermediateDirectories: true)
            try Data("\(type)\n".utf8).write(to: interface.appendingPathComponent("type"))
            try Data("\(state)\n".utf8).write(to: interface.appendingPathComponent("operstate"))
        }
        for name in ["eth0", "wlan0", "br0", "br-lan", "docker0", "br-0123456789ab", "veth12ab34f", "vethmac"] { try add(name) }
        // A Docker network with its own name, and a bridge for virtual Macs that a container also uses.
        try add("containers", part: "brif/veth0a1b2c3")
        try add("macs", part: "brif/veth3c2b1a0")
        try add("macs", part: "brif/tap1")
        try add("tap0", state: "unknown")
        try add("eth1", part: "brport")
        try add("eth2", part: "bonding_slave")
        try add("eth3", state: "down")
        try add("lo", type: 772, state: "unknown")
        try add("tun0", type: 65534, state: "unknown")

        #expect(LinuxPlatformServices.activeEthernetInterfaces(in: folder.path)
            == ["br-lan", "br0", "eth0", "macs", "tap0", "vethmac", "wlan0"])
    }

    @Test("The default interface is never a VPN's tunnel", arguments: [
        ("eth1", ["eth0", "eth1"], "eth1"), ("wg0", ["eth0"], "eth0"), ("wg0", [], nil), (nil, ["eth0"], "eth0"),
        // One that is not in the list, but has Ethernet frames
        ("vlan1", ["eth0"], "vlan1"),
    ] as [(String?, [String], String?)])
    func defaultInterface(route: String?, active: [String], expected: String?) {
        #expect(PlatformFactory.defaultEthernetInterface(
            defaultRoute: route, active: active, hasHardwareAddress: { $0 != "wg0" }
        ) == expected)
    }
}
#endif
