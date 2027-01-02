// AETEDecoder.swift
// PPCToolbox
//
// Pure-Swift, WASI-safe binary decoder and encoder for Classic Mac OS `'aete'` /
// `'aeut'` Apple Event Terminology Extension scripting dictionaries, returned by
// scriptable applications in response to `GetAETE` (`'ascr'` / `'gdte'`).
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapter 8
//   ("Apple Event Terminology Resources", pp. 8-1–8-45).
// - Apple macOS SDK Carbon Rez template `AE.framework/Headers/AEUserTermTypes.r`
//   (`type 'aeut'` and `type 'aete' as 'aeut'`), defining exact field order,
//   bit-flag assignments, and `align word;` 2-byte boundary padding rules.
// - Apple `OpenScripting.framework/Headers/ASRegistry.h` (`kASAppleScriptSuite = 'ascr'`,
//   `kGetAETE = 'gdte'`, `typeAETE = 'aete'`).

public import Foundation
import Utilities

// MARK: - AETE Data Model

/// A decoded Classic Mac OS `'aete'` (Apple Event Terminology Extension) scripting dictionary
/// (*Inside Macintosh: IAC*, Ch. 8; `AEUserTermTypes.r`).
public struct AETEDictionary: Equatable, Sendable {
    /// Major format version byte (typically `1` = `0x01`).
    public let majorVersion: UInt8
    /// Minor format version byte (typically `0` = `0x00`).
    public let minorVersion: UInt8
    /// Script Manager language code (`SInt16`, e.g. `0` = English, `11` = Japanese).
    public let languageCode: Int16
    /// Script Manager script code (`SInt16`, e.g. `0` = `smRoman`).
    public let scriptCode: Int16
    /// Scripting suites exposed by the application.
    public let suites: [AETESuite]

    /// Construct an `AETEDictionary` directly (also used by `AETEEncoder` and demo fixtures).
    public init(
        majorVersion: UInt8 = 1,
        minorVersion: UInt8 = 0,
        languageCode: Int16 = 0,
        scriptCode: Int16 = 0,
        suites: [AETESuite]
    ) {
        self.majorVersion = majorVersion
        self.minorVersion = minorVersion
        self.languageCode = languageCode
        self.scriptCode = scriptCode
        self.suites = suites
    }

    /// Total number of events across all suites.
    public var totalEventCount: Int {
        suites.reduce(0) { $0 + $1.events.count }
    }

    /// Total number of classes across all suites.
    public var totalClassCount: Int {
        suites.reduce(0) { $0 + $1.classes.count }
    }

    /// Format a readable plain-text summary of all suites, events, parameters, classes,
    /// properties, and enumerations for CLI output (`aft ppc dictionary`).
    public func formattedSummary() -> String {
        var lines: [String] = []
        lines.append("AETE v\(majorVersion).\(minorVersion) (language=\(languageCode), script=\(scriptCode), suites=\(suites.count))")
        for suite in suites {
            lines.append("")
            let descSuffix = suite.description.isEmpty ? "" : " — \(suite.description)"
            lines.append("Suite: \(suite.name) [\(suite.suiteID.quotedDescription) v\(suite.level).\(suite.version)]\(descSuffix)")
            if !suite.events.isEmpty {
                lines.append("  Events (\(suite.events.count)):")
                for ev in suite.events {
                    let evDesc = ev.description.isEmpty ? "" : " — \(ev.description)"
                    lines.append("    \(ev.name) (\(ev.eventClass.quotedDescription)/\(ev.eventID.quotedDescription))\(evDesc)")
                    if ev.directParameter.type != AEConstants.typeNull {
                        let opt = ev.directParameter.isOptional ? " [optional]" : ""
                        let list = ev.directParameter.isList ? " list" : ""
                        let dDesc = ev.directParameter.description.isEmpty ? "" : " — \(ev.directParameter.description)"
                        lines.append("      direct ('----'): \(ev.directParameter.type.quotedDescription)\(list)\(opt)\(dDesc)")
                    }
                    for p in ev.parameters {
                        let opt = p.isOptional ? " [optional]" : ""
                        let list = p.isList ? " list" : ""
                        let pDesc = p.description.isEmpty ? "" : " — \(p.description)"
                        lines.append("      \(p.name) (\(p.keyword.quotedDescription)): \(p.type.quotedDescription)\(list)\(opt)\(pDesc)")
                    }
                    if ev.reply.type != AEConstants.typeNull {
                        let opt = ev.reply.isOptional ? " [optional]" : ""
                        let list = ev.reply.isList ? " list" : ""
                        let rDesc = ev.reply.description.isEmpty ? "" : " — \(ev.reply.description)"
                        lines.append("      reply: \(ev.reply.type.quotedDescription)\(list)\(opt)\(rDesc)")
                    }
                }
            }
            if !suite.classes.isEmpty {
                lines.append("  Classes (\(suite.classes.count)):")
                for cls in suite.classes {
                    let clsDesc = cls.description.isEmpty ? "" : " — \(cls.description)"
                    lines.append("    \(cls.name) (\(cls.classID.quotedDescription))\(clsDesc)")
                    for prop in cls.properties {
                        let rw = prop.isReadWrite ? "rw" : "r/o"
                        let pDesc = prop.description.isEmpty ? "" : " — \(prop.description)"
                        lines.append("      .\(prop.name) (\(prop.propertyID.quotedDescription): \(prop.propertyClass.quotedDescription), \(rw))\(pDesc)")
                    }
                    for elem in cls.elements {
                        let forms = elem.keyForms.map(\.quotedDescription).joined(separator: ", ")
                        lines.append("      element \(elem.elementClass.quotedDescription) by [\(forms)]")
                    }
                }
            }
            if !suite.enumerations.isEmpty {
                lines.append("  Enumerations (\(suite.enumerations.count)):")
                for en in suite.enumerations {
                    let vals = en.enumerators.map { "\($0.name)=\($0.enumeratorID.quotedDescription)" }.joined(separator: ", ")
                    lines.append("    \(en.enumerationID.quotedDescription): \(vals)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// A single scripting suite inside an `'aete'` dictionary (`AEUserTermTypes.r`).
public struct AETESuite: Equatable, Sendable {
    public let name: String
    public let description: String
    public let suiteID: AEFourCC
    public let level: Int16
    public let version: Int16
    public let events: [AETEEvent]
    public let classes: [AETEClass]
    public let comparisonOps: [AETEComparisonOp]
    public let enumerations: [AETEEnumeration]

    public init(
        name: String,
        description: String = "",
        suiteID: AEFourCC,
        level: Int16 = 1,
        version: Int16 = 1,
        events: [AETEEvent] = [],
        classes: [AETEClass] = [],
        comparisonOps: [AETEComparisonOp] = [],
        enumerations: [AETEEnumeration] = []
    ) {
        self.name = name
        self.description = description
        self.suiteID = suiteID
        self.level = level
        self.version = version
        self.events = events
        self.classes = classes
        self.comparisonOps = comparisonOps
        self.enumerations = enumerations
    }
}

/// Reply or direct-parameter specification inside an ``AETEEvent`` (`AEUserTermTypes.r`).
public struct AETEEventSlot: Equatable, Sendable {
    public let type: AEFourCC
    public let description: String
    /// Raw 16-bit big-endian bit flags (`AEUserTermTypes.r`: bit 15 `optional`, bit 14 `listOfItems`,
    /// bit 13 `enumerated`, bit 12 `tightBinding`/`changesState`, bit 9 `isReference`).
    public let flags: UInt16

    public init(type: AEFourCC = AEConstants.typeNull, description: String = "", flags: UInt16 = 0) {
        self.type = type
        self.description = description
        self.flags = flags
    }

    /// Bit 15 (`0x8000`): true when the reply or direct parameter is optional.
    public var isOptional: Bool { (flags & 0x8000) != 0 }
    /// Bit 14 (`0x4000`): true when the value is a list of items.
    public var isList: Bool { (flags & 0x4000) != 0 }
    /// Bit 13 (`0x2000`): true when the type identifies an enumeration.
    public var isEnumerated: Bool { (flags & 0x2000) != 0 }
    /// Bit 12 (`0x1000`): `changesState` (for direct parameter) or `tightBindingFunction` (for reply).
    public var changesState: Bool { (flags & 0x1000) != 0 }
}

/// A named optional or required parameter of an ``AETEEvent`` (`AEUserTermTypes.r`).
public struct AETEParameter: Equatable, Sendable {
    public let name: String
    public let keyword: AEFourCC
    public let type: AEFourCC
    public let description: String
    /// Raw 16-bit parameter flags (bit 15 `optional`, bit 14 `listOfItems`, bit 13 `enumerated`,
    /// bit 9 `isReference`, bit 8 `isTarget`, bit 3 `labeledParam`).
    public let flags: UInt16

    public init(
        name: String,
        keyword: AEFourCC,
        type: AEFourCC,
        description: String = "",
        flags: UInt16 = 0
    ) {
        self.name = name
        self.keyword = keyword
        self.type = type
        self.description = description
        self.flags = flags
    }

    public var isOptional: Bool { (flags & 0x8000) != 0 }
    public var isList: Bool { (flags & 0x4000) != 0 }
    public var isEnumerated: Bool { (flags & 0x2000) != 0 }
}

/// An Apple Event command definition inside an ``AETESuite`` (`AEUserTermTypes.r`).
public struct AETEEvent: Equatable, Sendable {
    public let name: String
    public let description: String
    public let eventClass: AEFourCC
    public let eventID: AEFourCC
    public let reply: AETEEventSlot
    public let directParameter: AETEEventSlot
    public let parameters: [AETEParameter]

    public init(
        name: String,
        description: String = "",
        eventClass: AEFourCC,
        eventID: AEFourCC,
        reply: AETEEventSlot = AETEEventSlot(),
        directParameter: AETEEventSlot = AETEEventSlot(),
        parameters: [AETEParameter] = []
    ) {
        self.name = name
        self.description = description
        self.eventClass = eventClass
        self.eventID = eventID
        self.reply = reply
        self.directParameter = directParameter
        self.parameters = parameters
    }
}

/// A property of a scriptable ``AETEClass`` (`AEUserTermTypes.r`).
public struct AETEProperty: Equatable, Sendable {
    /// Special inheritance property ID (`kAESpecialHandler = 'c@#^'`) denoting a class's superclass.
    public static let inheritancePropertyID: AEFourCC = "c@#\u{5E}"

    public let name: String
    public let propertyID: AEFourCC
    public let propertyClass: AEFourCC
    public let description: String
    /// Raw 16-bit property flags (bit 14 `listOfItems`, bit 13 `enumerated`, bit 12 `readWrite`,
    /// bit 0 `plural`).
    public let flags: UInt16

    public init(
        name: String,
        propertyID: AEFourCC,
        propertyClass: AEFourCC,
        description: String = "",
        flags: UInt16 = 0
    ) {
        self.name = name
        self.propertyID = propertyID
        self.propertyClass = propertyClass
        self.description = description
        self.flags = flags
    }

    /// Bit 12 (`0x1000`): true when the property can be modified (`readWrite`), false for read-only.
    public var isReadWrite: Bool { (flags & 0x1000) != 0 }
    /// Bit 14 (`0x4000`): true when the property value is a list.
    public var isList: Bool { (flags & 0x4000) != 0 }
    /// Bit 0 (`0x0001`): true for plural class-name synonym entries.
    public var isPlural: Bool { (flags & 0x0001) != 0 }
}

/// An element containment declaration inside an ``AETEClass`` (`AEUserTermTypes.r`).
public struct AETEElement: Equatable, Sendable {
    public let elementClass: AEFourCC
    public let keyForms: [AEFourCC]

    public init(elementClass: AEFourCC, keyForms: [AEFourCC]) {
        self.elementClass = elementClass
        self.keyForms = keyForms
    }
}

/// A scriptable object class inside an ``AETESuite`` (`AEUserTermTypes.r`).
public struct AETEClass: Equatable, Sendable {
    public let name: String
    public let classID: AEFourCC
    public let description: String
    public let properties: [AETEProperty]
    public let elements: [AETEElement]

    public init(
        name: String,
        classID: AEFourCC,
        description: String = "",
        properties: [AETEProperty] = [],
        elements: [AETEElement] = []
    ) {
        self.name = name
        self.classID = classID
        self.description = description
        self.properties = properties
        self.elements = elements
    }

    /// Whether this is the plural of another class with the same code, such as `disks`. Its first property marks it:
    /// `kAESpecialClassProperties = 'c@#!'` without a name and with the plural flag (`AEUserTermTypes.r`).
    public var isPlural: Bool {
        properties.contains { $0.isPlural && $0.name.allSatisfy(\.isWhitespace) }
    }
}

/// A custom comparison operator defined in an ``AETESuite`` (`AEUserTermTypes.r`).
public struct AETEComparisonOp: Equatable, Sendable {
    public let name: String
    public let operatorID: AEFourCC
    public let comment: String

    public init(name: String, operatorID: AEFourCC, comment: String = "") {
        self.name = name
        self.operatorID = operatorID
        self.comment = comment
    }
}

/// A single constant inside an ``AETEEnumeration`` (`AEUserTermTypes.r`).
public struct AETEEnumerator: Equatable, Sendable {
    public let name: String
    public let enumeratorID: AEFourCC
    public let comment: String

    public init(name: String, enumeratorID: AEFourCC, comment: String = "") {
        self.name = name
        self.enumeratorID = enumeratorID
        self.comment = comment
    }
}

/// A named enumeration of 4-byte constants inside an ``AETESuite`` (`AEUserTermTypes.r`).
public struct AETEEnumeration: Equatable, Sendable {
    public let enumerationID: AEFourCC
    public let enumerators: [AETEEnumerator]

    public init(enumerationID: AEFourCC, enumerators: [AETEEnumerator]) {
        self.enumerationID = enumerationID
        self.enumerators = enumerators
    }
}

// MARK: - Binary Decoder & Encoder

/// Pure-Swift binary parser and serializer for Classic Mac OS `'aete'` / `'aeut'` resources
/// (*Inside Macintosh: IAC*, Ch. 8; Apple `AEUserTermTypes.r`).
///
/// Follows the exact 2-byte word alignment rule (`align word;`) from `AEUserTermTypes.r`:
/// notably, consecutive Pascal strings (`suiteName` + `suiteDescription`, `eventName` +
/// `eventDescription`) are packed back-to-back with **one** `align word;` after the second
/// string, NOT between them.
public enum AETEDecoder {
    /// Decode a binary `'aete'` resource payload into an ``AETEDictionary``.
    public static func decode(_ data: Data) throws -> AETEDictionary {
        var cursor = BinaryCursor(data: data)

        // Header (8 bytes, AEUserTermTypes.r):
        //   0x00: majorVersion (UInt8)
        //   0x01: minorVersion (UInt8)
        //   0x02: languageCode (SInt16 BE)
        //   0x04: scriptCode (SInt16 BE)
        //   0x06: suiteCount (UInt16 BE)
        let majorVersion = try cursor.readUInt8(context: "aete majorVersion")
        let minorVersion = try cursor.readUInt8(context: "aete minorVersion")
        let languageCode = Int16(bitPattern: try cursor.readBE16(context: "aete languageCode"))
        let scriptCode = Int16(bitPattern: try cursor.readBE16(context: "aete scriptCode"))
        let suiteCount = Int(try cursor.readBE16(context: "aete suiteCount"))

        var suites: [AETESuite] = []
        suites.reserveCapacity(suiteCount)

        for suiteIdx in 0..<suiteCount {
            // Suite header: pstring name + pstring description + align word
            let suiteName = try cursor.readPascalString(context: "suite[\(suiteIdx)].name")
            let suiteDesc = try cursor.readPascalString(context: "suite[\(suiteIdx)].description")
            cursor.alignWord()

            let suiteID = try cursor.readFourCC(context: "suite[\(suiteIdx)].id")
            let suiteLevel = Int16(bitPattern: try cursor.readBE16(context: "suite[\(suiteIdx)].level"))
            let suiteVersion = Int16(bitPattern: try cursor.readBE16(context: "suite[\(suiteIdx)].version"))

            // 1. Events array
            let eventCount = Int(try cursor.readBE16(context: "suite[\(suiteIdx)].eventCount"))
            var events: [AETEEvent] = []
            events.reserveCapacity(eventCount)
            for evIdx in 0..<eventCount {
                let evName = try cursor.readPascalString(context: "event[\(evIdx)].name")
                let evDesc = try cursor.readPascalString(context: "event[\(evIdx)].description")
                cursor.alignWord()

                let evClass = try cursor.readFourCC(context: "event[\(evIdx)].class")
                let evID = try cursor.readFourCC(context: "event[\(evIdx)].id")

                let replyType = try cursor.readFourCC(context: "event[\(evIdx)].replyType")
                let replyDesc = try cursor.readPascalString(context: "event[\(evIdx)].replyDesc")
                cursor.alignWord()
                let replyFlags = try cursor.readBE16(context: "event[\(evIdx)].replyFlags")

                let dpType = try cursor.readFourCC(context: "event[\(evIdx)].dpType")
                let dpDesc = try cursor.readPascalString(context: "event[\(evIdx)].dpDesc")
                cursor.alignWord()
                let dpFlags = try cursor.readBE16(context: "event[\(evIdx)].dpFlags")

                let paramCount = Int(try cursor.readBE16(context: "event[\(evIdx)].paramCount"))
                var params: [AETEParameter] = []
                params.reserveCapacity(paramCount)
                for pIdx in 0..<paramCount {
                    let pName = try cursor.readPascalString(context: "param[\(pIdx)].name")
                    cursor.alignWord()
                    let pKeyword = try cursor.readFourCC(context: "param[\(pIdx)].keyword")
                    let pType = try cursor.readFourCC(context: "param[\(pIdx)].type")
                    let pDesc = try cursor.readPascalString(context: "param[\(pIdx)].desc")
                    cursor.alignWord()
                    let pFlags = try cursor.readBE16(context: "param[\(pIdx)].flags")
                    params.append(AETEParameter(
                        name: pName,
                        keyword: pKeyword,
                        type: pType,
                        description: pDesc,
                        flags: pFlags
                    ))
                }

                events.append(AETEEvent(
                    name: evName,
                    description: evDesc,
                    eventClass: evClass,
                    eventID: evID,
                    reply: AETEEventSlot(type: replyType, description: replyDesc, flags: replyFlags),
                    directParameter: AETEEventSlot(type: dpType, description: dpDesc, flags: dpFlags),
                    parameters: params
                ))
            }

            // 2. Classes array
            let classCount = Int(try cursor.readBE16(context: "suite[\(suiteIdx)].classCount"))
            var classes: [AETEClass] = []
            classes.reserveCapacity(classCount)
            for cIdx in 0..<classCount {
                let cName = try cursor.readPascalString(context: "class[\(cIdx)].name")
                cursor.alignWord()
                let cID = try cursor.readFourCC(context: "class[\(cIdx)].id")
                let cDesc = try cursor.readPascalString(context: "class[\(cIdx)].desc")
                cursor.alignWord()

                let propCount = Int(try cursor.readBE16(context: "class[\(cIdx)].propCount"))
                var properties: [AETEProperty] = []
                properties.reserveCapacity(propCount)
                for prIdx in 0..<propCount {
                    let prName = try cursor.readPascalString(context: "prop[\(prIdx)].name")
                    cursor.alignWord()
                    let prID = try cursor.readFourCC(context: "prop[\(prIdx)].id")
                    let prClass = try cursor.readFourCC(context: "prop[\(prIdx)].class")
                    let prDesc = try cursor.readPascalString(context: "prop[\(prIdx)].desc")
                    cursor.alignWord()
                    let prFlags = try cursor.readBE16(context: "prop[\(prIdx)].flags")
                    properties.append(AETEProperty(
                        name: prName,
                        propertyID: prID,
                        propertyClass: prClass,
                        description: prDesc,
                        flags: prFlags
                    ))
                }

                let elemCount = Int(try cursor.readBE16(context: "class[\(cIdx)].elemCount"))
                var elements: [AETEElement] = []
                elements.reserveCapacity(elemCount)
                for eIdx in 0..<elemCount {
                    let eClass = try cursor.readFourCC(context: "elem[\(eIdx)].class")
                    let kfCount = Int(try cursor.readBE16(context: "elem[\(eIdx)].keyFormCount"))
                    var keyForms: [AEFourCC] = []
                    keyForms.reserveCapacity(kfCount)
                    for kfIdx in 0..<kfCount {
                        keyForms.append(try cursor.readFourCC(context: "elem[\(eIdx)].keyForm[\(kfIdx)]"))
                    }
                    elements.append(AETEElement(elementClass: eClass, keyForms: keyForms))
                }

                classes.append(AETEClass(
                    name: cName,
                    classID: cID,
                    description: cDesc,
                    properties: properties,
                    elements: elements
                ))
            }

            // 3. Comparison operators array
            let opCount = Int(try cursor.readBE16(context: "suite[\(suiteIdx)].comparisonOpCount"))
            var compOps: [AETEComparisonOp] = []
            compOps.reserveCapacity(opCount)
            for opIdx in 0..<opCount {
                let opName = try cursor.readPascalString(context: "compOp[\(opIdx)].name")
                cursor.alignWord()
                let opID = try cursor.readFourCC(context: "compOp[\(opIdx)].id")
                let opComment = try cursor.readPascalString(context: "compOp[\(opIdx)].comment")
                cursor.alignWord()
                compOps.append(AETEComparisonOp(name: opName, operatorID: opID, comment: opComment))
            }

            // 4. Enumerations array
            let enumCount = Int(try cursor.readBE16(context: "suite[\(suiteIdx)].enumCount"))
            var enumerations: [AETEEnumeration] = []
            enumerations.reserveCapacity(enumCount)
            for enIdx in 0..<enumCount {
                let enID = try cursor.readFourCC(context: "enum[\(enIdx)].id")
                let valCount = Int(try cursor.readBE16(context: "enum[\(enIdx)].count"))
                var enumerators: [AETEEnumerator] = []
                enumerators.reserveCapacity(valCount)
                for vIdx in 0..<valCount {
                    let vName = try cursor.readPascalString(context: "enumerator[\(vIdx)].name")
                    cursor.alignWord()
                    let vID = try cursor.readFourCC(context: "enumerator[\(vIdx)].id")
                    let vComment = try cursor.readPascalString(context: "enumerator[\(vIdx)].comment")
                    cursor.alignWord()
                    enumerators.append(AETEEnumerator(name: vName, enumeratorID: vID, comment: vComment))
                }
                enumerations.append(AETEEnumeration(enumerationID: enID, enumerators: enumerators))
            }

            suites.append(AETESuite(
                name: suiteName,
                description: suiteDesc,
                suiteID: suiteID,
                level: suiteLevel,
                version: suiteVersion,
                events: events,
                classes: classes,
                comparisonOps: compOps,
                enumerations: enumerations
            ))
        }

        return AETEDictionary(
            majorVersion: majorVersion,
            minorVersion: minorVersion,
            languageCode: languageCode,
            scriptCode: scriptCode,
            suites: suites
        )
    }

    /// Extract and decode one or more `'aete'` dictionaries from a `GetAETE` (`'ascr'`/`'gdte'`)
    /// reply event's direct object (`'----'`), which per *Inside Macintosh: IAC* Ch. 8 may be
    /// either a single `'aete'` descriptor or an `'list'` of `'aete'` descriptors.
    public static func decodeFromReply(_ reply: AppleEvent) throws -> [AETEDictionary] {
        guard let direct = reply.directObject else {
            return []
        }
        switch direct {
        case .aete(let blob):
            return [try decode(blob)]
        case .list(let items):
            var result: [AETEDictionary] = []
            for item in items {
                switch item {
                case .aete(let blob):
                    result.append(try decode(blob))
                case .raw(let type, let blob) where type == AEConstants.typeAETE || type == "aeut":
                    result.append(try decode(blob))
                default:
                    continue
                }
            }
            return result
        case .raw(let type, let blob) where type == AEConstants.typeAETE || type == "aeut":
            return [try decode(blob)]
        default:
            return []
        }
    }

    /// Encode an ``AETEDictionary`` into the canonical `'aete'` binary resource layout
    /// (`AEUserTermTypes.r`), maintaining exact 2-byte word alignment (`align word;`).
    public static func encode(_ dictionary: AETEDictionary) -> Data {
        var out = Data()
        out.append(dictionary.majorVersion)
        out.append(dictionary.minorVersion)
        AEDescCodec.appendBE16(&out, UInt16(bitPattern: dictionary.languageCode))
        AEDescCodec.appendBE16(&out, UInt16(bitPattern: dictionary.scriptCode))
        AEDescCodec.appendBE16(&out, UInt16(dictionary.suites.count))

        for suite in dictionary.suites {
            appendPascalString(&out, suite.name)
            appendPascalString(&out, suite.description)
            alignWord(&out)

            AEDescCodec.appendFourCC(&out, suite.suiteID)
            AEDescCodec.appendBE16(&out, UInt16(bitPattern: suite.level))
            AEDescCodec.appendBE16(&out, UInt16(bitPattern: suite.version))

            // Events
            AEDescCodec.appendBE16(&out, UInt16(suite.events.count))
            for ev in suite.events {
                appendPascalString(&out, ev.name)
                appendPascalString(&out, ev.description)
                alignWord(&out)

                AEDescCodec.appendFourCC(&out, ev.eventClass)
                AEDescCodec.appendFourCC(&out, ev.eventID)

                AEDescCodec.appendFourCC(&out, ev.reply.type)
                appendPascalString(&out, ev.reply.description)
                alignWord(&out)
                AEDescCodec.appendBE16(&out, ev.reply.flags)

                AEDescCodec.appendFourCC(&out, ev.directParameter.type)
                appendPascalString(&out, ev.directParameter.description)
                alignWord(&out)
                AEDescCodec.appendBE16(&out, ev.directParameter.flags)

                AEDescCodec.appendBE16(&out, UInt16(ev.parameters.count))
                for p in ev.parameters {
                    appendPascalString(&out, p.name)
                    alignWord(&out)
                    AEDescCodec.appendFourCC(&out, p.keyword)
                    AEDescCodec.appendFourCC(&out, p.type)
                    appendPascalString(&out, p.description)
                    alignWord(&out)
                    AEDescCodec.appendBE16(&out, p.flags)
                }
            }

            // Classes
            AEDescCodec.appendBE16(&out, UInt16(suite.classes.count))
            for cls in suite.classes {
                appendPascalString(&out, cls.name)
                alignWord(&out)
                AEDescCodec.appendFourCC(&out, cls.classID)
                appendPascalString(&out, cls.description)
                alignWord(&out)

                AEDescCodec.appendBE16(&out, UInt16(cls.properties.count))
                for prop in cls.properties {
                    appendPascalString(&out, prop.name)
                    alignWord(&out)
                    AEDescCodec.appendFourCC(&out, prop.propertyID)
                    AEDescCodec.appendFourCC(&out, prop.propertyClass)
                    appendPascalString(&out, prop.description)
                    alignWord(&out)
                    AEDescCodec.appendBE16(&out, prop.flags)
                }

                AEDescCodec.appendBE16(&out, UInt16(cls.elements.count))
                for elem in cls.elements {
                    AEDescCodec.appendFourCC(&out, elem.elementClass)
                    AEDescCodec.appendBE16(&out, UInt16(elem.keyForms.count))
                    for kf in elem.keyForms {
                        AEDescCodec.appendFourCC(&out, kf)
                    }
                }
            }

            // Comparison operators
            AEDescCodec.appendBE16(&out, UInt16(suite.comparisonOps.count))
            for op in suite.comparisonOps {
                appendPascalString(&out, op.name)
                alignWord(&out)
                AEDescCodec.appendFourCC(&out, op.operatorID)
                appendPascalString(&out, op.comment)
                alignWord(&out)
            }

            // Enumerations
            AEDescCodec.appendBE16(&out, UInt16(suite.enumerations.count))
            for en in suite.enumerations {
                AEDescCodec.appendFourCC(&out, en.enumerationID)
                AEDescCodec.appendBE16(&out, UInt16(en.enumerators.count))
                for val in en.enumerators {
                    appendPascalString(&out, val.name)
                    alignWord(&out)
                    AEDescCodec.appendFourCC(&out, val.enumeratorID)
                    appendPascalString(&out, val.comment)
                    alignWord(&out)
                }
            }
        }
        return out
    }

    private static func appendPascalString(_ out: inout Data, _ text: String) {
        let encoded = MacRomanCodec.encodeWithReplacement(text).prefix(255)
        out.append(UInt8(encoded.count))
        out.append(encoded)
    }

    private static func alignWord(_ out: inout Data) {
        if (out.count & 1) != 0 {
            out.append(0x00)
        }
    }
}
