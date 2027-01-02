// CBORCodec.swift
// AfterTalkDaemon
//
// Pure-Swift, WASI-compatible RFC 8949 Concise Binary Object Representation
// (CBOR) `Codable` encoder and decoder with RFC 8949 §4.2 deterministic map
// key ordering and native Major Type 2 byte-string encoding for `Foundation.Data`.
//
// Specification references:
// - RFC 8949 §3 (Specification of the CBOR Encoding): Major Types 0–7
// - RFC 8949 §3.1 (Major Types): 0 unsigned, 1 negative, 2 byte string,
//   3 UTF-8 text string, 4 array, 5 map, 6 semantic tag, 7 float/simple
// - RFC 8949 §3.3 (Floating-Point Numbers and Simple Values): IEEE 754 float64
//   (additional info 27), false (20), true (21), null (22), undefined (23)
// - RFC 8949 §4.2.1 (Core Deterministic Encoding Requirements): shortest integer
//   argument encoding and bytewise lexicographic map key sorting.

public import Foundation

// MARK: - Errors

/// Errors raised when encoding or decoding RFC 8949 CBOR wire frames.
public enum CBORError: Error, LocalizedError, Sendable, Equatable {
    case unexpectedEndOfInput
    case invalidAdditionalInfo(UInt8)
    case indefiniteLengthNotSupported
    case invalidUTF8String
    case trailingBytes(Int)
    case typeMismatch(expected: String, actual: String)
    case integerOverflow
    case nestingDepthExceeded
    case tooManyItems
    case encodingUnsupported(String)

    public var errorDescription: String? {
        switch self {
        case .unexpectedEndOfInput:
            return "CBOR stream ended unexpectedly."
        case .invalidAdditionalInfo(let ai):
            return "Invalid CBOR additional information value \(ai) (RFC 8949 §3)."
        case .indefiniteLengthNotSupported:
            return "Indefinite-length CBOR items are not permitted in deterministic control frames (RFC 8949 §4.2.1)."
        case .invalidUTF8String:
            return "CBOR text string (Major Type 3) contains invalid UTF-8 bytes."
        case .trailingBytes(let count):
            return "Unexpected \(count) trailing byte(s) after top-level CBOR data item."
        case .typeMismatch(let expected, let actual):
            return "CBOR type mismatch: expected \(expected), found \(actual)."
        case .integerOverflow:
            return "CBOR integer overflows target Swift integer width."
        case .nestingDepthExceeded:
            return "CBOR nesting depth exceeded safety limit (64)."
        case .tooManyItems:
            return "CBOR message has too many data items (more than \(CBORWire.maxItemCount))."
        case .encodingUnsupported(let detail):
            return "CBOR encoding unsupported: \(detail)"
        }
    }
}

// MARK: - RFC 8949 Data Model

/// In-memory representation of a single RFC 8949 CBOR data item (Major Types 0–7).
///
/// Used as the intermediate AST for ``CBORCodableEncoder`` and ``CBORCodableDecoder``
/// so `Data` values are preserved natively as Major Type 2 byte strings rather
/// than expanded into arrays of `UInt8` or base64 strings.
public enum CBORValue: Sendable, Equatable, Hashable {
    /// Major Type 0 (RFC 8949 §3.1): unsigned integer `0...(2^64 - 1)`.
    case unsigned(UInt64)
    /// Major Type 1 (RFC 8949 §3.1): negative integer representing `-1 - n`.
    case negative(UInt64)
    /// Major Type 2 (RFC 8949 §3.1): raw definite-length byte string.
    case byteString(Data)
    /// Major Type 3 (RFC 8949 §3.1): definite-length UTF-8 text string.
    case textString(String)
    /// Major Type 4 (RFC 8949 §3.1): definite-length array of CBOR data items.
    case array([CBORValue])
    /// Major Type 5 (RFC 8949 §3.1): definite-length map of key/value CBOR pairs.
    case map([(CBORValue, CBORValue)])
    /// Major Type 6 (RFC 8949 §3.4): semantic tag wrapping a nested data item.
    case tagged(UInt64, Box)
    /// Major Type 7, simple values 20 (`false`) / 21 (`true`) (RFC 8949 §3.3).
    case bool(Bool)
    /// Major Type 7, simple value 22 (`null`) (RFC 8949 §3.3).
    case null
    /// Major Type 7, IEEE 754 binary64 float (RFC 8949 §3.3, additional info 27).
    case double(Double)

    /// Heap box breaking recursive enum value-type cycle for Major Type 6 tags.
    public final class Box: Sendable, Equatable, Hashable {
        public let value: CBORValue
        public init(_ value: CBORValue) { self.value = value }
        public static func == (lhs: Box, rhs: Box) -> Bool { lhs.value == rhs.value }
        public func hash(into hasher: inout Hasher) { hasher.combine(value) }
    }

    public static func == (lhs: CBORValue, rhs: CBORValue) -> Bool {
        switch (lhs, rhs) {
        case (.unsigned(let a), .unsigned(let b)): return a == b
        case (.negative(let a), .negative(let b)): return a == b
        case (.byteString(let a), .byteString(let b)): return a == b
        case (.textString(let a), .textString(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.map(let a), .map(let b)):
            guard a.count == b.count else { return false }
            for idx in 0..<a.count {
                if a[idx].0 != b[idx].0 || a[idx].1 != b[idx].1 { return false }
            }
            return true
        case (.tagged(let t1, let v1), .tagged(let t2, let v2)): return t1 == t2 && v1 == v2
        case (.bool(let a), .bool(let b)): return a == b
        case (.null, .null): return true
        case (.double(let a), .double(let b)): return a.bitPattern == b.bitPattern
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .unsigned(let v): hasher.combine(0); hasher.combine(v)
        case .negative(let v): hasher.combine(1); hasher.combine(v)
        case .byteString(let d): hasher.combine(2); hasher.combine(d)
        case .textString(let s): hasher.combine(3); hasher.combine(s)
        case .array(let a): hasher.combine(4); hasher.combine(a)
        case .map(let pairs):
            hasher.combine(5)
            hasher.combine(pairs.count)
            for (k, v) in pairs { hasher.combine(k); hasher.combine(v) }
        case .tagged(let t, let b): hasher.combine(6); hasher.combine(t); hasher.combine(b)
        case .bool(let b): hasher.combine(7); hasher.combine(b)
        case .null: hasher.combine(8)
        case .double(let d): hasher.combine(9); hasher.combine(d.bitPattern)
        }
    }

    /// Human-readable major-type description used in decoding diagnostics.
    public var typeDescription: String {
        switch self {
        case .unsigned: return "unsigned integer"
        case .negative: return "negative integer"
        case .byteString: return "byte string"
        case .textString: return "text string"
        case .array: return "array"
        case .map: return "map"
        case .tagged(let tag, _): return "tagged(\(tag))"
        case .bool: return "bool"
        case .null: return "null"
        case .double: return "float64"
        }
    }

    /// Converts a signed 64-bit integer to RFC 8949 Major Type 0 or 1.
    public static func int64(_ value: Int64) -> CBORValue {
        if value >= 0 {
            return .unsigned(UInt64(value))
        }
        // RFC 8949 §3.1: Major Type 1 encodes `-1 - n`, so `n = -1 - value`.
        // Compute via unsigned arithmetic to avoid Int64.min negation overflow.
        let magnitude = UInt64(bitPattern: -(value &+ 1))
        return .negative(magnitude)
    }

    /// Extracts an `Int64` from Major Type 0 or 1, checking signed 64-bit bounds.
    public func asInt64() throws -> Int64 {
        switch self {
        case .unsigned(let u):
            guard u <= UInt64(Int64.max) else { throw CBORError.integerOverflow }
            return Int64(u)
        case .negative(let n):
            // `-1 - n >= Int64.min` holds iff `n <= Int64.max`.
            guard n <= UInt64(Int64.max) else { throw CBORError.integerOverflow }
            return -1 - Int64(n)
        default:
            throw CBORError.typeMismatch(expected: "integer", actual: typeDescription)
        }
    }

    /// Extracts a `UInt64` from Major Type 0.
    public func asUInt64() throws -> UInt64 {
        switch self {
        case .unsigned(let u):
            return u
        default:
            throw CBORError.typeMismatch(expected: "unsigned integer", actual: typeDescription)
        }
    }
}

// MARK: - Low-Level RFC 8949 Wire Encoder & Decoder

/// Low-level deterministic RFC 8949 §3 / §4.2.1 binary encoder and decoder for ``CBORValue``.
public enum CBORWire {
    /// Safety limit preventing stack exhaustion on malicious deeply nested CBOR inputs.
    public static let maxNestingDepth = 64

    /// Most data items in one message. An item of one byte takes up about 50 bytes in memory. The largest
    /// real messages, directory listings, have some ten thousand.
    public static let maxItemCount = 250_000

    /// Encodes a ``CBORValue`` into deterministic RFC 8949 §4.2.1 binary wire bytes.
    public static func encode(_ value: CBORValue) -> Data {
        var out = Data()
        encode(value, into: &out)
        return out
    }

    /// Appends a single ``CBORValue`` into `out` using shortest-length argument encoding (RFC 8949 §4.2.1).
    public static func encode(_ value: CBORValue, into out: inout Data) {
        switch value {
        case .unsigned(let u):
            // Major Type 0 (bits 7..5 = 0b000)
            appendHead(majorType: 0, argument: u, into: &out)

        case .negative(let n):
            // Major Type 1 (bits 7..5 = 0b001), represents `-1 - n`
            appendHead(majorType: 1, argument: n, into: &out)

        case .byteString(let data):
            // Major Type 2 (bits 7..5 = 0b010) + definite byte count + raw bytes
            appendHead(majorType: 2, argument: UInt64(data.count), into: &out)
            out.append(data)

        case .textString(let str):
            // Major Type 3 (bits 7..5 = 0b011) + definite UTF-8 byte count + UTF-8 bytes
            let utf8 = Data(str.utf8)
            appendHead(majorType: 3, argument: UInt64(utf8.count), into: &out)
            out.append(utf8)

        case .array(let items):
            // Major Type 4 (bits 7..5 = 0b100) + definite item count
            appendHead(majorType: 4, argument: UInt64(items.count), into: &out)
            for item in items {
                encode(item, into: &out)
            }

        case .map(let pairs):
            // Major Type 5 (bits 7..5 = 0b101) + definite pair count.
            // RFC 8949 §4.2.1 deterministic encoding sorts keys bytewise lexicographically
            // by their encoded CBOR representation.
            let encodedPairs: [(Data, CBORValue)] = pairs.map { (encode($0.0), $0.1) }
                .sorted { lhs, rhs in lhs.0.lexicographicallyPrecedes(rhs.0) }
            appendHead(majorType: 5, argument: UInt64(encodedPairs.count), into: &out)
            for (encodedKey, val) in encodedPairs {
                out.append(encodedKey)
                encode(val, into: &out)
            }

        case .tagged(let tag, let box):
            // Major Type 6 (bits 7..5 = 0b110) + tag number + nested item
            appendHead(majorType: 6, argument: tag, into: &out)
            encode(box.value, into: &out)

        case .bool(let b):
            // Major Type 7: false = 0xF4 (simple 20), true = 0xF5 (simple 21) (RFC 8949 §3.3)
            out.append(b ? 0xF5 : 0xF4)

        case .null:
            // Major Type 7: null = 0xF6 (simple 22) (RFC 8949 §3.3)
            out.append(0xF6)

        case .double(let d):
            // Major Type 7, additional info 27 = 0xFB + big-endian IEEE 754 binary64 (RFC 8949 §3.3)
            out.append(0xFB)
            var bits = d.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
    }

    /// Encodes the RFC 8949 §3 initial byte and shortest big-endian argument bytes.
    private static func appendHead(majorType: UInt8, argument: UInt64, into out: inout Data) {
        let prefix = majorType << 5
        if argument <= 23 {
            // Direct 5-bit argument inside the initial byte (RFC 8949 §3)
            out.append(prefix | UInt8(argument))
        } else if argument <= UInt64(UInt8.max) {
            // Additional info 24: 1-byte unsigned argument follows
            out.append(prefix | 24)
            out.append(UInt8(argument))
        } else if argument <= UInt64(UInt16.max) {
            // Additional info 25: 2-byte big-endian unsigned argument follows
            out.append(prefix | 25)
            out.append(UInt8((argument >> 8) & 0xFF))
            out.append(UInt8(argument & 0xFF))
        } else if argument <= UInt64(UInt32.max) {
            // Additional info 26: 4-byte big-endian unsigned argument follows
            out.append(prefix | 26)
            out.append(UInt8((argument >> 24) & 0xFF))
            out.append(UInt8((argument >> 16) & 0xFF))
            out.append(UInt8((argument >> 8) & 0xFF))
            out.append(UInt8(argument & 0xFF))
        } else {
            // Additional info 27: 8-byte big-endian unsigned argument follows
            out.append(prefix | 27)
            var be = argument.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
    }

    /// Decodes a single top-level RFC 8949 CBOR data item, rejecting trailing garbage bytes.
    public static func decode(_ data: Data) throws -> CBORValue {
        let bytes = Array(data)
        var offset = 0
        var itemsLeft = maxItemCount
        let item = try decodeItem(bytes: bytes, offset: &offset, itemsLeft: &itemsLeft, depth: 0)
        if offset != bytes.count {
            throw CBORError.trailingBytes(bytes.count - offset)
        }
        return item
    }

    private static func decodeItem(
        bytes: [UInt8], offset: inout Int, itemsLeft: inout Int, depth: Int
    ) throws -> CBORValue {
        guard itemsLeft > 0 else { throw CBORError.tooManyItems }
        itemsLeft -= 1
        guard depth <= maxNestingDepth else {
            throw CBORError.nestingDepthExceeded
        }
        guard offset < bytes.count else {
            throw CBORError.unexpectedEndOfInput
        }
        let initial = bytes[offset]
        offset += 1

        // RFC 8949 §3: high 3 bits = major type (0..7), low 5 bits = additional info (0..31).
        let majorType = initial >> 5
        let additionalInfo = initial & 0x1F

        // Major Type 7 carries booleans, null, undefined, and IEEE 754 floats (RFC 8949 §3.3).
        if majorType == 7 {
            switch additionalInfo {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22, 23: return .null // null (22) or undefined (23)
            case 25:
                // IEEE 754 binary16 half-precision float (RFC 8949 §3.3, Appendix D)
                let bits = try readUInt16(bytes: bytes, offset: &offset)
                return .double(decodeHalfFloat(bits))
            case 26:
                // IEEE 754 binary32 single-precision float
                let bits = try readUInt32(bytes: bytes, offset: &offset)
                return .double(Double(Float(bitPattern: bits)))
            case 27:
                // IEEE 754 binary64 double-precision float
                let bits = try readUInt64(bytes: bytes, offset: &offset)
                return .double(Double(bitPattern: bits))
            case 31:
                throw CBORError.indefiniteLengthNotSupported
            default:
                throw CBORError.invalidAdditionalInfo(additionalInfo)
            }
        }

        let argument = try readArgument(additionalInfo: additionalInfo, bytes: bytes, offset: &offset)

        switch majorType {
        case 0:
            return .unsigned(argument)
        case 1:
            return .negative(argument)
        case 2:
            guard argument <= UInt64(bytes.count - offset) else {
                throw CBORError.unexpectedEndOfInput
            }
            let count = Int(argument)
            let slice = Data(bytes[offset..<(offset + count)])
            offset += count
            return .byteString(slice)
        case 3:
            guard argument <= UInt64(bytes.count - offset) else {
                throw CBORError.unexpectedEndOfInput
            }
            let count = Int(argument)
            let slice = Data(bytes[offset..<(offset + count)])
            offset += count
            guard let str = String(data: slice, encoding: .utf8) else {
                throw CBORError.invalidUTF8String
            }
            return .textString(str)
        case 4:
            guard argument <= UInt64(bytes.count - offset) else {
                throw CBORError.unexpectedEndOfInput
            }
            let count = Int(argument)
            var items: [CBORValue] = []
            items.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                items.append(try decodeItem(bytes: bytes, offset: &offset, itemsLeft: &itemsLeft, depth: depth + 1))
            }
            return .array(items)
        case 5:
            guard argument <= UInt64(bytes.count - offset) else {
                throw CBORError.unexpectedEndOfInput
            }
            let count = Int(argument)
            var pairs: [(CBORValue, CBORValue)] = []
            pairs.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                let k = try decodeItem(bytes: bytes, offset: &offset, itemsLeft: &itemsLeft, depth: depth + 1)
                let v = try decodeItem(bytes: bytes, offset: &offset, itemsLeft: &itemsLeft, depth: depth + 1)
                pairs.append((k, v))
            }
            return .map(pairs)
        case 6:
            let inner = try decodeItem(bytes: bytes, offset: &offset, itemsLeft: &itemsLeft, depth: depth + 1)
            return .tagged(argument, CBORValue.Box(inner))
        default:
            throw CBORError.invalidAdditionalInfo(additionalInfo)
        }
    }

    private static func readArgument(additionalInfo: UInt8, bytes: [UInt8], offset: inout Int) throws -> UInt64 {
        switch additionalInfo {
        case 0...23:
            return UInt64(additionalInfo)
        case 24:
            guard offset < bytes.count else { throw CBORError.unexpectedEndOfInput }
            let v = bytes[offset]
            offset += 1
            return UInt64(v)
        case 25:
            return UInt64(try readUInt16(bytes: bytes, offset: &offset))
        case 26:
            return UInt64(try readUInt32(bytes: bytes, offset: &offset))
        case 27:
            return try readUInt64(bytes: bytes, offset: &offset)
        case 31:
            throw CBORError.indefiniteLengthNotSupported
        default:
            throw CBORError.invalidAdditionalInfo(additionalInfo)
        }
    }

    private static func readUInt16(bytes: [UInt8], offset: inout Int) throws -> UInt16 {
        guard offset + 2 <= bytes.count else { throw CBORError.unexpectedEndOfInput }
        let v = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        offset += 2
        return v
    }

    private static func readUInt32(bytes: [UInt8], offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw CBORError.unexpectedEndOfInput }
        let b0: UInt32 = UInt32(bytes[offset]) << 24
        let b1: UInt32 = UInt32(bytes[offset + 1]) << 16
        let b2: UInt32 = UInt32(bytes[offset + 2]) << 8
        let b3: UInt32 = UInt32(bytes[offset + 3])
        let v: UInt32 = b0 | b1 | b2 | b3
        offset += 4
        return v
    }

    private static func readUInt64(bytes: [UInt8], offset: inout Int) throws -> UInt64 {
        guard offset + 8 <= bytes.count else { throw CBORError.unexpectedEndOfInput }
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(bytes[offset + i])
        }
        offset += 8
        return v
    }

    /// Decodes an IEEE 754 binary16 half-precision float per RFC 8949 Appendix D.
    private static func decodeHalfFloat(_ half: UInt16) -> Double {
        let sign: FloatingPointSign = (half & 0x8000) != 0 ? .minus : .plus
        let exp = Int((half >> 10) & 0x1F)
        let mant = Int(half & 0x03FF)
        if exp == 0 {
            return Double(sign: sign, exponent: -24, significand: Double(mant))
        } else if exp == 31 {
            return mant == 0 ? Double(sign: sign, exponent: 0, significand: .infinity) : Double.nan
        } else {
            return Double(sign: sign, exponent: exp - 25, significand: Double(mant + 1024))
        }
    }
}

// MARK: - Codable Encoder (RFC 8949)

/// `Codable` encoder producing deterministic RFC 8949 CBOR wire payloads.
///
/// Encodes `Foundation.Data` natively as RFC 8949 Major Type 2 byte strings
/// (zero base64 overhead), `Date` as epoch seconds (Major Type 7 float64),
/// and `DaemonValue` preserving raw `.bytes` slices.
public struct CBORCodableEncoder: Sendable {
    public init() {}

    /// Encodes any `Encodable` Swift value into deterministic RFC 8949 CBOR bytes.
    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let cborValue = try encodeToCBORValue(value)
        return CBORWire.encode(cborValue)
    }

    /// Encodes any `Encodable` value into an intermediate ``CBORValue`` tree.
    public func encodeToCBORValue<T: Encodable>(_ value: T) throws -> CBORValue {
        let impl = _CBOREncoder(codingPath: [])
        return try impl.box(value)
    }
}

/// Turns an `Encodable` value into a ``CBORValue``.
private final class _CBOREncoder: Encoder {
    var codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]
    var storage: Storage = .empty

    /// What the value has written so far.
    enum Storage {
        case empty
        case single(CBORValue)
        case array([CBORValue])
        case map([(String, CBORValue)])
    }

    init(codingPath: [any CodingKey]) {
        self.codingPath = codingPath
    }

    func finalize() -> CBORValue {
        switch storage {
        case .empty:
            return .null
        case .single(let v):
            return v
        case .array(let items):
            return .array(items)
        case .map(let pairs):
            return .map(pairs.map { (.textString($0.0), $0.1) })
        }
    }

    func box<T: Encodable>(_ value: T) throws -> CBORValue {
        // Native fast-paths before falling through to Swift Codable containers:
        // - `Data` -> RFC 8949 Major Type 2 byte string (no base64, no [UInt8] array)
        // - `Date` -> RFC 8949 Tag 1 (epoch-based date/time) float64 seconds
        // - `URL` / `UUID` -> UTF-8 text string
        // - `DaemonValue` -> preserves `.bytes` as Major Type 2 natively
        if let data = value as? Data {
            return .byteString(data)
        }
        if let date = value as? Date {
            return .tagged(1, CBORValue.Box(.double(date.timeIntervalSince1970)))
        }
        if let url = value as? URL {
            return .textString(url.absoluteString)
        }
        if let uuid = value as? UUID {
            return .textString(uuid.uuidString)
        }
        if let dv = value as? DaemonValue {
            return boxDaemonValue(dv)
        }
        let nested = _CBOREncoder(codingPath: codingPath)
        try value.encode(to: nested)
        return nested.finalize()
    }

    private func boxDaemonValue(_ dv: DaemonValue) -> CBORValue {
        switch dv {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int64(Int64(i))
        case .double(let d): return .double(d)
        case .string(let s): return .textString(s)
        case .bytes(let data): return .byteString(data)
        case .array(let arr): return .array(arr.map(boxDaemonValue))
        case .object(let dict): return .map(dict.map { (.textString($0.key), boxDaemonValue($0.value)) })
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        if case .empty = storage { storage = .map([]) }
        return KeyedEncodingContainer(_CBORKeyedEncodingContainer<Key>(encoder: self))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        if case .empty = storage { storage = .array([]) }
        return _CBORUnkeyedEncodingContainer(encoder: self)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        _CBORSingleValueEncodingContainer(encoder: self)
    }
}

/// Writes the map of the encoder's own value.
private struct _CBORKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: _CBOREncoder
    var codingPath: [any CodingKey] { encoder.codingPath }

    private func set(_ value: CBORValue, forKey key: Key) {
        if case .map(var pairs) = encoder.storage {
            if let idx = pairs.firstIndex(where: { $0.0 == key.stringValue }) {
                pairs[idx].1 = value
            } else {
                pairs.append((key.stringValue, value))
            }
            encoder.storage = .map(pairs)
        } else {
            encoder.storage = .map([(key.stringValue, value)])
        }
    }

    mutating func encodeNil(forKey key: Key) throws { set(.null, forKey: key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { set(.bool(value), forKey: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { set(.textString(value), forKey: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { set(.double(value), forKey: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { set(.double(Double(value)), forKey: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { set(.int64(value), forKey: key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { set(.unsigned(value), forKey: key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        encoder.codingPath.append(key)
        defer { encoder.codingPath.removeLast() }
        set(try encoder.box(value), forKey: key)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        let nested = _CBOREncoder(codingPath: codingPath + [key])
        nested.storage = .map([])
        // Reference-backed deferred flush via wrapper
        let proxy = _CBORNestedKeyedEncodingContainer<NestedKey>(parent: encoder, parentKey: key.stringValue, codingPath: codingPath + [key])
        return KeyedEncodingContainer(proxy)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        _CBORNestedUnkeyedEncodingContainer(parent: encoder, parentKey: key.stringValue, codingPath: codingPath + [key])
    }

    mutating func superEncoder() -> any Encoder { encoder }
    mutating func superEncoder(forKey key: Key) -> any Encoder { encoder }
}

/// Writes a map inside another value.
private final class _CBORNestedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let parent: _CBOREncoder
    let parentKey: String
    var codingPath: [any CodingKey]
    private var pairs: [(String, CBORValue)] = []

    init(parent: _CBOREncoder, parentKey: String, codingPath: [any CodingKey]) {
        self.parent = parent
        self.parentKey = parentKey
        self.codingPath = codingPath
        flush()
    }

    private func flush() {
        let value = CBORValue.map(pairs.map { (.textString($0.0), $0.1) })
        if case .map(var outer) = parent.storage {
            if let idx = outer.firstIndex(where: { $0.0 == parentKey }) {
                outer[idx].1 = value
            } else {
                outer.append((parentKey, value))
            }
            parent.storage = .map(outer)
        } else {
            parent.storage = .map([(parentKey, value)])
        }
    }

    private func set(_ value: CBORValue, forKey key: Key) {
        if let idx = pairs.firstIndex(where: { $0.0 == key.stringValue }) {
            pairs[idx].1 = value
        } else {
            pairs.append((key.stringValue, value))
        }
        flush()
    }

    func encodeNil(forKey key: Key) throws { set(.null, forKey: key) }
    func encode(_ value: Bool, forKey key: Key) throws { set(.bool(value), forKey: key) }
    func encode(_ value: String, forKey key: Key) throws { set(.textString(value), forKey: key) }
    func encode(_ value: Double, forKey key: Key) throws { set(.double(value), forKey: key) }
    func encode(_ value: Float, forKey key: Key) throws { set(.double(Double(value)), forKey: key) }
    func encode(_ value: Int, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    func encode(_ value: Int8, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    func encode(_ value: Int16, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    func encode(_ value: Int32, forKey key: Key) throws { set(.int64(Int64(value)), forKey: key) }
    func encode(_ value: Int64, forKey key: Key) throws { set(.int64(value), forKey: key) }
    func encode(_ value: UInt, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    func encode(_ value: UInt8, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    func encode(_ value: UInt16, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    func encode(_ value: UInt32, forKey key: Key) throws { set(.unsigned(UInt64(value)), forKey: key) }
    func encode(_ value: UInt64, forKey key: Key) throws { set(.unsigned(value), forKey: key) }
    func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        let sub = _CBOREncoder(codingPath: codingPath + [key])
        set(try sub.box(value), forKey: key)
    }
    func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        let sub = _CBOREncoder(codingPath: codingPath + [key])
        return sub.container(keyedBy: keyType)
    }
    func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        _CBOREncoder(codingPath: codingPath + [key]).unkeyedContainer()
    }
    func superEncoder() -> any Encoder { parent }
    func superEncoder(forKey key: Key) -> any Encoder { parent }
}

/// Writes an array inside another value.
private final class _CBORNestedUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let parent: _CBOREncoder
    let parentKey: String
    var codingPath: [any CodingKey]
    private var items: [CBORValue] = []
    var count: Int { items.count }

    init(parent: _CBOREncoder, parentKey: String, codingPath: [any CodingKey]) {
        self.parent = parent
        self.parentKey = parentKey
        self.codingPath = codingPath
        flush()
    }

    private func flush() {
        let value = CBORValue.array(items)
        if case .map(var outer) = parent.storage {
            if let idx = outer.firstIndex(where: { $0.0 == parentKey }) {
                outer[idx].1 = value
            } else {
                outer.append((parentKey, value))
            }
            parent.storage = .map(outer)
        } else {
            parent.storage = .map([(parentKey, value)])
        }
    }

    private func append(_ v: CBORValue) { items.append(v); flush() }
    func encodeNil() throws { append(.null) }
    func encode(_ value: Bool) throws { append(.bool(value)) }
    func encode(_ value: String) throws { append(.textString(value)) }
    func encode(_ value: Double) throws { append(.double(value)) }
    func encode(_ value: Float) throws { append(.double(Double(value))) }
    func encode(_ value: Int) throws { append(.int64(Int64(value))) }
    func encode(_ value: Int8) throws { append(.int64(Int64(value))) }
    func encode(_ value: Int16) throws { append(.int64(Int64(value))) }
    func encode(_ value: Int32) throws { append(.int64(Int64(value))) }
    func encode(_ value: Int64) throws { append(.int64(value)) }
    func encode(_ value: UInt) throws { append(.unsigned(UInt64(value))) }
    func encode(_ value: UInt8) throws { append(.unsigned(UInt64(value))) }
    func encode(_ value: UInt16) throws { append(.unsigned(UInt64(value))) }
    func encode(_ value: UInt32) throws { append(.unsigned(UInt64(value))) }
    func encode(_ value: UInt64) throws { append(.unsigned(value)) }
    func encode<T: Encodable>(_ value: T) throws {
        let sub = _CBOREncoder(codingPath: codingPath)
        append(try sub.box(value))
    }
    func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        _CBOREncoder(codingPath: codingPath).container(keyedBy: keyType)
    }
    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        _CBOREncoder(codingPath: codingPath).unkeyedContainer()
    }
    func superEncoder() -> any Encoder { parent }
}

/// Writes the array of the encoder's own value.
private struct _CBORUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let encoder: _CBOREncoder
    var codingPath: [any CodingKey] { encoder.codingPath }
    var count: Int {
        if case .array(let arr) = encoder.storage { return arr.count }
        return 0
    }

    private func append(_ value: CBORValue) {
        if case .array(var arr) = encoder.storage {
            arr.append(value)
            encoder.storage = .array(arr)
        } else {
            encoder.storage = .array([value])
        }
    }

    mutating func encodeNil() throws { append(.null) }
    mutating func encode(_ value: Bool) throws { append(.bool(value)) }
    mutating func encode(_ value: String) throws { append(.textString(value)) }
    mutating func encode(_ value: Double) throws { append(.double(value)) }
    mutating func encode(_ value: Float) throws { append(.double(Double(value))) }
    mutating func encode(_ value: Int) throws { append(.int64(Int64(value))) }
    mutating func encode(_ value: Int8) throws { append(.int64(Int64(value))) }
    mutating func encode(_ value: Int16) throws { append(.int64(Int64(value))) }
    mutating func encode(_ value: Int32) throws { append(.int64(Int64(value))) }
    mutating func encode(_ value: Int64) throws { append(.int64(value)) }
    mutating func encode(_ value: UInt) throws { append(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { append(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { append(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { append(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { append(.unsigned(value)) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        append(try encoder.box(value))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let sub = _CBOREncoder(codingPath: codingPath)
        return sub.container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        _CBOREncoder(codingPath: codingPath).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder { encoder }
}

/// Writes a value that is neither a map nor an array.
private struct _CBORSingleValueEncodingContainer: SingleValueEncodingContainer {
    let encoder: _CBOREncoder
    var codingPath: [any CodingKey] { encoder.codingPath }

    mutating func encodeNil() throws { encoder.storage = .single(.null) }
    mutating func encode(_ value: Bool) throws { encoder.storage = .single(.bool(value)) }
    mutating func encode(_ value: String) throws { encoder.storage = .single(.textString(value)) }
    mutating func encode(_ value: Double) throws { encoder.storage = .single(.double(value)) }
    mutating func encode(_ value: Float) throws { encoder.storage = .single(.double(Double(value))) }
    mutating func encode(_ value: Int) throws { encoder.storage = .single(.int64(Int64(value))) }
    mutating func encode(_ value: Int8) throws { encoder.storage = .single(.int64(Int64(value))) }
    mutating func encode(_ value: Int16) throws { encoder.storage = .single(.int64(Int64(value))) }
    mutating func encode(_ value: Int32) throws { encoder.storage = .single(.int64(Int64(value))) }
    mutating func encode(_ value: Int64) throws { encoder.storage = .single(.int64(value)) }
    mutating func encode(_ value: UInt) throws { encoder.storage = .single(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { encoder.storage = .single(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { encoder.storage = .single(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { encoder.storage = .single(.unsigned(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { encoder.storage = .single(.unsigned(value)) }
    mutating func encode<T: Encodable>(_ value: T) throws { encoder.storage = .single(try encoder.box(value)) }
}

// MARK: - Codable Decoder (RFC 8949)

/// `Codable` decoder for RFC 8949 CBOR wire payloads.
public struct CBORCodableDecoder: Sendable {
    public init() {}

    /// Decodes a `Decodable` Swift type from RFC 8949 CBOR wire bytes.
    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try CBORWire.decode(data)
        return try decode(type, from: value)
    }

    /// Decodes a `Decodable` Swift type from an already-parsed ``CBORValue``.
    public func decode<T: Decodable>(_ type: T.Type, from value: CBORValue) throws -> T {
        let decoder = _CBORDecoder(value: value, codingPath: [])
        return try decoder.unbox(value, as: type)
    }
}

/// Reads a `Decodable` value from a ``CBORValue``.
private struct _CBORDecoder: Decoder {
    let value: CBORValue
    var codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .map(let pairs) = value else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected CBOR map, found \(value.typeDescription).")
            )
        }
        var dict: [String: CBORValue] = [:]
        dict.reserveCapacity(pairs.count)
        for (k, v) in pairs {
            if case .textString(let s) = k {
                dict[s] = v
            }
        }
        return KeyedDecodingContainer(_CBORKeyedDecodingContainer<Key>(map: dict, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard case .array(let items) = value else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected CBOR array, found \(value.typeDescription).")
            )
        }
        return _CBORUnkeyedDecodingContainer(items: items, codingPath: codingPath)
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        _CBORSingleValueDecodingContainer(value: value, codingPath: codingPath)
    }

    func unbox<T: Decodable>(_ rawValue: CBORValue, as type: T.Type) throws -> T {
        if type == Data.self {
            switch rawValue {
            case .byteString(let data):
                return data as! T
            case .textString(let b64):
                if let decoded = Data(base64Encoded: b64) { return decoded as! T }
                throw CBORError.typeMismatch(expected: "byte string", actual: rawValue.typeDescription)
            default:
                throw CBORError.typeMismatch(expected: "byte string", actual: rawValue.typeDescription)
            }
        }
        if type == Date.self {
            switch rawValue {
            case .tagged(1, let box):
                return Date(timeIntervalSince1970: try unboxDouble(box.value)) as! T
            case .double(let ts):
                return Date(timeIntervalSince1970: ts) as! T
            case .unsigned(let ts):
                return Date(timeIntervalSince1970: Double(ts)) as! T
            case .negative(let n):
                // `n` may be any UInt64 (RFC 8949 §3.1), beyond what Int64 holds.
                return Date(timeIntervalSince1970: -1.0 - Double(n)) as! T
            case .textString(let iso):
                if let parsed = try? Date(iso, strategy: .iso8601) {
                    return parsed as! T
                }
                throw CBORError.typeMismatch(expected: "Date", actual: rawValue.typeDescription)
            default:
                throw CBORError.typeMismatch(expected: "Date", actual: rawValue.typeDescription)
            }
        }
        if type == URL.self {
            guard case .textString(let s) = rawValue, let url = URL(string: s) else {
                throw CBORError.typeMismatch(expected: "URL string", actual: rawValue.typeDescription)
            }
            return url as! T
        }
        if type == UUID.self {
            guard case .textString(let s) = rawValue, let uuid = UUID(uuidString: s) else {
                throw CBORError.typeMismatch(expected: "UUID string", actual: rawValue.typeDescription)
            }
            return uuid as! T
        }
        if type == DaemonValue.self {
            return try unboxDaemonValue(rawValue) as! T
        }
        let nested = _CBORDecoder(value: rawValue, codingPath: codingPath)
        return try T(from: nested)
    }

    func unboxDouble(_ raw: CBORValue) throws -> Double {
        switch raw {
        case .double(let d): return d
        case .unsigned(let u): return Double(u)
        case .negative(let n): return -1.0 - Double(n)
        default: throw CBORError.typeMismatch(expected: "number", actual: raw.typeDescription)
        }
    }

    private func unboxDaemonValue(_ raw: CBORValue) throws -> DaemonValue {
        switch raw {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .unsigned(let u):
            if u <= UInt64(Int.max) { return .int(Int(u)) }
            return .double(Double(u))
        case .negative(let n):
            if n <= UInt64(Int.max) { return .int(-1 - Int(n)) }
            return .double(-1.0 - Double(n))
        case .double(let d): return .double(d)
        case .textString(let s): return .string(s)
        case .byteString(let d): return .bytes(d)
        case .array(let items): return .array(try items.map(unboxDaemonValue))
        case .map(let pairs):
            var dict: [String: DaemonValue] = [:]
            dict.reserveCapacity(pairs.count)
            for (k, v) in pairs {
                if case .textString(let s) = k {
                    dict[s] = try unboxDaemonValue(v)
                }
            }
            return .object(dict)
        case .tagged(_, let box):
            return try unboxDaemonValue(box.value)
        }
    }
}

/// Reads the entries of a map.
private struct _CBORKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let map: [String: CBORValue]
    let codingPath: [any CodingKey]

    var allKeys: [Key] { map.keys.compactMap { Key(stringValue: $0) } }
    func contains(_ key: Key) -> Bool { map[key.stringValue] != nil }

    private func require(_ key: Key) throws -> CBORValue {
        guard let v = map[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Missing CBOR map key '\(key.stringValue)'.")
            )
        }
        return v
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let v = map[key.stringValue] else { return true }
        if case .null = v { return true }
        return false
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        let v = try require(key)
        guard case .bool(let b) = v else { throw CBORError.typeMismatch(expected: "bool", actual: v.typeDescription) }
        return b
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        let v = try require(key)
        guard case .textString(let s) = v else { throw CBORError.typeMismatch(expected: "string", actual: v.typeDescription) }
        return s
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try _CBORDecoder(value: try require(key), codingPath: codingPath + [key]).unboxDouble(try require(key))
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        Float(try decode(Double.self, forKey: key))
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        guard let i = Int(exactly: try require(key).asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        guard let i = Int8(exactly: try require(key).asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        guard let i = Int16(exactly: try require(key).asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        guard let i = Int32(exactly: try require(key).asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try require(key).asInt64()
    }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        guard let u = UInt(exactly: try require(key).asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        guard let u = UInt8(exactly: try require(key).asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        guard let u = UInt16(exactly: try require(key).asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        guard let u = UInt32(exactly: try require(key).asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try require(key).asUInt64()
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let v = try require(key)
        return try _CBORDecoder(value: v, codingPath: codingPath + [key]).unbox(v, as: type)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        let v = try require(key)
        return try _CBORDecoder(value: v, codingPath: codingPath + [key]).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let v = try require(key)
        return try _CBORDecoder(value: v, codingPath: codingPath + [key]).unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        _CBORDecoder(value: .map(map.map { (.textString($0.key), $0.value) }), codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        _CBORDecoder(value: try require(key), codingPath: codingPath + [key])
    }
}

/// Reads the items of an array in order.
private struct _CBORUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let items: [CBORValue]
    let codingPath: [any CodingKey]
    var currentIndex: Int = 0
    var count: Int? { items.count }
    var isAtEnd: Bool { currentIndex >= items.count }

    private mutating func next() throws -> CBORValue {
        guard !isAtEnd else { throw CBORError.unexpectedEndOfInput }
        let v = items[currentIndex]
        currentIndex += 1
        return v
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { return true }
        if case .null = items[currentIndex] {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let v = try next()
        guard case .bool(let b) = v else { throw CBORError.typeMismatch(expected: "bool", actual: v.typeDescription) }
        return b
    }
    mutating func decode(_ type: String.Type) throws -> String {
        let v = try next()
        guard case .textString(let s) = v else { throw CBORError.typeMismatch(expected: "string", actual: v.typeDescription) }
        return s
    }
    mutating func decode(_ type: Double.Type) throws -> Double {
        let v = try next()
        return try _CBORDecoder(value: v, codingPath: codingPath).unboxDouble(v)
    }
    mutating func decode(_ type: Float.Type) throws -> Float { Float(try decode(Double.self)) }
    mutating func decode(_ type: Int.Type) throws -> Int {
        guard let i = Int(exactly: try next().asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    mutating func decode(_ type: Int8.Type) throws -> Int8 {
        guard let i = Int8(exactly: try next().asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    mutating func decode(_ type: Int16.Type) throws -> Int16 {
        guard let i = Int16(exactly: try next().asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    mutating func decode(_ type: Int32.Type) throws -> Int32 {
        guard let i = Int32(exactly: try next().asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try next().asInt64() }
    mutating func decode(_ type: UInt.Type) throws -> UInt {
        guard let u = UInt(exactly: try next().asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
        guard let u = UInt8(exactly: try next().asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
        guard let u = UInt16(exactly: try next().asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
        guard let u = UInt32(exactly: try next().asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next().asUInt64() }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let v = try next()
        return try _CBORDecoder(value: v, codingPath: codingPath).unbox(v, as: type)
    }
    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        let v = try next()
        return try _CBORDecoder(value: v, codingPath: codingPath).container(keyedBy: type)
    }
    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let v = try next()
        return try _CBORDecoder(value: v, codingPath: codingPath).unkeyedContainer()
    }
    mutating func superDecoder() throws -> any Decoder {
        _CBORDecoder(value: try next(), codingPath: codingPath)
    }
}

/// Reads a value that is neither a map nor an array.
private struct _CBORSingleValueDecodingContainer: SingleValueDecodingContainer {
    let value: CBORValue
    let codingPath: [any CodingKey]

    func decodeNil() -> Bool {
        if case .null = value { return true }
        return false
    }
    func decode(_ type: Bool.Type) throws -> Bool {
        guard case .bool(let b) = value else { throw CBORError.typeMismatch(expected: "bool", actual: value.typeDescription) }
        return b
    }
    func decode(_ type: String.Type) throws -> String {
        guard case .textString(let s) = value else { throw CBORError.typeMismatch(expected: "string", actual: value.typeDescription) }
        return s
    }
    func decode(_ type: Double.Type) throws -> Double {
        try _CBORDecoder(value: value, codingPath: codingPath).unboxDouble(value)
    }
    func decode(_ type: Float.Type) throws -> Float { Float(try decode(Double.self)) }
    func decode(_ type: Int.Type) throws -> Int {
        guard let i = Int(exactly: try value.asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int8.Type) throws -> Int8 {
        guard let i = Int8(exactly: try value.asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int16.Type) throws -> Int16 {
        guard let i = Int16(exactly: try value.asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int32.Type) throws -> Int32 {
        guard let i = Int32(exactly: try value.asInt64()) else { throw CBORError.integerOverflow }
        return i
    }
    func decode(_ type: Int64.Type) throws -> Int64 { try value.asInt64() }
    func decode(_ type: UInt.Type) throws -> UInt {
        guard let u = UInt(exactly: try value.asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt8.Type) throws -> UInt8 {
        guard let u = UInt8(exactly: try value.asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt16.Type) throws -> UInt16 {
        guard let u = UInt16(exactly: try value.asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt32.Type) throws -> UInt32 {
        guard let u = UInt32(exactly: try value.asUInt64()) else { throw CBORError.integerOverflow }
        return u
    }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try value.asUInt64() }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try _CBORDecoder(value: value, codingPath: codingPath).unbox(value, as: type)
    }
}
