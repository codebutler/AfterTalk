// AppleScriptTermResolver.swift
// AppleScriptEngine
//
// Live `'aete'` / `'aeut'` terminology resolver and Classic Mac OS Apple Event
// Object Specifier (`'obj '`) + `whose` test (`'test'` / `'cmpd'` / `'logi'`) builder.
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 6 ("Resolving and
//   Creating Object Specifier Records", pp. 6-1–6-40) and Ch. 8 ("Apple Event
//   Terminology Resources", pp. 8-1–8-45).
// - Apple Carbon Headers: `AEObjects.h`, `AERegistry.h`, `FinderRegistry.h`, `ASRegistry.h`.
// - System 7.6.1 `Finder Scripting Extension` `'aete'` resource ID `0` (22,688 B) &
//   Mac OS 9.2.2 `AppleScript` `'aeut'` resource ID `0` (31,646 B) verified in
//   `docs/reverse-engineering/04-ppc-eppc.md` §3.4.

import Foundation
public import PPCToolbox

/// A resolved Apple Event verb definition (event class, event ID, parameter keyword map,
/// and direct/parameter type metadata) drawn from a target application's live `'aete'`
/// dictionary or the built-in Classic Mac OS Standard/Core/Finder suites.
public struct ResolvedVerb: Equatable, Sendable {
    /// Human-readable English verb name (e.g. `"open"`, `"shut down"`, `"empty"`).
    public let name: String
    /// 4-byte Apple Event class (`'aevt'`, `'core'`, `'fndr'`, `'misc'`, etc.).
    public let eventClass: AEFourCC
    /// 4-byte Apple Event ID (`'odoc'`, `'shut'`, `'empt'`, `'actv'`, etc.).
    public let eventID: AEFourCC
    /// Normalized lowercase parameter label -> `AETEParameter` definition.
    public let parametersByLabel: [String: AETEParameter]

    public init(
        name: String,
        eventClass: AEFourCC,
        eventID: AEFourCC,
        parametersByLabel: [String: AETEParameter] = [:]
    ) {
        self.name = name
        self.eventClass = eventClass
        self.eventID = eventID
        self.parametersByLabel = parametersByLabel
    }
}

/// Resolves English AppleScript commands, labeled parameters, classes (singular & plural),
/// properties, and enumeration constants against live `'aete'` scripting dictionaries
/// (with built-in Classic Mac OS Standard/Core/Finder `'aeut'` fallback vocabulary).
///
/// Live `'aete'` entries always take precedence over built-in defaults so application-specific
/// 4CC overrides (such as System 7.6.1 Finder's `'fndr'/'snoz'` vs `'slep'`, or custom
/// SimpleText / FileMaker Pro commands) are honored faithfully.
public struct AppleScriptTermResolver: Sendable {
    private let verbs: [String: ResolvedVerb]
    /// The parameters of each event by their names in lower case. The key is the event's class and ID.
    private let parametersByEvent: [[AEFourCC]: [String: AETEParameter]]
    private let classes: [String: AEFourCC]
    private let classNamesByCode: [AEFourCC: String]
    private let properties: [String: AEFourCC]
    private let propertyNamesByCode: [AEFourCC: String]
    private let enumerators: [String: AEFourCC]
    private let enumeratorNamesByCode: [AEFourCC: String]

    /// Create a resolver backed by built-in Classic Mac OS Standard/Core/Finder vocabulary
    /// overlaid with zero or more live `'aete'` dictionaries fetched from a remote application.
    public init(dictionaries: [AETEDictionary] = []) {
        var verbs = Self.builtinVerbs
        var parametersByEvent: [[AEFourCC]: [String: AETEParameter]] = [:]
        for verb in verbs.values {
            parametersByEvent[[verb.eventClass, verb.eventID], default: [:]].merge(verb.parametersByLabel) { old, _ in old }
        }
        var classes = Self.builtinClasses
        var classNamesByCode = Self.builtinClassNamesByCode
        var properties = Self.builtinProperties
        var propertyNamesByCode = Self.builtinPropertyNamesByCode
        var enumerators = Self.builtinEnumerators
        var enumeratorNamesByCode = Self.builtinEnumeratorNamesByCode

        // Overlay live 'aete' dictionaries (highest priority — overrides built-ins).
        for dict in dictionaries {
            for suite in dict.suites {
                for ev in suite.events {
                    let normName = ev.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !normName.isEmpty else { continue }
                    var paramMap: [String: AETEParameter] = [:]
                    for param in ev.parameters {
                        let pName = param.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !pName.isEmpty {
                            paramMap[pName] = param
                        }
                    }
                    parametersByEvent[[ev.eventClass, ev.eventID], default: [:]].merge(paramMap) { _, new in new }
                    verbs[normName] = ResolvedVerb(
                        name: ev.name,
                        eventClass: ev.eventClass,
                        eventID: ev.eventID,
                        parametersByLabel: paramMap
                    )
                }

                for cls in suite.classes {
                    let trimmedClass = cls.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let normClass = trimmedClass.lowercased()
                    if !normClass.isEmpty {
                        classes[normClass] = cls.classID
                        // Register canonical singular class name for reverse 4CC formatting.
                        // The plural is a second class with the same code (`AEUserTermTypes.r`), as in `disks`.
                        if !cls.isPlural || classNamesByCode[cls.classID] == nil {
                            classNamesByCode[cls.classID] = trimmedClass
                        }
                        // Register simple English plural form if not explicitly overridden by a plural entry
                        if !normClass.hasSuffix("s") {
                            let autoPlural = normClass + "s"
                            if classes[autoPlural] == nil {
                                classes[autoPlural] = cls.classID
                            }
                        }
                    }
                    for prop in cls.properties {
                        // Skip inheritance pseudo-property 'c@#^'
                        if prop.propertyID == AETEProperty.inheritancePropertyID { continue }
                        let trimmedProp = prop.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normProp = trimmedProp.lowercased()
                        guard !normProp.isEmpty else { continue }
                        if prop.isPlural {
                            // Classic Mac OS 'aete' encodes plural class synonyms as a property
                            // with bit 0 (`isPlural`) set and `propertyID == classID` (`AEUserTermTypes.r`).
                            classes[normProp] = cls.classID
                        } else {
                            properties[normProp] = prop.propertyID
                            propertyNamesByCode[prop.propertyID] = trimmedProp
                        }
                    }
                }

                for en in suite.enumerations {
                    for val in en.enumerators {
                        let trimmedEnum = val.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normEnum = trimmedEnum.lowercased()
                        if !normEnum.isEmpty {
                            enumerators[normEnum] = val.enumeratorID
                            enumeratorNamesByCode[val.enumeratorID] = trimmedEnum
                        }
                    }
                }
            }
        }

        self.verbs = verbs
        self.parametersByEvent = parametersByEvent
        self.classes = classes
        self.classNamesByCode = classNamesByCode
        self.properties = properties
        self.propertyNamesByCode = propertyNamesByCode
        self.enumerators = enumerators
        self.enumeratorNamesByCode = enumeratorNamesByCode
    }

    // MARK: - Term Lookups

    /// The code in `name`, if that is written as `«class insh»` or `«event fndrfupd»`.
    static func rawCode(_ name: String) -> AppleScriptRawCode? {
        guard name.hasPrefix("«"), name.hasSuffix("»") else { return nil }
        return AppleScriptRawCode(String(name.dropFirst().dropLast()))
    }

    /// Look up a verb command (e.g. `"open"`, `"shut down"`, `"empty"`, `"quit"`, or a raw `"«event fndrfupd»"`).
    public func resolveVerb(named name: String) -> ResolvedVerb? {
        // A raw event needs no dictionary, and its codes are case-sensitive. If a dictionary has the event, the names
        // of its parameters can be used with it.
        if name.hasPrefix("«") {
            guard case .event(let eventClass, let eventID)? = Self.rawCode(name) else { return nil }
            return ResolvedVerb(
                name: name, eventClass: eventClass, eventID: eventID,
                parametersByLabel: parametersByEvent[[eventClass, eventID]] ?? [:]
            )
        }
        return verbs[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Look up a class 4CC code by singular or plural English name (e.g. `"disk"` / `"disks"` -> `'cdis'`).
    public func resolveClassCode(named name: String) -> AEFourCC? {
        let norm = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = classes[norm] { return exact }
        if norm.hasSuffix("es"), let stem = classes[String(norm.dropLast(2))] { return stem }
        if norm.hasSuffix("s"), let stem = classes[String(norm.dropLast(1))] { return stem }
        return nil
    }

    /// Reverse-lookup a canonical singular English class name from its 4CC code (e.g. `'cfol'` -> `"folder"`).
    public func className(for code: AEFourCC) -> String? {
        classNamesByCode[code]
    }

    /// Look up a property 4CC code by English name (e.g. `"name"` -> `'pnam'`, `"startup disk"` -> `'sdsk'`).
    ///
    /// A raw code such as `«class pnam»` is the code itself.
    public func resolvePropertyCode(named name: String) -> AEFourCC? {
        if case .type(let code)? = Self.rawCode(name) { return code }
        return properties[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Reverse-lookup a human-readable English property name from its 4CC keyword.
    public func propertyName(for code: AEFourCC) -> String? {
        propertyNamesByCode[code]
    }

    /// Look up an enumeration constant 4CC code (e.g. `"yes"` -> `'yes '`, `"no"` -> `'no  '`).
    public func resolveEnumeratorCode(named name: String) -> AEFourCC? {
        enumerators[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Reverse-lookup a human-readable English enumerator name from its 4CC code (e.g. `'yes '` -> `"yes"`).
    public func enumeratorName(for code: AEFourCC) -> String? {
        enumeratorNamesByCode[code]
    }

    /// Resolve a parameter label on `verb` into its 4CC `AEKeyword` (e.g. `"saving"` -> `'savo'`), or `nil` if
    /// the command has no such parameter. An application ignores a parameter it doesn't know, and would then
    /// run the command on more than the script asked for.
    ///
    /// A raw label such as `«class insh»` is the keyword itself.
    public func resolveParameterKeyword(label: String, on verb: ResolvedVerb) -> AEFourCC? {
        if case .type(let keyword)? = Self.rawCode(label) { return keyword }
        let norm = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return verb.parametersByLabel[norm]?.keyword
    }

    // MARK: - Object Specifier ('obj ') & Whose ('test') Builders

    /// Construct an `'obj '` ``AEObjectSpecifier`` for an ordinal element (`first`, `last`,
    /// `middle`, `some`, `every`, or numeric ordinals `second`..`tenth`) per
    /// *Inside Macintosh: IAC*, Ch. 6 pp. 6-14–6-16 and `AEObjects.h`.
    public func makeOrdinalSpecifier(
        className: String,
        ordinal: AppleScriptOrdinalForm,
        container: PPCToolbox.AEDesc = .null
    ) throws -> AEObjectSpecifier {
        guard let classCode = resolveClassCode(named: className) else {
            throw AppleScriptError.runtimeError(
                message: "Unknown scripting class '\(className)'.",
                number: -1728
            )
        }
        let keyData: PPCToolbox.AEDesc
        switch ordinal {
        case .first:
            keyData = .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalFirst.data)
        case .last:
            keyData = .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalLast.data)
        case .middle:
            keyData = .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalMiddle.data)
        case .some:
            keyData = .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalAny.data)
        case .every:
            keyData = .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalAll.data)
        case .second: keyData = .int32(2)
        case .third: keyData = .int32(3)
        case .fourth: keyData = .int32(4)
        case .fifth: keyData = .int32(5)
        case .sixth: keyData = .int32(6)
        case .seventh: keyData = .int32(7)
        case .eighth: keyData = .int32(8)
        case .ninth: keyData = .int32(9)
        case .tenth: keyData = .int32(10)
        }
        return AEObjectSpecifier(
            desiredClass: classCode,
            container: container,
            keyForm: AEConstants.formAbsolutePosition,
            keyData: keyData
        )
    }

    /// Construct a `formRange` (`'rang'`) object specifier (`items 1 thru 3 of ...`)
    /// per *Inside Macintosh: IAC*, Ch. 6 p. 6-17 (`typeRangeDescriptor = 'rang'`,
    /// keys `'star'` and `'stop'`).
    public func makeRangeSpecifier(
        className: String,
        startBoundary: AEObjectSpecifier,
        stopBoundary: AEObjectSpecifier,
        container: PPCToolbox.AEDesc = .null
    ) throws -> AEObjectSpecifier {
        guard let classCode = resolveClassCode(named: className) else {
            throw AppleScriptError.runtimeError(
                message: "Unknown scripting class '\(className)'.",
                number: -1728
            )
        }
        let rangePayload = try AEDescCodec.encodeCoercedRecordFields([
            AERecordField(keyword: AEConstants.keyAERangeStart, value: .objectSpecifier(startBoundary)),
            AERecordField(keyword: AEConstants.keyAERangeStop, value: .objectSpecifier(stopBoundary)),
        ])
        return AEObjectSpecifier(
            desiredClass: classCode,
            container: container,
            keyForm: AEConstants.formRange,
            keyData: .raw(type: AEConstants.typeRangeDescriptor, data: rangePayload)
        )
    }

    /// Construct a `formTest` (`'test'`) object specifier wrapping a `'cmpd'` or `'logi'`
    /// descriptor (`whose` clause) per *Inside Macintosh: IAC*, Ch. 6 pp. 6-18–6-25.
    public func makeTestSpecifier(
        desiredClass: AEFourCC,
        container: PPCToolbox.AEDesc,
        testDescriptor: PPCToolbox.AEDesc
    ) -> AEObjectSpecifier {
        AEObjectSpecifier(
            desiredClass: desiredClass,
            container: container,
            keyForm: AEConstants.formTest,
            keyData: testDescriptor
        )
    }

    /// Encode a comparison descriptor (`typeCompDescriptor = 'cmpd'`, *Inside Macintosh: IAC*
    /// Ch. 6 p. 6-20) with keys `'obj1'`, `'relo'`, and `'obj2'`.
    public func makeComparisonDescriptor(
        object1: PPCToolbox.AEDesc,
        operator op: AppleScriptBinaryOp,
        object2: PPCToolbox.AEDesc
    ) throws -> PPCToolbox.AEDesc {
        let relo: AEFourCC
        switch op {
        case .equal: relo = AEConstants.compEquals
        case .greater: relo = AEConstants.compGreaterThan
        case .greaterEqual: relo = AEConstants.compGreaterThanEquals
        case .less: relo = AEConstants.compLessThan
        case .lessEqual: relo = AEConstants.compLessThanEquals
        case .startsWith: relo = AEConstants.compBeginsWith
        case .endsWith: relo = AEConstants.compEndsWith
        case .contains: relo = AEConstants.compContains
        default:
            throw AppleScriptError.runtimeError(
                message: "Operator '\(op.rawValue)' is not supported inside a 'whose' test clause.",
                number: -1708
            )
        }
        let payload = try AEDescCodec.encodeCoercedRecordFields([
            AERecordField(keyword: AEConstants.keyAEObject1, value: object1),
            AERecordField(keyword: AEConstants.keyAECompOperator, value: .enumerated(relo)),
            AERecordField(keyword: AEConstants.keyAEObject2, value: object2),
        ])
        return .raw(type: AEConstants.typeCompDescriptor, data: payload)
    }

    /// Encode a logical descriptor (`typeLogicalDescriptor = 'logi'`, *Inside Macintosh: IAC*
    /// Ch. 6 p. 6-22) with keys `'logc'` (`'AND '`, `'OR  '`, `'NOT '`) and `'term'` (`'list'`).
    public func makeLogicalDescriptor(
        operator logicalOp: AEFourCC,
        terms: [PPCToolbox.AEDesc]
    ) throws -> PPCToolbox.AEDesc {
        let payload = try AEDescCodec.encodeCoercedRecordFields([
            AERecordField(keyword: AEConstants.keyAELogicalOperator, value: .enumerated(logicalOp)),
            AERecordField(keyword: AEConstants.keyAELogicalTerms, value: .list(terms)),
        ])
        return .raw(type: AEConstants.typeLogicalDescriptor, data: payload)
    }

    // MARK: - Built-In Classic Mac OS Standard / Core / Finder Vocabulary (`aeut`)

    private static let builtinVerbs: [String: ResolvedVerb] = [
        // Required Suite ('aevt')
        "run": ResolvedVerb(name: "run", eventClass: AEConstants.classRequired, eventID: AEConstants.eventOpenApplication),
        "launch": ResolvedVerb(name: "launch", eventClass: AEConstants.classRequired, eventID: AEConstants.eventOpenApplication),
        "open": ResolvedVerb(
            name: "open",
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventOpenDocuments,
            parametersByLabel: [
                "using": AETEParameter(name: "using", keyword: "usin", type: AEConstants.typeObjectSpecifier),
            ]
        ),
        "print": ResolvedVerb(name: "print", eventClass: AEConstants.classRequired, eventID: AEConstants.eventPrintDocuments),
        "quit": ResolvedVerb(
            name: "quit",
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventQuitApplication,
            parametersByLabel: [
                "saving": AETEParameter(name: "saving", keyword: "savo", type: "savo", flags: 0xA000),
            ]
        ),
        // Miscellaneous Standards Suite ('misc')
        "activate": ResolvedVerb(name: "activate", eventClass: AEConstants.classMiscStandards, eventID: AEConstants.eventActivate),
        // Core Suite ('core')
        "get": ResolvedVerb(name: "get", eventClass: AEConstants.classCore, eventID: AEConstants.eventGetData),
        "set": ResolvedVerb(
            name: "set",
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventSetData,
            parametersByLabel: [
                "to": AETEParameter(name: "to", keyword: AEConstants.keyAEData, type: AEConstants.typeWildCard),
            ]
        ),
        "count": ResolvedVerb(
            name: "count",
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventCountElements,
            parametersByLabel: [
                "each": AETEParameter(name: "each", keyword: AEConstants.keyAEObjectClass, type: AEConstants.typeType),
            ]
        ),
        "exists": ResolvedVerb(name: "exists", eventClass: AEConstants.classCore, eventID: AEConstants.eventExists),
        "close": ResolvedVerb(
            name: "close",
            eventClass: AEConstants.classCore,
            eventID: "clos",
            parametersByLabel: [
                "saving": AETEParameter(name: "saving", keyword: "savo", type: "savo", flags: 0xA000),
                "saving in": AETEParameter(name: "saving in", keyword: "kfil", type: AEConstants.typeAlias),
            ]
        ),
        "save": ResolvedVerb(
            name: "save",
            eventClass: AEConstants.classCore,
            eventID: "save",
            parametersByLabel: [
                "in": AETEParameter(name: "in", keyword: "kfil", type: AEConstants.typeAlias),
                "as": AETEParameter(name: "as", keyword: "fltp", type: AEConstants.typeType),
            ]
        ),
        "make": ResolvedVerb(
            name: "make",
            eventClass: AEConstants.classCore,
            eventID: "crel",
            parametersByLabel: [
                "new": AETEParameter(name: "new", keyword: "kocl", type: AEConstants.typeType),
                "at": AETEParameter(name: "at", keyword: "insh", type: "insl"),
                "with data": AETEParameter(name: "with data", keyword: AEConstants.keyAEData, type: AEConstants.typeWildCard),
                "with properties": AETEParameter(name: "with properties", keyword: "prdt", type: AEConstants.typeAERecord),
            ]
        ),
        "delete": ResolvedVerb(name: "delete", eventClass: AEConstants.classCore, eventID: "delo"),
        "duplicate": ResolvedVerb(
            name: "duplicate",
            eventClass: AEConstants.classCore,
            eventID: "clon",
            parametersByLabel: [
                "to": AETEParameter(name: "to", keyword: "insh", type: "insl"),
                "replacing": AETEParameter(name: "replacing", keyword: "alrp", type: AEConstants.typeBoolean),
            ]
        ),
        "move": ResolvedVerb(
            name: "move",
            eventClass: AEConstants.classCore,
            eventID: "move",
            parametersByLabel: [
                "to": AETEParameter(name: "to", keyword: "insh", type: "insl"),
                "replacing": AETEParameter(name: "replacing", keyword: "alrp", type: AEConstants.typeBoolean),
            ]
        ),
        "select": ResolvedVerb(name: "select", eventClass: AEConstants.classMiscStandards, eventID: "slct"),
        // Finder Suite ('fndr')
        "restart": ResolvedVerb(name: "restart", eventClass: AEConstants.classFinder, eventID: AEConstants.eventRestart),
        "shut down": ResolvedVerb(name: "shut down", eventClass: AEConstants.classFinder, eventID: AEConstants.eventShutDown),
        "sleep": ResolvedVerb(name: "sleep", eventClass: AEConstants.classFinder, eventID: AEConstants.eventSleep),
        "empty": ResolvedVerb(name: "empty", eventClass: AEConstants.classFinder, eventID: AEConstants.eventEmptyTrash),
        "reveal": ResolvedVerb(name: "reveal", eventClass: AEConstants.classMiscStandards, eventID: "mvis"),
        "eject": ResolvedVerb(name: "eject", eventClass: AEConstants.classFinder, eventID: "ejct"),
        "update": ResolvedVerb(name: "update", eventClass: AEConstants.classFinder, eventID: "fupd"),
    ]

    private static let builtinClasses: [String: AEFourCC] = [
        "application": "capp",
        "item": "cobj", "items": "cobj",
        "disk": "cdis", "disks": "cdis",
        "folder": "cfol", "folders": "cfol",
        "file": "file", "files": "file",
        "document file": "docf", "document files": "docf",
        "application file": "appf", "application files": "appf",
        "alias file": "alia", "alias files": "alia",
        "container": "ctnr", "containers": "ctnr",
        "window": "cwin", "windows": "cwin",
        "document": "docu", "documents": "docu",
        "process": "prcs", "processes": "prcs",
        "alias": "alis", "aliases": "alis",
        "character": "cha ", "characters": "cha ",
        "word": "cwor", "words": "cwor",
        "paragraph": "cpar", "paragraphs": "cpar",
        "text": "ctxt",
    ]

    /// Deterministic singular class names keyed by 4CC code (`AERegistry.h`, `FinderRegistry.h`).
    private static let builtinClassNamesByCode: [AEFourCC: String] = [
        "capp": "application",
        "cobj": "item",
        "cdis": "disk",
        "cfol": "folder",
        "file": "file",
        "docf": "document file",
        "appf": "application file",
        "alia": "alias file",
        "ctnr": "container",
        "cwin": "window",
        "docu": "document",
        "prcs": "process",
        "alis": "alias",
        "cha ": "character",
        "cwor": "word",
        "cpar": "paragraph",
        "ctxt": "text",
    ]

    private static let builtinProperties: [String: AEFourCC] = [
        "name": "pnam",
        "version": "vers",
        "frontmost": "pisf",
        "startup disk": "sdsk",
        "trash": "trsh",
        "desktop": "desk",
        "selection": "sele",
        "index": "pidx",
        "bounds": "pbnd",
        "visible": "pvis",
        "size": "ptsz",
        "physical size": "phys",
        "kind": "kind",
        "creator type": "fcrt",
        "file type": "asty",
        "free space": "frsp",
        "capacity": "capa",
        "local volume": "isrv",
        "ejectable": "isej",
        "id": "ID  ",
        "class": "pcls",
        "properties": "pALL",
        "creation date": "ascd",
        "modification date": "asmo",
        "comment": "comt",
        "label index": "labi",
        "entire contents": "ects",
        "system folder": "macs",
        "clipboard": "pcli",
    ]

    /// Deterministic reverse lookup for built-in property 4CC codes (`AERegistry.h`, `FinderRegistry.h`).
    private static let builtinPropertyNamesByCode: [AEFourCC: String] = [
        "pnam": "name",
        "vers": "version",
        "pisf": "frontmost",
        "sdsk": "startup disk",
        "trsh": "trash",
        "desk": "desktop",
        "sele": "selection",
        "pidx": "index",
        "pbnd": "bounds",
        "pvis": "visible",
        "ptsz": "size",
        "phys": "physical size",
        "kind": "kind",
        "fcrt": "creator type",
        "asty": "file type",
        "frsp": "free space",
        "capa": "capacity",
        "isrv": "local volume",
        "isej": "ejectable",
        "ID  ": "id",
        "pcls": "class",
        "pALL": "properties",
        "ascd": "creation date",
        "asmo": "modification date",
        "comt": "comment",
        "labi": "label index",
        "ects": "entire contents",
        "macs": "system folder",
        "pcli": "clipboard",
    ]

    private static let builtinEnumerators: [String: AEFourCC] = [
        "yes": "yes ",
        "no": "no  ",
        "ask": "ask ",
    ]

    /// Deterministic reverse lookup for built-in enumerator 4CC codes (`AERegistry.h`).
    private static let builtinEnumeratorNamesByCode: [AEFourCC: String] = [
        "yes ": "yes",
        "no  ": "no",
        "ask ": "ask",
    ]
}
