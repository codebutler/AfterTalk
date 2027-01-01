// PacketFirewallTests.swift
// Which datagrams from other networks are kept from old Macs, and which must pass.

@testable import AppleTalkCore
import Foundation
import Testing

@Suite("Packet firewall")
struct PacketFirewallTests {
    private static let outside = AppleTalkAddress(network: 300, node: 9, socket: 0x81)
    private static let mac = AppleTalkAddress(network: 100, node: 42, socket: 0x82)

    private func check(
        _ type: UInt8, _ payload: [UInt8], from source: AppleTalkAddress = outside, to destination: AppleTalkAddress = mac
    ) -> PacketFirewallRule? {
        PacketFirewall.violation(in: DDPDatagram(
            source: source, destination: destination, protocolType: type, payload: Data(payload)
        ))
    }

    private func mac(socket: UInt8, node: UInt8 = 42) -> AppleTalkAddress {
        AppleTalkAddress(network: 100, node: node, socket: socket)
    }

    private func name(_ length: Int) -> [UInt8] { [UInt8(length)] + [UInt8](repeating: 0x41, count: length) }

    private func nbp(_ function: UInt8, count: UInt8 = 1, node: UInt8 = 9, _ names: [[UInt8]]) -> [UInt8] {
        [function << 4 | count, 1, 1, 44, node, 0x81, 0] + names.flatMap { $0 }
    }

    @Test("DDP: reserved sockets, too much data, and a sender that is the receiver")
    func ddp() {
        #expect(check(0x2A, [1]) == nil)
        for socket: UInt8 in [0, 255] {
            #expect(check(0x2A, [1], to: mac(socket: socket)) == .malformedDDP)
            #expect(check(0x2A, [1], from: mac(socket: socket)) == .malformedDDP)
        }
        #expect(check(0x2A, [UInt8](repeating: 0, count: 586)) == nil)
        #expect(check(0x2A, [UInt8](repeating: 0, count: 587)) == .malformedDDP)
        #expect(check(0x2A, [1], from: Self.mac) == .sentToItself)
    }

    @Test("NBP: names that do not fit, and lookups whose answers go to everyone")
    func nbp() {
        for function: UInt8 in 1...4 {
            #expect(check(2, nbp(function, [name(32), name(32), name(32)])) == nil)
            #expect(check(2, nbp(function, [name(1), name(1), name(0)])) == nil)
            #expect(check(2, nbp(function, [name(33), name(1), name(1)])) == .malformedNBP)
            #expect(check(2, nbp(function, [name(1), name(1), [32, 0x41]])) == .malformedNBP)
            #expect(check(2, nbp(function, count: 2, [name(1), name(1), name(1)])) == .malformedNBP)
        }
        #expect(check(2, [0x21]) == .malformedNBP)
        #expect(check(2, [0x20, 1]) == .malformedNBP)
        #expect(check(2, [0x30, 1]) == nil)
        #expect(check(2, nbp(2, node: 0xFF, [name(1), name(1), name(1)])) == .broadcastEcho)
        // Functions of later versions.
        #expect(check(2, [0x91, 1]) == nil)
    }

    @Test("RTMP: another network's routing table does not reach a Mac, an answer to a program does")
    func rtmp() {
        let table: [UInt8] = [1, 44, 8, 9, 1, 44, 0x80, 1, 44, 0x82]
        #expect(check(1, table, to: mac(socket: 1)) == .remoteRouting)
        #expect(check(1, table) == nil)
        #expect(check(1, [1, 44, 8]) == .malformedRTMP)
        #expect(check(1, [1, 44, 16, 9]) == .malformedRTMP)
        #expect(check(5, [1], to: mac(socket: 1)) == nil)
    }

    @Test("ZIP: zone changes from another network, and zone names that do not fit")
    func zip() {
        // Notify, with the long name that overflows a buffer in Mac OS X (CVE-2009-1236) and without.
        #expect(check(6, [7, 0, 0, 1, 0, 1, 200], to: mac(socket: 6)) == .remoteZoneChange)
        #expect(check(6, [7, 0, 0, 1, 0, 1] + name(4), to: mac(socket: 6)) == .remoteZoneChange)
        #expect(check(6, [6, 0, 0, 1, 0, 1] + name(4), to: mac(socket: 6)) == .remoteZoneChange)
        #expect(check(6, [6, 0, 0, 1, 0, 1] + name(4)) == nil)
        #expect(check(6, [1, 1, 0, 5], to: mac(socket: 6)) == nil)
        for function: UInt8 in [2, 8] {
            #expect(check(6, [function, 2, 0, 1] + name(4) + [0, 2] + name(32)) == nil)
            #expect(check(6, [function, 1, 0, 1] + name(3) + [0]) == nil)
            #expect(check(6, [function, 1, 0, 1] + name(33)) == .malformedZIP)
            #expect(check(6, [function, 1, 0, 1, 9, 0x41]) == .malformedZIP)
        }
        #expect(check(6, [1]) == .malformedZIP)

        // A zone list is an ATP response from socket 6.
        let router = AppleTalkAddress(network: 300, node: 9, socket: 6)
        #expect(check(3, [0x90, 0, 0, 1, 1, 0, 0, 2] + name(4) + name(32), from: router) == nil)
        #expect(check(3, [0x90, 0, 0, 1, 1, 0, 0, 2] + name(4), from: router) == .malformedZIP)
        #expect(check(3, [0x90, 0, 0, 1, 1, 0, 0, 1] + name(33), from: router) == .malformedZIP)
        #expect(check(3, [0x90, 0, 0, 1, 1, 0, 0, 1] + name(33)) == nil)
    }

    @Test("AEP: a ping to one Mac passes, to a whole network it does not")
    func aep() {
        #expect(check(4, [1, 2, 3], to: mac(socket: 4)) == nil)
        #expect(check(4, [2, 2, 3]) == nil)
        #expect(check(4, [1, 2, 3], to: mac(socket: 4, node: 0xFF)) == .broadcastEcho)
        #expect(check(4, []) == .malformedAEP)
        #expect(check(4, [3]) == .malformedAEP)
    }

    @Test("ATP: functions and response numbers that do not exist")
    func atp() {
        #expect(check(3, [0x40, 0xFF, 0, 1, 0, 0, 0, 0]) == nil)
        #expect(check(3, [0xC0, 0, 0, 1, 0, 0, 0, 0]) == nil)
        #expect(check(3, [0x90, 7, 0, 1, 0, 0, 0, 0]) == nil)
        #expect(check(3, [0x90, 8, 0, 1, 0, 0, 0, 0]) == .malformedATP)
        #expect(check(3, [0x00, 0, 0, 1, 0, 0, 0, 0]) == .malformedATP)
        #expect(check(3, [0x40, 0xFF, 0, 1, 0, 0, 0]) == .malformedATP)
    }

    @Test("ADSP: short headers, and packets that open a connection without its parameters")
    func adsp() {
        func packet(_ descriptor: UInt8, more: Int = 0) -> [UInt8] {
            [UInt8](repeating: 0, count: 12) + [descriptor] + [UInt8](repeating: 0, count: more)
        }
        #expect(check(7, packet(0x40)) == nil)
        #expect(check(7, packet(0x80)) == nil)
        #expect(check(7, packet(0x85)) == nil)
        #expect(check(7, packet(0x81, more: 8)) == nil)
        #expect(check(7, packet(0x81, more: 7)) == .malformedADSP)
        #expect(check(7, [UInt8](repeating: 0, count: 12)) == .malformedADSP)
    }

    // MARK: - IP

    private func ip(
        _ proto: UInt8, offset: Int = 0, more: Bool = false, from: [UInt8] = [10, 0, 0, 1], to: [UInt8] = [10, 0, 0, 2],
        _ data: [UInt8]
    ) -> [UInt8] {
        let total = 20 + data.count, fragment = offset / 8 | (more ? 0x2000 : 0)
        return [0x45, 0, UInt8(total >> 8), UInt8(total & 0xFF), 0, 1, UInt8(fragment >> 8), UInt8(fragment & 0xFF), 64, proto, 0, 0]
            + from + to + data
    }

    private func tcp(flags: UInt8, header: UInt8 = 5) -> [UInt8] {
        [4, 0, 0, 80, 0, 0, 0, 0, 0, 0, 0, 0, header << 4, flags, 0, 0, 0, 0, 0, 0]
    }

    @Test("IP in MacIP: the ping of death, LAND, and headers that lie")
    func ip() {
        let ping: [UInt8] = [8, 0, 0, 0, 0, 1, 0, 1]
        #expect(check(22, ip(1, ping)) == nil)
        #expect(check(22, ip(1, offset: 65_480, ping)) == nil)
        #expect(check(22, ip(1, offset: 65_512, ping + ping)) == .pingOfDeath)
        #expect(check(22, ip(6, from: [10, 0, 0, 2], tcp(flags: 2))) == .sentToItself)
        #expect(check(22, ip(1, from: [127, 0, 0, 1], ping)) == .forgedSender)
        #expect(check(22, ip(1, from: [255, 255, 255, 255], ping)) == .forgedSender)

        #expect(check(22, ip(6, tcp(flags: 2))) == nil)
        #expect(check(22, ip(6, tcp(flags: 2, header: 4))) == .malformedIP)
        #expect(check(22, ip(6, tcp(flags: 2, header: 6))) == .malformedIP)
        #expect(check(22, ip(6, offset: 8, ping)) == .malformedIP)
        #expect(check(22, ip(17, [0, 53, 0, 53, 0, 8, 0, 0])) == nil)
        #expect(check(22, ip(17, [0, 53, 0, 53, 0, 9, 0, 0])) == .malformedIP)
        // The rest of a long UDP datagram comes in other fragments.
        #expect(check(22, ip(17, more: true, [0, 53, 0, 53, 4, 0, 0, 0])) == nil)

        var wrong = ip(1, ping)
        wrong[0] = 0x65
        #expect(check(22, wrong) == .malformedIP)
        wrong = ip(1, ping)
        wrong[3] = 200
        #expect(check(22, wrong) == .malformedIP)
        #expect(check(22, [0x45]) == .malformedIP)
        #expect(check(22, [0x4F] + ip(1, ping).dropFirst()) == .malformedIP)
    }

    @Test("Many new connections in a second are a flood, for the Mac they go to alone")
    func synFlood() {
        let firewall = PacketFirewall(), start = ContinuousClock.now
        func open(
            _ last: UInt8, from sender: UInt8 = 1, flags: UInt8 = 2, after seconds: Double = 0
        ) -> PacketFirewallRule? {
            var packet = ip(6, to: [10, 0, 0, last], tcp(flags: flags))
            packet[15] = sender
            return firewall.violation(inIPv4: Data(packet), now: start + .seconds(seconds))
        }
        for _ in 0..<PacketFirewall.maxNewConnectionsPerSender { #expect(open(2) == nil) }
        #expect(open(2) == .synFlood)
        // One sender does not use up what the Mac takes from all of them.
        for _ in 0..<500 { _ = open(2) }
        for sender in [UInt8](100...149) { #expect(open(2, from: sender) == nil) }
        #expect(open(2, from: 160) == .synFlood)
        #expect(open(2, flags: 0x12) == nil)
        #expect(open(2, flags: 0x10) == nil)
        #expect(open(3) == nil)
        #expect(open(2, after: 1) == nil)
    }

    @Test("Connections to many other addresses do not make the firewall forget a flood")
    func synFloodWithDecoys() {
        let firewall = PacketFirewall(), now = ContinuousClock.now
        func open(_ address: Int) -> PacketFirewallRule? {
            firewall.violation(
                inIPv4: Data(ip(6, to: [10, UInt8(address >> 16), UInt8(address >> 8 & 0xFF), UInt8(address & 0xFF)], tcp(flags: 2))),
                now: now
            )
        }
        for _ in 0...PacketFirewall.maxNewConnectionsPerSender { _ = open(2) }
        for decoy in 0..<(PacketFirewall.maxCounted + 300) { _ = open(1000 + decoy) }
        #expect(open(2) == .synFlood)
        #expect(open(100_000) == .synFlood)
    }

    @Test("No broken datagram crashes the check, of any type and length")
    func anyBytes() {
        var generator = SystemRandomNumberGenerator()
        for type in [UInt8](1...7) + [22] {
            for length in 0..<64 {
                for _ in 0..<20 {
                    var bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
                    if type == 22, length > 0 { bytes[0] = 0x45 }
                    _ = PacketFirewall().violation(in: DDPDatagram(
                        source: Self.outside, destination: Self.mac, protocolType: type, payload: Data(bytes)
                    ))
                }
            }
        }
    }

    // MARK: - Log

    @Test("The log counts what repeats, shows the newest first, and stays small")
    func log() {
        let log = PacketFirewallLog(), start = Date(timeIntervalSince1970: 1000)
        func block(_ source: String, _ destination: String = "1.2.3", after seconds: Double) {
            log.record(.malformedNBP, origin: "aurp", source: source, destination: destination, at: start + seconds)
        }
        block("300.1", after: 0)
        block("300.2", after: 1)
        block("300.1", "1.2.4", after: 2)
        let rows = log.snapshot()
        #expect(rows.map(\.source) == ["300.1", "300.2"])
        #expect(rows.map(\.count) == [2, 1])
        #expect(rows[0].destination == "1.2.4")
        #expect(rows[0].firstSeen == start)
        #expect(rows[0].lastSeen == start + 2)

        for index in 0..<PacketFirewallLog.maxEntries { block("400.\(index)", after: 3 + Double(index)) }
        #expect(log.snapshot().count == PacketFirewallLog.maxEntries)
        #expect(!log.snapshot().contains { $0.source.hasPrefix("300") })
        log.clear()
        #expect(log.snapshot().isEmpty)
    }

    @Test("A flood with changing senders writes few log lines")
    func noticesAreLimited() {
        let log = PacketFirewallLog(), start = ContinuousClock.now
        for _ in 0..<1000 { _ = log.nextNotice(now: start) }
        #expect(log.nextNotice(now: start + .seconds(59)) > PacketFirewallLog.maxNoticesPerMinute)
        #expect(log.nextNotice(now: start + .seconds(60)) == 1)
    }
}
