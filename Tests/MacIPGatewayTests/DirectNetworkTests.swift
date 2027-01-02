// DirectNetworkTests.swift
// MacIPGatewayTests
//
// MacIP connected directly to the local network, against a pretend network with a DHCP server.

#if !os(WASI)
import Foundation
import Synchronization
import Testing
import Utilities
@testable import AppleTalkCore
@testable import MacIPGateway

private func ip(_ last: UInt8) -> IPv4Address { IPv4Address(10, 77, 0, last) }
private let ownHardware: [UInt8] = [2, 0, 0, 0, 0, 1]
private let routerHardware: [UInt8] = [2, 0, 0, 0, 0, 0xFE]
private let server = IPv4Address(203, 0, 113, 5)

/// A network whose hosts answer ARP, with a DHCP server on the router.
private actor PretendLAN: LANPort {
    struct Closed: Error {}

    private var hosts: [IPv4Address: [UInt8]]
    private var offers: [IPv4Address]
    private var lease: UInt32
    private var refusesRenewal = false
    private var checksAddresses = false
    private(set) var addresses: [UInt32] = []
    private(set) var ip: [(to: [UInt8], packet: IPv4Packet)] = []
    private(set) var arp: [ARPPacket] = []
    private(set) var dhcp: [BOOTPPacket] = []
    private(set) var isClosed = false
    private let inbox: AsyncStream<Data>
    private let feed: AsyncStream<Data>.Continuation

    init(hosts: [IPv4Address: [UInt8]] = [:], offers: [IPv4Address] = [], lease: UInt32 = 3600) {
        self.hosts = hosts.merging([IPv4Address(10, 77, 0, 1): routerHardware]) { given, _ in given }
        self.offers = offers
        self.lease = lease
        (inbox, feed) = AsyncStream.makeStream()
    }

    func setAddresses(_ addresses: [UInt32]) { self.addresses = addresses }
    func refuseRenewal() { refusesRenewal = true }
    /// Whether the DHCP server looks for a user of an address before it offers it.
    func checkAddresses() { checksAddresses = true }
    func setOffers(_ offers: [IPv4Address]) { self.offers = offers }
    func close() {
        isClosed = true
        feed.finish()
    }
    nonisolated func receive() async throws -> [Data] {
        for await frame in inbox { return [frame] }
        throw Closed()
    }

    func inject(_ packet: IPv4Packet, from hardware: [UInt8] = routerHardware) {
        feed.yield(EthernetFrame(
            destination: ownHardware, source: hardware, type: EthernetFrame.typeIPv4, payload: packet.serialize()
        ).serialize())
    }

    func inject(_ packet: ARPPacket) {
        feed.yield(EthernetFrame(
            destination: EthernetFrame.broadcast, source: packet.senderHardware, type: EthernetFrame.typeARP,
            payload: packet.serialize()
        ).serialize())
    }

    func send(_ data: Data) throws {
        guard !isClosed else { throw Closed() }
        let frame = try #require(EthernetFrame(data))
        #expect(frame.source == ownHardware)
        #expect(LocalLANPort.frameLengths.contains(data.count))
        if frame.type == EthernetFrame.typeARP {
            let packet = try #require(ARPPacket(frame.payload))
            arp.append(packet)
            if packet.operation == ARPPacket.request, packet.senderIP != packet.targetIP, let hardware = hosts[packet.targetIP] {
                inject(ARPPacket(
                    operation: ARPPacket.reply, senderHardware: hardware, senderIP: packet.targetIP,
                    targetHardware: ownHardware, targetIP: packet.senderIP
                ))
            }
            return
        }
        let packet = try #require(IPv4Packet.parse(frame.payload, validateChecksum: true))
        if let udp = UDPPacket.parse(packet.payload, validateChecksum: false), packet.protocolNumber == 17,
           udp.destinationPort == BOOTPConstants.serverPort {
            let request = try BOOTPPacket.parse(udp.payload)
            if checksAddresses, request.dhcpMessageType == .discover, let next = offers.first {
                let router = IPv4Address(10, 77, 0, 1)
                let before = arp.count
                inject(ARPPacket(operation: ARPPacket.request, senderHardware: routerHardware, senderIP: router, targetIP: next))
                Task { [self] in
                    try? await Task.sleep(for: .milliseconds(50))
                    let isUsed = arp.dropFirst(before).contains { $0.operation == ARPPacket.reply && $0.senderIP == next }
                    if !isUsed { #expect(throws: Never.self) { try self.answer(request) } }
                }
            } else {
                try answer(request)
            }
        } else {
            ip.append((frame.destination, packet))
        }
    }

    private func answer(_ request: BOOTPPacket) throws {
        dhcp.append(request)
        #expect(Array(request.chaddr.prefix(6)) != ownHardware)
        let kind: DHCPMessageType
        var address = IPv4Address.zero
        switch request.dhcpMessageType {
        case .discover:
            guard let next = offers.first else { return }
            (kind, address) = (.offer, next)
        case .request where request.ciaddr != .zero:
            (kind, address) = (refusesRenewal ? .nak : .ack, IPv4Address(rawValue: request.ciaddr.rawValue))
        case .request:
            let wanted = try #require(request.optionValue(.requestedIPAddress).flatMap { IPv4Address(bigEndianBytes: $0) })
            (kind, address) = (offers.contains(wanted) ? .ack : .nak, wanted)
        case .decline:
            offers.removeFirst()
            return
        default:
            return
        }
        let reply = BOOTPPacket(
            op: .bootReply, xid: request.xid, flags: request.flags,
            yiaddr: NetBootIPv4(rawValue: kind == .nak ? 0 : address.rawValue), chaddr: request.chaddr,
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([kind.rawValue])),
                DHCPRawOption(code: .serverIdentifier, value: IPv4Address(10, 77, 0, 1).bigEndianData),
                DHCPRawOption(code: .leaseTime, value: IPv4Address(rawValue: lease).bigEndianData),
                DHCPRawOption(code: .dnsServer, value: IPv4Address(10, 77, 0, 53).bigEndianData),
            ]
        )
        let router = IPv4Address(10, 77, 0, 1)
        let udp = UDPPacket(sourcePort: 67, destinationPort: 68, payload: reply.encode())
        inject(IPv4Packet(
            identification: 1, protocolNumber: 17, source: router, destination: .broadcast,
            payload: udp.serialize(sourceIP: router, destinationIP: .broadcast)
        ))
    }
}

/// The direct mode on a pretend network, with one gateway.
private final class Harness: Sendable {
    let lan: PretendLAN
    let network: DirectNetwork
    let uplink: Int
    let log = PacketFirewallLog()
    let used = Mutex<Set<IPv4Address>>([])
    /// Of those, the ones whose Mac sent something lately but does not answer now.
    let silent = Mutex<Set<IPv4Address>>([])
    let place: Mutex<LANHost?>
    let moves = Mutex(0)
    private let received = Mutex<[IPv4Packet]>([])

    init(_ lan: PretendLAN, range: ClosedRange<IPv4Address>? = nil) async throws {
        self.lan = lan
        let host = LANHost(
            interface: "lan0", hardwareAddress: ownHardware, address: ip(2),
            subnet: try #require(IPv4Subnet(network: ip(0), prefixLength: 24)), router: ip(1), dnsServer: ip(1)
        )
        place = Mutex(host)
        let holder = Mutex<Harness?>(nil)
        network = DirectNetwork(
            settings: MacIPDirectSettings(range: range), openPort: { _ in await lan.isClosed ? PretendLAN() : lan },
            findHost: {
                guard let harness = holder.withLock({ $0 }) else { return host }
                return harness.place.withLock { $0 }
            }, pace: 0.1, firewallLog: log
        )
        let inUse = { @Sendable (address: IPv4Address, mustAnswer: Bool) in
            holder.withLock { harness in
                guard let harness, harness.used.withLock({ $0.contains(address) }) else { return false }
                return !mustAnswer || harness.silent.withLock { !$0.contains(address) }
            }
        }
        let arrive = { @Sendable (data: Data) in
            guard let packet = IPv4Packet.parse(data, validateChecksum: true) else { return }
            holder.withLock { $0?.received.withLock { $0.append(packet) } }
        }
        uplink = await network.attach(interface: "test", isInUse: inUse, send: arrive).id
        holder.withLock { $0 = self }
        _ = try await network.start { _ in holder.withLock { $0?.moves.withLock { $0 += 1 } } }
    }

    func mac(_ node: UInt8) -> DirectClient { DirectClient(AppleTalkAddress(network: 1, node: node, socket: 72), uplink: uplink) }

    func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(20)
        while .now < end {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    func arrived(_ count: Int) async -> [IPv4Packet] {
        _ = await eventually { received.withLock { $0.count >= count } }
        return received.withLock { $0 }
    }
}

private func udp(from source: IPv4Address, to destination: IPv4Address, _ count: Int = 4) -> IPv4Packet {
    IPv4Packet(
        identification: 7, protocolNumber: 17, source: source, destination: destination,
        payload: UDPPacket(sourcePort: 5000, destinationPort: 6000, payload: Data(repeating: 1, count: count))
            .serialize(sourceIP: source, destinationIP: destination)
    )
}

@Suite("MacIP directly on the network", .timeLimit(.minutes(2)))
struct DirectNetworkTests {
    @Test("A Mac gets an address from the DHCP server, keeps it, and gives it back")
    func lease() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        let mac = setup.mac(9)
        #expect(await setup.network.assign(to: mac) == ip(100))
        #expect(await setup.network.assign(to: mac) == ip(100))
        #expect(await setup.lan.addresses == [ip(100).rawValue])
        #expect(await setup.network.learnedDNS == ip(53))
        #expect(await setup.lan.dhcp.map(\.dhcpMessageType) == [.discover, .request])
        // It tells the network where the address is.
        #expect(await setup.lan.arp.contains { $0.senderIP == ip(100) && $0.targetIP == ip(100) })
        #expect(await setup.network.claim(ip(100), for: setup.mac(8)) == false)

        await setup.network.giveBack(ip(100))
        #expect(await setup.lan.addresses.isEmpty)
        #expect(await setup.eventually { await setup.lan.dhcp.last?.dhcpMessageType == .release })
        await setup.network.stop()
        #expect(await setup.lan.isClosed)
    }

    @Test("An offered address that another computer uses is declined")
    func conflict() async throws {
        let setup = try await Harness(PretendLAN(hosts: [ip(100): [2, 0, 0, 0, 0, 50]], offers: [ip(100), ip(101)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(101))
        #expect(await setup.lan.dhcp.map(\.dhcpMessageType) == [.discover, .request, .decline, .discover, .request])
        await setup.network.stop()
    }

    @Test("The address of this computer or the router is never given to a Mac")
    func reserved() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(2)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == nil)
        #expect(await setup.network.claim(ip(1), for: setup.mac(9)) == false)
        #expect(await setup.network.claim(IPv4Address(192, 168, 1, 5), for: setup.mac(9)) == false)
        #expect(await setup.lan.addresses.isEmpty)
        await setup.network.stop()
    }

    @Test("Leases are renewed while the Mac is there, and end when it is not")
    func renewal() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)], lease: 1000))
        let network = setup.network
        #expect(await network.assign(to: setup.mac(9)) == ip(100))
        setup.used.withLock { $0 = [ip(100)] }
        let start = ContinuousClock.now

        await network.maintain(uplink: setup.uplink, now: start + .seconds(400))
        #expect(await setup.lan.dhcp.count == 2)
        await network.maintain(uplink: setup.uplink, now: start + .seconds(600))
        #expect(await setup.lan.dhcp.count == 3)
        #expect(await setup.lan.dhcp.last?.ciaddr.rawValue == ip(100).rawValue)
        #expect(network.table.holding(of: ip(100)) != nil)

        // The server has forgotten the lease, as after a restart. It gives the same address again.
        await setup.lan.refuseRenewal()
        await setup.lan.checkAddresses()
        await network.maintain(uplink: setup.uplink, now: start + .seconds(1200))
        #expect(network.table.holding(of: ip(100))?.lease != nil)
        #expect(network.table.holding(of: ip(100))?.isPaused == false)
        #expect(await setup.lan.addresses == [ip(100).rawValue])
        #expect(await setup.lan.dhcp.suffix(2).map(\.dhcpMessageType) == [.discover, .request])
        #expect(await setup.lan.dhcp.suffix(2).allSatisfy { $0.optionValue(.requestedIPAddress) == ip(100).bigEndianData })

        // Now another computer has it.
        await setup.lan.setOffers([ip(101)])
        await network.maintain(uplink: setup.uplink, now: start + .seconds(2400))
        #expect(network.table.holding(of: ip(100)) == nil)

        // The Mac still uses it. Without the server's word it is not the Mac's anymore.
        #expect(await network.claim(ip(100), for: setup.mac(9)) == false)
        await network.stop()
    }

    @Test("An address that the DHCP server did not confirm is asked for again, less often each time")
    func confirmedLater() async throws {
        let setup = try await Harness(PretendLAN())
        let network = setup.network
        setup.used.withLock { $0 = [ip(100)] }
        #expect(await network.claim(ip(100), for: setup.mac(9)))
        #expect(network.table.holding(of: ip(100))?.lease == nil)

        let now = ContinuousClock.now + .seconds(70)
        await network.maintain(uplink: setup.uplink, now: now)
        #expect(network.table.holding(of: ip(100))?.checkAt == now + .seconds(120))
        await network.maintain(uplink: setup.uplink, now: now + .seconds(120))
        #expect(network.table.holding(of: ip(100))?.checkAt == now + .seconds(360))

        await setup.lan.setOffers([ip(100)])
        await network.maintain(uplink: setup.uplink, now: now + .seconds(360))
        #expect(network.table.holding(of: ip(100))?.lease != nil)
        await network.stop()
    }

    @Test("When no address is left, one comes back from a Mac that sent something lately but doesn't answer")
    func reclaimed() async throws {
        let setup = try await Harness(PretendLAN(), range: ip(200)...ip(201))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(200))
        #expect(await setup.network.assign(to: setup.mac(8)) == ip(201))
        setup.used.withLock { $0 = [ip(200), ip(201)] }
        #expect(await setup.network.assign(to: setup.mac(7)) == nil)
        setup.silent.withLock { $0 = [ip(201)] }
        #expect(await setup.network.assign(to: setup.mac(7)) == ip(201))
        #expect(setup.network.table.holding(of: ip(200))?.client == setup.mac(9))
        await setup.network.stop()
    }

    @Test("A Mac that was connected to another network keeps its address", arguments: [false, true])
    func otherUplink(oldOneAnswers: Bool) async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        setup.used.withLock { $0 = oldOneAnswers ? [ip(100)] : [] }
        let second = await setup.network.attach(interface: "second", isInUse: { _, _ in false }, send: { _ in }).id
        let moved = DirectClient(AppleTalkAddress(network: 2, node: 9, socket: 72), uplink: second)
        // A Mac first asks whether somebody has its address, and keeps it only when nobody answers.
        if oldOneAnswers {
            #expect(await setup.eventually { setup.network.answersLookup(for: ip(100), from: moved) })
        } else {
            for _ in 0..<20 {
                #expect(!setup.network.answersLookup(for: ip(100), from: moved))
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(await setup.network.claim(ip(100), for: moved) == !oldOneAnswers)
        #expect(setup.network.table.holding(of: ip(100))?.client == (oldOneAnswers ? setup.mac(9) : moved))
        #expect(setup.network.table.holding(of: ip(100))?.lease != nil)
        await setup.network.stop()
    }

    @Test("A lease that the server doesn't renew in time ends when it runs out")
    func expiry() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)], lease: 1000))
        let network = setup.network
        #expect(await network.assign(to: setup.mac(9)) == ip(100))
        setup.used.withLock { $0 = [ip(100)] }
        network.table.update(ip(100)) { $0.lease?.server = ip(66) } // Nobody is there.
        let start = ContinuousClock.now
        await network.maintain(uplink: setup.uplink, now: start + .seconds(840))
        let next = try #require(network.table.holding(of: ip(100)))
        #expect(next.checkAt <= start + .seconds(1000))
        await network.stop()
    }

    @Test("A Mac that gets another node keeps its lease, and one that gets its old node gets another address")
    func otherNode() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)], lease: 1000))
        let network = setup.network
        #expect(await network.assign(to: setup.mac(9)) == ip(100))
        setup.used.withLock { $0 = [ip(100)] }
        await network.move(ip(100), to: setup.mac(10))
        await network.maintain(uplink: setup.uplink, now: .now + .seconds(600))
        let asked = await setup.lan.dhcp.map(\.chaddr)
        #expect(asked.count == 3)
        #expect(Set(asked).count == 1)
        #expect(await network.identity(of: setup.mac(9)).hardwareAddress != Array(asked[0].prefix(6)))
        await network.stop()
    }

    @Test("An address is given back when its Mac is off")
    func switchedOff() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        let network = setup.network
        #expect(await network.assign(to: setup.mac(9)) == ip(100))
        await network.maintain(uplink: setup.uplink, now: .now + .seconds(7200))
        #expect(network.table.holdings.isEmpty)
        #expect(await setup.eventually { await setup.lan.dhcp.last?.dhcpMessageType == .release })
        await network.stop()
    }

    @Test("A range gives the first free address, and takes back those of Macs that are gone")
    func range() async throws {
        let lan = PretendLAN(hosts: [ip(200): [2, 0, 0, 0, 0, 50]])
        let setup = try await Harness(lan, range: ip(200)...ip(202))
        setup.used.withLock { $0 = [ip(201)] }
        // .200 is another computer's, and a Mac from before the start has .201.
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(202))
        #expect(await setup.network.claim(ip(201), for: setup.mac(8)))
        #expect(await setup.network.assign(to: setup.mac(7)) == ip(202))
        #expect(await setup.lan.dhcp.isEmpty)
        await setup.network.stop()
    }

    @Test("Several Macs that ask at once get different addresses")
    func together() async throws {
        let setup = try await Harness(PretendLAN(), range: ip(200)...ip(240))
        let given = await withTaskGroup(of: IPv4Address?.self) { group in
            for node in UInt8(1)...4 { group.addTask { await setup.network.assign(to: setup.mac(node)) } }
            return await group.reduce(into: [IPv4Address?]()) { $0.append($1) }
        }
        #expect(given.allSatisfy { $0 != nil })
        #expect(Set(given).count == 4)
        await setup.network.stop()
    }

    @Test("A range outside the network is an error that names both")
    func wrongRange() async throws {
        await #expect(throws: DirectNetworkError.rangeOutsideNetwork(
            start: "10.78.0.5", end: "10.78.0.9", subnet: "10.77.0.0/24"
        )) { _ = try await Harness(PretendLAN(), range: IPv4Address(10, 78, 0, 5)...IPv4Address(10, 78, 0, 9)) }
    }

    @Test("Packets go to the router or to the computer itself, once its hardware address is known")
    func sending() async throws {
        let neighbor: [UInt8] = [2, 0, 0, 0, 0, 5]
        let setup = try await Harness(PretendLAN(hosts: [ip(5): neighbor], offers: [ip(100), ip(101)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        await setup.network.send(udp(from: ip(100), to: server))
        await setup.network.send(udp(from: ip(100), to: ip(5)))
        await setup.network.send(udp(from: ip(100), to: ip(66)))
        await setup.network.send(udp(from: ip(100), to: ip(255)))
        #expect(await setup.eventually { await setup.lan.ip.count == 3 })
        let sent = await setup.lan.ip
        #expect(sent.first { $0.packet.destination == server }?.to == routerHardware)
        #expect(sent.first { $0.packet.destination == ip(5) }?.to == neighbor)
        #expect(sent.first { $0.packet.destination == ip(255) }?.to == EthernetFrame.broadcast)
        await setup.network.stop()
    }

    @Test("ARP requests for a Mac are answered, and its address is defended")
    func arp() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        let other: [UInt8] = [2, 0, 0, 0, 0, 50]
        await setup.lan.inject(ARPPacket(operation: 1, senderHardware: other, senderIP: ip(5), targetIP: ip(99)))
        await setup.lan.inject(ARPPacket(operation: 1, senderHardware: other, senderIP: ip(5), targetIP: ip(100)))
        #expect(await setup.eventually { await setup.lan.arp.contains { $0.operation == ARPPacket.reply } })
        let answers = await setup.lan.arp.filter { $0.operation == ARPPacket.reply }
        #expect(answers == [ARPPacket(
            operation: 2, senderHardware: ownHardware, senderIP: ip(100), targetHardware: other, targetIP: ip(5)
        )])

        let announced = { @Sendable in await setup.lan.arp.count { $0.senderIP == ip(100) && $0.targetIP == ip(100) } }
        #expect(await setup.eventually { await announced() == 2 })
        for _ in 0..<5 {
            await setup.lan.inject(ARPPacket(operation: 1, senderHardware: other, senderIP: ip(100), targetIP: ip(100)))
        }
        #expect(await setup.eventually { await announced() == 3 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await announced() == 3)
        await setup.network.stop()
    }

    @Test("What arrives for a Mac reaches it, but nothing uninvited from the internet")
    func receiving() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        await setup.lan.inject(udp(from: server, to: ip(100)))
        await setup.lan.inject(udp(from: ip(5), to: ip(101)))
        await setup.lan.inject(udp(from: ip(5), to: ip(100)))
        #expect(await setup.arrived(1).map(\.source) == [ip(5)])
        #expect(setup.log.snapshot().map(\.rule) == [.unsolicitedFromInternet])

        await setup.network.send(udp(from: ip(100), to: server))
        // In fragments, which arrive as one packet.
        for data in udp(from: server, to: ip(100), 1200).fragment(mtu: 576) {
            await setup.lan.inject(try #require(IPv4Packet.parse(data, validateChecksum: true)))
        }
        let whole = try #require(await setup.arrived(2).last)
        #expect(whole.source == server)
        #expect(whole.payload.count == 1208)
        await setup.network.stop()
    }

    @Test("Macs find the other computers of the network")
    func lookups() async throws {
        let setup = try await Harness(PretendLAN(hosts: [ip(5): [2, 0, 0, 0, 0, 5]], offers: [ip(100)]))
        let mac = setup.mac(9)
        #expect(await setup.network.assign(to: mac) == ip(100))
        #expect(!setup.network.answersLookup(for: ip(100), from: mac))
        #expect(await setup.eventually { setup.network.answersLookup(for: ip(5), from: mac) })
        #expect(!setup.network.answersLookup(for: ip(66), from: mac))
        await setup.network.stop()
    }

    @Test("When this computer moves to another network, the addresses are gone and the gateways start again")
    func moving() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        await setup.network.checkNetwork()
        #expect(setup.moves.withLock { $0 } == 0)

        setup.place.withLock { $0 = nil }
        await setup.network.checkNetwork()
        #expect(await setup.network.problem != nil)
        #expect(!setup.network.table.holdings.isEmpty)

        setup.place.withLock {
            $0 = LANHost(
                interface: "lan0", hardwareAddress: ownHardware, address: IPv4Address(10, 78, 0, 2),
                subnet: IPv4Subnet(network: IPv4Address(10, 78, 0, 0), prefixLength: 24)!, router: nil, dnsServer: server
            )
        }
        await setup.network.checkNetwork()
        #expect(setup.moves.withLock { $0 } == 1)
        #expect(setup.network.table.holdings.isEmpty)
        #expect(await setup.network.problem == nil)
        await setup.network.stop()
    }

    @Test("Another DNS server on the same network changes no address")
    func newDNSServer() async throws {
        let setup = try await Harness(PretendLAN(offers: [ip(100)]))
        #expect(await setup.network.assign(to: setup.mac(9)) == ip(100))
        setup.place.withLock { $0?.dnsServer = server }
        await setup.network.checkNetwork()
        #expect(setup.moves.withLock { $0 } == 0)
        #expect(setup.network.table.holdings.count == 1)
        #expect(await !setup.lan.isClosed)
        #expect(await setup.network.host?.dnsServer == server)

        // A new router with the address of a Mac
        setup.place.withLock { $0?.router = ip(100) }
        await setup.network.checkNetwork()
        #expect(setup.moves.withLock { $0 } == 1)
        #expect(setup.network.table.holdings.isEmpty)
        await setup.network.stop()
    }

    @Test("A network that is stopped while it opens its port leaves nothing open")
    func stoppedWhileOpening() async throws {
        let lan = PretendLAN()
        let host = LANHost(
            interface: "lan0", hardwareAddress: ownHardware, address: ip(2),
            subnet: try #require(IPv4Subnet(network: ip(0), prefixLength: 24)), router: ip(1), dnsServer: ip(1)
        )
        let (opening, started) = AsyncStream<Void>.makeStream()
        let (stopped, goOn) = AsyncStream<Void>.makeStream()
        let network = DirectNetwork(
            settings: MacIPDirectSettings(), openPort: { _ in
                started.yield()
                for await _ in stopped { break }
                return lan
            }, findHost: { host }, pace: 0.1, firewallLog: PacketFirewallLog()
        )
        let start = Task { try await network.start { _ in } }
        for await _ in opening { break }
        await network.stop()
        goOn.yield()
        await #expect(throws: (any Error).self) { _ = try await start.value }
        #expect(await lan.isClosed)
    }
}

@Suite("MacIP gateway on the local network", .timeLimit(.minutes(2)))
struct DirectGatewayTests {
    /// The names of a Mac that answers lookups for `address` itself, as MacTCP does.
    private static func answer(_ io: NATAndGatewayRobustnessTests.TestIO, from node: UInt8, for address: IPv4Address) async throws {
        let name = address.description
        let tuple = Data([0, 1, node, 72, 0, UInt8(name.utf8.count)]) + Data(name.utf8) + Data([9]) + Data("IPADDRESS".utf8) + Data([1, 0x2A])
        await io.receive(from: node, type: DDPConstants.protocolNBP, Data([0x31, 1]) + tuple)
    }

    @Test("A name reply takes an address over only when its holder is silent")
    func takeover() async throws {
        let io = NATAndGatewayRobustnessTests.TestIO()
        let host = AppleTalkSocketHost(io: io, interface: "test", options: .init(address: AppleTalkAddress(network: 1, node: 100, socket: 72)))
        _ = try await host.start()
        let lan = PretendLAN()
        let subnet = try #require(IPv4Subnet(network: ip(0), prefixLength: 24))
        let network = DirectNetwork(
            settings: MacIPDirectSettings(range: ip(200)...ip(220)), openPort: { _ in lan },
            findHost: {
                LANHost(interface: "lan0", hardwareAddress: ownHardware, address: ip(2), subnet: subnet, router: ip(1), dnsServer: ip(1))
            }, pace: 0.05, firewallLog: PacketFirewallLog()
        )
        _ = try await network.start { _ in }
        let configuration = MacIPGatewayConfiguration(
            subnet: subnet, gatewayIP: ip(2), direct: MacIPDirectSettings(range: ip(200)...ip(220))
        )
        let gateway = MacIPGateway(
            node: host, interfaceName: "test", configuration: configuration,
            uplink: { DirectUplink(network: network, interface: "test", configuration: configuration, send: $0) }
        )
        try await gateway.start()

        let holder = { @Sendable in network.table.holding(of: ip(100))?.client.node }
        func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
            let end = ContinuousClock.now + .seconds(20)
            while .now < end {
                if try await condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        // A Mac with an address set by hand.
        #expect(await eventually {
            await io.receive(from: 20, type: MacIPConstants.ddpProtocolIP, udp(from: ip(100), to: ip(5)).serialize())
            return holder() == 20
        })

        let isAnswering = Task {
            while !Task.isCancelled {
                try? await Self.answer(io, from: 20, for: ip(100))
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        for _ in 0..<15 {
            try await Self.answer(io, from: 21, for: ip(100))
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(holder() == 20)
        isAnswering.cancel()
        await isAnswering.value

        // A packet that waits for the Mac arrives at its new node. Repeated, because a packet waits for only 5
        // seconds, and a stalled machine may take longer.
        await gateway.expireLeases(asOf: Date() + 86_400)
        #expect(try await eventually {
            await lan.inject(udp(from: ip(5), to: ip(100)))
            try await Task.sleep(for: .milliseconds(100))
            try await Self.answer(io, from: 21, for: ip(100))
            try await Task.sleep(for: .seconds(1))
            return await !io.sentPayloads(to: 21, type: MacIPConstants.ddpProtocolIP).isEmpty
        })
        #expect(holder() == 21)
        await gateway.stop()
        await network.stop()
        await host.stop()
    }
}

@Suite("Frames of the local network")
struct LANFrameTests {
    @Test("ARP and Ethernet survive a round trip, and broken ones are refused")
    func roundTrip() throws {
        let packet = ARPPacket(operation: 1, senderHardware: ownHardware, senderIP: ip(2), targetIP: ip(5))
        #expect(ARPPacket(packet.serialize()) == packet)
        let frame = EthernetFrame(
            destination: EthernetFrame.broadcast, source: ownHardware, type: EthernetFrame.typeARP, payload: packet.serialize()
        ).serialize()
        #expect(frame.count == 60)
        #expect(try ARPPacket(#require(EthernetFrame(frame)).payload) == packet)
        #expect(ARPPacket(packet.serialize().dropLast()) == nil)
        #expect(EthernetFrame(Data(count: 13)) == nil)
        // RFC 1112 section 6.4, 224.0.0.251 and a group whose top bit is lost.
        #expect(EthernetFrame.multicast(IPv4Address(224, 128, 0, 251)) == [1, 0, 0x5E, 0, 0, 251])
    }

    @Test("A checksum that was left to the network card is completed, a whole one stays", arguments: [UInt8(6), 17])
    func checksums(number: UInt8) throws {
        let (source, destination) = (ip(5), ip(100))
        let whole = number == 17
            ? UDPPacket(sourcePort: 1, destinationPort: 2, payload: Data([1, 2, 3])).serialize(sourceIP: source, destinationIP: destination)
            : TCPPacket(sourcePort: 1, destinationPort: 2, sequenceNumber: 3, acknowledgmentNumber: 4, flags: [.ack], windowSize: 5, payload: Data([1, 2, 3]))
                .serialize(sourceIP: source, destinationIP: destination)
        func packet(_ payload: Data) -> IPv4Packet {
            IPv4Packet(identification: 1, protocolNumber: number, source: source, destination: destination, payload: payload)
        }
        #expect(packet(whole).completingChecksum().payload == whole)

        // The sum of the pseudo header, as Linux leaves it.
        var sum = [source, destination].reduce(UInt32(number) + UInt32(whole.count)) {
            $0 + ($1.rawValue >> 16) + ($1.rawValue & 0xFFFF)
        }
        while sum > 0xFFFF { sum = (sum >> 16) + (sum & 0xFFFF) }
        var partial = whole
        let field = partial.startIndex + (number == 17 ? 6 : 16)
        partial[field] = UInt8(sum >> 8)
        partial[field + 1] = UInt8(sum & 0xFF)
        #expect(partial != whole)
        #expect(packet(partial).completingChecksum().payload == whole)
    }

    @Test("TCP segments that Linux joined are split again")
    func splitting() throws {
        let data = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0) })
        let (source, destination) = (server, ip(100))
        let joined = IPv4Packet(
            identification: 1, protocolNumber: 6, source: source, destination: destination,
            payload: TCPPacket(
                sourcePort: 80, destinationPort: 2000, sequenceNumber: .max - 100, acknowledgmentNumber: 4,
                flags: [.ack, .psh, .fin], windowSize: 5, payload: data
            ).serialize(sourceIP: source, destinationIP: destination)
        )
        let parts = joined.splittingTCP(mtu: 576)
        #expect(parts.allSatisfy { $0.serialize().count <= 576 })
        let segments = try parts.map {
            try #require(TCPPacket.parse($0.payload, sourceIP: source, destinationIP: destination, validateChecksum: true))
        }
        #expect(segments.reduce(into: Data()) { $0.append($1.payload) } == data)
        #expect(segments.map { $0.flags.contains(.fin) }.firstIndex(of: true) == segments.count - 1)
        #expect(segments[1].sequenceNumber == UInt32.max &- 100 &+ UInt32(segments[0].payload.count))
        #expect(udp(from: source, to: destination, 2000).splittingTCP(mtu: 576).count == 1)
    }

    @Test("Ranges as people write them", arguments: [
        ("10.0.0.5-10.0.0.9", "10.0.0.9"), (" 10.0.0.5 – 9 ", "10.0.0.9"), ("10.0.0.5-10.0.1.9", "10.0.1.9"),
    ])
    func ranges(text: String, end: String) throws {
        let bounds = try #require(try MacIPDirectSettings.bounds(ofRange: text))
        #expect(bounds.start == "10.0.0.5")
        #expect(bounds.end == end)
    }

    @Test("Broken ranges are refused", arguments: ["10.0.0.5", "10.0.0.9-10.0.0.5", "10.0.0.5-300", "a-b", "10.0.0.5-6-7"])
    func badRanges(text: String) throws {
        #expect(throws: MacIPGatewayConfigError.invalidDirectRange(text)) { try MacIPDirectSettings.bounds(ofRange: text) }
        #expect(try MacIPDirectSettings.bounds(ofRange: " ") == nil)
    }
}
#endif
