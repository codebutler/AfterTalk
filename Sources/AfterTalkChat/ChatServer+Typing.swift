// ChatServer+Typing.swift
// AfterTalkChat
//
// Who is writing something now. It is only passed on while it lasts, and never kept.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension ChatServer {
    /// Someone who is writing.
    struct Typing {
        /// The person to whom they write (``RoomDesk/Visit/person``), or 0 for the room.
        let to: UInt32
        /// Ends it if their program says nothing more.
        let timer: Task<Void, Never>
    }

    /// How long someone counts as writing after their program said so. It says so again every four seconds while
    /// they go on.
    public static let typingTime: Duration = .seconds(8)

    /// Tells the others in the room that the person at this computer is writing something, or is not any more.
    /// In a room that is shared with strangers nobody hears of it.
    public func setTyping(_ isTyping: Bool, to person: UInt32 = 0) async {
        guard let ownSession else { return }
        await setTyping(isTyping, to: person, in: ownSession)
    }

    func setTyping(_ isTyping: Bool, to: UInt32, in session: UInt32) async {
        guard isTyping else {
            if endTyping(session) { await publishToRoom() }
            return
        }
        // Everyone in the Lobby would see it, also strangers.
        if to == 0, room.isShared { return }
        if to != 0 {
            guard let addressee = addressee(to), addressee != desk.client(of: session) else { return }
        }
        let isNew = typing[session]?.to != to
        if isNew {
            // Each start is told to everyone, so they can't follow each other too quickly.
            if let last = typingStarts[session], now() - last < .seconds(1) { return }
            typingStarts[session] = now()
        }
        endTyping(session)
        typing[session] = Typing(to: to, timer: Task { [weak self, sleep] in
            do { try await sleep(Self.typingTime) } catch { return }
            await self?.typingTimedOut(session)
        })
        room.setIdle(false, in: session, now: now())
        if isNew { await publish() }
    }

    private func typingTimedOut(_ session: UInt32) async {
        // It was said again, just when the time was over.
        guard !Task.isCancelled, endTyping(session) else { return }
        await publishToRoom()
    }

    /// Whether they were writing.
    @discardableResult
    func endTyping(_ session: UInt32) -> Bool {
        guard let old = typing.removeValue(forKey: session) else { return false }
        old.timer.cancel()
        return true
    }

    /// Who is writing, as the program of `session` may know it.
    func typing(for session: UInt32) -> RoomTyping {
        let client = desk.client(of: session)
        return RoomTyping(typing.compactMap { writer, entry in
            guard writer != session, let user = room.sessions.first(where: { $0.id == writer })?.user,
                  entry.to == 0 || (client != nil && addressee(entry.to) == client) else { return nil }
            let person = desk.client(of: writer).flatMap { desk.visits[$0]?.person } ?? user
            return RoomTyping.Writer(person: person, isToMe: entry.to != 0)
        })
    }

    /// The nicknames of those who write to the whole room, without the person at this computer.
    var typingNicknames: [String] {
        room.sessions.filter { $0.id != ownSession && typing[$0.id]?.to == 0 }
            .compactMap { room.user($0.user)?.nickname }.sorted()
    }
}
