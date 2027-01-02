// AfterTalk Room v1, docs/CLASSIC_CHAT_PROTOCOL.md §§2–5 and 8.
import AppleTalkCore
import Foundation
import Utilities

/// An update for a single visit. A letter is never part of the public transcript.
public struct RoomNews: Sendable {
    public let people: [RoomPerson]
    public let lines: [ChatLine]
    public let letters: [UInt32: [ChatLine]]
    public let typing: [UInt32: Bool]
}

struct RoomVisit {
    let header: Data
    let run: UInt32
    var after: UInt32
    var peopleVersion: UInt32 = 0
    var people: [RoomPerson] = []
    var typing: UInt32 = 0
    var postNumber: UInt32 = 0
}

extension ChatClient {
    func askRoom(
        _ operation: UInt32, _ data: Data, retries: ATPRequestChannel.Retries = .init(interval: .seconds(3), attempts: 3)
    ) async throws -> RoomRequest.Reader {
        let response = try await channel.response(
            data, userBytes: operation << 24 | UInt32(RoomProtocol.version) << 16, to: room, exactlyOnce: false, retries: retries
        )
        guard let bytes = response.userBytes, let result = RoomProtocol.Result(rawValue: UInt8(bytes >> 24)),
              bytes == result.userBytes else { throw RoomProtocol.Result.version }
        guard result == .done else { throw result }
        return RoomRequest.Reader(response.payload)
    }

    /// Probe before joining. GlobalTalk Chat hosts only understand the older protocol.
    public func joinRoomIfSupported(as nickname: String) async throws -> Bool {
        guard var info = try? await askRoom(1, Data(), retries: .init(interval: .seconds(1), attempts: 2)),
              try info.byte() == 2 else { return false }
        var request = Data()
        request.appendUInt32BE(.random(in: 1...UInt32.max))
        request += RoomAnswer.string(try ChatServerConfiguration.checked(nickname: nickname))
        request += RoomAnswer.string(Self.machineName)
        var reply = try await askRoom(2, request)
        var header = Data()
        header.appendUInt32BE(try reply.long())
        _ = try reply.long()
        roomVisit = RoomVisit(header: header, run: try reply.long(), after: try reply.long())
        return true
    }

    private func people(in visit: RoomVisit) async throws -> (UInt32, [RoomPerson]) {
        var people: [RoomPerson] = []
        var version: UInt32 = 0
        for _ in 0..<64 {
            var data = visit.header
            data.appendUInt32BE(version)
            data.appendUInt16BE(UInt16(people.count))
            var page = try await askRoom(5, data)
            let current = try page.long(), total = Int(try page.short()), count = Int(try page.short())
            if !people.isEmpty && current != version {
                people.removeAll()
                version = 0
                continue
            }
            version = current
            for _ in 0..<count {
                let id = try page.long(), level = try page.byte(), flags = try page.byte()
                people.append(RoomPerson(
                    id: id, level: level, isMe: flags & 1 != 0, takesDirectMessages: flags & 2 != 0,
                    isIdle: flags & 4 != 0, name: try page.string(), machine: try page.string()
                ))
            }
            if people.count == total { return (version, people) }
            guard count > 0, people.count < total else { break }
        }
        throw RoomProtocol.Result.request
    }

    public func pollRoom(idle: Bool) async throws -> RoomNews {
        guard let visit = roomVisit else { throw RoomProtocol.Result.session }
        var data = visit.header
        for field in [visit.run, visit.after, visit.peopleVersion] { data.appendUInt32BE(field) }
        data.append(contentsOf: [10, idle ? 1 : 0])
        data.appendUInt32BE(visit.typing)
        var reply = try await askRoom(3, data, retries: .init(interval: .seconds(13), attempts: 3))
        guard try reply.long() == visit.run else { throw RoomProtocol.Result.session }
        let version = try reply.long()
        _ = try reply.byte()
        var lines: [ChatLine] = [], letters: [UInt32: [ChatLine]] = [:]
        var after = visit.after
        for _ in 0..<(try reply.byte()) {
            let event = try reply.event()
            after = event.number
            let line = event.line(date: date(event.time))
            if event.to == 0 {
                lines.append(line)
            } else {
                letters[event.isMine ? event.to : event.from, default: []].append(line)
            }
        }
        let mark = try reply.long()
        var typing: [UInt32: Bool] = [:]
        for _ in 0..<(try reply.byte()) {
            let person = try reply.long()
            typing[person] = try reply.byte() != 0
        }
        let roster = version != visit.peopleVersion || visit.people.isEmpty
            ? try await people(in: visit) : (visit.peopleVersion, visit.people)
        guard roomVisit?.header == visit.header else { throw CancellationError() }
        roomVisit?.after = after
        roomVisit?.typing = mark
        roomVisit?.peopleVersion = roster.0
        roomVisit?.people = roster.1
        return RoomNews(people: roster.1, lines: lines, letters: letters, typing: typing)
    }

    public func postRoom(_ text: String, styles: ChatStyles, to person: UInt32, about: UInt32, reaction: Bool) async throws {
        guard let visit = roomVisit else { throw RoomProtocol.Result.session }
        let parsed = ChatText.parse(text, styles)
        let kind: RoomRequest.PostKind = reaction ? .reaction : parsed.isAction ? .action : .message
        var data = visit.header
        let number = visit.postNumber + 1
        roomVisit?.postNumber = number
        for field in [number, person, about] { data.appendUInt32BE(field) }
        data.append(kind.rawValue)
        data += RoomAnswer.styled(parsed.text, parsed.styles)
        guard data.count <= 578 else { throw ChatServerError.messageTooLong }
        var reply = try await askRoom(4, data)
        _ = try reply.long()
    }

    public func typeInRoom(_ typing: Bool, to person: UInt32) async {
        guard var data = roomVisit?.header else { return }
        data.appendUInt32BE(person)
        data.append(typing ? 1 : 0)
        _ = try? await askRoom(7, data)
    }
}

extension RoomRequest.Reader {
    mutating func event() throws -> RoomEvent {
        let number = try long(), time = try long()
        guard let kind = RoomEvent.Kind(rawValue: try byte()) else { throw RoomProtocol.Result.request }
        let flags = try byte(), from = try long(), to = try long()
        let name = try string(), text = try text(), styles = try styles(of: text)
        let about = try long(), summary = try string().components(separatedBy: ": ")
        let quote = about == 0 ? nil : ChatQuote(line: about, nickname: summary[0], text: summary.dropFirst().joined(separator: ": "))
        switch kind {
        case .picture: _ = try long()
        case .file: _ = try file()
        case .fileStep: _ = try byte()
        default: break
        }
        return RoomEvent(number: number, time: time, kind: kind, isMine: flags & 1 != 0, from: from, to: to,
                         nickname: name, text: text, styles: styles, about: quote)
    }
}

extension RoomEvent {
    func line(date: Date) -> ChatLine {
        let event: ChatLine.Event = switch kind {
        case .action: .action
        case .came: .presence(.online)
        case .left: .presence(.offline)
        case .lost: .presence(.timedOut)
        case .reaction, .reactionBack: .reaction(isOn: kind == .reaction)
        default: .message
        }
        return ChatLine(id: number, date: date, event: event, user: from, nickname: nickname, text: text, styles: styles, about: about)
    }
}
