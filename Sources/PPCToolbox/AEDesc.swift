// AEDesc.swift
// PPCToolbox
//
// Core Classic Mac OS Apple Event Manager descriptor (`AEDesc`), object specifier
// (`'obj '`), and Apple Event (`'aevt'`) data model.
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapters 3–6
//   ("Introduction to Apple Events", "Responding to Apple Events", "Creating and
//   Sending Apple Events", "Resolving and Creating Object Specifier Records").
// - Apple macOS SDK Carbon Headers: `AE.framework/Headers/AEDataModel.h`,
//   `AE.framework/Headers/AppleEvents.h`, `AE.framework/Headers/AEObjects.h`,
//   and `OpenScripting.framework/Headers/ASRegistry.h`.

public import Foundation
import Utilities

// MARK: - Four-Character Code (OSType / DescType / AEKeyword / AEEventClass / AEEventID)

/// A big-endian 4-byte Mac OS four-character code (`OSType` / `FourCharCode`), used
/// throughout the Apple Event Manager and PPC Toolbox for descriptor types (`DescType`),
/// parameter/attribute keywords (`AEKeyword`), event classes (`AEEventClass`), event IDs
/// (`AEEventID`), application creators, and file types.
///
/// Wire representation (*Inside Macintosh: Interapplication Communication*, Ch. 3;
/// `AEDataModel.h`): always transmitted as 4 bytes in big-endian (network) order, where
/// byte 0 is the leftmost MacRoman character (e.g. `'aevt'` = `0x61 0x65 0x76 0x74`).
public struct AEFourCC: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    /// Big-endian 32-bit integer value (`(b0 << 24) | (b1 << 16) | (b2 << 8) | b3`).
    public let rawValue: UInt32

    /// Construct a FourCC directly from its big-endian 32-bit value.
    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Construct a FourCC from four wire-order bytes (`b0` is most significant).
    public init(bytes b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) {
        self.rawValue = (UInt32(b0) << 24) | (UInt32(b1) << 16) | (UInt32(b2) << 8) | UInt32(b3)
    }

    /// Construct a FourCC from a 4-byte big-endian `Data` slice (`AEDataModel.h`).
    /// Returns `nil` if `data.count != 4`.
    public init?(data: Data) {
        guard data.count == 4 else { return nil }
        let s = data.startIndex
        self.init(bytes: data[s], data[s + 1], data[s + 2], data[s + 3])
    }

    /// Construct a FourCC from a 4-character MacRoman string (e.g. `"aevt"`, `"obj "`, `"----"`).
    /// Returns `nil` if the string does not encode to exactly 4 MacRoman bytes.
    public init?(macRoman string: String) {
        guard let encoded = MacRomanCodec.encode(string), encoded.count == 4 else {
            return nil
        }
        self.init(data: encoded)
    }

    /// Literal initializer for static 4-character codes such as `"aevt"` or `"obj "`.
    /// Pads shorter strings with ASCII space (`0x20`) and truncates longer strings to 4 MacRoman bytes.
    public init(stringLiteral value: String) {
        var encoded = Array(MacRomanCodec.encodeWithReplacement(value).prefix(4))
        while encoded.count < 4 {
            encoded.append(0x20)
        }
        self.init(bytes: encoded[0], encoded[1], encoded[2], encoded[3])
    }

    /// The 4 wire-order big-endian bytes (`[b0, b1, b2, b3]`).
    public var bytes: [UInt8] {
        [
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF),
        ]
    }

    /// The 4 wire-order bytes as `Data`.
    public var data: Data {
        Data(bytes)
    }

    /// Printable MacRoman 4-character representation, falling back to hex (`0xXXXXXXXX`)
    /// if any byte is a non-printable control character (`< 0x20` or `0x7F`).
    public var description: String {
        let raw = bytes
        if raw.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }),
           let decoded = MacRomanCodec.decode(Data(raw)) {
            return decoded
        }
        let hex = raw.map { byte in
            let hi = Self.hexDigit(byte >> 4)
            let lo = Self.hexDigit(byte & 0x0F)
            return "\(hi)\(lo)"
        }.joined()
        return "0x\(hex)"
    }

    /// Single-quoted Classic Mac notation (e.g. `'aevt'`, `'obj '`).
    public var quotedDescription: String {
        "'\(description)'"
    }

    private static func hexDigit(_ nibble: UInt8) -> Character {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
        return digits[Int(nibble & 0x0F)]
    }
}

// MARK: - Well-Known Apple Event Manager Constants

/// Standard Apple Event Manager descriptor types (`DescType`), event classes (`AEEventClass`),
/// event IDs (`AEEventID`), keywords (`AEKeyword`), and object specifier key forms
/// (*Inside Macintosh: Interapplication Communication*, Ch. 3–6 & 8; `AEDataModel.h`,
/// `AppleEvents.h`, `AEObjects.h`, `ASRegistry.h`).
public enum AEConstants {
    // MARK: Descriptor Types (AEDataModel.h)

    /// Empty/null descriptor (`typeNull = 'null'`, 0-byte payload).
    public static let typeNull: AEFourCC = "null"
    /// Boolean descriptor (`typeBoolean = 'bool'`, 1-byte `0x00`/`0x01`).
    public static let typeBoolean: AEFourCC = "bool"
    /// True boolean shorthand descriptor (`typeTrue = 'true'`, 0-byte payload).
    public static let typeTrue: AEFourCC = "true"
    /// False boolean shorthand descriptor (`typeFalse = 'fals'`, 0-byte payload).
    public static let typeFalse: AEFourCC = "fals"
    /// Signed 16-bit big-endian integer (`typeSInt16` / `typeShortInteger = 'shor'`, 2 bytes).
    public static let typeSInt16: AEFourCC = "shor"
    /// Unsigned 16-bit big-endian integer (`typeUInt16 = 'ushr'`, 2 bytes).
    public static let typeUInt16: AEFourCC = "ushr"
    /// Signed 32-bit big-endian integer (`typeSInt32` / `typeLongInteger = 'long'`, 4 bytes).
    public static let typeSInt32: AEFourCC = "long"
    /// Unsigned 32-bit big-endian integer (`typeUInt32` / `typeMagnitude = 'magn'`, 4 bytes).
    public static let typeUInt32: AEFourCC = "magn"
    /// Signed 64-bit big-endian integer (`typeSInt64` / `typeComp = 'comp'`, 8 bytes).
    public static let typeSInt64: AEFourCC = "comp"
    /// Unsigned 64-bit big-endian integer (`typeUInt64 = 'ucom'`, 8 bytes).
    public static let typeUInt64: AEFourCC = "ucom"
    /// 32-bit IEEE 754 big-endian float (`typeIEEE32BitFloatingPoint` / `typeShortFloat = 'sing'`, 4 bytes).
    public static let typeIEEE32: AEFourCC = "sing"
    /// 64-bit IEEE 754 big-endian double (`typeIEEE64BitFloatingPoint` / `typeFloat = 'doub'`, 8 bytes).
    public static let typeIEEE64: AEFourCC = "doub"
    /// Classic Mac OS MacRoman text (`typeChar = 'TEXT'`, no length prefix or NUL terminator).
    public static let typeChar: AEFourCC = "TEXT"
    /// Text with its script and language (`typeIntlText = 'itxt'`): a 2-byte `ScriptCode`, a 2-byte `LangCode` and the
    /// characters in that script (*Inside Macintosh: Interapplication Communication*, Ch. 3, "Descriptor Types").
    public static let typeIntlText: AEFourCC = "itxt"
    /// Styled text (`'STXT'`): a record with the text and its styles.
    public static let typeStyledTextRecord: AEFourCC = "STXT"
    /// The text of `typeStyledTextRecord` (`keyAEText = 'ktxt'`).
    public static let keyAEText: AEFourCC = "ktxt"
    /// Stands for the container of a range in the descriptions of its two ends (`typeCurrentContainer = 'ccnt'`,
    /// *Inside Macintosh: Interapplication Communication*, Ch. 6, "Key Data for a Range").
    public static let typeCurrentContainer: AEFourCC = "ccnt"
    /// Date and time: signed 64-bit seconds since 1904-01-01 in local time (`typeLongDateTime = 'ldt '`).
    public static let typeLongDateTime: AEFourCC = "ldt "
    /// Classic Mac OS QuickDraw Picture (`typePict = 'PICT'`, Scrap Manager / clipboard image).
    public static let typePICT: AEFourCC = "PICT"
    /// Classic Mac OS TextEdit styled text run array (`typeScrapStyles = 'styl'`).
    public static let typeStyledText: AEFourCC = "styl"
    /// UTF-16 big-endian Unicode text (`typeUnicodeText = 'utxt'`).
    public static let typeUnicodeText: AEFourCC = "utxt"
    /// UTF-8 Unicode text (`typeUTF8Text = 'utf8'`).
    public static let typeUTF8Text: AEFourCC = "utf8"
    /// 4-byte descriptor type code (`typeType = 'type'`).
    public static let typeType: AEFourCC = "type"
    /// 4-byte enumeration constant (`typeEnumerated = 'enum'`).
    public static let typeEnumerated: AEFourCC = "enum"
    /// 4-byte keyword (`typeKeyword = 'keyw'`).
    public static let typeKeyword: AEFourCC = "keyw"
    /// 4-byte application creator signature (`typeApplSignature = 'sign'`).
    public static let typeApplSignature: AEFourCC = "sign"
    /// 8-byte Process Serial Number (`typeProcessSerialNumber = 'psn '`, `BE32 high + BE32 low`).
    public static let typeProcessSerialNumber: AEFourCC = "psn "
    /// Classic Mac OS `TargetID` address (`typeTargetID = 'targ'`).
    public static let typeTargetID: AEFourCC = "targ"
    /// Classic Mac OS Alias Manager `AliasRecord` (`typeAlias = 'alis'`).
    public static let typeAlias: AEFourCC = "alis"
    /// Ordered list of descriptors (`typeAEList = 'list'`).
    public static let typeAEList: AEFourCC = "list"
    /// Keyword-value descriptor record (`typeAERecord = 'reco'`).
    public static let typeAERecord: AEFourCC = "reco"
    /// Apple Event descriptor (`typeAppleEvent = 'aevt'`).
    public static let typeAppleEvent: AEFourCC = "aevt"
    /// Object specifier record (`typeObjectSpecifier = 'obj '`, `AEObjects.h`).
    public static let typeObjectSpecifier: AEFourCC = "obj "
    /// Apple Event Terminology Extension binary resource (`typeAETE = 'aete'`, `ASRegistry.h`).
    public static let typeAETE: AEFourCC = "aete"
    /// Wildcard descriptor type (`typeWildCard = '****'`).
    public static let typeWildCard: AEFourCC = "****"

    // MARK: Event Classes (AppleEvents.h, ASRegistry.h, FinderRegistry.h)

    /// Core/Required Apple Event suite (`kCoreEventClass = 'aevt'`).
    public static let classRequired: AEFourCC = "aevt"
    /// Standard Core scripting suite (`kAECoreSuite = 'core'`).
    public static let classCore: AEFourCC = "core"
    /// Classic Mac OS Finder scripting suite (`kAEFinderSuite = 'fndr'`).
    public static let classFinder: AEFourCC = "fndr"
    /// AppleScript / Open Scripting Architecture suite (`kASAppleScriptSuite = 'ascr'`).
    public static let classAppleScript: AEFourCC = "ascr"
    /// Standard Additions scripting suite code (`'syso'`, `StandardAdditions.sdef` Clipboard & File suites).
    public static let classStandardAdditions: AEFourCC = "syso"
    /// Standard Additions Clipboard Commands event class (`'Jons'`, originally Jon Pugh's
    /// *Jon's Commands* OSAX licensed by Apple into Mac OS 8.5–9.2.2+ Standard Additions;
    /// verified in Apple `StandardAdditions.sdef` Clipboard Commands suite).
    public static let classClipboardCommands: AEFourCC = "Jons"

    // MARK: Event IDs (AppleEvents.h, ASRegistry.h, FinderRegistry.h)

    /// Open Application (`kAEOpenApplication = 'oapp'`, class `'aevt'`).
    public static let eventOpenApplication: AEFourCC = "oapp"
    /// Open Documents (`kAEOpenDocuments = 'odoc'`, class `'aevt'`).
    public static let eventOpenDocuments: AEFourCC = "odoc"
    /// Print Documents (`kAEPrintDocuments = 'pdoc'`, class `'aevt'`).
    public static let eventPrintDocuments: AEFourCC = "pdoc"
    /// Quit Application (`kAEQuitApplication = 'quit'`, class `'aevt'`).
    public static let eventQuitApplication: AEFourCC = "quit"
    /// Standard Apple Event reply (`kAEAnswer = 'ansr'`, class `'aevt'`).
    public static let eventAnswer: AEFourCC = "ansr"
    /// Intermediate reply timer reset notification (`'aevt'` / `'cans'`, `AEResetTimer`,
    /// verified in System 7.6.1 / Mac OS 8.1 `PACK 8` `FUN_00005362`).
    public static let eventResetTimer: AEFourCC = "cans"
    /// Interaction level enumeration constant for never interacting with local UI (`'nevi'`,
    /// written into `'inte'` attribute by Classic `AESend` for remote `'targ'` events;
    /// verified in Mac OS 9.2.2 `PACK 8 AevtMgr` `FUN_00004da2 @ 0x4e0e..0x4f34`).
    public static let enumNeverInteract: AEFourCC = "nevi"
    /// Default Classic Mac OS Apple Event reply timeout in 1/60s ticks (`kAEDefaultTimeout`
    /// normalized to `0x00000e10` = 3600 ticks = 60 seconds in System 7.6.1 / Mac OS 8.1
    /// `PACK 8` `FUN_00000c4e` & Mac OS 9.2.2 `PACK 8 AevtMgr` `FUN_00005d40`).
    public static let defaultTimeoutTicks: Int32 = 3600
    /// Get Data (`kAEGetData = 'getd'`, class `'core'`).
    public static let eventGetData: AEFourCC = "getd"
    /// Set Data (`kAESetData = 'setd'`, class `'core'`).
    public static let eventSetData: AEFourCC = "setd"
    /// Count Elements (`kAECountElements = 'cnte'`, class `'core'`).
    public static let eventCountElements: AEFourCC = "cnte"
    /// Exists (`kAEDoObjectsExist = 'doex'`, class `'core'`).
    public static let eventExists: AEFourCC = "doex"
    /// Finder Restart (`kAERestart = 'rest'`, class `'fndr'`).
    public static let eventRestart: AEFourCC = "rest"
    /// Finder Shut Down (`kAEShutDown = 'shut'`, class `'fndr'`).
    public static let eventShutDown: AEFourCC = "shut"
    /// Finder Sleep (`'fndr'` / `'snoz'`, verified from System 7.6.1 `Finder Scripting Extension`
    /// `'aete'` resource ID `0` [22,688 B]; note that Apple's later `AERegistry.h` defines
    /// `kAESleep = 'slep'`, whereas Classic Finder 7.6.1 expects `'snoz'`).
    public static let eventSleep: AEFourCC = "snoz"
    /// Legacy Carbon / `AERegistry.h` sleep event ID (`kAESleep = 'slep'`).
    public static let eventSleepLegacy: AEFourCC = "slep"
    /// Finder Empty Trash (`kAEEmpty = 'empt'`, class `'fndr'`).
    public static let eventEmptyTrash: AEFourCC = "empt"
    /// Dynamic scripting terminology query (`kGetAETE = 'gdte'`, class `'ascr'`, `ASRegistry.h`).
    public static let eventGetAETE: AEFourCC = "gdte"
    /// Standard Additions `the clipboard` (`'Jons'` / `'gClp'`, optional `'rtyp'` requested type;
    /// verified in Apple `StandardAdditions.sdef`).
    public static let eventGetClipboard: AEFourCC = "gClp"
    /// Standard Additions `set the clipboard to` (`'Jons'` / `'pClp'`, direct object `'----'`;
    /// verified in Apple `StandardAdditions.sdef`).
    public static let eventSetClipboard: AEFourCC = "pClp"
    /// Standard Additions `clipboard info` (`'Jons'` / `'iClp'`, optional `'for '` type filter;
    /// verified in Apple `StandardAdditions.sdef`).
    public static let eventClipboardInfo: AEFourCC = "iClp"
    /// Standard Additions / Core Suite requested return type parameter (`keyAERequestedType = 'rtyp'`,
    /// `AERegistry.h`, `StandardAdditions.sdef`).
    public static let keyRequestedType: AEFourCC = "rtyp"
    /// Standard Additions `clipboard info` optional flavor filter keyword (`'for '`,
    /// `StandardAdditions.sdef`).
    public static let keyClipboardInfoFor: AEFourCC = "for "
    /// Core / Finder Suite clipboard property (`pClipboard = 'pcli'`, `AERegistry.h:452`,
    /// `AppleScript.bin @ 0xb7e4a`, `Finder_Scripting_Extension.bin @ 0x22b9`). Used with
    /// `'core'/'getd'` and `'core'/'setd'` as a System 7.5–8.1 fallback when Standard Additions
    /// (`'Jons'/'gClp'`/`'pClp'`) is unavailable.
    public static let propClipboard: AEFourCC = "pcli"
    /// Standard Apple Event Manager error `errAEEventNotHandled` (`-1708`, `MacErrors.h`).
    public static let errAEEventNotHandled: Int32 = -1708

    // MARK: Attribute & Parameter Keywords (AEDataModel.h, AppleEvents.h, AEObjects.h)

    /// Direct object parameter (`keyDirectObject = '----'`).
    public static let keyDirectObject: AEFourCC = "----"
    /// Reply error number parameter (`keyErrorNumber = 'errn'`, `'long'`).
    public static let keyErrorNumber: AEFourCC = "errn"
    /// Reply error description parameter (`keyErrorString = 'errs'`, `'TEXT'`).
    public static let keyErrorString: AEFourCC = "errs"
    /// Transaction ID attribute (`keyTransactionIDAttr = 'tran'`, `'long'`).
    public static let keyTransactionIDAttr: AEFourCC = "tran"
    /// Return ID attribute (`keyReturnIDAttr = 'rtid'`, `'shor'`/`'long'`).
    public static let keyReturnIDAttr: AEFourCC = "rtid"
    /// Event class attribute (`keyEventClassAttr = 'evcl'`, `'type'`).
    public static let keyEventClassAttr: AEFourCC = "evcl"
    /// Event ID attribute (`keyEventIDAttr = 'evid'`, `'type'`).
    public static let keyEventIDAttr: AEFourCC = "evid"
    /// Target address attribute (`keyAddressAttr = 'addr'`).
    public static let keyAddressAttr: AEFourCC = "addr"
    /// Original sender address attribute (`keyOriginalAddressAttr = 'from'`).
    public static let keyOriginalAddressAttr: AEFourCC = "from"
    /// Interaction level attribute (`keyInteractLevelAttr = 'inte'`, `'long'`).
    public static let keyInteractLevelAttr: AEFourCC = "inte"
    /// Reply requested attribute (`keyReplyRequestedAttr = 'repq'`, `'long'`).
    public static let keyReplyRequestedAttr: AEFourCC = "repq"
    /// Event timeout attribute (`keyTimeoutAttr = 'timo'`, `'long'`).
    public static let keyTimeoutAttr: AEFourCC = "timo"
    /// Object specifier desired class key (`keyAEDesiredClass = 'want'`, `AEObjects.h`).
    public static let keyAEDesiredClass: AEFourCC = "want"
    /// Object specifier container key (`keyAEContainer = 'from'`, `AEObjects.h`).
    public static let keyAEContainer: AEFourCC = "from"
    /// Object specifier key form key (`keyAEKeyForm = 'form'`, `AEObjects.h`).
    public static let keyAEKeyForm: AEFourCC = "form"
    /// Object specifier key data key (`keyAEKeyData = 'seld'`, `AEObjects.h`).
    public static let keyAEKeyData: AEFourCC = "seld"

    // MARK: Object Specifier Key Forms (AEObjects.h)

    /// Access element by 1-based numeric index (`formAbsolutePosition = 'indx'`).
    public static let formAbsolutePosition: AEFourCC = "indx"
    /// Access element by name (`formName = 'name'`).
    public static let formName: AEFourCC = "name"
    /// Access property of container (`formPropertyID = 'prop'`).
    public static let formPropertyID: AEFourCC = "prop"
    /// Access element by unique ID (`formUniqueID = 'ID  '`).
    public static let formUniqueID: AEFourCC = "ID  "
    /// Access element relative to another (`formRelativePosition = 'rele'`).
    public static let formRelativePosition: AEFourCC = "rele"
    /// Access range of elements (`formRange = 'rang'`).
    public static let formRange: AEFourCC = "rang"
    /// Access elements matching a predicate (`formTest = 'test'`).
    public static let formTest: AEFourCC = "test"

    // MARK: Object Specifier Ordinals, Ranges & Whose Test Descriptors (AEObjects.h)

    /// Absolute ordinal descriptor type (`typeAbsoluteOrdinal = 'abso'`, `AEObjects.h`).
    public static let typeAbsoluteOrdinal: AEFourCC = "abso"
    /// Comparison descriptor record type (`typeCompDescriptor = 'cmpd'`, *Inside Macintosh: IAC* Ch. 6 p. 6-20).
    public static let typeCompDescriptor: AEFourCC = "cmpd"
    /// Logical descriptor record type (`typeLogicalDescriptor = 'logi'`, *Inside Macintosh: IAC* Ch. 6 p. 6-22).
    public static let typeLogicalDescriptor: AEFourCC = "logi"
    /// Range descriptor record type (`typeRangeDescriptor = 'rang'`, *Inside Macintosh: IAC* Ch. 6 p. 6-17).
    public static let typeRangeDescriptor: AEFourCC = "rang"
    /// Object-being-examined placeholder descriptor (`typeObjectBeingExamined = 'exmn'`, 0-byte payload).
    public static let typeObjectBeingExamined: AEFourCC = "exmn"

    /// Absolute ordinal: first element (`kAEFirst = 'firs'`, `AEObjects.h`).
    public static let ordinalFirst: AEFourCC = "firs"
    /// Absolute ordinal: last element (`kAELast = 'last'`, `AEObjects.h`).
    public static let ordinalLast: AEFourCC = "last"
    /// Absolute ordinal: middle element (`kAEMiddle = 'midd'`, `AEObjects.h`).
    public static let ordinalMiddle: AEFourCC = "midd"
    /// Absolute ordinal: arbitrary/some element (`kAEAny = 'any '`, `AEObjects.h`).
    public static let ordinalAny: AEFourCC = "any "
    /// Absolute ordinal: every/all elements (`kAEAll = 'all '`, `AEObjects.h`).
    public static let ordinalAll: AEFourCC = "all "

    /// Comparison descriptor key: left operand (`keyAEObject1 = 'obj1'`, `AEObjects.h`).
    public static let keyAEObject1: AEFourCC = "obj1"
    /// Comparison descriptor key: comparison operator (`keyAECompOperator = 'relo'`, `AEObjects.h`).
    public static let keyAECompOperator: AEFourCC = "relo"
    /// Comparison descriptor key: right operand (`keyAEObject2 = 'obj2'`, `AEObjects.h`).
    public static let keyAEObject2: AEFourCC = "obj2"
    /// Logical descriptor key: logical operator (`keyAELogicalOperator = 'logc'`, `AEObjects.h`).
    public static let keyAELogicalOperator: AEFourCC = "logc"
    /// Logical descriptor key: list of sub-terms (`keyAELogicalTerms = 'term'`, `AEObjects.h`).
    public static let keyAELogicalTerms: AEFourCC = "term"
    /// Range descriptor key: range start (`keyAERangeStart = 'star'`, `AEObjects.h`).
    public static let keyAERangeStart: AEFourCC = "star"
    /// Range descriptor key: range stop (`keyAERangeStop = 'stop'`, `AEObjects.h`).
    public static let keyAERangeStop: AEFourCC = "stop"

    /// Comparison operator: equals (`kAEEquals = '=   '`, `AEObjects.h`).
    public static let compEquals: AEFourCC = "=   "
    /// Comparison operator: greater than (`kAEGreaterThan = '>   '`, `AEObjects.h`).
    public static let compGreaterThan: AEFourCC = ">   "
    /// Comparison operator: greater than or equal (`kAEGreaterThanEquals = '>=  '`, `AEObjects.h`).
    public static let compGreaterThanEquals: AEFourCC = ">=  "
    /// Comparison operator: less than (`kAELessThan = '<   '`, `AEObjects.h`).
    public static let compLessThan: AEFourCC = "<   "
    /// Comparison operator: less than or equal (`kAELessThanEquals = '<=  '`, `AEObjects.h`).
    public static let compLessThanEquals: AEFourCC = "<=  "
    /// Comparison operator: begins with (`kAEBeginsWith = 'bgwt'`, `AEObjects.h`).
    public static let compBeginsWith: AEFourCC = "bgwt"
    /// Comparison operator: ends with (`kAEEndsWith = 'ends'`, `AEObjects.h`).
    public static let compEndsWith: AEFourCC = "ends"
    /// Comparison operator: contains (`kAEContains = 'cont'`, `AEObjects.h`).
    public static let compContains: AEFourCC = "cont"

    /// Logical operator: AND (`kAEAND = 'AND '`, `AEObjects.h`).
    public static let logicalAND: AEFourCC = "AND "
    /// Logical operator: OR (`kAEOR = 'OR  '`, `AEObjects.h`).
    public static let logicalOR: AEFourCC = "OR  "
    /// Logical operator: NOT (`kAENOT = 'NOT '`, `AEObjects.h`).
    public static let logicalNOT: AEFourCC = "NOT "

    /// Miscellaneous Standards suite (`kAEMiscStandards = 'misc'`, `AERegistry.h`).
    public static let classMiscStandards: AEFourCC = "misc"
    /// Activate application event (`kAEActivate = 'actv'`, class `'misc'`, `AERegistry.h`).
    public static let eventActivate: AEFourCC = "actv"
    /// Set Data value parameter (`keyAEData = 'data'`, `AppleEvents.h`).
    public static let keyAEData: AEFourCC = "data"
    /// The class of every item, whatever its kind (`cObject = 'cobj'`, `AEObjects.h`).
    public static let classItem: AEFourCC = "cobj"
    /// Count Elements class parameter (`keyAEObjectClass = 'kocl'`, `AERegistry.h`).
    public static let keyAEObjectClass: AEFourCC = "kocl"

    // MARK: Special Identifiers

    /// Classic Finder creator signature (`'MACS'`).
    public static let finderSignature: AEFourCC = "MACS"
    /// Any transaction sentinel (`kAnyTransactionID = 0`, `AEDataModel.h`).
    public static let anyTransactionID: Int32 = 0
}

// MARK: - Record Field & Object Specifier

/// A single keyword-value entry inside an Apple Event record (`'reco'`), attribute section,
/// or parameter section (*Inside Macintosh: Interapplication Communication*, Ch. 3–4; `AEDataModel.h`).
public struct AERecordField: Equatable, Sendable {
    /// 4-byte keyword (`AEKeyword`, e.g. `'----'`, `'errn'`, `'errs'`, `'want'`).
    public let keyword: AEFourCC
    /// Typed descriptor value associated with `keyword`.
    public let value: AEDesc

    /// Create a keyword-value descriptor entry.
    public init(keyword: AEFourCC, value: AEDesc) {
        self.keyword = keyword
        self.value = value
    }
}

/// An Apple Event Object Specifier Record (`typeObjectSpecifier = 'obj '`) representing a
/// reference to an application object or property (*Inside Macintosh: Interapplication
/// Communication*, Ch. 6 "Resolving and Creating Object Specifier Records"; `AEObjects.h`).
///
/// On the wire, an `'obj '` descriptor is encoded as a 4-field record with keywords
/// `'want'` (`typeType`), `'from'` (`typeNull` for the application root or a nested `'obj '`),
/// `'form'` (`typeEnumerated`), and `'seld'` (key data).
public struct AEObjectSpecifier: Equatable, Sendable {
    /// Desired object class (`keyAEDesiredClass = 'want'`, e.g. `'cwin'`, `'prop'`, `'cobj'`).
    public let desiredClass: AEFourCC
    /// Container object (`keyAEContainer = 'from'`; `.null` designates the target application root).
    public let container: AEDesc
    /// Key form (`keyAEKeyForm = 'form'`, e.g. `'indx'`, `'name'`, `'prop'`, `'ID  '`).
    public let keyForm: AEFourCC
    /// Key data (`keyAEKeyData = 'seld'`, e.g. `.int32(1)`, `.text("Macintosh HD")`, `.type("pnam")`).
    public let keyData: AEDesc

    /// Create an object specifier record.
    public init(
        desiredClass: AEFourCC,
        container: AEDesc = .null,
        keyForm: AEFourCC,
        keyData: AEDesc
    ) {
        self.desiredClass = desiredClass
        self.container = container
        self.keyForm = keyForm
        self.keyData = keyData
    }

    /// Convenience builder for a property specifier (`want='prop'`, `form='prop'`, `seld=.type(propertyID)`).
    public static func property(_ propertyID: AEFourCC, of container: AEDesc = .null) -> AEObjectSpecifier {
        AEObjectSpecifier(
            desiredClass: "prop",
            container: container,
            keyForm: AEConstants.formPropertyID,
            keyData: .type(propertyID)
        )
    }

    /// Convenience builder for a 1-based indexed element specifier (`form='indx'`, `seld=.int32(index)`).
    public static func element(_ elementClass: AEFourCC, index: Int32, of container: AEDesc = .null) -> AEObjectSpecifier {
        AEObjectSpecifier(
            desiredClass: elementClass,
            container: container,
            keyForm: AEConstants.formAbsolutePosition,
            keyData: .int32(index)
        )
    }

    /// Convenience builder for a named element specifier (`form='name'`, `seld=.text(name)`).
    public static func element(_ elementClass: AEFourCC, named name: String, of container: AEDesc = .null) -> AEObjectSpecifier {
        AEObjectSpecifier(
            desiredClass: elementClass,
            container: container,
            keyForm: AEConstants.formName,
            keyData: .text(name)
        )
    }
}

// MARK: - Apple Event ('aevt')

/// A Classic Mac OS Apple Event (`typeAppleEvent = 'aevt'`) combining routing header fields,
/// event attributes, and keyword parameters (*Inside Macintosh: Interapplication Communication*,
/// Ch. 3–5; `AEDataModel.h`, `AppleEvents.h`).
///
/// Wire layouts:
/// - **Classic Mac OS PPC wire format** (System 7.6.1/8.1/9.2.2 `PACK 8` `FUN_00004f3c`,
///   `scod -16463` `0x7090`/`FUN_000058be`): transmitted over PPC as a 12-byte `PPCWrite`
///   block (`blockCreator = eventClass`, `blockType = eventID`, `userData = 0`) whose payload
///   is a 36-byte `HighLevelEventMsg` (`userRefCon = returnID`) followed by the Classic wire
///   `'aevt'` body (`'aevt'`, `0x00010001`, optional attributes, `';;;;'`, optional parameters —
///   or 0 bytes for empty events).
/// - **Carbon / macOS flattened format** (`CarbonLib` `AEFlattenDesc @ 0x1007a3f4`): 16-byte
///   `'dle2'` header + 136-byte (`0x88`) `AEEventRecord` header + attributes + `';;;;'` + parameters.
public struct AppleEvent: Equatable, Sendable {
    /// 4-byte event class (`keyEventClassAttr = 'evcl'`, e.g. `'aevt'`, `'core'`, `'fndr'`, `'ascr'`).
    public let eventClass: AEFourCC
    /// 4-byte event identifier (`keyEventIDAttr = 'evid'`, e.g. `'oapp'`, `'quit'`, `'rest'`, `'gdte'`).
    public let eventID: AEFourCC
    /// 16-bit return ID correlating replies with requests (`keyReturnIDAttr = 'rtid'`).
    public let returnID: UInt16
    /// 32-bit transaction ID (`keyTransactionIDAttr = 'tran'`; `0` = `kAnyTransactionID`).
    public let transactionID: Int32
    /// Event attributes (e.g. `'addr'`, `'inte'`, `'repq'`, `'from'`, `'timo'`).
    public let attributes: [AERecordField]
    /// Event parameters (e.g. direct object `'----'`, reply error `'errn'`/`'errs'`).
    public let parameters: [AERecordField]

    /// Create an Apple Event with explicit class, ID, correlation IDs, attributes, and parameters.
    public init(
        eventClass: AEFourCC,
        eventID: AEFourCC,
        returnID: UInt16 = 1,
        transactionID: Int32 = AEConstants.anyTransactionID,
        attributes: [AERecordField] = [],
        parameters: [AERecordField] = []
    ) {
        self.eventClass = eventClass
        self.eventID = eventID
        self.returnID = returnID
        self.transactionID = transactionID
        self.attributes = attributes
        self.parameters = parameters
    }

    // MARK: Parameter & Attribute Lookups

    /// Look up the first parameter matching `keyword`.
    public func parameter(for keyword: AEFourCC) -> AEDesc? {
        parameters.first(where: { $0.keyword == keyword })?.value
    }

    /// Look up the first attribute matching `keyword`.
    public func attribute(for keyword: AEFourCC) -> AEDesc? {
        attributes.first(where: { $0.keyword == keyword })?.value
    }

    /// The direct object parameter (`keyDirectObject = '----'`), if present.
    public var directObject: AEDesc? {
        parameter(for: AEConstants.keyDirectObject)
    }

    /// Reply OSStatus / OSErr error number (`keyErrorNumber = 'errn'`), if present (`AppleEvents.h`).
    public var errorNumber: Int32? {
        switch parameter(for: AEConstants.keyErrorNumber) {
        case .int32(let n): return n
        case .int16(let n): return Int32(n)
        case .uint32(let n): return Int32(bitPattern: n)
        default: return nil
        }
    }

    /// Reply error message string (`keyErrorString = 'errs'`), if present (`AppleEvents.h`).
    public var errorString: String? {
        parameter(for: AEConstants.keyErrorString)?.textValue
    }

    /// Target address attribute (`keyAddressAttr = 'addr'`), if present.
    public var targetAddress: AEDesc? {
        attribute(for: AEConstants.keyAddressAttr)
    }

    /// True if this event is a standard Apple Event reply (`'aevt'`/`'ansr'`).
    public var isReply: Bool {
        eventClass == AEConstants.classRequired && eventID == AEConstants.eventAnswer
    }

    // MARK: Built-in Suite Factory Methods

    /// Required Suite: Open Application (`'aevt'` / `'oapp'`, *Inside Macintosh: IAC* Ch. 4 p. 4-11).
    public static func openApplication(returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventOpenApplication,
            returnID: returnID
        )
    }

    /// Required Suite: Open Documents (`'aevt'` / `'odoc'`, *Inside Macintosh: IAC* Ch. 4 p. 4-12).
    /// Passes a `'list'` of descriptor references (typically `'alis'` alias records or `'TEXT'` paths)
    /// as the direct object (`'----'`).
    public static func openDocuments(_ items: [AEDesc], returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventOpenDocuments,
            returnID: returnID,
            parameters: [AERecordField(keyword: AEConstants.keyDirectObject, value: .list(items))]
        )
    }

    /// Required Suite: Quit Application (`'aevt'` / `'quit'`, *Inside Macintosh: IAC* Ch. 4 p. 4-13).
    /// Optional `saving` parameter (`'savo'`): `'yes '`, `'no  '`, or `'ask '`.
    public static func quitApplication(saving: AEFourCC? = nil, returnID: UInt16 = 1) -> AppleEvent {
        var params: [AERecordField] = []
        if let saving {
            params.append(AERecordField(keyword: "savo", value: .enumerated(saving)))
        }
        return AppleEvent(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventQuitApplication,
            returnID: returnID,
            parameters: params
        )
    }

    /// Finder Suite: Restart the remote Classic Mac (`'fndr'` / `'rest'`, target Finder `'MACS'`).
    public static func restart(returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classFinder,
            eventID: AEConstants.eventRestart,
            returnID: returnID
        )
    }

    /// Finder Suite: Shut Down the remote Classic Mac (`'fndr'` / `'shut'`, target Finder `'MACS'`).
    public static func shutDown(returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classFinder,
            eventID: AEConstants.eventShutDown,
            returnID: returnID
        )
    }

    /// Finder Suite: Put the remote Classic Mac to Sleep (`'fndr'` / `'snoz'`, target Finder `'MACS'`;
    /// verified from System 7.6.1 `Finder Scripting Extension` `'aete'` resource ID `0`).
    public static func sleep(returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classFinder,
            eventID: AEConstants.eventSleep,
            returnID: returnID
        )
    }

    /// Finder Suite: Empty the Trash (`'fndr'` / `'empt'`, target Finder `'MACS'`).
    public static func emptyTrash(returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classFinder,
            eventID: AEConstants.eventEmptyTrash,
            returnID: returnID
        )
    }

    /// Core Suite: Get Data (`'core'` / `'getd'`, *Inside Macintosh: IAC* Ch. 6) for an object specifier.
    public static func getData(
        of object: AEObjectSpecifier,
        requestedType: AEFourCC? = nil,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        var params: [AERecordField] = [
            AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(object))
        ]
        if let requestedType {
            params.append(AERecordField(keyword: "rtyp", value: .type(requestedType)))
        }
        return AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventGetData,
            returnID: returnID,
            parameters: params
        )
    }

    /// AppleScript Suite: Get AETE dynamic scripting terminology (`'ascr'` / `'gdte'`,
    /// *Inside Macintosh: IAC* Ch. 8; `ASRegistry.h`).
    /// Direct parameter (`'----'`) is the `'shor'` (`SInt16`) script/language code (`0` = English).
    public static func getAETE(languageCode: Int16 = 0, returnID: UInt16 = 1) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classAppleScript,
            eventID: AEConstants.eventGetAETE,
            returnID: returnID,
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: .int16(languageCode))
            ]
        )
    }

    /// Standard Additions Clipboard Commands: `the clipboard` (`'Jons'` / `'gClp'`; verified in
    /// Apple `StandardAdditions.sdef` under suite `'syso'`).
    ///
    /// - Parameters:
    ///   - requestedType: Optional `'rtyp'` (`typeType`) requesting a specific Scrap Manager flavor
    ///     such as `'TEXT'` (`AEConstants.typeChar`) or `'PICT'` (`AEConstants.typePICT`).
    ///   - returnID: Apple Event return correlation ID.
    public static func getClipboard(
        as requestedType: AEFourCC? = nil,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        var params: [AERecordField] = []
        if let requestedType {
            params.append(AERecordField(keyword: AEConstants.keyRequestedType, value: .type(requestedType)))
        }
        return AppleEvent(
            eventClass: AEConstants.classClipboardCommands,
            eventID: AEConstants.eventGetClipboard,
            returnID: returnID,
            parameters: params
        )
    }

    /// Standard Additions Clipboard Commands: `set the clipboard to` (`'Jons'` / `'pClp'`; verified
    /// in Apple `StandardAdditions.sdef` under suite `'syso'`).
    ///
    /// - Parameters:
    ///   - value: Direct object (`'----'`) placed on the remote Mac's Scrap Manager (e.g., `.text(...)`
    ///     with CR line endings or `.pict(...)`).
    ///   - returnID: Apple Event return correlation ID.
    public static func setClipboard(
        to value: AEDesc,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classClipboardCommands,
            eventID: AEConstants.eventSetClipboard,
            returnID: returnID,
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: value)
            ]
        )
    }

    /// Standard Additions Clipboard Commands: `clipboard info` (`'Jons'` / `'iClp'`; verified in
    /// Apple `StandardAdditions.sdef` under suite `'syso'`).
    ///
    /// Returns a `'list'` of 2-element `'list'`s `[{typeType, typeLongInteger}, ...]` describing
    /// each flavor and byte count currently on the remote Mac's clipboard.
    public static func clipboardInfo(
        for flavorType: AEFourCC? = nil,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        var params: [AERecordField] = []
        if let flavorType {
            params.append(AERecordField(keyword: AEConstants.keyClipboardInfoFor, value: .type(flavorType)))
        }
        return AppleEvent(
            eventClass: AEConstants.classClipboardCommands,
            eventID: AEConstants.eventClipboardInfo,
            returnID: returnID,
            parameters: params
        )
    }

    /// Core Suite fallback for System 7.5–8.1 hosts without Standard Additions: `get clipboard`
    /// (`'core'` / `'getd'` on application property `pClipboard = 'pcli'`, `AERegistry.h:452`,
    /// `AppleScript.bin @ 0xb7e4a`).
    public static func getClipboardProperty(
        requestedType: AEFourCC? = nil,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        getData(
            of: .property(AEConstants.propClipboard),
            requestedType: requestedType,
            returnID: returnID
        )
    }

    /// Core Suite fallback for System 7.5–8.1 hosts without Standard Additions: `set clipboard to`
    /// (`'core'` / `'setd'` on application property `pClipboard = 'pcli'` with `'data'` parameter,
    /// `AERegistry.h:452`, `AppleEvents.h`).
    public static func setClipboardProperty(
        to value: AEDesc,
        returnID: UInt16 = 1
    ) -> AppleEvent {
        AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventSetData,
            returnID: returnID,
            parameters: [
                AERecordField(
                    keyword: AEConstants.keyDirectObject,
                    value: .objectSpecifier(.property(AEConstants.propClipboard))
                ),
                AERecordField(keyword: AEConstants.keyAEData, value: value),
            ]
        )
    }

    /// Build a standard Apple Event reply (`'aevt'` / `'ansr'`) echoing `returnID` and `transactionID`,
    /// optionally carrying a direct object, error number (`'errn'`), and error string (`'errs'`).
    public static func reply(
        to request: AppleEvent,
        directObject: AEDesc? = nil,
        errorNumber: Int32? = nil,
        errorString: String? = nil,
        extraParameters: [AERecordField] = []
    ) -> AppleEvent {
        var params: [AERecordField] = []
        if let directObject {
            params.append(AERecordField(keyword: AEConstants.keyDirectObject, value: directObject))
        }
        if let errorNumber {
            params.append(AERecordField(keyword: AEConstants.keyErrorNumber, value: .int32(errorNumber)))
        }
        if let errorString {
            params.append(AERecordField(keyword: AEConstants.keyErrorString, value: .text(errorString)))
        }
        params.append(contentsOf: extraParameters)
        return AppleEvent(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventAnswer,
            returnID: request.returnID,
            transactionID: request.transactionID,
            parameters: params
        )
    }
}

// MARK: - AEDesc Enum

/// Strongly-typed Swift model of an Apple Event Manager descriptor (`AEDesc`,
/// *Inside Macintosh: Interapplication Communication*, Ch. 3–6; `AEDataModel.h`).
///
/// Every standard scalar, text, container (`'list'`, `'reco'`, `'obj '`), Apple Event
/// (`'aevt'`), and `'aete'` scripting resource type is modeled natively, while unknown
/// or application-private descriptor types round-trip losslessly via `.raw(type:data:)`.
public indirect enum AEDesc: Equatable, Sendable {
    /// Empty null descriptor (`'null'`).
    case null
    /// Boolean value (`'bool'`, 1 byte `0x00`/`0x01`; also decodes `'true'`/`'fals'`).
    case boolean(Bool)
    /// Signed 16-bit big-endian integer (`'shor'`).
    case int16(Int16)
    /// Unsigned 16-bit big-endian integer (`'ushr'`).
    case uint16(UInt16)
    /// Signed 32-bit big-endian integer (`'long'`).
    case int32(Int32)
    /// Unsigned 32-bit big-endian integer (`'magn'`).
    case uint32(UInt32)
    /// Signed 64-bit big-endian integer (`'comp'`).
    case int64(Int64)
    /// Unsigned 64-bit big-endian integer (`'ucom'`).
    case uint64(UInt64)
    /// 32-bit IEEE 754 big-endian floating-point number (`'sing'`).
    case float32(Float)
    /// 64-bit IEEE 754 big-endian floating-point number (`'doub'`).
    case float64(Double)
    /// Classic Mac OS MacRoman string (`'TEXT'`).
    case text(String)
    /// UTF-16 big-endian Unicode string (`'utxt'`).
    case unicodeText(String)
    /// UTF-8 Unicode string (`'utf8'`).
    case utf8Text(String)
    /// 4-byte descriptor type code (`'type'`).
    case type(AEFourCC)
    /// 4-byte enumeration constant (`'enum'`).
    case enumerated(AEFourCC)
    /// 4-byte keyword (`'keyw'`).
    case keyword(AEFourCC)
    /// 4-byte application creator signature (`'sign'`).
    case signature(AEFourCC)
    /// 8-byte Classic Mac OS Process Serial Number (`'psn '`).
    case psn(high: UInt32, low: UInt32)
    /// Classic Mac OS Alias Manager record (`'alis'`).
    case alias(Data)
    /// Raw `'aete'` Apple Event Terminology Extension binary blob (`'aete'`).
    case aete(Data)
    /// Ordered descriptor list (`'list'`).
    case list([AEDesc])
    /// Keyword-value descriptor record (`'reco'`).
    case record([AERecordField])
    /// Object specifier record (`'obj '`).
    case objectSpecifier(AEObjectSpecifier)
    /// Nested or top-level Apple Event (`'aevt'`).
    case appleEvent(AppleEvent)
    /// Uninterpreted descriptor of arbitrary type for lossless round-trip.
    case raw(type: AEFourCC, data: Data)

    /// Convenience constructor for a Classic Mac OS QuickDraw Picture (`'PICT'`) descriptor.
    public static func pict(_ data: Data) -> AEDesc {
        .raw(type: AEConstants.typePICT, data: data)
    }

    /// Raw QuickDraw Picture (`'PICT'`) bytes when this descriptor has type `'PICT'`.
    public var pictData: Data? {
        if case .raw(let type, let data) = self, type == AEConstants.typePICT {
            return data
        }
        return nil
    }

    /// Wire `DescType` four-character code for this descriptor.
    public var descriptorType: AEFourCC {
        switch self {
        case .null: return AEConstants.typeNull
        case .boolean: return AEConstants.typeBoolean
        case .int16: return AEConstants.typeSInt16
        case .uint16: return AEConstants.typeUInt16
        case .int32: return AEConstants.typeSInt32
        case .uint32: return AEConstants.typeUInt32
        case .int64: return AEConstants.typeSInt64
        case .uint64: return AEConstants.typeUInt64
        case .float32: return AEConstants.typeIEEE32
        case .float64: return AEConstants.typeIEEE64
        case .text: return AEConstants.typeChar
        case .unicodeText: return AEConstants.typeUnicodeText
        case .utf8Text: return AEConstants.typeUTF8Text
        case .type: return AEConstants.typeType
        case .enumerated: return AEConstants.typeEnumerated
        case .keyword: return AEConstants.typeKeyword
        case .signature: return AEConstants.typeApplSignature
        case .psn: return AEConstants.typeProcessSerialNumber
        case .alias: return AEConstants.typeAlias
        case .aete: return AEConstants.typeAETE
        case .list: return AEConstants.typeAEList
        case .record: return AEConstants.typeAERecord
        case .objectSpecifier: return AEConstants.typeObjectSpecifier
        case .appleEvent: return AEConstants.typeAppleEvent
        case .raw(let t, _): return t
        }
    }

    /// The characters of a text descriptor of any kind, without styles, or `nil` for anything else.
    public var textValue: String? {
        switch self {
        case .text(let text), .unicodeText(let text), .utf8Text(let text):
            return text
        case .raw(type: AEConstants.typeIntlText, let data):
            guard data.count >= 4 else { return nil }
            let scriptCode = data.prefix(2).reduce(0) { $0 << 8 | UInt16($1) }
            let script = MacScriptEncoding.allCases.first { UInt16($0.scriptCode) == scriptCode } ?? .macRoman
            return script.decodeLossy(data.dropFirst(4))
        case .raw(type: AEConstants.typeStyledTextRecord, let data):
            let text = try? AEDescCodec.decodeCoercedRecordFields(data).first { $0.keyword == AEConstants.keyAEText }?.value
            // Styled text inside styled text means nothing, and following it could use up the stack.
            if case .raw(type: AEConstants.typeStyledTextRecord, _)? = text { return nil }
            return text?.textValue
        default:
            return nil
        }
    }

    /// Concise human-readable description suitable for CLI output and Platinum inspector tables.
    public var displayString: String {
        switch self {
        case .null:
            return "null"
        case .boolean(let b):
            return b ? "true" : "false"
        case .int16(let v):
            return "\(v)"
        case .uint16(let v):
            return "\(v)"
        case .int32(let v):
            return "\(v)"
        case .uint32(let v):
            return "\(v)"
        case .int64(let v):
            return "\(v)"
        case .uint64(let v):
            return "\(v)"
        case .float32(let v):
            return "\(v)"
        case .float64(let v):
            return "\(v)"
        case .text(let s), .unicodeText(let s), .utf8Text(let s):
            return "\"\(s)\""
        case .type(let c), .enumerated(let c), .keyword(let c), .signature(let c):
            return c.quotedDescription
        case .psn(let high, let low):
            return "PSN(\(high):\(low))"
        case .alias(let d):
            return "alias(\(d.count) bytes)"
        case .aete(let d):
            return "aete(\(d.count) bytes)"
        case .list(let items):
            return "[\(items.map(\.displayString).joined(separator: ", "))]"
        case .record(let fields):
            let inner = fields.map { "\($0.keyword.quotedDescription): \($0.value.displayString)" }.joined(separator: ", ")
            return "{\(inner)}"
        case .objectSpecifier(let spec):
            return "obj(want: \(spec.desiredClass.quotedDescription), form: \(spec.keyForm.quotedDescription), seld: \(spec.keyData.displayString), from: \(spec.container.displayString))"
        case .appleEvent(let ev):
            return "aevt(\(ev.eventClass.quotedDescription)/\(ev.eventID.quotedDescription), rtid=\(ev.returnID), params=\(ev.parameters.count))"
        case .raw(let type, let data):
            return "\(type.quotedDescription)(\(data.count) bytes)"
        }
    }
}
