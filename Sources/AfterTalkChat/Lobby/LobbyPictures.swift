// LobbyPictures.swift
// AfterTalkChat
//
// How pictures of the Lobby get from computer to computer (docs/P2P_PROTOCOL.md section 11.10), without packets, clocks
// or files like `LobbyMesh`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// The name of a picture in a line of the Lobby. Only the name travels to everybody.
public struct LobbyPictureName: Sendable, Hashable, Codable {
    /// Large enough for a classic Mac, and small enough for any link: 76,800 bytes at most.
    public static let maxWidth = ChatPicture.MacDots.maxSentWidth, maxHeight = ChatPicture.MacDots.maxSentHeight

    /// The hash of ``bytes(of:)``.
    public let hash: Data
    public let width: Int
    public let height: Int

    public var size: ChatPicture.Size { ChatPicture.Size(width: width, height: height) }
    var isValid: Bool { hash.count == 32 && (1...Self.maxWidth).contains(width) && (1...Self.maxHeight).contains(height) }

    /// What travels: a byte for each dot, its place in the color table of the Mac's system. Nobody has to open a file that
    /// a stranger made.
    static func bytes(of picture: ChatPicture) -> ChatPicture.MacDots {
        picture.macDots(.colors, width: maxWidth, height: maxHeight)
    }

    var byteCount: Int { ChatPicture.MacDots.rowBytes(width, .colors) * height }

    func picture(from bytes: Data) -> ChatPicture? {
        ChatPicture(ChatPicture.MacDots(size: size, depth: .colors, bytes: bytes))
    }
}

extension ChatPicture {
    /// As everybody in the Lobby sees it: small, and in the colors of a classic Mac.
    public var inLobby: ChatPicture { ChatPicture(LobbyPictureName.bytes(of: self)) ?? self }
}

/// What linked nodes say to each other about pictures.
public enum LobbyPictureMessage: Sendable, Equatable, Codable {
    /// Who can get this picture? Passed on to all other peers by who doesn't have it.
    case find(LobbyPictureName)
    /// The sender has it, or knows a peer that can get it.
    case found(LobbyPictureName)
    /// Asks for the bytes from an offset on.
    case get(LobbyPictureName, offset: Int)
    case piece(LobbyPictureName, offset: Int, bytes: Data)
}

/// The pictures of the Lobby that one node has, and those that it is getting for its user or for a peer.
struct LobbyPictures<Link: Hashable & Sendable>: Sendable {
    /// How much is kept and asked for, so that nobody can keep others busy.
    struct Limits: Sendable {
        /// Only so many of the newest pictures of one author can be had at all.
        var perAuthor = 10
        /// How many pictures are kept in memory. None are kept in a file.
        var kept = 100
        /// How many a node looks for at the same time.
        var searches = 30
        /// What a link may ask for at once (a whole picture is at least four messages), and how much a second after that.
        var requests = 200.0
        var requestsPerSecond = 4.0
        var pieceSize = 32_768
        /// How long a peer that has a picture may be silent, and how long to look for one that has it.
        var pieceTime: Duration = .seconds(15)
        var searchTime: Duration = .seconds(30)
    }

    typealias Message = (link: Link, message: LobbyPictureMessage)

    /// A picture that is being looked for or is on its way here.
    private struct Search {
        let started: ContinuousClock.Instant
        var isForUser = false
        /// Peers that want to know whether it was found.
        var askers: Set<Link> = []
        /// Peers that said they can get it, in the order to try them.
        var sources: [Link] = []
        /// The one that it comes from now.
        var source: Link?
        var lastPiece: ContinuousClock.Instant
        var bytes = Data()
        /// Peers that wait for it.
        var waiting: Set<Link> = []
    }

    private let limits: Limits
    private let hash: @Sendable (Data) -> Data
    private var links: Set<Link> = []
    private var requests: [Link: Double] = [:]
    private var kept: [LobbyPictureName: Data] = [:]
    /// The one that was used last is at the end.
    private var order: [LobbyPictureName] = []
    private var searches: [LobbyPictureName: Search] = [:]
    /// The newest pictures of each author, the newest at the end.
    private var named: [Data: [(stamp: LobbyStamp, name: LobbyPictureName)]] = [:]
    private var refilled: ContinuousClock.Instant?

    /// What is to be sent.
    private(set) var messages: [Message] = []
    /// What the user waited for. `nil` if nobody has it now.
    private(set) var results: [(name: LobbyPictureName, bytes: Data?)] = []

    init(limits: Limits = Limits(), hash: @escaping @Sendable (Data) -> Data) {
        self.limits = limits
        self.hash = hash
    }

    mutating func takeMessages() -> [Message] { defer { messages = [] }; return messages }
    mutating func takeResults() -> [(name: LobbyPictureName, bytes: Data?)] { defer { results = [] }; return results }

    // MARK: - Names

    /// Notes that a line has a picture.
    mutating func note(_ name: LobbyPictureName, in stamp: LobbyStamp) {
        let author = stamp.run.author
        var all = named[author] ?? []
        guard !all.contains(where: { $0.stamp == stamp }) else { return }
        all.append((stamp, name))
        all.sort { $0.stamp < $1.stamp }
        named[author] = all.suffix(limits.perAuthor)
    }

    /// Forgets those whose lines are gone.
    mutating func keepNames(in stamps: Set<LobbyStamp>) {
        named = named.compactMapValues { all in
            let left = all.filter { stamps.contains($0.stamp) }
            return left.isEmpty ? nil : left
        }
        let names = Set(named.values.joined().map(\.name))
        for name in order where !names.contains(name) { kept[name] = nil }
        order.removeAll { kept[$0] == nil }
    }

    /// Whether the picture is one of the newest of its author, so that it can be had.
    func isKnown(_ name: LobbyPictureName, in stamp: LobbyStamp) -> Bool {
        named[stamp.run.author]?.contains { $0.stamp == stamp && $0.name == name } ?? false
    }

    /// Whether someone who isn't blocked showed it lately. Nobody uses the peers to pass on anything else.
    private func isNamed(_ name: LobbyPictureName, blocked: Set<Data>) -> Bool {
        named.contains { author, all in !blocked.contains(author) && all.contains { $0.name == name } }
    }

    // MARK: - Pictures

    mutating func keep(_ bytes: Data, as name: LobbyPictureName) {
        kept[name] = bytes
        order.removeAll { $0 == name }
        order.append(name)
        while order.count > limits.kept { kept[order.removeFirst()] = nil }
    }

    /// The picture, if it is here.
    mutating func bytes(of name: LobbyPictureName) -> Data? {
        guard let bytes = kept[name] else { return nil }
        keep(bytes, as: name)
        return bytes
    }

    /// Gets a picture for the user. The answer comes in ``takeResults()``.
    mutating func want(_ name: LobbyPictureName, now: ContinuousClock.Instant) {
        if let bytes = bytes(of: name) { return results.append((name, bytes)) }
        guard search(for: name, askedBy: nil, now: now) else { return results.append((name, nil)) }
        searches[name]?.isForUser = true
        fetch(name, now: now)
    }

    /// - Returns: Whether this node looks for it now.
    private mutating func search(for name: LobbyPictureName, askedBy link: Link?, now: ContinuousClock.Instant) -> Bool {
        if searches[name] != nil { return true }
        let others = links.filter { $0 != link }
        guard searches.count < limits.searches, !others.isEmpty else { return false }
        searches[name] = Search(started: now, lastPiece: now)
        messages += others.map { ($0, .find(name)) }
        return true
    }

    // MARK: - Links

    /// The links on which the peer has the Lobby turned on too.
    mutating func setLinks(_ open: Set<Link>, now: ContinuousClock.Instant) {
        for link in links.subtracting(open) { close(link, now: now) }
        for link in open.subtracting(links) {
            links.insert(link)
            requests[link] = requests[link] ?? limits.requests
        }
    }

    /// Ends a link, which doesn't come back.
    mutating func end(_ link: Link, now: ContinuousClock.Instant) {
        close(link, now: now)
        requests[link] = nil
    }

    private mutating func close(_ link: Link, now: ContinuousClock.Instant) {
        links.remove(link)
        for name in searches.keys {
            searches[name]?.askers.remove(link)
            searches[name]?.waiting.remove(link)
            drop(link, from: name, now: now)
        }
    }

    /// Takes in what a peer sent.
    mutating func receive(_ message: LobbyPictureMessage, from link: Link, blocked: Set<Data>, now: ContinuousClock.Instant) {
        guard links.contains(link) else { return }
        switch message {
        case .find(let name):
            guard isAllowed(link), name.isValid, isNamed(name, blocked: blocked) else { return }
            if kept[name] != nil { return messages.append((link, .found(name))) }
            guard search(for: name, askedBy: link, now: now) else { return }
            if searches[name]?.sources.contains(where: { $0 != link }) == true {
                messages.append((link, .found(name)))
            } else {
                searches[name]?.askers.insert(link)
            }
        case .found(let name):
            guard let search = searches[name], !search.sources.contains(link) else { return }
            searches[name]?.sources.append(link)
            for asker in search.askers where asker != link { messages.append((asker, .found(name))) }
            searches[name]?.askers.formIntersection([link])
            fetch(name, now: now)
        case .get(let name, let offset):
            guard isAllowed(link), name.isValid, isNamed(name, blocked: blocked) else { return }
            if let bytes = bytes(of: name) {
                send(bytes, from: offset, of: name, to: link)
            } else if offset == 0, searches[name] != nil {
                // It gets all of it before it passes it on, so that it never passes on something else.
                searches[name]?.waiting.insert(link)
                fetch(name, now: now)
            }
        case .piece(let name, let offset, let bytes):
            guard let search = searches[name], search.source == link, offset == search.bytes.count, !bytes.isEmpty else { return }
            guard offset + bytes.count <= name.byteCount else { return drop(link, from: name, now: now) }
            searches[name]?.bytes.append(bytes)
            searches[name]?.lastPiece = now
            if offset + bytes.count < name.byteCount {
                messages.append((link, .get(name, offset: offset + bytes.count)))
            } else {
                finish(name, from: link, now: now)
            }
        }
    }

    private mutating func isAllowed(_ link: Link) -> Bool {
        guard let left = requests[link], left >= 1 else { return false }
        requests[link] = left - 1
        return true
    }

    private mutating func send(_ bytes: Data, from offset: Int, of name: LobbyPictureName, to link: Link) {
        guard offset >= 0, offset < bytes.count else { return }
        let piece = Data(bytes.dropFirst(offset).prefix(limits.pieceSize))
        messages.append((link, .piece(name, offset: offset, bytes: piece)))
    }

    /// Starts to get a picture from the first peer that has it, if someone waits for it and it isn't on its way.
    private mutating func fetch(_ name: LobbyPictureName, now: ContinuousClock.Instant) {
        guard let search = searches[name], search.source == nil, search.isForUser || !search.waiting.isEmpty else { return }
        // Not from one that waits for it too: two nodes would wait for each other.
        guard let source = search.sources.first(where: { !search.waiting.contains($0) }) else { return }
        searches[name]?.source = source
        searches[name]?.lastPiece = now
        searches[name]?.bytes = Data()
        messages.append((source, .get(name, offset: 0)))
    }

    private mutating func finish(_ name: LobbyPictureName, from link: Link, now: ContinuousClock.Instant) {
        guard let search = searches[name] else { return }
        guard hash(search.bytes) == name.hash else { return drop(link, from: name, now: now) }
        searches[name] = nil
        keep(search.bytes, as: name)
        for peer in search.waiting { send(search.bytes, from: 0, of: name, to: peer) }
        for asker in search.askers { messages.append((asker, .found(name))) }
        if search.isForUser { results.append((name, search.bytes)) }
    }

    /// Goes on without a peer that doesn't send what it promised.
    private mutating func drop(_ link: Link, from name: LobbyPictureName, now: ContinuousClock.Instant) {
        searches[name]?.sources.removeAll { $0 == link }
        guard searches[name]?.source == link else { return }
        searches[name]?.source = nil
        fetch(name, now: now)
    }

    /// To be called about once a second.
    mutating func tick(now: ContinuousClock.Instant) {
        let seconds = refilled.map { Double((now - $0).components.seconds) + Double((now - $0).components.attoseconds) / 1e18 } ?? 0
        refilled = now
        requests = requests.mapValues { min(limits.requests, $0 + seconds * limits.requestsPerSecond) }
        for (name, search) in searches {
            if let source = search.source, now - search.lastPiece >= limits.pieceTime { drop(source, from: name, now: now) }
            guard searches[name]?.source == nil, now - search.started >= limits.searchTime else { continue }
            searches[name] = nil
            if search.isForUser { results.append((name, nil)) }
        }
    }
}
