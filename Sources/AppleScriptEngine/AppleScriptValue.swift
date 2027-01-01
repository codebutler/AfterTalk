// AppleScriptValue.swift
// AppleScriptEngine
//
// Runtime value model for the pure-Swift AppleScript evaluator with lossless
// conversion to/from Classic Mac OS Apple Event descriptors (`AEDesc`), authentic
// AppleScript pretty-printing, coercions, and comparison/arithmetic semantics.
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 3 ("Values and Constants"), Ch. 4 ("Operators and Coercions").
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 3 (`AEDesc` types).

public import Foundation
public import PPCToolbox

/// Items of an AppleScript list, together with how deeply they nest.
///
/// Releasing, printing, comparing, or coercing a value recurses into it, so a script that runs
/// `set x to {x}` in a long loop could overflow the stack. Keeping the depth here lets
/// ``AppleScriptInterpreter`` check each new list or record from its direct items alone, without
/// walking the whole value again.
public struct AppleScriptList: RandomAccessCollection, ExpressibleByArrayLiteral, Sendable {
    /// The items in order.
    public private(set) var elements: [AppleScriptValue]
    /// Levels of lists and records, this one included: 1 for a list of plain values.
    public private(set) var nesting: Int

    public init(_ elements: [AppleScriptValue]) {
        self.elements = elements
        nesting = Self.nesting(of: elements)
    }

    public init(arrayLiteral elements: AppleScriptValue...) { self.init(elements) }

    public var startIndex: Int { 0 }
    public var endIndex: Int { elements.count }
    public subscript(index: Int) -> AppleScriptValue { elements[index] }

    private static func nesting(of elements: [AppleScriptValue]) -> Int {
        1 + elements.reduce(0) { Swift.max($0, $1.nesting) }
    }

    /// Adds the items of `other` at the end.
    mutating func append(contentsOf other: AppleScriptList) {
        elements += other.elements
        nesting = Swift.max(nesting, other.nesting)
    }

    /// Adds `value` before the first item or after the last one.
    mutating func insert(_ value: AppleScriptValue, atEnd: Bool) {
        elements.insert(value, at: atEnd ? elements.endIndex : 0)
        nesting = Swift.max(nesting, value.nesting + 1)
    }

    /// Replaces the item at `index`. Looks at the other items only if the deepest one may be gone.
    mutating func replace(at index: Int, with value: AppleScriptValue) {
        let oldNesting = elements[index].nesting
        elements[index] = value
        if value.nesting + 1 >= nesting {
            nesting = value.nesting + 1
        } else if oldNesting + 1 == nesting {
            nesting = Self.nesting(of: elements)
        }
    }
}

/// Fields of an AppleScript record, together with how deeply they nest. See ``AppleScriptList``.
public struct AppleScriptRecord: RandomAccessCollection, ExpressibleByArrayLiteral, Sendable {
    /// The key as it is compared: names without regard to case, and codes by their four bytes, so `«class abcd»` is
    /// the same as `«property abcd»` but not as `«class ABCD»`.
    static func normalizedKey(_ key: String) -> String {
        switch AppleScriptTermResolver.rawCode(key) {
        case .type(let code): "«class \(code.rawValue)»"
        case nil: key.lowercased()
        default: key
        }
    }

    static func isSameKey(_ lhs: String, _ rhs: String) -> Bool {
        normalizedKey(lhs) == normalizedKey(rhs)
    }

    public typealias Element = (key: String, value: AppleScriptValue)

    /// The fields in order.
    public let fields: [Element]
    /// Levels of lists and records, this one included.
    public let nesting: Int

    public init(_ fields: [Element]) {
        self.fields = fields
        nesting = 1 + fields.reduce(0) { Swift.max($0, $1.value.nesting) }
    }

    public init(arrayLiteral elements: Element...) { self.init(elements) }

    public var startIndex: Int { 0 }
    public var endIndex: Int { fields.count }
    public subscript(index: Int) -> Element { fields[index] }
}

/// A runtime AppleScript value, bridging local interpreter data structures and
/// Classic Mac OS Apple Event Manager descriptors (`AEDesc`).
public indirect enum AppleScriptValue: Equatable, Sendable {
    /// Empty/void value (`null`).
    case null
    /// Explicit AppleScript `missing value` (`typeType` `'msng'`).
    case missingValue
    /// Boolean value (`true` / `false`).
    case boolean(Bool)
    /// Signed 64-bit integer value (`'long'` / `'shor'` / `'comp'`).
    case integer(Int64)
    /// 64-bit IEEE floating-point real (`'doub'` / `'sing'`).
    case real(Double)
    /// Text string (`'TEXT'` / `'utxt'` / `'utf8'`).
    case string(String)
    /// Ordered AppleScript list (`{a, b, c}`, `'list'`).
    case list(AppleScriptList)
    /// Named-field AppleScript record (`{name:"Finder", version:"9.2.2"}`, `'reco'`).
    case record(AppleScriptRecord)
    /// Unresolved or returned Apple Event Object Specifier (`'obj '`).
    case objectSpecifier(AEObjectSpecifier)
    /// Apple Event type code (`'type'`).
    case typeCode(AEFourCC)
    /// Apple Event enumeration constant (`'enum'`).
    case enumerated(AEFourCC)
    /// Classic Mac OS Alias Manager record (`'alis'`).
    case alias(Data)
    /// Uninterpreted descriptor of arbitrary 4CC type.
    case raw(type: AEFourCC, data: Data)

    /// Levels of lists and records in this value: 0 for a plain value, 1 for a flat list.
    public var nesting: Int {
        switch self {
        case .list(let items): return items.nesting
        case .record(let fields): return fields.nesting
        default: return 0
        }
    }

    public static func == (lhs: AppleScriptValue, rhs: AppleScriptValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null), (.missingValue, .missingValue):
            return true
        case (.boolean(let a), .boolean(let b)):
            return a == b
        case (.integer(let a), .integer(let b)):
            return a == b
        case (.real(let a), .real(let b)):
            return a == b
        case (.integer(let a), .real(let b)):
            return Double(a) == b
        case (.real(let a), .integer(let b)):
            return a == Double(b)
        case (.string(let a), .string(let b)):
            return a == b
        case (.list(let a), .list(let b)):
            return a.elements == b.elements
        case (.record(let a), .record(let b)):
            return recordsEqual(a, b, by: ==)
        case (.objectSpecifier(let a), .objectSpecifier(let b)):
            return a == b
        case (.typeCode(let a), .typeCode(let b)):
            return a == b
        case (.enumerated(let a), .enumerated(let b)):
            return a == b
        case (.alias(let a), .alias(let b)):
            return a == b
        case (.raw(let ta, let da), .raw(let tb, let db)):
            return ta == tb && da == db
        default:
            return false
        }
    }

    // MARK: - Authentic AppleScript Formatting

    /// Format this value in Classic Mac OS Script Editor result notation
    /// (e.g. `"Mac OS 9.2.2"`, `{"Macintosh HD", "Data"}`, `{name:"Finder", count:3}`).
    public var appleScriptDescription: String {
        switch self {
        case .null:
            return ""
        case .missingValue:
            return "missing value"
        case .boolean(let b):
            return b ? "true" : "false"
        case .integer(let i):
            return "\(i)"
        case .real(let d):
            if d.isFinite && d.rounded() == d && abs(d) < 1e15 {
                return "\(Int64(d)).0"
            }
            return "\(d)"
        case .string(let s):
            let escaped = s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        case .list(let items):
            return "{\(items.map(\.appleScriptDescription).joined(separator: ", "))}"
        case .record(let fields):
            let inner = fields.map { "\($0.key):\($0.value.appleScriptDescription)" }.joined(separator: ", ")
            return "{\(inner)}"
        case .objectSpecifier(let spec):
            return spec.appleScriptDescription
        case .typeCode(let code):
            return "«class \(code.description)»"
        case .enumerated(let code):
            return "«constant \(code.description)»"
        case .alias(let data):
            return "alias (\(data.count) bytes)"
        case .raw(let type, let data):
            if let date = dateText { return "date \"\(date)\"" }
            return "«data \(type.description) (\(data.count) bytes)»"
        }
    }

    // MARK: - Pretty-Printed AppleScript Formatting

    /// Format this value as human-readable, indented AppleScript notation suitable for
    /// the Script Editor Result & Event Log panes and pretty CLI output.
    ///
    /// Formatting rules (*AppleScript Language Guide*, Ch. 3; *Inside Macintosh: IAC*, Ch. 6 & 8):
    /// - Simple lists and records containing only primitive values are kept compact on a single line
    ///   when they fit within `maxInlineWidth` (e.g. `{"a", "b"}`, `{x: 1, y: 2}`).
    /// - Nested lists/records or lists/records exceeding `maxInlineWidth` expand cleanly onto multiple
    ///   lines indented by `indentStep` spaces per nesting level, with closing `}` aligned to the parent.
    /// - When `'aete'` `dictionaries` (plus built-in Standard/Core/Finder vocabulary) are supplied,
    ///   4CC class codes, property codes, enumeration constants, and nested ``AEObjectSpecifier``
    ///   chains resolve to English terms (e.g. `folder "Control Panels" of folder "System Folder" of startup disk`).
    /// - Raw descriptors and aliases render compact hex previews when small (`<= 16` bytes) or
    ///   readable byte-count summaries with a hex prefix when larger.
    public func prettyAppleScriptDescription(
        dictionaries: [AETEDictionary] = [],
        indentStep: Int = 2,
        maxInlineWidth: Int = 64
    ) -> String {
        let resolver = AppleScriptTermResolver(dictionaries: dictionaries)
        return prettyAppleScriptDescription(
            resolver: resolver,
            indentStep: indentStep,
            maxInlineWidth: maxInlineWidth
        )
    }

    /// Convenience overload accepting a single optional `'aete'` ``AETEDictionary``.
    public func prettyAppleScriptDescription(
        dictionary: AETEDictionary?,
        indentStep: Int = 2,
        maxInlineWidth: Int = 64
    ) -> String {
        prettyAppleScriptDescription(
            dictionaries: dictionary.map { [$0] } ?? [],
            indentStep: indentStep,
            maxInlineWidth: maxInlineWidth
        )
    }

    /// Format this value using a pre-built ``AppleScriptTermResolver`` (avoids rebuilding
    /// lookup tables across repeated calls in loops or event log formatting).
    public func prettyAppleScriptDescription(
        resolver: AppleScriptTermResolver,
        indentStep: Int = 2,
        maxInlineWidth: Int = 64
    ) -> String {
        formatPretty(
            resolver: resolver,
            depth: 0,
            indentStep: max(1, indentStep),
            maxInlineWidth: max(16, maxInlineWidth),
            nesting: 0
        )
    }

    /// Deepest nesting that is written out. A reply may hold undecoded data inside undecoded data
    /// (`whose` tests, ranges), to which the decoder's own limit does not apply, and formatting
    /// must not use up the stack.
    fileprivate static let maxFormattedNesting = 100

    /// Stands for whatever is nested more deeply than that.
    fileprivate static let tooDeeplyNested = "…"

    /// Formats a descriptor that is part of an object specifier, `nesting` levels down.
    fileprivate static func pretty(_ desc: PPCToolbox.AEDesc, resolver: AppleScriptTermResolver, nesting: Int) -> String {
        guard nesting < maxFormattedNesting else { return tooDeeplyNested }
        return fromAEDesc(desc, termResolver: resolver)
            .formatPretty(resolver: resolver, depth: 0, indentStep: 2, maxInlineWidth: 64, nesting: nesting)
    }

    /// Whether this value is a non-empty structured container (`.list` or `.record`) that
    /// should force enclosing collections onto multiple indented lines for readability.
    private var isNonEmptyContainer: Bool {
        switch self {
        case .list(let items): return !items.isEmpty
        case .record(let fields): return !fields.isEmpty
        default: return false
        }
    }

    /// Recursive indented pretty-printer for ``AppleScriptValue``.
    private func formatPretty(
        resolver: AppleScriptTermResolver,
        depth: Int,
        indentStep: Int,
        maxInlineWidth: Int,
        nesting: Int
    ) -> String {
        guard nesting < Self.maxFormattedNesting else { return Self.tooDeeplyNested }
        switch self {
        case .null:
            return ""
        case .missingValue:
            return "missing value"
        case .boolean(let b):
            return b ? "true" : "false"
        case .integer(let i):
            return "\(i)"
        case .real(let d):
            if d.isFinite && d.rounded() == d && abs(d) < 1e15 {
                return "\(Int64(d)).0"
            }
            return "\(d)"
        case .string(let s):
            return Self.escapedAppleScriptString(s)
        case .typeCode(let code):
            if let cls = resolver.className(for: code) {
                return cls
            }
            if let prop = resolver.propertyName(for: code) {
                return prop
            }
            return "«class \(code.description)»"
        case .enumerated(let code):
            if let name = resolver.enumeratorName(for: code) {
                return name
            }
            return "«constant \(code.description)»"
        case .objectSpecifier(let spec):
            return spec.prettyDescription(resolver: resolver, nesting: nesting + 1)
        case .alias(let data):
            if data.isEmpty {
                return "alias (0 bytes)"
            }
            if data.count <= 16 {
                return "alias «data alis\(Self.uppercaseHex(data))»"
            }
            return "alias (\(data.count) bytes)"
        case .raw(let type, let data):
            if let date = dateText { return "date \"\(date)\"" }
            if data.isEmpty {
                return "«data \(type.description) (0 bytes)»"
            }
            if data.count <= 16 {
                return "«data \(type.description)\(Self.uppercaseHex(data))»"
            }
            return "«data \(type.description) (\(data.count) bytes: \(Self.uppercaseHex(data.prefix(8)))…)»"
        case .list(let items):
            return Self.layOut(
                items.map {
                    $0.formatPretty(resolver: resolver, depth: depth + 1, indentStep: indentStep, maxInlineWidth: maxInlineWidth, nesting: nesting + 1)
                },
                forcesLines: items.contains(where: \.isNonEmptyContainer),
                depth: depth, indentStep: indentStep, maxInlineWidth: maxInlineWidth
            )
        case .record(let fields):
            return Self.layOut(
                fields.map { field in
                    let value = field.value.formatPretty(resolver: resolver, depth: depth + 1, indentStep: indentStep, maxInlineWidth: maxInlineWidth, nesting: nesting + 1)
                    return "\(Self.resolvedRecordKey(field.key, resolver: resolver)): \(value)"
                },
                forcesLines: fields.contains(where: { $0.value.isNonEmptyContainer }),
                depth: depth, indentStep: indentStep, maxInlineWidth: maxInlineWidth
            )
        }
    }

    /// Puts formatted elements between braces, on one line if they fit there and on a line each
    /// otherwise. Taking them as text means that each is formatted once: formatting them again for
    /// the second layout would double the work at every level.
    private static func layOut(
        _ elements: [String],
        forcesLines: Bool,
        depth: Int,
        indentStep: Int,
        maxInlineWidth: Int
    ) -> String {
        guard !elements.isEmpty else { return "{}" }
        if !forcesLines {
            let inline = "{\(elements.joined(separator: ", "))}"
            if !inline.contains("\n") && inline.count <= maxInlineWidth {
                return inline
            }
        }
        let childIndent = String(repeating: " ", count: (depth + 1) * indentStep)
        let lines = elements.map { childIndent + $0 }.joined(separator: ",\n")
        return "{\n\(lines)\n\(String(repeating: " ", count: depth * indentStep))}"
    }

    /// Resolve a raw 4CC record key (e.g. `"pnam"` -> `"name"`) when it is not already an
    /// English property identifier in the active terminology resolver.
    private static func resolvedRecordKey(_ key: String, resolver: AppleScriptTermResolver) -> String {
        recordKeyword(key).flatMap(resolver.propertyName(for:)) ?? key
    }

    /// The Apple event keyword in a record key that is written as a raw code, such as `«class pnam»`. Any other key
    /// is a name, also if it has four letters, such as `city`.
    private static func recordKeyword(_ key: String) -> AEFourCC? {
        guard case .type(let keyword)? = AppleScriptTermResolver.rawCode(key) else { return nil }
        return keyword
    }

    /// Escape backslashes, double quotes, and control whitespace (`\n`, `\r`, `\t`) into a
    /// valid single-line AppleScript string literal (*AppleScript Language Guide*, Ch. 2).
    private static func escapedAppleScriptString(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.count + 2)
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out.append("\"")
        return out
    }

    /// Pure-Swift, WASI-safe uppercase hexadecimal encoder (no C `snprintf` / unsafe pointers).
    private static func uppercaseHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits: [UInt8] = [
            0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
            0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46,
        ]
        var utf8: [UInt8] = []
        for byte in bytes {
            utf8.append(digits[Int(byte >> 4)])
            utf8.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Plain string representation (unquoted for strings, matching AppleScript `as text` coercion).
    public var stringValue: String {
        switch self {
        case .null: return ""
        case .missingValue: return "missing value"
        case .boolean(let b): return b ? "true" : "false"
        case .integer(let i): return "\(i)"
        case .real(let d):
            // A real keeps its decimal part as text: `(6 / 2) as string` is "3.0".
            if d.isFinite && d.rounded() == d && abs(d) < 1e15 {
                return "\(Int64(d)).0"
            }
            return "\(d)"
        case .string(let s): return s
        case .list(let items): return items.map(\.stringValue).joined()
        case .record: return appleScriptDescription
        case .objectSpecifier: return appleScriptDescription
        case .typeCode(let c), .enumerated(let c): return c.description
        case .alias, .raw: return dateText ?? appleScriptDescription
        }
    }

    /// The seconds since 1904-01-01 if this is a date (`'ldt '`). The data is kept as it came, to send it back.
    private var dateSeconds: Int64? {
        guard case .raw(type: AEConstants.typeLongDateTime, let data) = self, data.count == 8 else { return nil }
        return Int64(bitPattern: data.reduce(0) { $0 << 8 | UInt64($1) })
    }

    /// A date in the long form of the U.S. system software: `Friday, January 1, 1904 12:00:00 AM` (*AppleScript
    /// Language Guide*, Ch. 3, "Date").
    private var dateText: String? {
        // The largest date of the classic Mac OS is in the year 29940.
        guard let seconds = dateSeconds, (-900_000_000_000...900_000_000_000).contains(seconds),
              let utc = TimeZone(secondsFromGMT: 0) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        // 2,082,844,800 seconds lie between 1904 and 1970.
        let date = Date(timeIntervalSince1970: Double(seconds - 2_082_844_800))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day, let weekday = parts.weekday,
              let hour = parts.hour, let minute = parts.minute, let second = parts.second else { return nil }
        let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let months = [
            "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
            "December",
        ]
        func twoDigits(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        let time = "\(hour % 12 == 0 ? 12 : hour % 12):\(twoDigits(minute)):\(twoDigits(second)) \(hour < 12 ? "AM" : "PM")"
        return "\(days[weekday - 1]), \(months[month - 1]) \(day), \(year) \(time)"
    }

    /// Convert to numeric `Double` when numeric (or numeric string), otherwise `nil`.
    public var asDouble: Double? {
        switch self {
        case .integer(let i): return Double(i)
        case .real(let d): return d
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    /// Convert to `Int64` when integer or integral real/string, otherwise `nil`.
    public var asInteger: Int64? {
        switch self {
        case .integer(let i): return i
        case .real(let d):
            // `Double(Int64.max)` rounds up to 2^63, which Int64 cannot hold, so a range check against
            // it is not enough. The exact initializer also rejects infinities and NaN.
            return Int64(exactly: d.rounded())
        case .boolean(let b): return b ? 1 : 0
        case .string(let s): return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    /// Boolean evaluation (`true`/`false`), throwing a runtime error for non-boolean values
    /// per *AppleScript Language Guide* Ch. 7 ("Boolean Expressions").
    public func requireBoolean(at location: AppleScriptSourceLocation? = nil) throws -> Bool {
        if case .boolean(let b) = self { return b }
        throw AppleScriptError.runtimeError(
            message: "Can't make \(appleScriptDescription) into type boolean.",
            number: -1700,
            location: location
        )
    }

    // MARK: - Coercions (`as string`, `as integer`, `as real`, `as boolean`, `as list`)

    /// Coerce this value to the requested AppleScript type name (*AppleScript Language Guide*, Ch. 4).
    public func coerced(to typeName: String, at location: AppleScriptSourceLocation? = nil) throws -> AppleScriptValue {
        switch typeName.lowercased() {
        case "string", "text", "unicode text":
            return .string(stringValue)
        case "integer":
            if let i = asInteger { return .integer(i) }
            // Text such as "3.0", which is how a real turns into text.
            if let d = asDouble, let i = AppleScriptValue.real(d).asInteger { return .integer(i) }
            throw AppleScriptError.runtimeError(
                message: "Can't make \(appleScriptDescription) into type \(typeName).",
                number: -1700,
                location: location
            )
        case "number":
            // A real is a number already, so it keeps its value.
            if case .real = self { return self }
            if let i = asInteger { return .integer(i) }
            if let d = asDouble { return .real(d) }
            throw AppleScriptError.runtimeError(
                message: "Can't make \(appleScriptDescription) into type \(typeName).",
                number: -1700,
                location: location
            )
        case "real":
            guard let d = asDouble else {
                throw AppleScriptError.runtimeError(
                    message: "Can't make \(appleScriptDescription) into type real.",
                    number: -1700,
                    location: location
                )
            }
            return .real(d)
        case "boolean":
            switch self {
            case .boolean: return self
            case .integer(let i): return .boolean(i != 0)
            case .string(let s):
                switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true": return .boolean(true)
                case "false": return .boolean(false)
                default: break
                }
            default: break
            }
            throw AppleScriptError.runtimeError(
                message: "Can't make \(appleScriptDescription) into type boolean.",
                number: -1700,
                location: location
            )
        case "list":
            if case .list = self { return self }
            return .list([self])
        default:
            throw AppleScriptError.runtimeError(
                message: "Unsupported coercion target type '\(typeName)'.",
                number: -1700,
                location: location
            )
        }
    }

    // MARK: - AEDesc Wire Conversion

    /// Convert this AppleScript value into a Classic Mac OS ``AEDesc`` for transmission
    /// inside an ``AppleEvent`` (*Inside Macintosh: IAC*, Ch. 3).
    public func toAEDesc(termResolver: AppleScriptTermResolver? = nil) -> PPCToolbox.AEDesc {
        switch self {
        case .null:
            return .null
        case .missingValue:
            return .type("msng")
        case .boolean(let b):
            return .boolean(b)
        case .integer(let i):
            if i >= Int64(Int32.min) && i <= Int64(Int32.max) {
                return .int32(Int32(i))
            }
            return .int64(i)
        case .real(let d):
            return .float64(d)
        case .string(let s):
            return .text(s)
        case .list(let items):
            return .list(items.map { $0.toAEDesc(termResolver: termResolver) })
        case .record(let fields):
            var aeFields: [AERecordField] = []
            var userFields: [PPCToolbox.AEDesc] = []
            for (key, val) in fields {
                if let code = Self.recordKeyword(key) ?? termResolver?.resolvePropertyCode(named: key) {
                    aeFields.append(AERecordField(keyword: code, value: val.toAEDesc(termResolver: termResolver)))
                } else {
                    // AppleScript user-defined record keys live in `keyASUserRecordFields = 'usrf'`
                    // as alternating `[name, value, ...]` pairs (`ASRegistry.h`).
                    userFields.append(.text(key))
                    userFields.append(val.toAEDesc(termResolver: termResolver))
                }
            }
            if !userFields.isEmpty {
                aeFields.append(AERecordField(keyword: "usrf", value: .list(userFields)))
            }
            return .record(aeFields)
        case .objectSpecifier(let spec):
            return .objectSpecifier(spec)
        case .typeCode(let code):
            return .type(code)
        case .enumerated(let code):
            return .enumerated(code)
        case .alias(let data):
            return .alias(data)
        case .raw(let type, let data):
            return .raw(type: type, data: data)
        }
    }

    /// Decode a Classic Mac OS ``AEDesc`` reply payload back into an ``AppleScriptValue``,
    /// optionally using a live ``AppleScriptTermResolver`` to map 4CC record keywords and
    /// enumerator codes back to human-readable English names.
    public static func fromAEDesc(_ desc: PPCToolbox.AEDesc, termResolver: AppleScriptTermResolver? = nil) -> AppleScriptValue {
        switch desc {
        case .null:
            return .null
        case .boolean(let b):
            return .boolean(b)
        case .int16(let v):
            return .integer(Int64(v))
        case .uint16(let v):
            return .integer(Int64(v))
        case .int32(let v):
            return .integer(Int64(v))
        case .uint32(let v):
            return .integer(Int64(v))
        case .int64(let v):
            return .integer(v)
        case .uint64(let v):
            return .integer(Int64(clamping: v))
        case .float32(let v):
            return .real(Double(v))
        case .float64(let v):
            return .real(v)
        case .text(let s), .unicodeText(let s), .utf8Text(let s):
            return .string(s)
        case .type(let code):
            if code == "msng" { return .missingValue }
            return .typeCode(code)
        case .enumerated(let code):
            return .enumerated(code)
        case .keyword(let code), .signature(let code):
            return .typeCode(code)
        case .psn(let high, let low):
            return .record([("high", .integer(Int64(high))), ("low", .integer(Int64(low)))])
        case .alias(let data):
            return .alias(data)
        case .aete(let data):
            return .raw(type: AEConstants.typeAETE, data: data)
        case .list(let items):
            return .list(AppleScriptList(items.map { fromAEDesc($0, termResolver: termResolver) }))
        case .record(let fields):
            var result: [(key: String, value: AppleScriptValue)] = []
            for field in fields {
                if field.keyword == "usrf", case .list(let pairs) = field.value {
                    var idx = 0
                    while idx + 1 < pairs.count {
                        let k = fromAEDesc(pairs[idx], termResolver: termResolver).stringValue
                        let v = fromAEDesc(pairs[idx + 1], termResolver: termResolver)
                        result.append((key: k, value: v))
                        idx += 2
                    }
                } else {
                    let name = termResolver?.propertyName(for: field.keyword) ?? "«class \(field.keyword.description)»"
                    result.append((key: name, value: fromAEDesc(field.value, termResolver: termResolver)))
                }
            }
            return .record(AppleScriptRecord(result))
        case .objectSpecifier(let spec):
            return .objectSpecifier(spec)
        case .appleEvent(let ev):
            if let direct = ev.directObject {
                return fromAEDesc(direct, termResolver: termResolver)
            }
            return .null
        case .raw(let type, let data):
            if type == AEConstants.typeTrue { return .boolean(true) }
            if type == AEConstants.typeFalse { return .boolean(false) }
            if let text = desc.textValue { return .string(text) }
            return .raw(type: type, data: data)
        }
    }

    // MARK: - Case-Insensitive AppleScript Comparison Semantics

    /// Compare two AppleScript values for equality (`=` / `is`), using case-insensitive
    /// string comparison by default per *AppleScript Language Guide* Ch. 4.
    public static func appleScriptEquals(_ lhs: AppleScriptValue, _ rhs: AppleScriptValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)):
            return a.lowercased() == b.lowercased()
        case (.integer(let a), .real(let b)):
            return Double(a) == b
        case (.real(let a), .integer(let b)):
            return a == Double(b)
        case (.list(let a), .list(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { appleScriptEquals($0, $1) }
        case (.record(let a), .record(let b)):
            return recordsEqual(a, b, by: appleScriptEquals)
        default:
            return lhs == rhs
        }
    }

    /// Whether two records have the same fields. Their order does not matter (*AppleScript Language Guide*,
    /// Ch. 6, "Equal, Is Not Equal To").
    private static func recordsEqual(
        _ lhs: AppleScriptRecord, _ rhs: AppleScriptRecord, by equal: (AppleScriptValue, AppleScriptValue) -> Bool
    ) -> Bool {
        lhs.count == rhs.count && recordContains(lhs, rhs, by: equal)
    }

    /// Whether `record` has every field of `fields` with an equal value.
    static func recordContains(
        _ record: AppleScriptRecord,
        _ fields: AppleScriptRecord,
        by equal: (AppleScriptValue, AppleScriptValue) -> Bool = appleScriptEquals
    ) -> Bool {
        let values = Dictionary(record.map { (AppleScriptRecord.normalizedKey($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        return fields.allSatisfy { field in
            values[AppleScriptRecord.normalizedKey(field.key)].map { equal($0, field.value) } ?? false
        }
    }

    /// Ordered comparison (`<`, `<=`, `>`, `>=`) for numbers and strings.
    public static func compareOrdered(
        _ lhs: AppleScriptValue,
        _ rhs: AppleScriptValue,
        at location: AppleScriptSourceLocation? = nil
    ) throws -> Int {
        switch (lhs, rhs) {
        case (.integer(let a), .integer(let b)):
            return a < b ? -1 : (a > b ? 1 : 0)
        case (.real(let a), .real(let b)):
            return a < b ? -1 : (a > b ? 1 : 0)
        case (.integer(let a), .real(let b)):
            let da = Double(a)
            return da < b ? -1 : (da > b ? 1 : 0)
        case (.real(let a), .integer(let b)):
            let db = Double(b)
            return a < db ? -1 : (a > db ? 1 : 0)
        case (.string(let a), .string(let b)):
            let la = a.lowercased()
            let lb = b.lowercased()
            return la < lb ? -1 : (la > lb ? 1 : 0)
        default:
            if let a = lhs.dateSeconds, let b = rhs.dateSeconds { return a < b ? -1 : (a > b ? 1 : 0) }
            throw AppleScriptError.runtimeError(
                message: "Can't compare \(lhs.appleScriptDescription) and \(rhs.appleScriptDescription).",
                number: -1700,
                location: location
            )
        }
    }

    /// Pure-Swift, WASI-safe floating-point exponentiation (avoids C `pow()` for strict WASI portability).
    public static func power(_ base: Double, _ exponent: Double) -> Double {
        if exponent == 0 { return 1.0 }
        if base == 0 { return exponent > 0 ? 0.0 : .infinity }
        // Exact binary exponentiation for integer exponents
        let roundedExp = exponent.rounded()
        if exponent == roundedExp && abs(roundedExp) <= 1024 {
            var n = Int(abs(roundedExp))
            var acc = 1.0
            var factor = base
            while n > 0 {
                if (n & 1) != 0 { acc *= factor }
                factor *= factor
                n >>= 1
            }
            return roundedExp < 0 ? (1.0 / acc) : acc
        }
        // Fallback exp(y * ln(x)) via Newton-Raphson ln + Taylor exp for fractional exponents
        guard base > 0, !exponent.isNaN else { return .nan }
        // Handle infinities here: argument reduction in `swiftLn` never ends for an infinite input.
        if base == 1 { return 1 }
        if base.isInfinite || exponent.isInfinite {
            return (base > 1) == (exponent > 0) ? .infinity : 0
        }
        return swiftExp(exponent * swiftLn(base))
    }

    private static func swiftLn(_ x: Double) -> Double {
        // Argument reduction: x = m * 2^k with m in [0.5, 1.5]
        var m = x
        var k = 0
        while m > 1.5 { m *= 0.5; k += 1 }
        while m < 0.5 { m *= 2.0; k -= 1 }
        // Series: ln(m) = 2 * sum_{n=0} (t^(2n+1) / (2n+1)), t = (m - 1) / (m + 1)
        let t = (m - 1.0) / (m + 1.0)
        let t2 = t * t
        var term = t
        var sum = 0.0
        for n in 0..<25 {
            sum += term / Double(2 * n + 1)
            term *= t2
        }
        return 2.0 * sum + Double(k) * 0.6931471805599453
    }

    private static func swiftExp(_ x: Double) -> Double {
        // Range reduction: e^x = 2^k * e^r with |r| <= ln(2)/2
        let ln2 = 0.6931471805599453
        // Outside this range the result is not representable as a Double (ln of the largest finite
        // value is about 709.78 and of the smallest about -745.13), and `k` below could exceed Int.
        if x > 709.79 { return .infinity }
        if x < -745.14 { return 0 }
        let k = Int((x / ln2).rounded())
        let r = x - Double(k) * ln2
        var term = 1.0
        var sum = 1.0
        for n in 1..<25 {
            term *= r / Double(n)
            sum += term
        }
        if k >= 0 {
            var p = 1.0
            for _ in 0..<min(k, 1023) { p *= 2.0 }
            // 2^1024 is not a Double, but `sum` can be below 1, so multiply by the last factor of 2 separately.
            return k > 1023 ? sum * p * 2.0 : sum * p
        } else {
            var p = 1.0
            for _ in 0..<min(-k, 1022) { p *= 0.5 }
            return sum * p
        }
    }
}

extension AEObjectSpecifier {
    /// Human-readable Classic AppleScript description of an `'obj '` specifier.
    public var appleScriptDescription: String {
        let head: String
        switch keyForm {
        case AEConstants.formPropertyID:
            if case .type(let p) = keyData {
                head = "property «\(p.description)»"
            } else {
                head = "property \(keyData.displayString)"
            }
        case AEConstants.formName:
            head = "«class \(desiredClass.description)» \(keyData.displayString)"
        case AEConstants.formAbsolutePosition:
            if case .raw(let t, let d) = keyData, t == AEConstants.typeAbsoluteOrdinal, let ord = AEFourCC(data: d) {
                let ordName: String = switch ord {
                case AEConstants.ordinalFirst: "first"
                case AEConstants.ordinalLast: "last"
                case AEConstants.ordinalMiddle: "middle"
                case AEConstants.ordinalAny: "some"
                case AEConstants.ordinalAll: "every"
                default: ord.description
                }
                head = "\(ordName) «class \(desiredClass.description)»"
            } else {
                head = "«class \(desiredClass.description)» \(keyData.displayString)"
            }
        case AEConstants.formTest:
            head = "every «class \(desiredClass.description)» whose (...)"
        case AEConstants.formRange:
            head = "«class \(desiredClass.description)» range"
        default:
            head = "«class \(desiredClass.description)» (\(keyForm.description): \(keyData.displayString))"
        }
        if case .objectSpecifier(let parent) = container {
            return "\(head) of \(parent.appleScriptDescription)"
        }
        return head
    }

    /// Format this `'obj '` specifier chain using human-readable English class and property names
    /// resolved from `dictionaries` overlaid onto built-in Classic Mac OS Standard/Core/Finder terms
    /// (e.g. `folder "Control Panels" of folder "System Folder" of startup disk`).
    ///
    /// Reference: *Inside Macintosh: Interapplication Communication* (1993), Ch. 6 & Ch. 8.
    public func prettyDescription(dictionaries: [AETEDictionary] = []) -> String {
        prettyDescription(resolver: AppleScriptTermResolver(dictionaries: dictionaries))
    }

    /// Convenience overload accepting a single optional `'aete'` ``AETEDictionary``.
    public func prettyDescription(dictionary: AETEDictionary?) -> String {
        prettyDescription(dictionaries: dictionary.map { [$0] } ?? [])
    }

    /// Format this `'obj '` specifier chain using a pre-built ``AppleScriptTermResolver``.
    public func prettyDescription(resolver: AppleScriptTermResolver) -> String {
        prettyDescription(resolver: resolver, nesting: 0)
    }

    fileprivate func prettyDescription(resolver: AppleScriptTermResolver, nesting: Int) -> String {
        guard nesting < AppleScriptValue.maxFormattedNesting else { return AppleScriptValue.tooDeeplyNested }
        let classLabel = resolver.className(for: desiredClass) ?? "«class \(desiredClass.description)»"
        let head: String
        switch keyForm {
        case AEConstants.formPropertyID:
            if case .type(let p) = keyData {
                head = resolver.propertyName(for: p) ?? "«property \(p.description)»"
            } else {
                head = "property \(keyData.displayString)"
            }
        case AEConstants.formName:
            let nameDesc = AppleScriptValue.pretty(keyData, resolver: resolver, nesting: nesting + 1)
            head = "\(classLabel) \(nameDesc)"
        case AEConstants.formAbsolutePosition:
            if case .raw(let t, let d) = keyData, t == AEConstants.typeAbsoluteOrdinal, let ord = AEFourCC(data: d) {
                let ordName: String = switch ord {
                case AEConstants.ordinalFirst: "first"
                case AEConstants.ordinalLast: "last"
                case AEConstants.ordinalMiddle: "middle"
                case AEConstants.ordinalAny: "some"
                case AEConstants.ordinalAll: "every"
                default: ord.description
                }
                head = "\(ordName) \(classLabel)"
            } else {
                head = "\(classLabel) \(keyData.displayString)"
            }
        case AEConstants.formUniqueID:
            let idDesc = AppleScriptValue.pretty(keyData, resolver: resolver, nesting: nesting + 1)
            head = "\(classLabel) id \(idDesc)"
        case AEConstants.formRelativePosition:
            if case .enumerated(let rel) = keyData {
                let relWord: String = switch rel {
                case "befo": "before"
                case "afte": "after"
                default: rel.description
                }
                head = "\(classLabel) \(relWord)"
            } else {
                head = "\(classLabel) (\(keyForm.description): \(keyData.displayString))"
            }
        case AEConstants.formTest:
            if let decodedTest = Self.prettyTestClause(keyData, resolver: resolver, nesting: nesting + 1) {
                head = "every \(classLabel) whose \(decodedTest)"
            } else {
                head = "every \(classLabel) whose (...)"
            }
        case AEConstants.formRange:
            if let decodedRange = Self.prettyRangeBounds(keyData, resolver: resolver, nesting: nesting + 1) {
                head = "\(classLabel) \(decodedRange.start) thru \(decodedRange.stop)"
            } else {
                head = "\(classLabel) range"
            }
        default:
            head = "\(classLabel) (\(keyForm.description): \(keyData.displayString))"
        }

        if case .objectSpecifier(let parent) = container {
            return "\(head) of \(parent.prettyDescription(resolver: resolver, nesting: nesting + 1))"
        }
        if container != .null {
            // Avoid printing `'exmn'` (object-being-examined inside a whose predicate) as a container
            if case .raw(let t, _) = container, t == AEConstants.typeObjectBeingExamined {
                return head
            }
            let parentStr = AppleScriptValue.pretty(container, resolver: resolver, nesting: nesting + 1)
            if !parentStr.isEmpty {
                return "\(head) of \(parentStr)"
            }
        }
        return head
    }

    /// Decode a `'cmpd'` or `'logi'` `whose` test descriptor into readable English
    /// (*Inside Macintosh: IAC*, Ch. 6 pp. 6-20–6-23).
    private static func prettyTestClause(_ desc: PPCToolbox.AEDesc, resolver: AppleScriptTermResolver, nesting: Int) -> String? {
        guard nesting < AppleScriptValue.maxFormattedNesting, case .raw(let type, let data) = desc,
              let fields = try? AEDescCodec.decodeCoercedRecordFields(data) else {
            return nil
        }
        if type == AEConstants.typeCompDescriptor {
            guard let obj1 = fields.first(where: { $0.keyword == AEConstants.keyAEObject1 })?.value,
                  let reloDesc = fields.first(where: { $0.keyword == AEConstants.keyAECompOperator })?.value,
                  let obj2 = fields.first(where: { $0.keyword == AEConstants.keyAEObject2 })?.value else {
                return nil
            }
            let opStr: String
            if case .enumerated(let op) = reloDesc {
                opStr = switch op {
                case AEConstants.compEquals: "="
                case AEConstants.compGreaterThan: ">"
                case AEConstants.compGreaterThanEquals: "≥"
                case AEConstants.compLessThan: "<"
                case AEConstants.compLessThanEquals: "≤"
                case AEConstants.compBeginsWith: "starts with"
                case AEConstants.compEndsWith: "ends with"
                case AEConstants.compContains: "contains"
                default: op.description
                }
            } else {
                opStr = reloDesc.displayString
            }
            let lhs = AppleScriptValue.pretty(obj1, resolver: resolver, nesting: nesting + 1)
            let rhs = AppleScriptValue.pretty(obj2, resolver: resolver, nesting: nesting + 1)
            return "\(lhs) \(opStr) \(rhs)"
        }
        if type == AEConstants.typeLogicalDescriptor {
            guard let opDesc = fields.first(where: { $0.keyword == AEConstants.keyAELogicalOperator })?.value,
                  case .list(let terms) = fields.first(where: { $0.keyword == AEConstants.keyAELogicalTerms })?.value else {
                return nil
            }
            let decodedTerms = terms.compactMap { prettyTestClause($0, resolver: resolver, nesting: nesting + 1) }
            guard decodedTerms.count == terms.count, !decodedTerms.isEmpty else { return nil }
            if case .enumerated(let logOp) = opDesc {
                switch logOp {
                case AEConstants.logicalAND:
                    return decodedTerms.map { "(\($0))" }.joined(separator: " and ")
                case AEConstants.logicalOR:
                    return decodedTerms.map { "(\($0))" }.joined(separator: " or ")
                case AEConstants.logicalNOT:
                    return "not (\(decodedTerms[0]))"
                default:
                    break
                }
            }
        }
        return nil
    }

    /// Decode a `'rang'` descriptor's `'star'` and `'stop'` boundary indices/names
    /// (*Inside Macintosh: IAC*, Ch. 6 p. 6-17).
    private static func prettyRangeBounds(_ desc: PPCToolbox.AEDesc, resolver: AppleScriptTermResolver, nesting: Int) -> (start: String, stop: String)? {
        guard nesting < AppleScriptValue.maxFormattedNesting, case .raw(let type, let data) = desc,
              type == AEConstants.typeRangeDescriptor,
              let fields = try? AEDescCodec.decodeCoercedRecordFields(data),
              let startDesc = fields.first(where: { $0.keyword == AEConstants.keyAERangeStart })?.value,
              let stopDesc = fields.first(where: { $0.keyword == AEConstants.keyAERangeStop })?.value else {
            return nil
        }
        func formatBound(_ d: PPCToolbox.AEDesc) -> String {
            if case .objectSpecifier(let spec) = d {
                if spec.keyForm == AEConstants.formAbsolutePosition || spec.keyForm == AEConstants.formName {
                    return AppleScriptValue.pretty(spec.keyData, resolver: resolver, nesting: nesting + 1)
                }
                return spec.prettyDescription(resolver: resolver, nesting: nesting + 1)
            }
            return AppleScriptValue.pretty(d, resolver: resolver, nesting: nesting + 1)
        }
        return (formatBound(startDesc), formatBound(stopDesc))
    }
}
