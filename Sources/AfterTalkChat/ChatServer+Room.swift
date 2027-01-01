// ChatServer+Room.swift
// AfterTalkChat
//
// Lets AfterTalk Chat, our own program for classic Macs, into a room, next to the Macs with GlobalTalk Chat.
// The protocol is in docs/CLASSIC_CHAT_PROTOCOL.md.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Utilities

/// What a ``ChatServer`` remembers about the Macs with AfterTalk Chat.
struct RoomDesk {
    /// One run of the program on one Mac, which comes back with the same number after a lost connection.
    struct Client: Hashable {
        let node: ChatNode
        let nonce: UInt32
    }

    /// Kept for some time after the session, so that a message that is sent again after a lost connection
    /// is not posted twice (docs/CLASSIC_CHAT_PROTOCOL.md section 3).
    struct Visit {
        var session: UInt32
        /// The Mac's number of its last message, and the event it became.
        var lastNumber: UInt32 = 0
        var lastEvent: UInt32 = 0
        var lastUsed: ContinuousClock.Instant
    }

    /// A message to one person. It belongs to the programs it is for and not to their nicknames, so that
    /// whoever comes under the same name later can't read it.
    struct Letter {
        let event: RoomEvent
        let from: Client
        let to: Set<Client>

        /// The message as `client` gets it, or `nil` if it is for others.
        func event(for client: Client) -> RoomEvent? {
            guard client == from || to.contains(client) else { return nil }
            var event = event
            event.isMine = client == from
            return event
        }
    }

    /// A request for news that waits for some.
    struct Poll {
        let question: ChatServer.Question
        let after: UInt32
        let people: UInt32
        let timer: Task<Void, Never>
    }

    /// Another number each time the room opens, because the events then count from 1 again.
    let run = UInt32.random(in: 1...UInt32.max)
    var visits: [Client: Visit] = [:]
    /// By session.
    var polls: [UInt32: Poll] = [:]
    /// Oldest first. Kept as long as a Mac could still ask for them, but not without limit.
    private(set) var letters: [Letter] = []
    /// Goes up when someone comes, leaves or changes their name.
    private(set) var peopleVersion: UInt32 = 1
    private var people: [RoomPerson] = []

    mutating func update(_ people: [RoomPerson]) {
        guard people != self.people else { return }
        self.people = people
        peopleVersion += 1
    }

    func client(of session: UInt32) -> Client? { visits.first { $0.value.session == session }?.key }

    mutating func add(_ letter: Letter) {
        letters.append(letter)
        if letters.count > 500 { letters.removeFirst() }
    }

    func letters(for client: Client, after: UInt32) -> [RoomEvent] {
        letters.lazy.filter { $0.event.number > after }.compactMap { $0.event(for: client) }
    }

    /// Forgets programs that have been gone for ten minutes, or the oldest ones if there are too many.
    mutating func forgetOldVisits(now: ContinuousClock.Instant) {
        visits = visits.filter { now - $0.value.lastUsed < .seconds(600) }
        for (client, _) in visits.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }).dropLast(500) {
            visits[client] = nil
        }
        letters.removeAll { letter in !letter.to.contains { visits[$0] != nil } && visits[letter.from] == nil }
    }
}

extension ChatServer {
    func answerRoom(_ question: Question) async {
        let packet = question.request.packet, requester = question.request.requester
        let node = ChatNode(network: requester.network, node: requester.node, link: question.network)
        let before = room.lines.last?.id
        do throws(RoomProtocol.Result) {
            switch try RoomRequest(userBytes: packet.userBytes, packet.payload) {
            case .info:
                let online = room.users.count { $0.presence == .online }
                await answer(RoomAnswer.info(people: online, name: configuration.roomName, note: ""), to: question)
            case .join(let nonce, let nickname, let machine):
                let login = ChatLogin(nickname: nickname, machineName: ChatRoom.clean(machine, limit: 31))
                try await join(RoomDesk.Client(node: node, nonce: nonce), login, question)
            case .poll(let id, _, let after, let people, let wait):
                let client = try visit(id, from: node)
                await poll(id, client, after: after, people: people, wait: wait, question)
            case .post(let id, let number, let to, let isAction, let text):
                let client = try visit(id, from: node)
                try await post(text, to: to, isAction: isAction, number: number, client: client, session: id, question)
            case .people(let id, let from):
                _ = try visit(id, from: node)
                let user = room.session(id, from: node)?.user
                let people = people(for: user)
                desk.update(self.people(for: nil))
                await answer(
                    RoomAnswer.people(people, version: desk.peopleVersion, from: from, limit: question.replySize),
                    to: question
                )
            case .leave(let id):
                _ = try visit(id, from: node)
                if let poll = takeRoomPoll(id) { abandon(poll.question) }
                room.logOut(id, date: clock())
                await answer(Data(), to: question)
            }
        } catch {
            await reply(Data(), userBytes: error.userBytes, to: question)
        }
        // Someone said something, left, or came: the first request after the join lets them in.
        if room.lines.last?.id != before { await publish() }
    }

    private func answer(_ data: Data, to question: Question) async {
        await reply(data, userBytes: RoomProtocol.Result.done.userBytes, to: question)
    }

    /// Checks that the session belongs to this Mac and to our program, and notes that it is still there.
    private func visit(_ session: UInt32, from node: ChatNode) throws(RoomProtocol.Result) -> RoomDesk.Client {
        guard room.session(session, from: node) != nil, let client = desk.client(of: session) else { throw .session }
        room.keepAlive(session, now: now(), date: clock())
        desk.visits[client]?.lastUsed = now()
        return client
    }

    private func join(_ client: RoomDesk.Client, _ login: ChatLogin, _ question: Question) async throws(RoomProtocol.Result) {
        let session: ChatSession
        if let old = desk.visits[client], let open = room.session(old.session, from: client.node) {
            // The answer got lost, or the connection was away for a moment. Someone who has not come in yet
            // stays outside: this could be the same false sender again (``ChatSession``).
            session = open
            if open.isConfirmed { room.keepAlive(open.id, now: now(), date: clock()) }
            desk.visits[client]?.lastUsed = now()
        } else {
            let ended: [UInt32]
            do throws(ChatRoom.Problem) {
                (session, ended) = try room.logIn(login, from: client.node, now: now(), date: clock())
            } catch {
                throw RoomProtocol.Result(error)
            }
            var visit = desk.visits[client] ?? RoomDesk.Visit(session: session.id, lastUsed: now())
            visit.session = session.id
            visit.lastUsed = now()
            desk.visits[client] = visit
            await dismiss(ended)
        }
        await answer(RoomAnswer.join(
            session: session.id, me: session.user, run: desk.run, oldest: room.lines.first?.id ?? 1,
            last: room.lastNumber, note: ""
        ), to: question)
    }

    private func post(
        _ text: String, to: UInt32, isAction: Bool, number: UInt32, client: RoomDesk.Client, session: UInt32,
        _ question: Question
    ) async throws(RoomProtocol.Result) {
        guard var visit = desk.visits[client] else { throw .session }
        if number > visit.lastNumber {
            do throws(ChatRoom.Problem) {
                if to == 0 {
                    try room.post(text, isAction: isAction, in: session, now: now(), date: clock())
                } else {
                    let addressees = direct(to, except: client)
                    guard let me = room.session(session, from: client.node).flatMap({ room.user($0.user) }),
                          me.id != to, !addressees.isEmpty else {
                        return await reply(Data(), userBytes: RoomProtocol.Result.person.userBytes, to: question)
                    }
                    let message = try room.whisper(text, in: session, now: now(), date: clock())
                    desk.add(RoomDesk.Letter(event: RoomEvent(
                        number: message.number, time: macTime(clock()), kind: isAction ? .action : .message,
                        isMine: false, from: me.id, to: to, nickname: me.nickname, text: message.text
                    ), from: client, to: addressees))
                }
            } catch {
                throw RoomProtocol.Result(error)
            }
            visit.lastNumber = number
            visit.lastEvent = room.lastNumber
            desk.visits[client] = visit
            if to != 0 { await publishToRoom() }
        }
        var data = Data()
        data.appendUInt32BE(visit.lastEvent)
        await answer(data, to: question)
    }

    /// The programs that get a message to this person: ours, on every Mac where they are in the room.
    private func direct(_ user: UInt32, except sender: RoomDesk.Client?) -> Set<RoomDesk.Client> {
        let sessions = Set(room.sessions(of: user).map(\.id))
        return Set(desk.visits.filter { sessions.contains($0.value.session) && $0.key != sender }.keys)
    }

    // MARK: - News

    private func poll(_ session: UInt32, _ client: RoomDesk.Client, after: UInt32, people: UInt32, wait: UInt8, _ question: Question) async {
        // The Mac's driver repeats a request every few seconds. That must not start the wait again.
        if desk.polls[session]?.question.request.id == question.request.id { return }
        // The Mac has given up on its last request.
        if let old = takeRoomPoll(session) { abandon(old.question) }
        desk.update(self.people(for: nil))
        guard wait > 0, !hasNews(for: client, after: after, people: people) else {
            return await sendNews(to: session, after: after, question)
        }
        let time = Duration.seconds(min(wait, RoomProtocol.longestWait)), id = question.request.id
        let timer = Task { [weak self, sleep] in
            do { try await sleep(time) } catch { return }
            await self?.roomPollTimedOut(session, id)
        }
        desk.polls[session] = RoomDesk.Poll(question: question, after: after, people: people, timer: timer)
    }

    private func hasNews(for client: RoomDesk.Client, after: UInt32, people: UInt32) -> Bool {
        people != desk.peopleVersion || (room.lines.last?.id ?? 0) > after
            || !desk.letters(for: client, after: after).isEmpty
    }

    private func roomPollTimedOut(_ session: UInt32, _ request: ATPRequest.ID) async {
        guard desk.polls[session]?.question.request.id == request, let poll = takeRoomPoll(session) else { return }
        await sendNews(to: session, after: poll.after, poll.question)
    }

    func takeRoomPoll(_ session: UInt32) -> RoomDesk.Poll? {
        let poll = desk.polls.removeValue(forKey: session)
        poll?.timer.cancel()
        return poll
    }

    private func sendNews(to session: UInt32, after: UInt32, _ question: Question) async {
        let user = room.sessions.first { $0.id == session }?.user
        var events = room.lines(after: after).map { line in
            let kind: RoomEvent.Kind = switch line.event {
            case .message: .message
            case .action: .action
            case .presence(.online): .came
            case .presence(.offline): .left
            case .presence(.timedOut): .lost
            }
            return RoomEvent(
                number: line.id, time: macTime(line.date), kind: kind, isMine: line.user == user, from: line.user,
                nickname: line.nickname, text: line.text
            )
        }
        if let client = desk.client(of: session) {
            events += desk.letters(for: client, after: after)
            events.sort { $0.number < $1.number }
        }
        await answer(
            RoomAnswer.news(run: desk.run, people: desk.peopleVersion, events: events, limit: question.replySize),
            to: question
        )
    }

    /// Answers the Macs that wait for news, if there is any, or if their session is over.
    func publishToRoom() async {
        desk.update(people(for: nil))
        let sessions = Set(room.sessions.map(\.id))
        for (session, poll) in desk.polls {
            if !sessions.contains(session) {
                guard let poll = takeRoomPoll(session) else { continue }
                await reply(Data(), userBytes: RoomProtocol.Result.session.userBytes, to: poll.question)
            } else if let client = desk.client(of: session),
                      hasNews(for: client, after: poll.after, people: poll.people), let poll = takeRoomPoll(session) {
                await sendNews(to: session, after: poll.after, poll.question)
            }
        }
    }

    /// The list of people: each computer, and after it the people who are there.
    private func people(for user: UInt32?) -> [RoomPerson] {
        computers(for: user).flatMap { computer in [RoomPerson(id: 0, name: computer.name)] + computer.people }
    }

    /// The computers that share the room, this one first, and the people at each, by nickname.
    private func computers(for user: UInt32?) -> [(name: String, people: [RoomPerson])] {
        let people = room.users.filter { $0.presence == .online }.map { person in
            let sessions = room.sessions(of: person.id)
            // Someone at this computer has no Mac beside it.
            let mac = sessions.allSatisfy { $0.node != nil } ? sessions.last : nil
            let machine = mac?.login.machineName ?? ""
            return RoomPerson(
                id: person.id, level: 1, isMe: person.id == user,
                takesDirectMessages: !direct(person.id, except: nil).isEmpty, name: person.nickname,
                machine: mac != nil && machine.isEmpty ? "Macintosh" : machine
            )
        }
        return [(configuration.computerName, people)]
    }
}
