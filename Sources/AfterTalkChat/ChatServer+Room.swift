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
import Logging
import TimeServer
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
        /// The number under which others write to this program alone. A nickname is not enough for that:
        /// anyone can come under the same one. It is random, so that a Mac that still has one from before
        /// the room started again reaches nobody with it. Above the numbers of ``ChatUser``.
        let person: UInt32
        var session: UInt32
        var nickname = ""
        /// The Mac's number of its last message, and the event it became.
        var lastNumber: UInt32 = 0
        var lastEvent: UInt32 = 0
        var lastUsed: ContinuousClock.Instant
        /// The picture that the Mac is sending, or has sent and not posted yet.
        var upload: Upload?
    }

    /// A picture that comes in pieces.
    struct Upload {
        let number: UInt32
        let size: ChatPicture.Size
        let depth: ChatPicture.Depth
        var bytes = Data()

        var total: Int { ChatPicture.MacDots.rowBytes(size.width, depth) * size.height }
    }

    /// A message to one person. It belongs to the programs it is for and not to their nicknames, so that
    /// whoever comes under the same name later can't read it.
    struct Letter {
        let event: RoomEvent
        let from: Client
        let to: Client

        /// The message as `client` gets it, or `nil` if it is for others.
        func event(for client: Client) -> RoomEvent? {
            guard client == from || client == to else { return nil }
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
        let typing: UInt32
        let timer: Task<Void, Never>
    }

    /// Another number each time the room opens, because the events then count from 1 again.
    let run = UInt32.random(in: 1...UInt32.max)
    var visits: [Client: Visit] = [:]
    /// By session.
    var polls: [UInt32: Poll] = [:]
    /// Oldest first. Kept as long as a Mac could still ask for them, but not without limit.
    private(set) var letters: [Letter] = []
    /// Files that were offered, by the event of the offer.
    var transfers: [UInt32: RoomTransfer] = [:]
    /// Goes up when someone comes, leaves or changes their name.
    private(set) var peopleVersion: UInt32 = 1
    private var people: [RoomPerson] = []

    mutating func update(_ people: [RoomPerson]) {
        guard people != self.people else { return }
        self.people = people
        peopleVersion += 1
    }

    func newPerson() -> UInt32 {
        while true {
            let number = UInt32.random(in: 0x10000...0x7FFF_FFFF)
            if !visits.values.contains(where: { $0.person == number }) { return number }
        }
    }

    func client(of session: UInt32) -> Client? { visits.first { $0.value.session == session }?.key }

    mutating func add(_ letter: Letter) {
        letters.append(letter)
        if letters.count > 500 { letters.removeFirst() }
    }

    func letters(for client: Client, after: UInt32) -> [RoomEvent] {
        letters.lazy.filter { $0.event.number > after }.compactMap { $0.event(for: client) }
    }

    /// What the people at two Macs wrote to each other.
    func letters(between a: Client, _ b: Client) -> [RoomEvent] {
        letters.filter { ($0.from == a && $0.to == b) || ($0.from == b && $0.to == a) }.map(\.event)
    }

    /// Forgets programs that have been gone for ten minutes, or the oldest ones if there are too many.
    ///
    /// - Parameter open: The sessions of those who are in the room. They stay, whatever the number of others.
    mutating func forgetOldVisits(now: ContinuousClock.Instant, open: Set<UInt32>) {
        let gone = visits.filter { !open.contains($0.value.session) }
        let recent = gone.filter { now - $0.value.lastUsed < .seconds(600) }
            .sorted { $0.value.lastUsed > $1.value.lastUsed }.prefix(500)
        let kept = Set(recent.map(\.key))
        // Up to 77 KB each, which is too much to wait for somebody who may not come back.
        for client in gone.keys { visits[client]?.upload = nil }
        for client in gone.keys where !kept.contains(client) {
            visits[client] = nil
        }
        transfers = transfers.filter { visits[$0.value.from] != nil && visits[$0.value.to] != nil }
        letters.removeAll { letter in visits[letter.to] == nil && visits[letter.from] == nil }
    }
}

extension ChatServer {
    func answerRoom(_ question: Question) async {
        let packet = question.request.packet, requester = question.request.requester
        let node = ChatNode(network: requester.network, node: requester.node, link: question.network)
        let before = (room.lines.last?.id, room.sessions.filter(\.isIdle).count)
        do throws(RoomProtocol.Result) {
            switch try RoomRequest(userBytes: packet.userBytes, packet.payload) {
            case .info:
                let online = room.users.count { $0.presence == .online }
                await answer(RoomAnswer.info(people: online, name: configuration.roomName, note: configuration.sharedNote ?? "", isLobby: room.isShared), to: question)
            case .join(let nonce, let nickname, let machine):
                let login = ChatLogin(nickname: nickname, machineName: ChatRoom.clean(machine, limit: 31))
                try await join(RoomDesk.Client(node: node, nonce: nonce), login, question)
            case .poll(let id, _, let after, let people, let wait, let isIdle, let typing):
                let client = try visit(id, from: node)
                room.setIdle(isIdle, in: id, now: now())
                await poll(id, client, after: after, people: people, typing: typing, wait: wait, question)
            case .post(let id, let number, let to, let about, let kind, let text, let styles, let picture, let file):
                let client = try visit(id, from: node)
                try await post(text, styles, to: to, about: about, kind: kind, picture: picture, file: file, number: number, client: client, session: id, question)
            case .people(let id, let from):
                _ = try visit(id, from: node)
                let people = people(for: id)
                desk.update(self.people(for: nil))
                await answer(
                    RoomAnswer.people(people, version: desk.peopleVersion, from: from, limit: question.replySize),
                    to: question
                )
            case .leave(let id):
                _ = try visit(id, from: node)
                if let poll = takeRoomPoll(id) { abandon(poll.question) }
                endTransfersOfThoseWhoLeft(and: id)
                room.logOut(id, date: clock())
                await answer(Data(), to: question)
            case .typing(let id, let to, let isTyping):
                _ = try visit(id, from: node)
                await answer(Data(), to: question)
                await setTyping(isTyping, to: to, in: id)
            case .getPicture(let id, let event, let depth, let offset):
                let client = try visit(id, from: node)
                // Nobody gets the picture of a message to somebody else.
                guard room.quote(event) != nil || !desk.letters(for: client, after: event &- 1).filter({ $0.number == event }).isEmpty,
                      let dots = room.album.dots(event, depth) else { throw .line }
                await answer(RoomAnswer.picture(dots, from: offset, limit: question.replySize), to: question)
            case .putPicture(let id, let number, let size, let depth, let offset, let data):
                let client = try visit(id, from: node)
                try await answer(take(data, at: offset, of: RoomDesk.Upload(number: number, size: size, depth: depth), from: client), to: question)
            case .file(let id, let event, let step):
                let client = try visit(id, from: node)
                guard let transfer = desk.transfer(event, for: client) else { throw .line }
                // Only the one who gets it can say so. The same again changes nothing.
                guard step == .ended || transfer.to == client, step != .arrived || transfer.isAccepted else { throw .request }
                if step != .accepted || !transfer.isAccepted { note(step, of: event, by: client) }
                await answer(Data(), to: question)
                await publishToRoom()
            case .putFile(let id, let event, let offset, let data):
                let client = try visit(id, from: node)
                guard let transfer = desk.transfer(event, for: client) else { throw .line }
                guard transfer.from == client, transfer.isAccepted else { throw .request }
                desk.transfers[event]?.put(data, at: offset)
                var wanted = Data()
                wanted.appendUInt32BE(UInt32(desk.transfers[event]?.wanted ?? 0))
                await answer(wanted, to: question)
            case .getFile(let id, let event, let offset):
                let client = try visit(id, from: node)
                guard let transfer = desk.transfer(event, for: client) else { throw .line }
                guard transfer.to == client, transfer.isAccepted else { throw .request }
                await answer(desk.transfers[event]?.get(from: offset, limit: question.replySize) ?? Data(), to: question)
            }
        } catch {
            await reply(Data(), userBytes: error.userBytes, to: question)
        }
        // Someone said something, left, or came: the first request after the join lets them in. Or they are idle now.
        if (room.lines.last?.id, room.sessions.filter(\.isIdle).count) != before { await publish() }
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
        let open = desk.visits[client].flatMap { room.session($0.session, from: client.node) }
        if let open, open.login.nickname == login.nickname {
            // The answer got lost, or the connection was away for a moment. Someone who has not come in yet
            // stays outside: this could be the same false sender again (``ChatSession``).
            session = open
            if open.isConfirmed { room.keepAlive(open.id, now: now(), date: clock()) }
            desk.visits[client]?.lastUsed = now()
        } else {
            var ended: [UInt32]
            // The same program with another name gets a new session for the open one, which stays if the room
            // does not allow the new name.
            var changed = room
            if let open { changed.logOut(open.id, date: clock()) }
            do throws(ChatRoom.Problem) {
                (session, ended) = try changed.logIn(login, from: client.node, now: now(), date: clock())
            } catch {
                throw RoomProtocol.Result(error)
            }
            room = changed
            if let open {
                if let poll = takeRoomPoll(open.id) { abandon(poll.question) }
                ended.append(open.id)
            }
            var visit = desk.visits[client]
                ?? RoomDesk.Visit(person: desk.newPerson(), session: session.id, lastUsed: now())
            visit.session = session.id
            visit.nickname = room.user(session.user)?.nickname ?? ""
            visit.lastUsed = now()
            desk.visits[client] = visit
            await dismiss(ended)
        }
        let events = events(for: client, user: session.user, after: 0)
        await answer(RoomAnswer.join(
            session: session.id, me: desk.visits[client]?.person ?? 0, run: desk.run,
            start: Self.start(of: events), note: configuration.sharedNote ?? "",
            newest: events.last?.number ?? 0
        ), to: question)
    }

    /// Adds a piece to a picture that a Mac sends, and answers how much is there (4). One that came before is there
    /// already. Each Mac has one picture on its way, which ends when it starts another.
    private func take(
        _ data: Data, at offset: Int, of new: RoomDesk.Upload, from client: RoomDesk.Client
    ) throws(RoomProtocol.Result) -> Data {
        guard (1...ChatPicture.MacDots.maxSentWidth).contains(new.size.width),
              (1...ChatPicture.MacDots.maxSentHeight).contains(new.size.height) else { throw .request }
        var upload = desk.visits[client]?.upload ?? new
        if (upload.number, upload.size, upload.depth) != (new.number, new.size, new.depth) { upload = new }
        if offset == upload.bytes.count { upload.bytes += data.prefix(upload.total - offset) }
        desk.visits[client]?.upload = upload
        var answer = Data()
        answer.appendUInt32BE(UInt32(upload.bytes.count))
        return answer
    }

    /// Who has left the room, or was silent for too long, can't send or take the rest. The other Mac hears it.
    /// Who took another name is still there, even before the first request of the new session.
    private func endTransfersOfThoseWhoLeft(and leaving: UInt32? = nil) {
        let isHere = { [desk, room] (client: RoomDesk.Client) in
            guard let session = desk.visits[client]?.session, session != leaving else { return false }
            return room.session(session, from: client.node) != nil
        }
        for (event, transfer) in desk.transfers {
            if let gone = [transfer.from, transfer.to].first(where: { !isHere($0) }) {
                note(.ended, of: event, by: gone)
            }
        }
    }

    /// Tells both Macs what one of them did with a file.
    private func note(_ step: RoomFileStep, of offer: UInt32, by client: RoomDesk.Client) {
        guard let transfer = desk.transfers[offer], let visit = desk.visits[client] else { return }
        let other = transfer.from == client ? transfer.to : transfer.from
        desk.add(RoomDesk.Letter(event: RoomEvent(
            number: room.takeNumber(), time: macTime(clock()), kind: .fileStep, isMine: false, from: visit.person,
            to: desk.visits[other]?.person ?? 0, nickname: visit.nickname,
            text: transfer.name, about: ChatQuote(line: offer, nickname: "", text: ""), step: step
        ), from: client, to: other))
        if step == .arrived { chatLogger.debug("A file has arrived") }
        if step == .accepted { desk.transfers[offer]?.accept() } else { desk.transfers[offer] = nil }
    }

    /// The picture that a Mac has sent under this number, if all of it is there.
    private func sentPicture(_ number: UInt32, by client: RoomDesk.Client) throws(ChatRoom.Problem) -> ChatPicture {
        guard let upload = desk.visits[client]?.upload, upload.number == number, upload.bytes.count == upload.total,
              let picture = ChatPicture(.init(size: upload.size, depth: upload.depth, bytes: upload.bytes)) else { throw .picture }
        return picture
    }

    private func post(
        _ text: String, _ styles: ChatStyles, to: UInt32, about: UInt32, kind: RoomRequest.PostKind, picture: UInt32, file: RoomFile?, number: UInt32,
        client: RoomDesk.Client, session: UInt32, _ question: Question?
    ) async throws(RoomProtocol.Result) {
        guard var visit = desk.visits[client] else { throw .session }
        if number > visit.lastNumber {
            do throws(ChatRoom.Problem) {
                if to == 0, kind == .reaction {
                    try room.react(text, to: about, in: session, now: now(), date: clock())
                } else if to == 0, kind == .picture {
                    try room.post(sentPicture(picture, by: client), about: about, in: session, now: now(), date: clock())
                } else if to == 0 {
                    guard kind != .file else { throw ChatRoom.Problem.line }
                    try room.post(
                        text, styles: styles, isAction: kind == .action, about: about, in: session, now: now(), date: clock()
                    )
                } else {
                    guard let me = room.session(session, from: question == nil ? nil : client.node).flatMap({ room.user($0.user) }),
                          let addressee = addressee(to), addressee != client else {
                        guard let question else { throw ChatRoom.Problem.session }
                        return await reply(Data(), userBytes: RoomProtocol.Result.person.userBytes, to: question)
                    }
                    let all = desk.letters(between: client, addressee)
                    let quote = all.first { $0.number == about && [.message, .action, .picture].contains($0.kind) }
                        .map { ChatQuote(line: about, nickname: $0.nickname, text: $0.text) }
                    var text = text, eventKind: RoomEvent.Kind = kind == .action ? .action : .message
                    if kind == .reaction {
                        guard let emoji = ChatReaction.emoji(text) else { throw ChatRoom.Problem.text(.notAnEmoji) }
                        guard quote != nil else { throw ChatRoom.Problem.line }
                        let last = all.last { $0.about?.line == about && $0.from == visit.person && $0.text == emoji && [.reaction, .reactionBack].contains($0.kind) }
                        (text, eventKind) = (emoji, last?.kind == .reaction ? .reactionBack : .reaction)
                    }
                    var message = (number: UInt32(0), text: "", styles: ChatStyles.plain), size: ChatPicture.Size?
                    if kind == .picture {
                        let picture = try sentPicture(picture, by: client)
                        message.number = try room.whisper(picture, in: session, now: now(), date: clock())
                        message.text = ChatPicture.text(for: picture.size)
                        (eventKind, size) = (.picture, picture.size)
                    } else {
                        if kind == .file {
                            guard desk.transfers.values.count(where: { $0.from == client }) < RoomTransfer.maxOpen else { throw ChatRoom.Problem.full }
                            eventKind = .file
                        }
                        message = try room.whisper(text, styles: styles, in: session, now: now(), date: clock())
                    }
                    desk.add(RoomDesk.Letter(event: RoomEvent(
                        number: message.number, time: macTime(clock()), kind: eventKind,
                        isMine: false, from: visit.person, to: to, nickname: me.nickname, text: message.text,
                        styles: message.styles, about: quote, picture: size, file: file
                    ), from: client, to: addressee))
                    if let file {
                        chatLogger.debug("A file was offered")
                        desk.transfers[message.number] = RoomTransfer(from: client, to: addressee, name: message.text, size: file.size)
                    }
                }
            } catch {
                throw RoomProtocol.Result(error)
            }
            if kind == .picture { visit.upload = nil }
            visit.lastNumber = number
            visit.lastEvent = room.lastNumber
            desk.visits[client] = visit
            endTyping(session)
            if to != 0 { await publishToRoom() }
        }
        guard let question else { return }
        var data = Data()
        data.appendUInt32BE(visit.lastEvent)
        await answer(data, to: question)
    }

    /// The host sees private events only for its own current visit, never through the room snapshot.
    public func hostNews(after: UInt32) -> RoomNews? {
        guard let ownSession, let client = desk.client(of: ownSession) else { return nil }
        var letters: [UInt32: [ChatLine]] = [:]
        for event in desk.letters(for: client, after: after) {
            let date = TimeLordEpoch.date(fromMacSeconds: event.time, mode: .local, timeZone: timeZone)
            letters[event.isMine ? event.to : event.from, default: []].append(event.line(date: date))
        }
        let typing = typing(for: ownSession).writers.reduce(into: [UInt32: Bool]()) { $0[$1.person] = $1.isToMe }
        return RoomNews(people: people(for: ownSession), lines: [], letters: letters, typing: typing)
    }

    public func sendDirect(_ text: String, styles: ChatStyles, to person: UInt32, about: UInt32, reaction: Bool) async throws {
        guard person != 0, let ownSession, let client = desk.client(of: ownSession),
              let visit = desk.visits[client], addressee(person) != nil else { throw RoomProtocol.Result.person }
        let parsed = ChatText.parse(text, styles)
        try await post(
            parsed.text, parsed.styles, to: person, about: about,
            kind: reaction ? .reaction : parsed.isAction ? .action : .message,
            picture: 0, file: nil, number: visit.lastNumber + 1, client: client, session: ownSession, nil
        )
    }

    /// The program that gets a message to this person, if it is in the room.
    func addressee(_ person: UInt32) -> RoomDesk.Client? {
        desk.visits.first { _, visit in
            visit.person == person && room.sessions.contains { $0.id == visit.session }
        }?.key
    }

    // MARK: - News

    private func poll(_ session: UInt32, _ client: RoomDesk.Client, after: UInt32, people: UInt32, typing: UInt32, wait: UInt8, _ question: Question) async {
        // The Mac's driver repeats a request every few seconds. That must not start the wait again.
        if desk.polls[session]?.question.request.id == question.request.id { return }
        // The Mac has given up on its last request.
        if let old = takeRoomPoll(session) { abandon(old.question) }
        desk.update(self.people(for: nil))
        guard wait > 0, !hasNews(for: client, in: session, after: after, people: people, typing: typing) else {
            return await sendNews(to: session, after: after, question)
        }
        let time = Duration.seconds(min(wait, RoomProtocol.longestWait)), id = question.request.id
        let timer = Task { [weak self, sleep] in
            do { try await sleep(time) } catch { return }
            await self?.roomPollTimedOut(session, id)
        }
        desk.polls[session] = RoomDesk.Poll(question: question, after: after, people: people, typing: typing, timer: timer)
    }

    private func hasNews(
        for client: RoomDesk.Client, in session: UInt32, after: UInt32, people: UInt32, typing: UInt32
    ) -> Bool {
        people != desk.peopleVersion || (room.lines.last?.id ?? 0) > after
            || !desk.letters(for: client, after: after).isEmpty || self.typing(for: session).mark != typing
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

    /// What happened after an event, as far as `client` may know of it.
    private func events(for client: RoomDesk.Client?, user: UInt32?, after: UInt32) -> [RoomEvent] {
        let nickname = user.flatMap { room.user($0)?.nickname } ?? ""
        var events = room.lines(after: after).map { line in
            let kind: RoomEvent.Kind = switch line.event {
            case .message: .message
            case .action: .action
            case .presence(.online): .came
            case .presence(.offline): .left
            case .presence(.timedOut): .lost
            case .reaction(true): .reaction
            case .reaction(false): .reactionBack
            // The person at the Mac can't open it.
            case .picture: line.isClosed ? .message : .picture
            }
            let picture: ChatPicture.Size? = if case .picture(let size) = line.event, !line.isClosed { size } else { nil }
            let isMine = line.user == user
            return RoomEvent(
                number: line.id, time: macTime(line.date), kind: kind, isMine: isMine,
                mentionsMe: !isMine && isMentioned(nickname, in: line.text), from: line.user,
                nickname: room.isShared ? LobbyRoom.shortName(line.nickname, here: computerNickname) : line.nickname,
                text: line.text, styles: line.styles, about: line.about, picture: picture
            )
        }
        if let client {
            events += desk.letters(for: client, after: after).map { letter in
                var letter = letter
                letter.mentionsMe = !letter.isMine && isMentioned(nickname, in: letter.text)
                return letter
            }
            events.sort { $0.number < $1.number }
        }
        return events
    }

    private func isMentioned(_ nickname: String, in text: String) -> Bool {
        !ChatMention.ranges(of: nickname, at: room.isShared ? computerName : nil, in: text).isEmpty
    }

    /// The event after which a Mac starts that has nothing of this room yet: it gets the 30 before now that it
    /// may see.
    private static func start(of events: [RoomEvent]) -> UInt32 {
        events.dropLast(30).last?.number ?? 0
    }

    private func sendNews(to session: UInt32, after: UInt32, _ question: Question) async {
        let user = room.sessions.first { $0.id == session }?.user
        let events = events(for: desk.client(of: session), user: user, after: after)
        await answer(
            RoomAnswer.news(
                run: desk.run, people: desk.peopleVersion, events: events, typing: typing(for: session),
                limit: question.replySize
            ),
            to: question
        )
    }

    /// Answers the Macs that wait for news, if there is any, or if their session is over.
    func publishToRoom() async {
        endTransfersOfThoseWhoLeft()
        desk.update(people(for: nil))
        let sessions = Set(room.sessions.map(\.id))
        for (session, poll) in desk.polls {
            if !sessions.contains(session) {
                guard let poll = takeRoomPoll(session) else { continue }
                await reply(Data(), userBytes: RoomProtocol.Result.session.userBytes, to: poll.question)
            } else if let client = desk.client(of: session),
                      hasNews(for: client, in: session, after: poll.after, people: poll.people, typing: poll.typing), let poll = takeRoomPoll(session) {
                await sendNews(to: session, after: poll.after, poll.question)
            }
        }
    }

    /// The list of people as `session` gets it: each computer, and after it the people who are there. Who uses
    /// AfterTalk at a computer has its name and no entry beside it.
    private func people(for session: UInt32?) -> [RoomPerson] {
        computers(for: session).flatMap { computer in
            var heading = RoomPerson(id: 0, name: computer.name), people = computer.people
            if let user = people.firstIndex(where: { LobbyPerson(name: $0.name, computer: $0.machine.isEmpty ? nil : $0.machine).isUser(of: computer.name) }) {
                heading = people.remove(at: user)
                // It keeps the nickname, which mentions need. That is the computer's name, cut to fit.
                heading.level = 0
            }
            return [heading] + people
        }
    }

    /// The computers that share the room, this one first, and the people at each, by nickname. Every Mac with
    /// our program has an entry of its own, because one can write to it alone.
    private func computers(for session: UInt32?) -> [(name: String, people: [RoomPerson])] {
        let present = room.users.filter { $0.presence == .online }
        let people = present.filter { $0.guest == nil }.flatMap { user in
            var people: [RoomPerson] = [], others: [ChatSession] = []
            for open in room.sessions(of: user.id) {
                guard let client = desk.client(of: open.id), let visit = desk.visits[client] else {
                    others.append(open)
                    continue
                }
                people.append(RoomPerson(
                    id: visit.person, level: 1, isMe: open.id == session, takesDirectMessages: true, isIdle: open.isIdle,
                    name: user.nickname, machine: machine(of: open)
                ))
            }
            if let other = others.last {
                people.append(RoomPerson(
                    id: user.id, level: 1, isIdle: others.allSatisfy(\.isIdle), name: user.nickname, machine: machine(of: other)
                ))
            }
            return people.sorted { $0.id < $1.id }
        }
        let guests = Dictionary(grouping: present.filter { $0.guest != nil }) { $0.guest?.computer }
        let others = guests.compactMap { computer, users in computer.map { ($0, users) } }
            .sorted { ($0.0.name.lowercased(), $0.0.id) < ($1.0.name.lowercased(), $1.0.id) }
            .map { computer, users in
                // One can't write to them alone.
                (computer.name, users.map { user in
                    RoomPerson(
                        id: user.id, level: 1, isIdle: user.isIdle, name: user.guest?.name ?? "",
                        machine: user.guest?.machine ?? ""
                    )
                })
            }
        return [(computerName, people)] + others
    }

    /// The model of the Mac of a session. Someone at this computer has none beside it.
    private func machine(of session: ChatSession) -> String {
        guard session.node != nil else { return "" }
        return session.login.machineName.isEmpty ? "Macintosh" : session.login.machineName
    }
}
