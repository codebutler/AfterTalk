// LobbyRecord.swift
// AfterTalkChat
//
// What nodes pass on in the Lobby, the chat room that is shared between peers, and the messages in
// which they do (docs/P2P_PROTOCOL.md section 11).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// One run of an author's program: its records are numbered.
///
/// A program that starts again takes a new random number. So it never uses a record's number twice,
/// not even if it lost its files, or if two computers have the same keys.
public struct LobbyRun: Sendable, Hashable, Codable, Comparable {
    /// The author's Lobby ID, a hash of the keys that it signs with. 32 bytes.
    public let author: Data
    public let number: UInt64

    public init(author: Data, number: UInt64) {
        self.author = author
        self.number = number
    }

    public static func < (a: Self, b: Self) -> Bool {
        a.author == b.author ? a.number < b.number : a.author.lexicographicallyPrecedes(b.author)
    }
}

/// Where a record belongs in the conversation. The order is the same on every node.
///
/// The time of a new record is later than that of all records its author had seen, so an answer always
/// comes after what it answers, also when clocks differ (a hybrid logical clock, Kulkarni et al. 2014).
public struct LobbyStamp: Sendable, Hashable, Codable, Comparable {
    /// Milliseconds since 1970.
    public let time: Int64
    public let run: LobbyRun
    /// From 1.
    public let number: UInt32

    public init(time: Int64, run: LobbyRun, number: UInt32) {
        (self.time, self.run, self.number) = (time, run, number)
    }

    public static func < (a: Self, b: Self) -> Bool {
        if a.time != b.time { return a.time < b.time }
        return a.run == b.run ? a.number < b.number : a.run < b.run
    }

    /// Before everything.
    static let zero = LobbyStamp(time: 0, run: LobbyRun(author: Data(), number: 0), number: 0)
}

/// Something that an author signed. Nodes pass on the bytes as they are, so that nobody on the way
/// can change them.
///
///     content = kind (1B) || author (32B) || run (8B) || number (4B) || time (8B) || body
///
/// Integers are big-endian.
public struct LobbyRecord: Sendable, Hashable, Codable {
    /// What the record is for, as it is sent.
    public enum Kind: UInt8, Sendable {
        /// Part of the conversation. All nodes keep it and pass it on.
        case line = 1
        /// Who is at the author's node now. Only the newest one of a run counts. Its number counts the presences of
        /// the run, so that a clock that was set back changes nothing.
        case presence = 2
    }

    public let content: Data
    public let signature: Data
    public let kind: Kind
    public let stamp: LobbyStamp

    public static let headerLength = 53
    /// What a body may hold, enough for a sealed link request with the keys of its sender.
    public static let maxBodyLength = 10_240

    public var body: Data { Data(content.dropFirst(Self.headerLength)) }

    static func content(_ kind: Kind, _ stamp: LobbyStamp, body: Data) -> Data {
        var content = Data([kind.rawValue]) + stamp.run.author
        content.append(bigEndian: stamp.run.number)
        content.append(bigEndian: stamp.number)
        content.append(bigEndian: stamp.time)
        return content + body
    }

    /// - Returns: `nil` for bytes that aren't a record. The signature isn't checked here.
    public init?(content: Data, signature: Data) {
        let bytes = [UInt8](content)
        guard (Self.headerLength...Self.headerLength + Self.maxBodyLength).contains(bytes.count),
              let kind = Kind(rawValue: bytes[0]) else { return nil }
        func integer(_ range: Range<Int>) -> UInt64 { bytes[range].reduce(0) { $0 << 8 | UInt64($1) } }
        let number = UInt32(integer(41..<45))
        guard let time = Int64(exactly: integer(45..<53)), number > 0 else { return nil }
        self.content = content
        self.signature = signature
        self.kind = kind
        stamp = LobbyStamp(
            time: time, run: LobbyRun(author: Data(bytes[1..<33]), number: integer(33..<41)), number: number
        )
    }

    private enum CodingKeys: CodingKey { case content, signature }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let record = try Self(
            content: fields.decode(Data.self, forKey: .content), signature: fields.decode(Data.self, forKey: .signature)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .content, in: fields, debugDescription: "Not a Lobby record.")
        }
        self = record
    }
}

/// Which lines a node has, sent to a peer so that it can send the others.
public struct LobbyHoldings: Sendable, Equatable, Codable {
    /// The node wants no line up to here: it is too old.
    public let floor: LobbyStamp
    /// For each run (the first 16B of the author, 8B number) the count of ranges (4B), and the first and
    /// last number of each (4B + 4B), ascending. Big-endian. Whole authors would not fit into one message
    /// of the channel if every line was from a run of its own.
    let runs: Data

    /// - Parameter dropped: Numbers that the node doesn't want again. They count as if it had them.
    init(floor: LobbyStamp, stamps: some Sequence<LobbyStamp>, dropped: [LobbyRun: [ClosedRange<UInt32>]] = [:]) {
        self.floor = floor
        let all = Dictionary(grouping: stamps, by: \.run).mapValues { $0.map { $0.number...$0.number } }
            .merging(dropped, uniquingKeysWith: +)
        var bytes = Data()
        for (run, numbers) in all.sorted(by: { $0.key < $1.key }) {
            let ranges = Self.joined(numbers)
            bytes.append(Self.key(run))
            bytes.append(bigEndian: UInt32(ranges.count))
            for range in ranges {
                bytes.append(bigEndian: range.lowerBound)
                bytes.append(bigEndian: range.upperBound)
            }
        }
        runs = bytes
    }

    /// The same numbers in as few ranges as possible, ascending.
    static func joined(_ ranges: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
        ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { joined, range in
            // A number comes twice if its author used it for two times.
            if let last = joined.last, range.lowerBound <= last.upperBound || range.lowerBound - 1 == last.upperBound {
                joined[joined.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
    }

    /// How a run is named here.
    static func key(_ run: LobbyRun) -> Data {
        var key = Data(run.author.prefix(16))
        key.append(bigEndian: run.number)
        return key
    }

    /// The ranges by the ``key(_:)`` of their run, or `nil` if the bytes are damaged.
    func ranges() -> [Data: [ClosedRange<UInt32>]]? {
        var result: [Data: [ClosedRange<UInt32>]] = [:]
        var rest = [UInt8](runs)[...]
        func take(_ count: Int) -> UInt64? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count).reduce(0) { $0 << 8 | UInt64($1) }
        }
        while !rest.isEmpty {
            guard rest.count >= 28 else { return nil }
            let key = Data(rest.prefix(24))
            rest = rest.dropFirst(24)
            guard let count = take(4), count <= rest.count / 8 else { return nil }
            var ranges: [ClosedRange<UInt32>] = []
            for _ in 0..<count {
                guard let first = take(4), let last = take(4), first <= last,
                      UInt32(first) > ranges.last?.upperBound ?? 0 else { return nil }
                ranges.append(UInt32(first)...UInt32(last))
            }
            result[key] = ranges
        }
        return result
    }
}

/// What two linked nodes say to each other about the Lobby. The link must keep the order and lose
/// nothing while it is up.
public enum LobbyMessage: Sendable, Equatable, Codable {
    /// Opens the Lobby on a link. Both sides send one, and answer one that doesn't name theirs as
    /// `answering`. Nothing else counts before. A new `session` starts from the beginning.
    case hello(version: Int, session: UInt64, answering: UInt64?, time: Int64)
    /// Sent at the start and now and then, in case something was missed.
    case have(LobbyHoldings)
    /// The keys come before the first record of their author on this link.
    case records(keys: [Data], records: [LobbyRecord])
    /// How many records arrived in this session. The other side only sends a limited amount ahead, so
    /// that a slow node isn't buried, and one that sends too much can be slowed down.
    case received(UInt64)
    /// The Lobby was turned off here.
    case leave
    /// About the pictures of lines. Taken only after both said hello.
    case picture(LobbyPictureMessage)
}

/// The keys of a node in the Lobby. They aren't those of its peer identity: people who are linked to
/// neither can't tell that the two belong together.
public protocol LobbyKeys: Sendable {
    /// The Lobby ID, a hash of `publicKeys`.
    var author: Data { get }
    var publicKeys: Data { get }
    func sign(_ content: Data) throws -> Data
    /// SHA-256.
    func hash(_ data: Data) -> Data
    /// - Returns: The Lobby ID that keys belong to, or `nil` if they are malformed.
    func author(of publicKeys: Data) -> Data?
    func isValid(_ signature: Data, for content: Data, publicKeys: Data) -> Bool
    /// Encrypts something that only the owner of `publicKeys` can read.
    func seal(_ plaintext: Data, to publicKeys: Data) throws -> Data
    /// - Returns: `nil` if it is for somebody else.
    func open(_ sealed: Data) -> Data?
}

extension Data {
    fileprivate mutating func append(bigEndian value: some FixedWidthInteger) {
        for shift in stride(from: value.bitWidth - 8, through: 0, by: -8) { append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
}
