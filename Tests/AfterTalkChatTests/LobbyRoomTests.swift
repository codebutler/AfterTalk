// LobbyRoomTests.swift
// AfterTalkChatTests

@testable import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat

/// A Mac with GlobalTalk Chat, and what it has shown so far.
private actor Mac {
    private let node: AppleTalkNode
    private let client: ChatClient
    private var reading: Task<Void, Never>?
    private(set) var lines: [ChatLine] = []

    init(_ name: String, on ether: VirtualEthernet, node number: UInt8, room: AppleTalkAddress) async throws {
        node = ether.node(number)
        try await node.start()
        let socket = try await node.openSocket(nil)
        client = ChatClient(io: socket, socket: socket.number, room: room)
        let news = try await client.join(as: name)
        reading = Task { [weak self] in
            do { for try await line in news { await self?.add(line) } } catch {}
        }
    }

    private func add(_ line: ChatLine) { lines.append(line) }
    func send(_ text: String) async throws { try await client.send(text) }
    var messages: [String] { lines.filter { $0.event == .message || $0.event == .action }.map(\.summary) }
    var people: [String] { get async { await client.users.filter { $0.presence == .online }.map(\.nickname).sorted() } }
    func leave() async {
        reading?.cancel()
        await client.leave()
        node.close()
    }
}

/// An AfterTalk with the Lobby and a network of Macs.
private struct Computer {
    let ether = VirtualEthernet()
    let lobby: LobbyService
    let room: LobbyRoom

    init(_ number: Int, name: String, friends: [Int] = []) {
        let friends = Set(friends.map { SimulatedKeys($0).author })
        lobby = LobbyService(keys: SimulatedKeys(number), nodeName: name, isFriend: { friends.contains($0) })
        let ether = ether
        room = LobbyRoom(lobby, on: AppleTalkNetworks(find: { ["a"] }, make: { interface in
            let mac: [UInt8] = [2, 0, 0, 0, 0, UInt8(number)]
            return AppleTalkNetwork(
                interface: interface, io: LocalAppleTalkService(device: ether.attach(mac: mac), mac: mac)
            )
        }))
    }

    func start() async {
        await lobby.start()
        await room.start()
    }

    func address() async throws -> AppleTalkAddress { try #require(await room.snapshot?.places.first).address }

    func stop() async {
        await room.stop()
        await lobby.stop()
    }

    static func link(_ a: Computer, _ b: Computer) async {
        let id = UUID(), (a, b) = (a.lobby, b.lobby)
        await a.connect(id) { await b.receive($0, from: id) }
        await b.connect(id) { await a.receive($0, from: id) }
    }
}

/// A connection to a cable with the networks 100 to 105, whose router answers GetNetInfo.
private actor RoutedCable: AppleTalkSelfAddressingIO {
    nonisolated let isNonExtendedLocalTalk = false
    nonisolated let isSingleSocketBound: Bool
    private nonisolated let queue = DatagramQueue(capacity: 16)

    init(isSingleSocketBound: Bool) { self.isSingleSocketBound = isSingleSocketBound }
    func open(interface: String, promiscuous: Bool) {}
    func close() { queue.close() }
    func acquiredLocalAddress() -> AppleTalkAddress? { AppleTalkAddress(network: 100, node: 9, socket: 0) }
    func setLocalAddress(network: UInt16, node: UInt8) {}
    func readDDP() async throws -> AppleTalkDatagram? { try await queue.pop() }
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) {
        guard protocolType == ZIPConstants.ddpProtocolType, payload.first == 5 else { return }
        queue.push(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: 6, destinationNet: 100, destinationNode: 9,
            destinationSocket: sourceSocket, protocolType: ZIPConstants.ddpProtocolType,
            payload: ZIPBuilder.getNetInfoReply(
                flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
                networkRange: AppleTalkNetworkRange(start: 100, end: 105), requestedZoneName: "",
                multicastAddress: [9, 0, 7, 0, 0, 1], defaultZoneName: "Ether"
            )
        ))
    }
}

@Suite("Lobby room", .timeLimit(.minutes(1)))
struct LobbyRoomTests {
    private static let note = "Lobby: \(LobbyRoom.note)"

    @Test("Macs of two computers and the people at them talk to each other")
    func conversation() async throws {
        let (eric, dana) = (Computer(1, name: "Eric"), Computer(2, name: "Dana's Mac"))
        await eric.start()
        await dana.start()
        await Computer.link(eric, dana)
        let bob = try await Mac("Bob", on: eric.ether, node: 9, room: eric.address())
        let zoe = try await Mac("Zoe", on: dana.ether, node: 9, room: dana.address())
        try await dana.room.enter()

        #expect(await eventually { await bob.people == ["Bob", "Dana's Mac/AfterTalk", "Dana's Mac/Zoe"] })
        #expect(await eventually { await zoe.people == ["Dana's Mac", "Eric/Bob", "Zoe"] })
        #expect(await eventually {
            let nodes = await eric.lobby.nodes
            return nodes.map(\.name) == ["Dana's Mac", "Eric"] && nodes[0].people.map(\.computer) == [nil, "AfterTalk"]
                && nodes[1].people.map(\.name) == ["Bob"]
        })

        await dana.room.setIdle(true)
        #expect(await eventually { await eric.lobby.nodes.first?.idle.map(\.name) == ["Dana's Mac"] })
        #expect(await eventually { await eric.room.snapshot?.users.filter(\.isIdle).map(\.nickname) == ["Dana's Mac/AfterTalk"] })
        await dana.room.setIdle(false)
        #expect(await eventually { await eric.room.snapshot?.users.allSatisfy { !$0.isIdle } == true })

        try await bob.send("Hello")
        #expect(await eventually { await zoe.messages == [Self.note, "Eric/Bob: Hello"] })
        try await zoe.send("/me waves")
        #expect(await eventually { await bob.messages == [Self.note, "Bob: Hello", "* Dana's Mac/Zoe waves"] })
        try await dana.room.post("Hi Bob")
        #expect(await eventually { await bob.messages.last == "Dana's Mac/AfterTalk: Hi Bob" })
        #expect(await eventually { await zoe.messages.count == 4 })
        #expect(await zoe.messages.last == "Dana's Mac: Hi Bob")
        #expect(await dana.lobby.lines.map(\.text) == ["Hello", "waves", "Hi Bob"])
        // Each room has its own numbers, and a Mac with GlobalTalk Chat gets words.
        let hello = try #require(await dana.room.snapshot?.lines.first { $0.text == "Hello" })
        try await dana.room.react("👍", to: hello.id)
        try await dana.room.post("Bye", about: hello.id)
        #expect(await eventually { await bob.messages.last == "Dana's Mac/AfterTalk: (to Bob: “Hello”) Bye" })
        let there = await eric.room.snapshot?.lines ?? []
        let original = there.first { $0.text == "Hello" }
        #expect(original != nil && there.last?.about?.line == original?.id)
        #expect(ChatReaction.all(in: there)[original?.id ?? 0]?.map(\.nicknames) == [["Dana's Mac/AfterTalk"]])

        await zoe.leave()
        #expect(await eventually { await bob.people == ["Bob", "Dana's Mac/AfterTalk"] })
        await bob.leave()
        await eric.stop()
        await dana.stop()
    }

    @Test("A picture of a trusted peer shows by itself, and one of a stranger when the user asks for it")
    func pictures() async throws {
        let (eric, dana, zoe) = (
            Computer(1, name: "Eric"), Computer(2, name: "Dana", friends: [1]), Computer(3, name: "Zoe", friends: [2])
        )
        for computer in [eric, dana, zoe] { await computer.start() }
        await Computer.link(eric, dana)
        await Computer.link(dana, zoe)
        try await eric.room.enter()
        let mac = try await Mac("Bob", on: zoe.ether, node: 9, room: zoe.address())
        let picture = try #require(samplePicture(width: 64, height: 48))
        try await eric.room.post(picture)
        try await eric.room.post("My cat")
        for computer in [eric, dana, zoe] { #expect(await eventually { await computer.room.snapshot?.lines.contains { $0.text == "My cat" } == true }) }

        #expect(await eric.room.snapshot?.pictures.values.first == picture.inLobby)
        let atDana = try #require(await dana.room.snapshot)
        #expect(atDana.pictures.values.first == picture.inLobby)
        #expect(atDana.lines.contains { $0.event == .picture(picture.size) && !$0.isClosed })

        let atZoe = try #require(await zoe.room.snapshot)
        let line = try #require(atZoe.lines.first { $0.event == .picture(picture.size) })
        #expect(line.isClosed && atZoe.pictures.isEmpty)
        try await zoe.room.showPicture(of: line.id)
        #expect(await zoe.room.snapshot?.pictures == [line.id: picture.inLobby])
        // The line goes to the Mac over the network, so it can come after the room has it.
        #expect(await eventually { await mac.messages.contains("Eric/AfterTalk: [Picture, 64 x 48]") })
        await #expect(throws: LobbyService.Problem.noPicture) { try await zoe.room.showPicture(of: line.id + 1) }
        await mac.leave()
        for computer in [eric, dana, zoe] { await computer.stop() }
    }

    @Test("Pictures of a trusted peer from before the room opened come back")
    func earlierPictures() async throws {
        let (eric, dana) = (Computer(1, name: "Eric"), Computer(2, name: "Dana", friends: [1]))
        await eric.start()
        await dana.lobby.start()
        await Computer.link(eric, dana)
        let picture = try #require(samplePicture(width: 64, height: 48))
        // More than can be had of one person. The first of them must not keep the others away.
        for height in 30..<42 {
            try await eric.lobby.post(#require(samplePicture(width: 64, height: height)), as: LobbyPerson(name: "Eric"))
        }
        try await eric.lobby.post(picture, as: LobbyPerson(name: "Eric"))
        #expect(await eventually { await dana.lobby.lines.count == 13 })
        // The room opens with all of them as its history.
        await dana.room.start()
        await eric.lobby.setPeople([LobbyPerson(name: "Eric")])
        #expect(await eventually { await dana.room.snapshot?.pictures.count == 10 })
        #expect(await dana.room.snapshot?.pictures.values.contains(picture.inLobby) == true)
        for computer in [eric, dana] { await computer.stop() }
    }

    @Test("Someone who comes later reads the note and then what was said")
    func history() async throws {
        let (eric, dana) = (Computer(1, name: "Eric"), Computer(2, name: "Dana"))
        await eric.lobby.start()
        await dana.start()
        await Computer.link(eric, dana)
        let bob = LobbyPerson(name: "Bob")
        for number in 1...60 {
            try await eric.lobby.post("Line \(number) " + String(repeating: "x", count: 200), as: bob)
        }
        #expect(await eventually { await dana.room.snapshot?.lines.count == 60 })
        let zoe = try await Mac("Zoe", on: dana.ether, node: 9, room: dana.address())
        #expect(await eventually { await zoe.messages.last?.hasPrefix("Eric/Bob: Line 60 ") == true })
        // Not all of it fits into the one answer, but the note does.
        #expect(await zoe.messages.first == Self.note)

        // The room of a computer that starts again has its own people's lines too.
        await eric.room.start()
        let ben = try await Mac("Ben", on: eric.ether, node: 9, room: eric.address())
        #expect(await eventually { await ben.messages.last?.hasPrefix("Bob: Line 60 ") == true })
        await zoe.leave()
        await ben.leave()
        await eric.stop()
        await dana.stop()
    }

    @Test("Turning the Lobby off closes the room, and turning it on opens it with the same person in it")
    func offAndOn() async throws {
        let eric = Computer(1, name: "Eric")
        await eric.start()
        try await eric.room.enter()
        #expect(await eventually { await eric.lobby.nodes.count == 1 })
        await eric.lobby.stop()
        #expect(await eventually { await eric.room.snapshot == nil })
        await #expect(throws: LobbyService.Problem.isOff) { try await eric.room.post("Anyone?") }
        await eric.lobby.start()
        #expect(await eventually { await eric.lobby.nodes.first?.people == [LobbyPerson(name: "Eric")] })
        await eric.lobby.setNodeName("Attic")
        #expect(await eventually { await eric.lobby.nodes.first?.people == [LobbyPerson(name: "Attic")] })
        await eric.room.leave()
        #expect(await eventually { await eric.lobby.nodes.isEmpty })
        await eric.stop()
    }

    @Test("Macs behind a router neither find the room nor get in")
    func farMacs() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 1, node: 5, socket: 0))
        var configuration = try ChatServerConfiguration(roomName: LobbyRoom.name)
        configuration.sharedNote = LobbyRoom.note
        let server = ChatServer(
            link: AppleTalkServerLink(io: link, interface: "test"), socketNumber: 205, configuration: configuration
        )
        try await server.start()
        func ask(from network: UInt16) {
            for type in [GlobalTalkChat.nbpType, RoomProtocol.nbpType] {
                link.deliver(AppleTalkDatagram(
                    sourceNet: network, sourceNode: 10, sourceSocket: 250, destinationNet: 1, destinationNode: 5,
                    destinationSocket: NBPConstants.nisSocket, protocolType: DDPConstants.protocolNBP,
                    payload: NBPBuilder.lookupPacket(
                        object: "=", type: type, zone: "*", id: 1,
                        address: AppleTalkAddress(network: network, node: 10, socket: 250)
                    )
                ))
            }
            link.deliver(AppleTalkDatagram(
                sourceNet: network, sourceNode: 10, sourceSocket: 250, destinationNet: 1, destinationNode: 5,
                destinationSocket: 205, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: network, userBytes: GlobalTalkChat.userBytes,
                    payload: ChatRequest.login(ChatLogin(nickname: "From \(network)")).encoded(), exactlyOnce: true, bitmap: 1
                )
            ))
        }
        ask(from: 700)
        ask(from: 1)
        #expect(await eventually { await link.sent(type: DDPConstants.protocolATP).count > 0 })
        #expect(await eventually { await link.sent(type: DDPConstants.protocolNBP).map(\.destination.network) == [1, 1] })
        #expect(await link.sent(type: DDPConstants.protocolATP).map(\.destination.network) == [1])
        await server.stop()
    }

    @Test("Every network number of the cable counts, which the router tells", arguments: [false, true])
    func cableRange(eachSocketNeedsConnection: Bool) async throws {
        let network = eachSocketNeedsConnection
            ? AppleTalkNetwork(interface: "a", openingEachSocket: { _ in RoutedCable(isSingleSocketBound: true) })
            : AppleTalkNetwork(interface: "a", io: RoutedCable(isSingleSocketBound: false))
        try await network.start(mark: NBPName(object: "1", type: "Mark", zone: "*"))
        let socket = try await network.bindSocket(205)
        let members = CableMembers(of: socket, link: .shared(network))
        #expect(members.contains(100) && !members.contains(103))
        #expect(await eventually { members.contains(103) })
        #expect(!members.contains(106))
        await network.stop()
    }

    @Test("Computers with many people leave places for the others")
    func sharedPlaces() {
        func guests(_ computer: String, _ count: Int) -> [ChatGuest] {
            (0..<count).map { ChatGuest(computer: .init(id: computer, name: computer), name: "\($0)", nickname: "\(computer)/\($0)") }
        }
        var room = ChatRoom(shared: ("Lobby", "Note"))
        func online(_ computer: String) -> Int {
            room.users.count { $0.guest?.computer.id == computer && $0.presence == .online }
        }
        let crowds = guests("A", 90) + guests("B", 90)
        room.setGuests(Set(crowds), date: .now)
        #expect(online("A") > 30 && online("B") > 30)
        room.setGuests(Set(crowds + guests("Z", 2)), date: .now)
        #expect(online("Z") == 2)
        // Nobody comes or goes without a change.
        let last = room.lines.last?.id
        room.setGuests(Set(crowds + guests("Z", 2)), date: .now)
        #expect(room.lines.last?.id == last)
    }

    @Test("In a full Lobby nobody who is shown leaves because others come")
    func fullLobby() async throws {
        let studio = Computer(1, name: "Studio")
        await studio.start()
        var others: [LobbyService] = []
        func people(_ count: Int) -> [LobbyPerson] { (1...count).map { LobbyPerson(name: String(format: "a%02d", $0)) } }
        // Zoe comes last in the list of her computer, and first among the names in the room.
        for (number, list) in [people(31) + [LobbyPerson(name: "Zoe")], people(27), people(27), people(29)].enumerated() {
            let other = LobbyService(keys: SimulatedKeys(number + 2), nodeName: "Node \(number)")
            await other.start()
            await other.setPeople(list)
            let id = UUID(), lobby = studio.lobby
            await other.connect(id) { await lobby.receive($0, from: id) }
            await lobby.connect(id) { await other.receive($0, from: id) }
            others.append(other)
        }
        @Sendable func online() async -> Set<String> {
            Set(await studio.room.snapshot?.users.filter { $0.presence == .online }.map(\.nickname) ?? [])
        }
        #expect(await eventually { await online().contains("Node 0/Zoe") })
        #expect(await eventually { await studio.lobby.nodes.count == 4 })
        // The nodes can come in any order, and the room shows them a moment after the Lobby knows them.
        #expect(await eventually {
            let online = await online()
            return (0..<4).allSatisfy { online.contains("Node \($0)/a01") }
        })
        let before = await online()
        await others[3].setPeople(people(30))
        #expect(await eventually { await studio.lobby.nodes.last?.people.count == 30 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(await online() == before)
        for other in others { await other.stop() }
        await studio.stop()
    }

    @Test("Names of guests fit and can't be taken")
    func names() throws {
        func name(_ person: String, _ node: String) -> String {
            LobbyRoom.guest(LobbyPerson(name: person), at: node, Data([1])).nickname
        }
        #expect(name("Bob", "Eric") == "Eric/Bob")
        #expect(name("Eric", "Eric") == "Eric/AfterTalk")
        let guest = LobbyRoom.guest(LobbyPerson(name: "aftertalk", computer: "Macintosh Plus"), at: "Eric", Data([1]))
        #expect(guest.nickname == "Eric/AfterTalk/Mac", "Who uses AfterTalk there is someone else")
        #expect(LobbyRoom.shortName("Eric/AfterTalk", here: "Ada") == "Eric")
        #expect(LobbyRoom.shortName("Eric/AfterTalk", here: "eric") == "Eric/AfterTalk")
        #expect(LobbyRoom.shortName("Eric/Bob", here: nil) == "Eric/Bob")
        #expect(name("Bob", "A/C") == "A-C/Bob")
        #expect(name("Bob", "A very long name of a computer") == "A very long name of a comp/Bob")
        #expect(name("Someone with quite a long name", "A very long name") == "A very long/Someone with quite")
        var room = ChatRoom(shared: ("Lobby", "Note"))
        room.setGuests([ChatGuest(computer: .init(id: "x", name: "Eric"), name: "Bob", nickname: "Eric/Bob")], date: .now)
        let node = ChatNode(network: 1, node: 2)
        let session = try room.logIn(ChatLogin(nickname: "Eric/Bob"), from: node, date: .now).session
        room.keepAlive(session.id, date: .now)
        #expect(room.user(session.user)?.nickname == "Eric-Bob")
        #expect(throws: ChatRoom.Problem.nickname) { try room.logIn(ChatLogin(nickname: "lobby"), from: node, date: .now) }
        room.setGuests([], date: .now)
        #expect(room.lines.map(\.summary) == ["Eric/Bob joined", "Eric-Bob joined", "Eric/Bob left"])
        #expect(room.lines.map(\.isRelayed) == [true, false, true])
    }
}
