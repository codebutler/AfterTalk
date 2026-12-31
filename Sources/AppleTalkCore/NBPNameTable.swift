// NBPNameTable.swift
// AppleTalkCore
//
// The names table of one node (Inside AppleTalk, Second Edition (1990), Chapter 7, pp. 7-5 to 7-9),
// shared by `AppleTalkNode` and `AppleTalkSocketHost`.

/// One name to register: `object:type@zone` (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-5).
public struct NBPName: Equatable, Hashable, Sendable {
    public let object: String
    public let type: String
    /// `"*"` or empty means the node's own zone.
    public let zone: String

    public init(object: String, type: String, zone: String = "*") {
        self.object = object
        self.type = type
        self.zone = zone
    }
}

/// Picks the names that answer a lookup, for a server whose names depend on the question. The names
/// carry the server's own socket. Their zone is checked afterwards.
public typealias NBPNameSource = @Sendable (_ request: NBPTuple) -> [NBPRegisteredName]

/// The names that the sockets of one node are registered under. The owner guards it with its lock.
struct NBPNameTable: Sendable {
    private let limit: Int
    private var names: [NBPRegisteredName] = []
    private var sources: [UInt8: NBPNameSource] = [:]

    init(limit: Int) { self.limit = limit }

    /// Adds a name. The same name on the same socket again changes nothing.
    ///
    /// Names on one socket are told apart by an 8-bit enumerator (Ch. 7 p. 7-9 & Fig. 7-2 p. 7-15).
    mutating func register(_ name: NBPName, socket: UInt8) throws {
        let zone = name.zone.isEmpty ? "*" : name.zone
        for field in [name.object, name.type, zone] where !AppleTalkNameCodec.fitsNameField(field) {
            throw AppleTalkNodeError.invalidName
        }
        let onSocket = names.filter { $0.socket == socket }
        if onSocket.contains(where: { $0.object == name.object && $0.type == name.type && $0.zone == zone }) { return }
        let used = Set(onSocket.map(\.enumerator))
        guard names.count < limit, let enumerator = (UInt8.min...UInt8.max).first(where: { !used.contains($0) }) else {
            throw AppleTalkNodeError.limitReached
        }
        names.append(NBPRegisteredName(
            object: name.object, type: name.type, zone: zone, socket: socket, enumerator: enumerator
        ))
    }

    /// Registers exactly `newNames` on `socket`. If one of them is refused, nothing changes.
    mutating func replace(with newNames: [NBPName], socket: UInt8) throws {
        var changed = self
        changed.names.removeAll { $0.socket == socket }
        for name in newNames { try changed.register(name, socket: socket) }
        self = changed
    }

    /// Whether a registered name on `socket` has a type that `matches`.
    func hasName(on socket: UInt8, withType matches: (String) -> Bool) -> Bool {
        names.contains { $0.socket == socket && matches($0.type) }
    }

    /// Lets `source` answer lookups too, besides the registered names. `nil` ends that.
    mutating func setSource(_ source: NBPNameSource?, socket: UInt8) {
        sources[socket] = source
    }

    mutating func removeAll(socket: UInt8) {
        names.removeAll { $0.socket == socket }
        sources[socket] = nil
    }

    mutating func removeAll() {
        names.removeAll()
        sources.removeAll()
    }

    /// The names whose object and type answer `request`.
    func candidates(for request: NBPTuple) -> [NBPRegisteredName] {
        names.filter { $0.matches(object: request.object, type: request.type) }
            + sources.sorted { $0.key < $1.key }.flatMap { $0.value(request) }
    }
}
