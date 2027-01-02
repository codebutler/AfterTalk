// LobbyMesh.swift
// AfterTalkChat
//
// How a node keeps the Lobby and passes it on to its peers, without packets, clocks or files, so that
// a test can run fifty of them (docs/P2P_PROTOCOL.md section 11).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// The Lobby as one node has it.
///
/// Each node keeps the newest lines and sends each peer what it lacks, in the order in which they
/// arrived here. That gives:
/// - Nodes that are linked, directly or through others, end up with the same lines, also after a link
///   was gone for a while. Which lines are dropped to make room depends only on their stamps.
/// - A line crosses a link at most once in each direction, except when something went wrong. No loops:
///   a node knows a line that it still has, and refuses what is older than the ones it dropped.
/// - A line never arrives before one that its author had seen, unless that one is no longer kept.
///
/// `Link` names a link to a peer.
public struct LobbyMesh<Link: Hashable & Sendable>: Sendable {
    /// How much is kept and accepted, so that nobody can fill the memory of others.
    public struct Limits: Sendable, Equatable {
        /// How many lines are kept, and for how long.
        public var lines = 2_000
        public var age: Duration = .seconds(7 * 86_400)
        /// Lines that are further ahead of this node's clock wait until their time has come.
        public var clockTolerance: Duration = .seconds(600)
        /// How many lines may wait, and how far ahead they may be. Others are refused.
        public var waitingLines = 2_000
        public var waitingTime: Duration = .seconds(86_400)
        /// How many authors' presences are kept, how often a node repeats its own, and how long one counts.
        public var presences = 1_000
        /// How many runs of one author count among them. Two programs can run with the same keys.
        public var presencesPerAuthor = 2
        public var presenceInterval: Duration = .seconds(300)
        public var presenceAge: Duration = .seconds(900)
        /// How often linked nodes compare what they have.
        public var compareInterval: Duration = .seconds(600)
        /// How many authors' keys are kept without need.
        public var keys = 2_000
        /// Once this many bytes are ahead of the peer's acknowledgement, or in one message, no record is
        /// added. So a little more than this is sent.
        public var window = 262_144
        public var batch = 32_768
        /// How many records a peer may send at once, and how many a second after that.
        public var burst = 4_000
        public var rate = 20
        /// How many authors of whom nothing is here a peer may bring at once, how often one more after that,
        /// and how many it can be ahead. Anyone can make new identities, and room is shared by author.
        public var newAuthors = 200
        public var newAuthorInterval: Duration = .seconds(10)
        public var newAuthorsAhead = 100
        /// What counts as more than one of these records: a new session or comparison, for which this node
        /// sends much in return, and a line that pushes out another one.
        public var comparisonCost = 200
        public var replacementCost = 4

        public init() {}
    }

    /// What changed.
    public struct News: Sendable, Equatable {
        /// New lines in the order to show them.
        public var lines: [LobbyRecord] = []
        public var presence = false

        public init() {}
    }

    /// The Lobby as it is kept while the program doesn't run.
    public struct Saved: Sendable, Equatable, Codable {
        var lines: [LobbyRecord]
        /// Not shown yet.
        var waiting: [LobbyRecord]
        var keys: [Data]
        var dropped: LobbyStamp
        /// `nil` in a file from before these were kept.
        var droppedLines: Dropped?
        var clockCorrection: Int64

        /// Adds what another program saved that runs with the same keys.
        ///
        /// It may judge times by a different clock, so this doesn't look at them. Only what this one has
        /// dropped stays away.
        ///
        /// - Parameter floor: Lines that wait and are not after this go first when there are too many. The clock can
        ///   be wrong for a moment, so they stay as long as there is room.
        func merging(_ other: Saved, limits: Limits, floor: LobbyStamp, author: (_ publicKeys: Data) -> Data?) -> Saved {
            var all = self
            var known = Set((lines + waiting).map(\.stamp))
            func isNew(_ record: LobbyRecord) -> Bool {
                record.stamp > dropped && droppedLines?.contains(record.stamp) != true && known.insert(record.stamp).inserted
            }
            all.lines += other.lines.filter(isNew)
            all.waiting += other.waiting.filter(isNew)
            // What comes first stays, as in the running exchange.
            // But what nobody was there to show in time makes room for the others.
            all.waiting.sort { ($0.stamp <= floor ? 1 : 0, $0.stamp) < ($1.stamp <= floor ? 1 : 0, $1.stamp) }
            all.waiting = all.waiting.prefix(limits.waitingLines).sorted { $0.stamp < $1.stamp }
            let excess = Set(LobbyShares.excess(all.lines.map(\.stamp), limit: limits.lines, group: \.run.author))
            all.lines.removeAll { excess.contains($0.stamp) }
            let authors = Set((all.lines + all.waiting).map(\.stamp.run.author))
            all.keys += Set(other.keys).subtracting(keys)
            all.keys = all.keys.filter { author($0).map(authors.contains) == true }
            return all
        }
    }

    /// Why a line can't be written.
    public enum Problem: Error, Sendable, Equatable { case tooLong }

    static var version: Int { 1 }

    /// The lines that were dropped to make room.
    struct Dropped: Sendable, Equatable, Codable {
        /// The dropped lines of one author from one start of their program.
        struct Run: Sendable, Equatable, Codable {
            /// The one with the highest stamp.
            var last: LobbyStamp
            var numbers: [ClosedRange<UInt32>]
        }

        private var runs: [Data: [UInt64: Run]] = [:]

        mutating func insert(_ stamp: LobbyStamp) {
            let (author, run) = (stamp.run.author, stamp.run.number)
            let old = runs[author]?[run] ?? Run(last: stamp, numbers: [])
            // Higher numbers can have earlier times, after a wrong clock was corrected.
            runs[author, default: [:]][run] = Run(
                last: max(old.last, stamp), numbers: LobbyHoldings.joined(old.numbers + [stamp.number...stamp.number])
            )
        }

        /// An author's oldest lines go first, so everything before a dropped one is gone too.
        func contains(_ stamp: LobbyStamp) -> Bool {
            runs[stamp.run.author]?.values.contains { stamp <= $0.last } ?? false
        }

        /// The numbers in the latest runs, at most so many ranges.
        func numbers(limit: Int) -> [LobbyRun: [ClosedRange<UInt32>]] {
            var room = limit
            return runs.values.flatMap(\.values).sorted { $0.last > $1.last }.prefix {
                room -= $0.numbers.count
                return room >= 0
            }.reduce(into: [:]) { $0[$1.last.run] = $1.numbers }
        }

        /// Forgets those that are refused anyway, and the oldest if there are too many.
        mutating func trim(floor: LobbyStamp, limit: Int) {
            guard !runs.isEmpty else { return }
            let all = runs.values.flatMap(\.values)
            var kept = all.filter { $0.last > floor }
            if kept.count > limit { kept = Array(kept.sorted { $0.last > $1.last }.prefix(limit / 2)) }
            guard kept.count < all.count else { return }
            runs = kept.reduce(into: [:]) { $0[$1.last.run.author, default: [:]][$1.last.run.number] = $1 }
        }
    }

    /// What a peer may still send at the moment. Below zero it has to wait.
    private struct Allowance: Sendable {
        var records: Double
        var newAuthors: Double

        init(_ limits: Limits) { (records, newAuthors) = (Double(limits.burst), Double(limits.newAuthors)) }

        mutating func refill(seconds: Double, _ limits: Limits) {
            records = min(Double(limits.burst), records + seconds * Double(limits.rate))
            let interval = Double(LobbyMesh.milliseconds(limits.newAuthorInterval)) / 1_000
            newAuthors = min(Double(limits.newAuthors), newAuthors + seconds / interval)
        }

        func isFull(_ limits: Limits) -> Bool {
            records >= Double(limits.burst) && newAuthors >= Double(limits.newAuthors)
        }
    }

    /// How far the exchange with one peer is.
    private struct LinkState: Sendable {
        /// Whose link it is, if known.
        let peer: String?
        /// Names this start of the exchange to the peer.
        let session: UInt64
        /// The peer's session, once it said hello.
        var peerSession: UInt64?
        /// Whether the peer knows our session, so that it takes what we send.
        var isOpen = false
        /// Milliseconds that the peer's clock was ahead of ours, both uncorrected.
        var clockDifference: Int64 = 0
        /// A hello that is due, and which session it answers.
        var hello: UInt64??
        /// Goes out after the hello and before any records.
        var queue: [LobbyMessage] = []

        /// What the peer has, as far as we know. `nil` until it told us.
        var peerLines: Set<LobbyStamp>?
        var peerFloor = LobbyStamp.zero
        /// The next of our lines to look at.
        var next: UInt64 = 0
        /// Presences to send, in this order.
        var presences: [LobbyRun] = []
        var sentKeys: Set<Data> = []
        /// Records that the peer hasn't acknowledged, with their sizes. Presences have no stamp here.
        var underway: [(line: LobbyStamp?, size: Int)] = []
        var underwaySize = 0
        var acknowledged: UInt64 = 0

        var received: UInt64 = 0
        var reported: UInt64 = 0
        var allowance: Allowance
        /// It sent more than it was allowed to, so nothing more is taken from it.
        var isShut = false

        init(session: UInt64, of peer: String?, allowance: Allowance) {
            (self.session, self.peer, self.allowance) = (session, peer, allowance)
        }
    }

    /// A line that is kept.
    private struct Line: Sendable {
        let record: LobbyRecord
        /// The order in which lines came here.
        let position: UInt64
    }

    public let limits: Limits
    private let keys: any LobbyKeys
    /// This start of the program.
    public let run: LobbyRun
    private var nextSession: UInt64
    private var links: [Link: LinkState] = [:]
    /// Of peers whose links have closed, so that a new link doesn't start from the beginning.
    private var closedAllowances: [String: Allowance] = [:]

    /// By position.
    private var lines: [Line] = [] { didSet { historyVersion += 1 } }
    private var stamps: Set<LobbyStamp> = []
    private var nextPosition: UInt64 = 1
    /// The last line, in the order of stamps, that was dropped because of its age.
    private var dropped = LobbyStamp.zero
    private var droppedLines = Dropped()
    /// Lines from a clock that is ahead, by stamp.
    private var waiting: [LobbyRecord] = [] { didSet { historyVersion += 1 } }
    /// Changes whenever the lines in ``saved`` may have changed.
    public private(set) var historyVersion = 0
    /// Lines that wait although they were shown already.
    private var shownBefore: Set<LobbyStamp> = []
    private var presenceByRun: [LobbyRun: LobbyRecord] = [:]
    private var publicKeys: [Data: Data] = [:]

    private var nextNumber: UInt32 = 1
    private var ownPresence: Data?
    private var ownPresenceTime: Int64 = 0
    private var nextPresence: UInt32 = 1
    private var clockCorrection: Int64 = 0
    /// Whether more than one peer agreed to it, since this computer's clock was last set.
    private var isCorrectionConfirmed = false
    private var comparedAt: Int64 = 0
    private var allowancesAt: Int64 = 0

    /// - Parameters:
    ///   - run: Random, unlike any that this node used before.
    ///   - saved: From ``saved``.
    public init(keys: any LobbyKeys, run: UInt64, saved: Saved? = nil, limits: Limits = Limits(), now: Date) {
        self.keys = keys
        self.limits = limits
        self.run = LobbyRun(author: keys.author, number: run)
        nextSession = run
        publicKeys[keys.author] = keys.publicKeys
        comparedAt = Self.milliseconds(now)
        allowancesAt = comparedAt
        guard let saved else { return }
        clockCorrection = min(max(saved.clockCorrection, -Self.year), Self.year)
        for key in saved.keys { if let author = keys.author(of: key) { publicKeys[author] = key } }
        if saved.dropped.time <= time(now) + Self.milliseconds(limits.clockTolerance) { dropped = saved.dropped }
        droppedLines = saved.droppedLines ?? Dropped()
        // A file is as little to be trusted as a peer, except that its order is ours.
        for record in saved.lines.suffix(limits.lines) where !stamps.contains(record.stamp) && isAuthentic(record) {
            append(record, time(now))
        }
        for record in saved.waiting.sorted(by: { $0.stamp < $1.stamp }).prefix(limits.waitingLines)
            where !stamps.contains(record.stamp) && isAuthentic(record) {
            waiting.append(record)
        }
        expire(now)
    }

    // MARK: - Looking

    /// The lines in the order in which they arrived.
    public var records: [LobbyRecord] { lines.map(\.record) }
    /// Who is where, the newest from each run.
    public var presences: [LobbyRecord] { presenceByRun.values.sorted { $0.stamp.run < $1.stamp.run } }
    public func publicKeys(of author: Data) -> Data? { publicKeys[author] }
    public var saved: Saved {
        let authors = Set((records + waiting).map(\.stamp.run.author)).sorted { $0.lexicographicallyPrecedes($1) }
        return Saved(
            lines: records, waiting: waiting, keys: authors.compactMap { publicKeys[$0] },
            dropped: dropped, droppedLines: droppedLines, clockCorrection: clockCorrection
        )
    }
    /// The links on which the peer has the Lobby turned on too.
    public var openLinks: Set<Link> { Set(links.filter { $0.value.isOpen && !$0.value.isShut }.keys) }
    /// How far this computer's clock seems to be behind (ahead if negative), if by more than a minute.
    /// The Lobby corrects it for itself.
    public var clockProblem: Duration? { clockCorrection == 0 ? nil : .milliseconds(clockCorrection) }

    /// The time in the Lobby. A clock that is hours slow would otherwise hold back everybody's lines,
    /// and one that is hours fast would have its own lines held back by the others.
    private func time(_ date: Date) -> Int64 { Self.milliseconds(date) + clockCorrection }

    /// Takes the middle of this clock and those of the peers. Of two, it takes the one that is ahead, so
    /// that two nodes with different clocks don't both change theirs.
    private mutating func correctClock() {
        let peers = links.values.filter { $0.peerSession != nil }.map(\.clockDifference)
        // Without peers the last correction stays. The lines that are here were judged by it.
        guard !peers.isEmpty else { return }
        let clocks = (peers + [0]).sorted()
        var middle = clocks[clocks.count / 2]
        if peers.count == 1 {
            // One alone may be wrong, so it doesn't change what several said. And it doesn't count if it is so
            // far ahead that the others would refuse what this node says.
            if isCorrectionConfirmed { return }
            // It may be one of them, after a restart or when the computer woke up.
            let tolerance = Self.milliseconds(limits.clockTolerance)
            if clockCorrection != 0, abs(peers[0] - clockCorrection) <= tolerance { return }
            let limit = Self.milliseconds(limits.waitingTime) - 2 * Self.milliseconds(limits.clockTolerance)
            if middle > limit { middle = 0 }
        }
        isCorrectionConfirmed = peers.count > 1
        clockCorrection = abs(middle) > 60_000 ? middle : 0
    }

    // MARK: - Speaking

    /// Adds a line of this node.
    @discardableResult
    public mutating func post(_ body: Data, now: Date) throws -> LobbyRecord {
        guard body.count <= LobbyRecord.maxBodyLength else { throw Problem.tooLong }
        expire(now)
        let now = time(now)
        // Later than all that this node has shown, except what is far ahead because it was written before
        // a wrong clock was corrected. The others don't show that yet, and would only show this line
        // after it, maybe hours from now.
        let limit = farAhead(now)
        let newest = max(dropped.time, lines.lazy.map(\.record.stamp.time).filter { $0 <= limit }.max() ?? 0)
        let stamp = LobbyStamp(time: max(now, newest + 1), run: run, number: nextNumber)
        let record = try sign(.line, stamp, body: body)
        nextNumber += 1
        append(record, now)
        return record
    }

    /// Tells the others who is here, now and from time to time. `nil` when nobody is any more.
    public mutating func setPresence(_ body: Data?, now: Date) throws {
        guard body != ownPresence else { return }
        guard body?.count ?? 0 <= LobbyRecord.maxBodyLength else { throw Problem.tooLong }
        try announce(body, time(now))
        ownPresence = body
    }

    private mutating func announce(_ body: Data?, _ now: Int64) throws {
        // An empty body: nobody is here.
        let record = try sign(.presence, LobbyStamp(time: now, run: run, number: nextPresence), body: body ?? Data())
        nextPresence += 1
        ownPresenceTime = now
        take(presence: record)
    }

    private func sign(_ kind: LobbyRecord.Kind, _ stamp: LobbyStamp, body: Data) throws -> LobbyRecord {
        let content = LobbyRecord.content(kind, stamp, body: body)
        guard let record = try LobbyRecord(content: content, signature: keys.sign(content)) else { throw Problem.tooLong }
        return record
    }

    // MARK: - Links

    /// Starts the exchange on a link, also again on one that is open.
    ///
    /// - Parameter peer: Whose link it is. What a peer may send doesn't start from the beginning with each link.
    public mutating func open(_ link: Link, of peer: String? = nil, now: Date) {
        let old = links[link] ?? peer.flatMap { peer in links.values.first { $0.peer == peer } }
        let allowance = old?.allowance ?? peer.flatMap { closedAllowances.removeValue(forKey: $0) } ?? Allowance(limits)
        links[link] = newState(of: peer ?? old?.peer, allowance: allowance)
    }

    private mutating func newState(of peer: String?, allowance: Allowance) -> LinkState {
        nextSession &+= 1
        var state = LinkState(session: nextSession, of: peer, allowance: allowance)
        state.hello = .some(nil)
        return state
    }

    public mutating func close(_ link: Link) {
        if let state = links.removeValue(forKey: link), let peer = state.peer { closedAllowances[peer] = state.allowance }
        correctClock()
    }

    /// Takes in what a peer sent.
    public mutating func receive(_ message: LobbyMessage, from link: Link, now date: Date) -> News {
        var news = News()
        guard var state = links[link], !state.isShut else { return news }
        switch message {
        case .hello(let version, let peer, let answering, let time):
            guard version == Self.version else { return news }
            if peer != state.peerSession {
                // The peer started again, so this side does too.
                state = LinkState(session: state.session, of: state.peer, allowance: state.allowance)
                state.peerSession = peer
                state.allowance.records -= Double(limits.comparisonCost)
                let now = Self.milliseconds(date)
                state.clockDifference = min(max(time, now - Self.year), now + Self.year) - now
                state.hello = .some(peer)
            }
            if answering == state.session, !state.isOpen {
                state.isOpen = true
                state.queue.append(.have(holdings(date)))
                state.presences = presenceByRun.keys.sorted()
            }
        case _ where !state.isOpen:
            // From before the peer knew this session.
            return news
        case .have(let holdings):
            // Too many. The regular one comes again later.
            guard state.allowance.records >= 0 || state.peerLines == nil else { return news }
            state.allowance.records -= Double(limits.comparisonCost)
            guard let ranges = holdings.ranges() else { return news }
            var known = Set(state.underway.compactMap(\.line))
            // What waits is sent later, unless the peer has it already.
            for stamp in stamps.union(waiting.map(\.stamp)) {
                guard let ranges = ranges[LobbyHoldings.key(stamp.run)] else { continue }
                // The first that ends at or after this number.
                let index = Self.firstIndex(in: ranges) { $0.upperBound >= stamp.number }
                if index < ranges.count, ranges[index].contains(stamp.number) { known.insert(stamp) }
            }
            state.peerLines = known
            state.peerFloor = holdings.floor
            state.next = 0
        case .picture:
            // `LobbyService` takes these.
            return news
        case .received(let count):
            while state.acknowledged < count, !state.underway.isEmpty {
                state.underwaySize -= state.underway.removeFirst().size
                state.acknowledged += 1
            }
        case .leave:
            // The next hello comes from the peer.
            state = newState(of: state.peer, allowance: state.allowance)
            state.hello = nil
        case .records(let newKeys, let records):
            // Keys come with the first record of their author. Others would fill the memory.
            let authors = Set(records.map(\.stamp.run.author))
            for key in newKeys.prefix(authors.count) {
                if let author = keys.author(of: key), authors.contains(author) { publicKeys[author] = key }
            }
            var isMissingKeys = false
            var known = Set(stamps.lazy.map(\.run.author)).union(waiting.lazy.map(\.stamp.run.author))
                .union(presenceByRun.keys.lazy.map(\.author)).union([keys.author])
            for record in records {
                state.received += 1
                state.allowance.records -= 1
                if record.kind == .line {
                    state.peerLines?.insert(record.stamp)
                } else {
                    state.presences.removeAll { $0 == record.stamp.run && presenceByRun[$0] == record }
                }
                let author = record.stamp.run.author
                if publicKeys[author] == nil {
                    isMissingKeys = true
                } else if known.contains(author) || state.allowance.newAuthors > -Double(limits.newAuthorsAhead) {
                    // A peer that waits when it has to never gets so far ahead. It can send the rest again later.
                    let replaces = lines.count >= limits.lines && !has(record.stamp)
                    take(record, date, &news)
                    // Otherwise one peer could replace the whole conversation at once. What waits does it later.
                    if replaces, has(record.stamp) { state.allowance.records -= Double(limits.replacementCost - 1) }
                    if has(record.stamp) || presenceByRun[record.stamp.run] == record, known.insert(author).inserted {
                        state.allowance.newAuthors -= 1
                    }
                }
            }
            // This node has forgotten the keys since it got them. Start over to get them again.
            if isMissingKeys { state = newState(of: state.peer, allowance: state.allowance) }
        }
        // Nobody who waits for acknowledgements and answers gets this far.
        let most = limits.window / LobbyRecord.headerLength * limits.replacementCost + 20 * limits.comparisonCost
        if state.allowance.records < -Double(most) { state.isShut = true }
        // This also takes back what `take` queued for this link: the peer has it.
        links[link] = state
        correctClock()
        return news
    }

    /// Takes in one record from a peer, if it is new, in time and signed by its author.
    private mutating func take(_ record: LobbyRecord, _ date: Date, _ news: inout News) {
        let now = time(date)
        switch record.kind {
        case .presence:
            // Two computers with the same keys differ in the run.
            guard record.stamp.run != run, record.stamp.time > now - Self.milliseconds(limits.presenceAge),
                  record.stamp.time <= now + Self.milliseconds(limits.clockTolerance),
                  record.stamp.number > presenceByRun[record.stamp.run]?.stamp.number ?? 0,
                  isAuthentic(record) else { return }
            take(presence: record)
            news.presence = true
        case .line:
            // What waits comes first: this record may answer it.
            news.lines += releaseWaiting(now)
            guard record.stamp > floor(date) else { return }
            if droppedLines.contains(record.stamp) {
                // It may be from another run. The peers learn that it isn't wanted either.
                if isAuthentic(record) { droppedLines.insert(record.stamp) }
                return
            }
            guard !stamps.contains(record.stamp),
                  !waiting.contains(where: { $0.stamp == record.stamp }),
                  record.stamp.time <= now + Self.milliseconds(limits.waitingTime), isAuthentic(record) else { return }
            if record.stamp.time > now + Self.milliseconds(limits.clockTolerance) {
                wait(record)
            } else if append(record, now), shownBefore.remove(record.stamp) == nil {
                news.lines.append(record)
            }
        }
    }

    /// Whether the line is here, shown or waiting.
    private func has(_ stamp: LobbyStamp) -> Bool { stamps.contains(stamp) || waiting.contains { $0.stamp == stamp } }

    private func isAuthentic(_ record: LobbyRecord) -> Bool {
        guard let publicKeys = publicKeys[record.stamp.run.author] else { return false }
        return keys.isValid(record.signature, for: record.content, publicKeys: publicKeys)
    }

    private mutating func take(presence record: LobbyRecord) {
        let run = record.stamp.run
        presenceByRun[run] = record
        // The same ones go on all nodes, because the stamps decide. So nobody sends them back.
        let ofAuthor = presenceByRun.values.filter { $0.stamp.run.author == run.author }
        if ofAuthor.count > limits.presencesPerAuthor, let oldest = ofAuthor.min(by: { $0.stamp < $1.stamp }) {
            presenceByRun[oldest.stamp.run] = nil
        }
        if presenceByRun.count > limits.presences {
            // Authors with several runs make room before the others.
            let byAuthor = Dictionary(grouping: presenceByRun.values, by: \.stamp.run.author).values
            let most = byAuthor.map(\.count).max()
            let oldest = byAuthor.filter { $0.count == most }.joined().min { $0.stamp < $1.stamp }
            if let oldest { presenceByRun[oldest.stamp.run] = nil }
        }
        guard presenceByRun[run] != nil else { return }
        for link in links.keys where links[link]?.presences.contains(run) == false { links[link]?.presences.append(run) }
    }

    // MARK: - The lines

    /// Adds a line at the end, and drops one if there are too many: the oldest of the author who has most, so
    /// that nobody pushes out what the others said.
    ///
    /// - Returns: Whether the line is still there.
    @discardableResult
    private mutating func append(_ record: LobbyRecord, _ now: Int64) -> Bool {
        lines.append(Line(record: record, position: nextPosition))
        nextPosition += 1
        stamps.insert(record.stamp)
        if lines.count > limits.lines, let last = lines.indices.max(by: { lines[$0].record.stamp < lines[$1].record.stamp }),
           lines[last].record.stamp.time > farAhead(now) {
            // Left from before a wrong clock was corrected. It gives way to what is said now and waits, as it
            // does at the peers. It isn't counted as dropped, which would refuse all lines before it.
            let record = lines.remove(at: last).record
            stamps.remove(record.stamp)
            shownBefore.insert(record.stamp)
            wait(record)
            return true
        }
        for stamp in LobbyShares.excess(lines.map(\.record.stamp), limit: limits.lines, group: \.run.author) {
            droppedLines.insert(stamp)
            stamps.remove(stamp)
            lines.removeAll { $0.record.stamp == stamp }
        }
        return stamps.contains(record.stamp)
    }

    /// Lines up to here are refused.
    ///
    /// Of this clock and the corrected one, the one that is behind decides. What expires doesn't come back,
    /// so neither one peer with a wrong clock nor an old correction may decide it.
    func floor(_ date: Date) -> LobbyStamp {
        let now = min(Self.milliseconds(date), time(date))
        return max(dropped, LobbyStamp(time: now - Self.milliseconds(limits.age), run: LobbyStamp.zero.run, number: 0))
    }

    /// Lines after this are not from a clock that is only a bit ahead.
    private func farAhead(_ now: Int64) -> Int64 { now + 2 * Self.milliseconds(limits.clockTolerance) }

    private func holdings(_ date: Date) -> LobbyHoldings {
        let here = stamps.union(waiting.map(\.stamp))
        // All of it has to fit into one message.
        let dropped = droppedLines.numbers(limit: limits.lines + limits.waitingLines - here.count)
        return LobbyHoldings(floor: floor(date), stamps: here, dropped: dropped)
    }

    private mutating func wait(_ record: LobbyRecord) {
        waiting.append(record)
        waiting.sort { $0.stamp < $1.stamp }
        if waiting.count > limits.waitingLines { waiting.removeLast() }
    }

    private mutating func releaseWaiting(_ now: Int64) -> [LobbyRecord] {
        let limit = now + Self.milliseconds(limits.clockTolerance)
        let due = waiting.prefix { $0.stamp.time <= limit }
        guard !due.isEmpty else { return [] }
        waiting.removeFirst(due.count)
        return due.filter { append($0, now) && shownBefore.remove($0.stamp) == nil }
    }

    private mutating func expire(_ date: Date) {
        let floor = floor(date)
        droppedLines.trim(floor: floor, limit: 2 * limits.lines)
        shownBefore = shownBefore.filter { $0 > floor }
        // Also lines so far ahead that nobody takes them, which stay behind when a wrong clock is set right.
        let limit = max(Self.milliseconds(date), time(date)) + Self.milliseconds(limits.waitingTime)
        guard lines.contains(where: { $0.record.stamp <= floor || $0.record.stamp.time > limit }) else { return }
        // If the clock goes back, old lines must not come again from peers that still have them.
        dropped = max(dropped, lines.lazy.map(\.record.stamp).filter { $0 <= floor }.max() ?? .zero)
        lines.removeAll { $0.record.stamp <= floor || $0.record.stamp.time > limit }
        stamps = Set(lines.map(\.record.stamp))
    }

    // MARK: - Time

    /// To be called about once a second.
    public mutating func tick(now date: Date) -> News {
        let now = time(date)
        let uncorrected = Self.milliseconds(date)
        // Someone set the clock, or the computer slept. Starting over compares the clocks again.
        if !(-1_000...120_000).contains(uncorrected - allowancesAt) {
            isCorrectionConfirmed = false
            for (link, state) in links where state.peerSession != nil {
                links[link] = newState(of: state.peer, allowance: state.allowance)
            }
        }
        var news = News()
        news.lines = releaseWaiting(now)
        expire(date)

        let old = presenceByRun.filter { $0.value.stamp.time <= now - Self.milliseconds(limits.presenceAge) }.keys
        for run in old { presenceByRun[run] = nil }
        news.presence = !old.isEmpty
        // Also after the clock went back: the others may have refused the last one.
        if ownPresence != nil, abs(now - ownPresenceTime) >= Self.milliseconds(limits.presenceInterval) {
            try? announce(ownPresence, now)
            // It can be newer now than the one of another run with the same keys.
            news.presence = true
        }

        // Those of authors who are silent now stay for a while. The peers won't send them again.
        if publicKeys.count > limits.keys {
            let authors = Set(lines.map(\.record.stamp.run.author)).union(waiting.map(\.stamp.run.author))
                .union(presenceByRun.keys.map(\.author)).union([keys.author])
            publicKeys = publicKeys.filter { authors.contains($0.key) }
        }

        let seconds = max(0, Double(uncorrected - allowancesAt) / 1_000)
        allowancesAt = uncorrected
        // A clock that was set back must not stop anything.
        let compares = abs(uncorrected - comparedAt) >= Self.milliseconds(limits.compareInterval)
        if compares { comparedAt = uncorrected }
        closedAllowances = closedAllowances.mapValues { [limits] in
            var allowance = $0
            allowance.refill(seconds: seconds, limits)
            return allowance
        }.filter { [limits] in !$0.value.isFull(limits) }
        for link in links.keys {
            guard var state = links[link] else { continue }
            state.allowance.refill(seconds: seconds, limits)
            // Lines that this node no longer has don't matter.
            if state.peerLines?.count ?? 0 > stamps.count + 1_000 {
                state.peerLines?.formIntersection(stamps.union(waiting.map(\.stamp)))
            }
            if compares, state.isOpen { state.queue.append(.have(holdings(date))) }
            links[link] = state
        }
        return news
    }

    // MARK: - Sending

    /// What to send to a peer now. To be called after everything else that changes something.
    public mutating func messages(for link: Link, now: Date) -> [LobbyMessage] {
        guard var state = links[link] else { return [] }
        defer { links[link] = state }
        var messages: [LobbyMessage] = []
        // A peer that starts again and again has to wait for the answer.
        if state.hello != nil, state.allowance.records < 0 { return [] }
        if let answering = state.hello {
            messages = [.hello(
                version: Self.version, session: state.session, answering: answering, time: Self.milliseconds(now)
            )]
            state.hello = nil
        }
        messages += state.queue
        state.queue = []
        guard state.isOpen, !state.isShut else { return messages }
        if state.received > state.reported, state.allowance.records >= 0, state.allowance.newAuthors >= 0 {
            state.reported = state.received
            messages.append(.received(state.received))
        }

        var newKeys: [Data] = []
        var batch: [LobbyRecord] = []
        var batchSize = 0
        func flush() {
            if !batch.isEmpty { messages.append(.records(keys: newKeys, records: batch)) }
            (newKeys, batch, batchSize) = ([], [], 0)
        }
        while state.underwaySize < limits.window, let record = nextRecord(&state) {
            let author = record.stamp.run.author
            var size = record.content.count + record.signature.count
            if !state.sentKeys.contains(author), let keys = publicKeys[author] {
                size += keys.count
                newKeys.append(keys)
                state.sentKeys.insert(author)
            }
            batch.append(record)
            batchSize += size
            state.underway.append((record.kind == .line ? record.stamp : nil, size))
            state.underwaySize += size
            if batchSize >= limits.batch { flush() }
        }
        flush()
        return messages
    }

    private func nextRecord(_ state: inout LinkState) -> LobbyRecord? {
        while !state.presences.isEmpty {
            if let record = presenceByRun[state.presences.removeFirst()] { return record }
        }
        guard state.peerLines != nil else { return nil }
        // Positions only go up, so this finds the first line at or after `next`.
        let low = Self.firstIndex(in: lines) { $0.position >= state.next }
        for line in lines[low...] {
            state.next = line.position + 1
            let stamp = line.record.stamp
            if stamp > state.peerFloor, state.peerLines?.insert(stamp).inserted == true { return line.record }
        }
        return nil
    }

    /// The first element that fits, if all after it fit too. Otherwise the end.
    private static func firstIndex<Element>(in elements: [Element], where fits: (Element) -> Bool) -> Int {
        var (low, high) = (0, elements.count)
        while low < high {
            let middle = (low + high) / 2
            if fits(elements[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    // MARK: - Numbers

    private static var year: Int64 { 366 * 86_400_000 }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) ?? 0
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    }
}

/// Shares limited room, so that whoever fills it makes room first.
enum LobbyShares {
    /// What to drop so that `limit` are left: one after the other the oldest of the group that has most, and of
    /// several such groups the oldest of all.
    ///
    /// Nodes that got the same lines keep the same ones, whatever order they got them in: a line is dropped when
    /// enough others have a lower place in their group, or the same place and a later stamp. More lines only make
    /// that truer.
    static func excess<Group: Hashable>(
        _ stamps: [LobbyStamp], limit: Int, group: (LobbyStamp) -> Group
    ) -> [LobbyStamp] {
        guard stamps.count > limit else { return [] }
        var groups = Dictionary(grouping: stamps, by: group)
        return (limit..<stamps.count).compactMap { _ in
            let most = groups.values.lazy.map(\.count).max()
            let oldest = groups.lazy.filter { $0.value.count == most }.compactMap { group, stamps in
                stamps.min().map { (group, $0) }
            }.min { $0.1 < $1.1 }
            guard let (group, stamp) = oldest else { return nil }
            groups[group]?.removeAll { $0 == stamp }
            return stamp
        }
    }
}
