#if !os(WASI)
import AppleTalkCore
import Foundation
import Testing

/// Runs the filter the way the kernel does (McCanne and Jacobson, "The BSD Packet Filter", section 3.3).
private func accepts(_ filter: IPv4FrameFilter, _ frame: [UInt8]) -> Bool {
    var a: UInt32 = 0, x = 0, next = 0
    func load(_ at: Int, _ count: Int) -> UInt32? {
        at + count <= frame.count ? frame[at..<at + count].reduce(0) { $0 << 8 | UInt32($1) } : nil
    }
    while true {
        let step = filter.instructions[next]
        next += 1
        let k = Int(step.operand)
        func jump(_ isTrue: Bool) { next += Int(isTrue ? step.ifTrue : step.ifFalse) }
        switch step.code {
        case 0x20, 0x28, 0x30, 0x48:
            let count = [0x20: 4, 0x28: 2, 0x30: 1, 0x48: 2][step.code] ?? 0
            // The kernel drops a frame that is too short.
            guard let value = load(step.code == 0x48 ? x + k : k, count) else { return false }
            a = value
        case 0xB1:
            guard let value = load(k, 1) else { return false }
            x = Int(value & 0x0F) * 4
        case 0x15: jump(a == step.operand)
        case 0x45: jump(a & step.operand != 0)
        case 0x06: return step.operand != 0
        default:
            Issue.record("Unknown instruction \(step.code)")
            return false
        }
    }
}

private func ip(
    to address: UInt32, protocol number: UInt8 = 6, fragment: UInt16 = 0, options: Int = 0, port: UInt16 = 80
) -> [UInt8] {
    var frame = [UInt8](repeating: 2, count: 12) + [0x08, 0x00, UInt8(0x45 + options / 4), 0, 0, 40, 0, 1]
    frame += [UInt8(fragment >> 8), UInt8(fragment & 0xFF), 64, number, 0, 0, 10, 0, 0, 1]
    frame += withUnsafeBytes(of: address.bigEndian, Array.init) + [UInt8](repeating: 1, count: options)
    return frame + [0, 67, UInt8(port >> 8), UInt8(port & 0xFF)] + [UInt8](repeating: 0, count: 16)
}

@Suite("The kernel filter of MacIP on the local network")
struct IPv4FrameFilterTests {
    private let macs: [UInt32] = [0x0A00_0064, 0x0A00_0065]

    @Test("Frames for the Macs, ARP and DHCP answers pass, the computer's own traffic doesn't")
    func whatPasses() {
        let filter = IPv4FrameFilter(addresses: macs)
        #expect(accepts(filter, ip(to: macs[0])))
        #expect(accepts(filter, ip(to: macs[1], protocol: 17, fragment: 0x2010)))
        #expect(!accepts(filter, ip(to: 0x0A00_0009)))
        #expect(accepts(filter, [UInt8](repeating: 0xFF, count: 12) + [0x08, 0x06] + [UInt8](repeating: 0, count: 46)))
        #expect(!accepts(filter, [UInt8](repeating: 0xFF, count: 12) + [0x86, 0xDD] + [UInt8](repeating: 0, count: 46)))

        #expect(accepts(filter, ip(to: .max, protocol: 17, port: 68)))
        #expect(accepts(filter, ip(to: .max, protocol: 17, options: 8, port: 68)))
        #expect(!accepts(filter, ip(to: .max, protocol: 17, port: 67)))
        #expect(!accepts(filter, ip(to: .max, protocol: 6, port: 68)))
        // A later fragment has no ports.
        #expect(!accepts(filter, ip(to: .max, protocol: 17, fragment: 2, port: 68)))
        #expect(!accepts(filter, [1, 2, 3]))
    }

    @Test("It works with no address and with as many as fit")
    func sizes() {
        #expect(!accepts(IPv4FrameFilter(addresses: []), ip(to: macs[0])))
        let many = (0..<UInt32(IPv4FrameFilter.maxAddresses + 50)).map { 0x0A01_0000 + $0 }
        let filter = IPv4FrameFilter(addresses: many)
        #expect(accepts(filter, ip(to: many[0])))
        #expect(accepts(filter, ip(to: many[IPv4FrameFilter.maxAddresses - 1])))
        #expect(!accepts(filter, ip(to: many[IPv4FrameFilter.maxAddresses])))
        #expect(accepts(filter, ip(to: .max, protocol: 17, port: 68)))
    }
}

@Suite("Uninvited from the internet")
struct InternetGuardTests {
    private let mac: UInt32 = 0xC633_6464 // 198.51.100.100, in a network with public addresses
    private let server: UInt32 = 0xCB00_7105 // 203.0.113.5

    private func packet(from source: UInt32, _ number: UInt8, _ header: [UInt8]) -> Data {
        var bytes: [UInt8] = [0x45, 0, 0, UInt8(20 + header.count), 0, 1, 0, 0, 64, number, 0, 0]
        for address in [source, mac] { bytes += withUnsafeBytes(of: address.bigEndian, Array.init) }
        return Data(bytes + header)
    }

    private func tcp(_ flags: UInt8) -> [UInt8] { [UInt8](repeating: 0, count: 12) + [0x50, flags] + [UInt8](repeating: 0, count: 6) }

    @Test("Only hosts that the Mac contacted may start something, and only for a while")
    func contacts() {
        let firewall = InternetGuard(localNetwork: (0xC633_6400, 0xFFFF_FF00))
        let now = ContinuousClock.now
        let syn = packet(from: server, 6, tcp(0x02))
        #expect(firewall.violation(inIPv4: syn, now: now) == .unsolicitedFromInternet)
        #expect(firewall.violation(inIPv4: packet(from: server, 17, [0, 53, 4, 0, 0, 8, 0, 0]), now: now) == .unsolicitedFromInternet)
        #expect(firewall.violation(inIPv4: packet(from: server, 1, [8, 0, 0, 0]), now: now) == .unsolicitedFromInternet)
        // Answers, which the Mac's own TCP judges, and errors.
        #expect(firewall.violation(inIPv4: packet(from: server, 6, tcp(0x12)), now: now) == nil)
        #expect(firewall.violation(inIPv4: packet(from: server, 1, [3, 1, 0, 0]), now: now) == nil)

        firewall.noteContact(from: mac, to: server, now: now)
        #expect(firewall.violation(inIPv4: syn, now: now + .seconds(60)) == nil)
        #expect(firewall.violation(inIPv4: syn, now: now + .seconds(601)) == .unsolicitedFromInternet)
        #expect(firewall.violation(inIPv4: packet(from: server + 1, 6, tcp(0x02)), now: now) == .unsolicitedFromInternet)
    }

    @Test("The local network may, also with public addresses")
    func local() {
        let firewall = InternetGuard(localNetwork: (0xC633_6400, 0xFFFF_FF00))
        for source: UInt32 in [0xC633_6405, 0x0A01_0203, 0xC0A8_0101, 0xAC1F_FFFF, 0xA9FE_0101, 0x6440_0001] {
            #expect(firewall.violation(inIPv4: packet(from: source, 6, tcp(0x02))) == nil)
        }
        for source: UInt32 in [0xC633_6505, 0xAC20_0001, 0x6480_0001, 0x0B00_0001] {
            #expect(firewall.violation(inIPv4: packet(from: source, 6, tcp(0x02))) == .unsolicitedFromInternet)
        }
    }
}
#endif
