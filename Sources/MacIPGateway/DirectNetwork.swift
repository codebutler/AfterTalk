// DirectNetwork.swift
// MacIPGateway
//
// MacIP connected directly to the local network: Macs get addresses of that network.
//
// A Mac on AppleTalk has no Ethernet address that the network could send to, and Wi-Fi only carries frames
// from hardware addresses that have signed in. So every frame uses this computer's own hardware address: it
// answers ARP requests for the addresses of the Macs ("proxy ARP", RFC 1027) and sorts what arrives by its IP
// address. VirtualBox and others connect virtual machines over Wi-Fi in the same way.
//
// - ARP: RFC 826. Checking that an address is free and defending it: RFC 5227.
// - Addresses from the network's own DHCP server: RFC 2131, in DirectNetwork+DHCP.swift.

#if !os(WASI)
import AppleTalkCore
import Foundation
import Logging
import Utilities

let directLogger = Logger(label: "com.codebutler.aftertalk.macip.direct")

/// Why MacIP can't connect Macs directly to the network.
enum DirectNetworkError: Error, LocalizedError, Equatable {
    case noNetwork(interface: String?)
    case rangeOutsideNetwork(start: String, end: String, subnet: String)

    var errorDescription: String? {
        switch self {
        case .noNetwork(nil):
            "MacIP can't connect directly: this computer has no Ethernet or Wi-Fi connection with an IPv4 address."
        case .noNetwork(let interface?):
            "MacIP can't connect directly: \(interface) has no IPv4 address."
        case .rangeOutsideNetwork(let start, let end, let subnet):
            "The addresses \(start)-\(end) are not in this computer's network, which is \(subnet)."
        }
    }
}

/// The local network as MacIP's gateways use it together: it holds the addresses of their Macs and carries
/// their packets.
actor DirectNetwork {
    /// A gateway that is connected.
    struct Uplink: Sendable {
        /// The network that its Macs are on, such as `en0` or `ltoudp://…`.
        let interface: String
        /// Takes an IPv4 packet for one of its Macs.
        let inbox: AsyncStream<Data>.Continuation
        /// Asks the network whether a Mac uses an address.
        let isInUse: MacIPAddressCheck
    }

    let settings: MacIPDirectSettings
    /// How long an address is kept for a Mac that is not heard from, unless the DHCP server says more.
    let idleLifetime: Duration
    private let openPort: LANPortOpener
    private let findHost: @Sendable () -> LANHost?
    private let pace: Double
    private let firewallLog: PacketFirewallLog

    nonisolated let table = DirectAddressTable()
    private(set) var host: LANHost?
    private var port: (any LANPort)?
    private(set) var problem: String?
    private var readerTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var onChange: @Sendable (LANHost) async -> Void = { _ in }
    /// Changes on every stop, so that a connection that is being made then notices.
    private var generation: UInt64 = 0

    var uplinks: [Int: Uplink] = [:]
    private var nextUplinkID = 0
    private var firewall = PacketFirewall()
    private var internetGuard: InternetGuard?
    private var reassembler = IPv4Reassembler()

    /// Packets that wait for the hardware address of the next host.
    private var waitingPackets: [IPv4Address: [Data]] = [:]
    private var resolving: Set<IPv4Address> = []
    private var lastDefense: [IPv4Address: ContinuousClock.Instant] = [:]
    /// Addresses that are being checked, and those of them that are in use.
    private var probing: [IPv4Address: Int] = [:]
    private var probeAnswers: Set<IPv4Address> = []
    /// Addresses of the range that turned out to be in use, until when they are not tried again.
    private var busy: [IPv4Address: ContinuousClock.Instant] = [:]
    /// Addresses on their way to a Mac.
    private var claimed: Set<IPv4Address> = []
    /// Addresses whose Macs are being looked for now.
    private var presenceChecks: Set<IPv4Address> = []
    private var assignments: [DirectClient: Task<IPv4Address?, Never>] = [:]
    private var failedClaims: [IPv4Address: ContinuousClock.Instant] = [:]
    /// Addresses whose lease the DHCP server did not renew.
    private var ended: Set<IPv4Address> = []

    // DHCP, by transaction.
    var dhcpReplies: [UInt32: [BOOTPPacket]] = [:]
    var dhcpWaiters: [UInt32: CheckedContinuation<BOOTPPacket?, Never>] = [:]
    private(set) var learnedDNS: IPv4Address?

    /// - Parameters:
    ///   - findHost: This computer's place in the network now.
    ///   - pace: Multiplies every wait for an answer, for tests.
    init(
        settings: MacIPDirectSettings,
        idleLifetime: Duration = .seconds(3600),
        openPort: @escaping LANPortOpener,
        findHost: (@Sendable () -> LANHost?)? = nil,
        pace: Double = 1,
        firewallLog: PacketFirewallLog = .shared
    ) {
        self.settings = settings
        self.idleLifetime = idleLifetime
        self.openPort = openPort
        self.findHost = findHost ?? { [interface = settings.interface] in LANHost.current(interface: interface) }
        self.pace = pace
        self.firewallLog = firewallLog
    }

    func pause(_ duration: Duration) async { try? await Task.sleep(for: duration * pace) }

    // MARK: - Starting, stopping and changes of the network

    /// Connects to the network.
    ///
    /// - Parameter onChange: Called when this computer moved to another network or got another address. All
    ///   addresses are gone then, and the gateways have to start again.
    /// - Returns: This computer's place in the network.
    func start(onChange: @escaping @Sendable (LANHost) async -> Void) async throws -> LANHost {
        let mine = generation
        self.onChange = onChange
        var found = findHost()
        // When the computer has just started, its network may still be on its way.
        for _ in 0..<10 where found == nil {
            await pause(.seconds(1))
            try Task.checkCancellation()
            found = findHost()
        }
        guard let found else { throw DirectNetworkError.noNetwork(interface: settings.interface) }
        try await connect(to: found, generation: mine)
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await self?.checkNetwork()
            }
        }
        return found
    }

    /// The Macs keep their addresses, and go on using them when MacIP starts again. So they are not given back.
    func stop() async {
        generation &+= 1
        monitorTask?.cancel()
        monitorTask = nil
        for uplink in uplinks.values { uplink.inbox.finish() }
        uplinks.removeAll()
        await disconnect()
        host = nil
    }

    private func connect(to new: LANHost, generation mine: UInt64) async throws {
        if let range = settings.range,
           !new.subnet.isUsableHost(range.lowerBound) || !new.subnet.isUsableHost(range.upperBound) {
            throw DirectNetworkError.rangeOutsideNetwork(
                start: "\(range.lowerBound)", end: "\(range.upperBound)", subnet: "\(new.subnet)"
            )
        }
        let opened = try await openPort(new.interface)
        guard generation == mine else {
            await opened.close()
            throw CancellationError()
        }
        host = new
        port = opened
        problem = nil
        internetGuard = InternetGuard(localNetwork: (new.subnet.network.rawValue, new.subnet.mask.rawValue))
        readerTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    for frame in try await opened.receive() { await self?.receive(frame) }
                }
            } catch {
                await self?.portFailed(opened, error)
            }
        }
        // Addresses that were held before the port had to be opened again.
        await updateFilter()
        guard generation == mine else { throw CancellationError() }
        directLogger.info("Connected to \(new.interface) as \(new.address) in \(new.subnet)")
    }

    private func disconnect() async {
        readerTask?.cancel()
        readerTask = nil
        let old = port
        port = nil
        resetAddresses()
        await old?.close()
    }

    private func resetAddresses() {
        table.clear()
        waitingPackets.removeAll()
        busy.removeAll()
        failedClaims.removeAll()
        ended.removeAll()
        lastDefense.removeAll()
        learnedDNS = nil
        reassembler = IPv4Reassembler()
    }

    private func portFailed(_ failed: any LANPort, _ error: any Error) async {
        guard let port, port as AnyObject === failed as AnyObject else { return }
        self.port = nil
        readerTask = nil
        problem = Self.text(of: error)
        directLogger.warning("The connection to \(host?.interface ?? "the network") failed: \(error)")
        await failed.close()
    }

    private static func text(of error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? "\(error)"
    }

    func checkNetwork() async {
        guard let now = findHost() else {
            problem = Self.text(of: DirectNetworkError.noNetwork(interface: settings.interface))
            return
        }
        // A router that took a Mac's address could not be reached while that Mac keeps it.
        let isRouterHeld = now.router != host?.router && now.router.map { table.holding(of: $0) != nil || claimed.contains($0) } == true
        let moved = host.map { !now.isSamePlace(as: $0) } ?? true || isRouterHeld
        guard moved || port == nil else {
            // The router or the DNS server may be another one.
            host = now
            problem = nil
            return
        }
        let mine = generation
        do {
            if moved {
                await disconnect()
                host = nil
            }
            try await connect(to: now, generation: mine)
            if moved { await onChange(now) }
        } catch where generation == mine {
            problem = Self.text(of: error)
        } catch {
            // Stopped meanwhile.
        }
    }

    // MARK: - Gateways

    /// Connects a gateway. What arrives for its Macs goes through `send`, in order, and is dropped when a slow
    /// network can't take any more.
    func attach(
        interface: String, isInUse: @escaping MacIPAddressCheck,
        send: @escaping @Sendable (Data) async -> Void
    ) -> (id: Int, delivery: Task<Void, Never>) {
        nextUplinkID += 1
        let (packets, inbox) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
        uplinks[nextUplinkID] = Uplink(interface: interface, inbox: inbox, isInUse: isInUse)
        return (nextUplinkID, Task { for await packet in packets { await send(packet) } })
    }

    func detach(_ id: Int) async {
        uplinks.removeValue(forKey: id)?.inbox.finish()
        table.drop(uplink: id)
        await updateFilter()
    }

    // MARK: - Giving out addresses

    /// Addresses that no Mac may have: this computer's and the router's.
    private func isReserved(_ address: IPv4Address) -> Bool {
        guard let host else { return true }
        return !host.subnet.isUsableHost(address) || address == host.address || address == host.router
    }

    /// An address for a Mac that asks for one. The same as before, if it has one.
    func assign(to client: DirectClient) async -> IPv4Address? {
        if let held = table.address(of: client) { return held }
        // A Mac repeats its request while the first one is still being answered.
        if let running = assignments[client] { return await running.value }
        let task = Task { await settings.range == nil ? leaseAddress(for: client) : pickAddress(for: client) }
        assignments[client] = task
        defer { assignments[client] = nil }
        return await task.value
    }

    private func leaseAddress(for client: DirectClient) async -> IPv4Address? {
        for _ in 0..<2 {
            guard let (address, lease) = await obtainLease(for: identity(of: client)) else { return nil }
            if isReserved(address) || table.holding(of: address) != nil || !claimed.insert(address).inserted {
                directLogger.warning("The DHCP server offered \(address), which can't be used")
                await releaseLease(address, lease)
                return nil
            }
            defer { claimed.remove(address) }
            if await !probe([address]).isEmpty {
                // RFC 2131 section 3.1, step 5.
                directLogger.warning("The DHCP server offered \(address), but another computer uses it")
                await declineLease(address, lease)
                continue
            }
            ended.remove(address)
            return await hold(address, for: client, lease: lease) ? address : nil
        }
        return nil
    }

    private func pickAddress(for client: DirectClient) async -> IPv4Address? {
        guard let range = settings.range else { return nil }
        for round in 0..<2 {
            let now = ContinuousClock.now
            busy = busy.filter { $0.value > now }
            var checked: Set<IPv4Address> = []
            for raw in range.lowerBound.rawValue...range.upperBound.rawValue where checked.count < 8 {
                let address = IPv4Address(rawValue: raw)
                let isTaken = isReserved(address) || table.holding(of: address) != nil || claimed.contains(address)
                if !isTaken, busy[address] == nil { checked.insert(address) }
            }
            let candidates = checked
            guard !candidates.isEmpty else {
                // All are given out. Take back those whose Macs are gone.
                guard round == 0 else { break }
                await reclaimAddresses()
                continue
            }
            claimed.formUnion(candidates)
            defer { claimed.subtract(candidates) }
            // A Mac that had its address before this program started does not answer ARP: that is done here.
            // One that lost it just now, for not answering, has sent something lately all the same.
            async let answered = probe(candidates)
            async let asked = usedByMacs(candidates, mustAnswer: round > 0)
            let used = await answered.union(asked)
            for address in used { busy[address] = now + .seconds(600) }
            guard let free = candidates.subtracting(used).min() else { continue }
            return await hold(free, for: client, lease: nil) ? free : nil
        }
        directLogger.warning("No address from \(range.lowerBound) to \(range.upperBound) is free")
        return nil
    }

    private func usedByMacs(_ addresses: Set<IPv4Address>, mustAnswer: Bool) async -> Set<IPv4Address> {
        let questions = uplinks.values.map(\.isInUse)
        return await withTaskGroup(of: IPv4Address?.self) { group in
            for address in addresses {
                for isInUse in questions { group.addTask { await isInUse(address, mustAnswer) ? address : nil } }
            }
            return await group.reduce(into: []) { if let used = $1 { $0.insert(used) } }
        }
    }

    /// Takes an address back whose Mac does not answer, even if it sent something lately: another one waits for it.
    private func reclaimAddresses() async {
        for address in table.holdings.sorted(by: { $0.checkAt < $1.checkAt }).prefix(16).map(\.address) {
            guard let uplink = table.holding(of: address).flatMap({ uplinks[$0.client.uplink] }) else { continue }
            if await !uplink.isInUse(address, true) {
                await giveBack(address)
                return
            }
        }
    }

    /// An address that a Mac uses already: it was set by hand, or the Mac got it before this program started.
    func claim(_ address: IPv4Address, for client: DirectClient) async -> Bool {
        if let holding = table.holding(of: address) {
            if holding.client == client { return true }
            return await takeOver(holding, for: client)
        }
        guard !isReserved(address) else { return false }
        if let failed = failedClaims[address], ContinuousClock.now - failed < .seconds(30) { return false }
        guard claimed.insert(address).inserted else { return false }
        defer { claimed.remove(address) }

        // The DHCP server may have given it out, and then it has to be renewed (RFC 2131 section 3.2). It says
        // no to, or nothing about, an address outside its range, which the Mac may have been set to by hand. The
        // probe tells whether such an address is free.
        let identity = identity(of: client)
        var lease = settings.range == nil ? await confirmLease(of: address, for: identity) : nil
        // But one whose lease has ended is the server's again (section 4.4.5), which may give it out anew.
        if lease == nil, ended.contains(address) {
            lease = await obtainLease(for: identity, wanting: address)?.lease
        }
        guard lease != nil || !ended.contains(address) else {
            failedClaims[address] = .now
            return false
        }
        ended.remove(address)
        guard await probe([address]).isEmpty else {
            failedClaims = failedClaims.filter { ContinuousClock.now - $0.value < .seconds(30) }
            failedClaims[address] = .now
            directLogger.warning("A Mac uses \(address), but so does another computer in the network")
            return false
        }
        // A Mac has one address. One that it was given before is of no use now.
        if let old = table.address(of: client) { await giveBack(old) }
        return await hold(address, for: client, lease: lease)
    }

    /// Gives a Mac an address that is held for the Macs of another network, if none of those answers for it: the same
    /// Mac may have been connected to this network since.
    private func takeOver(_ holding: DirectHolding, for client: DirectClient) async -> Bool {
        let address = holding.address
        guard holding.client.uplink != client.uplink, let other = uplinks[holding.client.uplink] else { return false }
        if let failed = failedClaims[address], ContinuousClock.now - failed < .seconds(30) { return false }
        guard claimed.insert(address).inserted else { return false }
        defer { claimed.remove(address) }
        guard await !other.isInUse(address, true) else {
            failedClaims[address] = .now
            return false
        }
        guard uplinks[client.uplink] != nil, table.holding(of: address)?.client == holding.client else { return false }
        if let old = table.address(of: client) { await giveBack(old) }
        directLogger.info("The Mac with \(address) is on \(uplinks[client.uplink]?.interface ?? "") now")
        return table.update(address) {
            $0.client = client
            $0.answeredAt = nil
        }
    }

    private func hold(_ address: IPv4Address, for client: DirectClient, lease: DirectHolding.Lease?) async -> Bool {
        guard uplinks[client.uplink] != nil, port != nil,
              table.holdings.count < IPv4FrameFilter.maxAddresses else { return false }
        table.hold(DirectHolding(
            address: address, client: client, lease: lease,
            checkAt: lease?.renewAt ?? .now + (settings.range == nil ? min(.seconds(60), idleLifetime) : idleLifetime)
        ))
        await updateFilter()
        directLogger.info("Holding \(address) for \(client.network).\(client.node) on \(uplinks[client.uplink]?.interface ?? "")")
        await announce(address)
        return true
    }

    /// A Mac that has `address` says so from another AppleTalk address than before.
    func move(_ address: IPv4Address, to client: DirectClient) {
        table.update(address) { if $0.client.uplink == client.uplink { $0.client = client } }
    }

    func giveBack(_ address: IPv4Address) async {
        guard let holding = table.drop(address) else { return }
        if let lease = holding.lease { await releaseLease(address, lease) }
        await updateFilter()
    }

    private func updateFilter() async {
        guard let port else { return }
        do {
            try await port.setAddresses(table.holdings.map(\.address.rawValue))
        } catch {
            await portFailed(port, error)
        }
    }

    /// Checks the addresses of one gateway whose time has come: gives those back that no Mac uses anymore, and
    /// renews the others.
    func maintain(uplink id: Int, now: ContinuousClock.Instant = .now) async {
        guard let uplink = uplinks[id], port != nil else { return }
        for holding in table.holdings where holding.client.uplink == id && holding.checkAt <= now {
            let address = holding.address
            guard await uplink.isInUse(address, false) else {
                directLogger.info("No Mac uses \(address) anymore")
                await giveBack(address)
                continue
            }
            guard let lease = holding.lease else {
                await confirm(holding, now: now)
                continue
            }
            switch await renew(address, lease, now: now) {
            case .renewed(let new):
                table.update(address) {
                    $0.lease = new
                    $0.checkAt = new.renewAt
                }
            case .unanswered where now < lease.expiresAt:
                // Half of the time that is left, but not more than once a minute (RFC 2131 section 4.4.5).
                let limit = now < lease.rebindAt ? lease.rebindAt : lease.expiresAt
                table.update(address) { $0.checkAt = min(now + max(.seconds(60), (limit - now) / 2), lease.expiresAt) }
            case .refused, .unanswered:
                // The Mac does not know, and goes on using the address. So ask for the same one again, like a client
                // that has to start over (RFC 2131 section 4.4.5).
                if await leaseAgain(address, for: lease.identity) { continue }
                directLogger.warning("The lease of \(address) was not renewed")
                ended.insert(address)
                table.drop(address)
                await updateFilter()
            }
        }
    }

    /// Gets a new lease for an address that a Mac goes on using.
    private func leaseAgain(_ address: IPv4Address, for identity: DHCPIdentity) async -> Bool {
        table.update(address) { $0.isPaused = true }
        defer { table.update(address) { $0.isPaused = false } }
        guard let new = await obtainLease(for: identity, wanting: address)?.lease else { return false }
        guard await probe([address]).isEmpty else {
            directLogger.warning("The DHCP server offered \(address) again, but another computer uses it")
            await declineLease(address, new)
            return false
        }
        let isHeld = table.update(address) {
            $0.lease = new
            $0.checkAt = new.renewAt
        }
        // Given back meanwhile.
        if !isHeld { await releaseLease(address, new) }
        return true
    }

    /// Asks the DHCP server again about an address that it did not confirm. It may have been starting then. One that
    /// was set by hand outside the server's range is never confirmed, so ask less often each time.
    private func confirm(_ holding: DirectHolding, now: ContinuousClock.Instant) async {
        var wait = idleLifetime
        if settings.range == nil {
            if let lease = await confirmLease(of: holding.address, for: identity(of: holding.client)) {
                table.update(holding.address) {
                    $0.lease = lease
                    $0.checkAt = lease.renewAt
                }
                return
            }
            wait = min(.seconds(120) * (1 << min(holding.unconfirmed, 10)), idleLifetime)
        }
        table.update(holding.address) {
            $0.unconfirmed += 1
            $0.checkAt = now + wait
        }
    }

    // MARK: - Packets from Macs

    /// Takes a whole packet from a Mac that holds its source address.
    func send(_ packet: IPv4Packet) async {
        guard let host else { return }
        let destination = packet.destination
        if let holding = table.holding(of: destination) {
            deliver(packet, to: holding)
            return
        }
        if destination == .broadcast || destination == host.subnet.broadcast {
            await sendFrames(of: packet, to: EthernetFrame.broadcast)
        } else if destination.isMulticast {
            await sendFrames(of: packet, to: EthernetFrame.multicast(destination))
        } else {
            guard let next = host.subnet.contains(destination) ? destination : host.router else { return }
            internetGuard?.noteContact(from: packet.source.rawValue, to: destination.rawValue)
            await route(packet, to: next)
        }
    }

    private func route(_ packet: IPv4Packet, to next: IPv4Address) async {
        if let known = table.neighbor(next) {
            await sendFrames(of: packet, to: known.hardwareAddress)
            if !known.isFresh { resolve(next) }
            return
        }
        var queue = waitingPackets[next] ?? []
        // RFC 1122 section 2.3.2.2 asks for at least one.
        guard queue.count < 16, waitingPackets.count < 256 else { return }
        queue.append(contentsOf: packet.fragment(mtu: 1500))
        waitingPackets[next] = queue
        resolve(next)
    }

    private func sendFrames(of packet: IPv4Packet, to hardwareAddress: [UInt8]) async {
        for data in packet.fragment(mtu: 1500) { await sendFrame(EthernetFrame.typeIPv4, data, to: hardwareAddress) }
    }

    func sendFrame(_ type: UInt16, _ payload: Data, to hardwareAddress: [UInt8]) async {
        guard let host, let port else { return }
        let frame = EthernetFrame(destination: hardwareAddress, source: host.hardwareAddress, type: type, payload: payload)
        do {
            try await port.send(frame.serialize())
        } catch {
            // The next check of the network finds out whether it is gone for good.
            directLogger.debug("Can't send to the network: \(error)")
        }
    }

    // MARK: - ARP

    private func sendARP(
        _ operation: UInt16 = ARPPacket.request, from sender: IPv4Address, to target: IPv4Address,
        at hardwareAddress: [UInt8]? = nil
    ) async {
        guard let host else { return }
        let packet = ARPPacket(
            operation: operation, senderHardware: host.hardwareAddress, senderIP: sender,
            targetHardware: hardwareAddress ?? [UInt8](repeating: 0, count: 6), targetIP: target
        )
        await sendFrame(EthernetFrame.typeARP, packet.serialize(), to: hardwareAddress ?? EthernetFrame.broadcast)
    }

    /// Starts to look for the hardware address of `address`: three requests, a second apart.
    func resolve(_ address: IPv4Address) {
        guard let host, resolving.insert(address).inserted else { return }
        Task {
            for _ in 0..<3 {
                await sendARP(from: host.address, to: address)
                for _ in 0..<20 {
                    await pause(.milliseconds(50))
                    if !resolving.contains(address) { return }
                }
            }
            resolving.remove(address)
            waitingPackets[address] = nil
            directLogger.debug("\(address) did not answer")
        }
    }

    /// The addresses out of `addresses` that another computer uses (RFC 5227 section 2.1.1). Faster than that
    /// RFC's seven seconds, because a Mac waits for the answer.
    private func probe(_ addresses: Set<IPv4Address>) async -> Set<IPv4Address> {
        for address in addresses { probing[address, default: 0] += 1 }
        for _ in 0..<3 {
            for address in addresses { await sendARP(from: .zero, to: address) }
            await pause(.milliseconds(200))
        }
        let used = addresses.intersection(probeAnswers)
        for address in addresses {
            probing[address, default: 1] -= 1
            if probing[address] == 0 {
                probing[address] = nil
                probeAnswers.remove(address)
            }
        }
        return used
    }

    /// Tells the network where `address` is now (RFC 5227 section 2.3).
    private func announce(_ address: IPv4Address) async {
        await sendARP(from: address, to: address)
        Task {
            await pause(.seconds(2))
            if table.holding(of: address) != nil { await sendARP(from: address, to: address) }
        }
    }

    private func receiveARP(_ packet: ARPPacket, host: LANHost) async {
        let (sender, target, hardwareAddress) = (packet.senderIP, packet.targetIP, packet.senderHardware)
        // Our own, which some access points repeat or answer with.
        guard hardwareAddress != host.hardwareAddress, hardwareAddress[0] & 1 == 0 else { return }
        if probing[sender] != nil { probeAnswers.insert(sender) }
        // Another computer that is checking the same address right now.
        if sender.isZero, probing[target] != nil { probeAnswers.insert(target) }

        if let holding = table.holding(of: sender) {
            guard !holding.isPaused else { return }
            // Another computer uses the address of a Mac. Defend it, at most every ten seconds (section 2.4).
            if lastDefense[sender].map({ .now - $0 >= .seconds(10) }) ?? true {
                lastDefense[sender] = .now
                directLogger.warning("Another computer uses \(sender), which a Mac has")
                await sendARP(from: sender, to: sender)
            }
            return
        }
        let isForMac = table.holding(of: target)?.isPaused == false
        let wasAskedFor = resolving.contains(sender) && packet.operation == ARPPacket.reply
        if host.subnet.isUsableHost(sender) {
            table.learn(sender, at: hardwareAddress, addsNew: wasAskedFor || isForMac)
            if wasAskedFor || isForMac { await flush(sender, to: hardwareAddress) }
        }
        if isForMac, packet.operation == ARPPacket.request {
            await sendARP(ARPPacket.reply, from: target, to: sender, at: hardwareAddress)
        }
    }

    private func flush(_ address: IPv4Address, to hardwareAddress: [UInt8]) async {
        resolving.remove(address)
        for packet in waitingPackets.removeValue(forKey: address) ?? [] {
            await sendFrame(EthernetFrame.typeIPv4, packet, to: hardwareAddress)
        }
    }

    /// Whether the gateway should answer a Mac that looks for `address`, which is in the local network, as if it
    /// were its own. The Mac itself asks for an address before it uses it, and takes an answer for a conflict.
    nonisolated func answersLookup(for address: IPv4Address, from client: DirectClient) -> Bool {
        if let holding = table.holding(of: address) {
            guard holding.client.uplink != client.uplink else { return false }
            // The one that asks may be the same Mac, connected to another network since. MacTCP then takes an answer
            // for a conflict and gives up its address. So answer only while the Mac is there. Macs ask again.
            if let answeredAt = holding.answeredAt, ContinuousClock.now - answeredAt < .seconds(30) { return true }
            Task { await checkPresence(of: address) }
            return false
        }
        let known = table.neighbor(address)
        // Not known: look for it now, and answer when the Mac asks again.
        if known?.isFresh != true { Task { await resolve(address) } }
        return known != nil
    }

    private func checkPresence(of address: IPv4Address) async {
        guard let holding = table.holding(of: address), let uplink = uplinks[holding.client.uplink],
              presenceChecks.insert(address).inserted else { return }
        defer { presenceChecks.remove(address) }
        guard await uplink.isInUse(address, true) else { return }
        table.update(address) { if $0.client.uplink == holding.client.uplink { $0.answeredAt = .now } }
    }

    // MARK: - Packets from the network

    private func receive(_ data: Data) async {
        // What this computer sends arrives here too.
        guard let host, let frame = EthernetFrame(data), frame.source != host.hardwareAddress else { return }
        switch frame.type {
        case EthernetFrame.typeARP:
            if let packet = ARPPacket(frame.payload) { await receiveARP(packet, host: host) }
        case EthernetFrame.typeIPv4:
            receiveIPv4(frame.payload)
        default:
            break
        }
    }

    private func receiveIPv4(_ data: Data) {
        guard let packet = IPv4Packet.parse(data, validateChecksum: true) else { return }
        if packet.protocolNumber == IPProtocol.udp.rawValue, !packet.isFragmented,
           let udp = UDPPacket.parse(packet.payload, validateChecksum: false),
           udp.destinationPort == BOOTPConstants.clientPort {
            receiveDHCP(udp.payload)
            return
        }
        guard let holding = table.holding(of: packet.destination), !holding.isPaused else { return }
        // Each fragment on its own first, then what they make together.
        if let rule = PacketFirewall.violation(inIPv4: data) {
            recordBlocked(packet, by: rule)
            return
        }
        guard let whole = reassembler.process(packet) else { return }
        if let rule = internetGuard?.violation(inIPv4: whole.serialize()) {
            recordBlocked(whole, by: rule)
            return
        }
        deliver(whole.completingChecksum(), to: holding)
    }

    private func deliver(_ packet: IPv4Packet, to holding: DirectHolding) {
        if let rule = firewall.violation(inIPv4: packet.serialize()) {
            recordBlocked(packet, by: rule)
            return
        }
        guard let inbox = uplinks[holding.client.uplink]?.inbox else { return }
        for segment in packet.splittingTCP(mtu: MacIPMTU.defaultMTU) { inbox.yield(segment.serialize()) }
    }

    private func recordBlocked(_ packet: IPv4Packet, by rule: PacketFirewallRule) {
        firewallLog.record(
            rule, origin: "MacIP", source: packet.source.description, destination: packet.destination.description
        )
    }

    func noteDNS(_ server: IPv4Address) { learnedDNS = server }
}
#endif
