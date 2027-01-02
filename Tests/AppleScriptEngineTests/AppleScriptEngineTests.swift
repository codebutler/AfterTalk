// AppleScriptEngineTests.swift
// AppleScriptEngineTests
//
// Comprehensive unit tests covering AppleScriptLexer, AppleScriptSyntaxHighlighter,
// AppleScriptParser, AppleScriptTermResolver, nested 'obj ' / 'test' / 'rang' wire
// encoding, AppleScriptValue, and AppleScriptInterpreter with mock PPC/AE round-trips.

import Foundation
import Testing
import AppleTalkCore
import PPCToolbox
import TestSupport
@testable import AppleScriptEngine

// MARK: - Mock Program Linking Transport

private actor MockAppleScriptTransport: AppleScriptSessionTransport {
    var dictionariesByApp: [String: [AETEDictionary]] = [:]
    var sentEvents: [(target: AppleScriptTargetSpec, event: PPCToolbox.AppleEvent)] = []
    var fetchCount: Int = 0
    var closedCount: Int = 0
    var replyHandler: (@Sendable (AppleScriptTargetSpec, PPCToolbox.AppleEvent) -> PPCToolbox.AppleEvent?)?

    func setDictionaries(_ dicts: [AETEDictionary], forApp app: String) {
        dictionariesByApp[app.lowercased()] = dicts
    }

    func setReplyHandler(_ handler: @escaping @Sendable (AppleScriptTargetSpec, PPCToolbox.AppleEvent) -> PPCToolbox.AppleEvent?) {
        replyHandler = handler
    }

    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] {
        fetchCount += 1
        return dictionariesByApp[target.application.lowercased()] ?? []
    }

    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to target: AppleScriptTargetSpec,
        expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        sentEvents.append((target: target, event: event))
        guard expectReply else { return nil }
        if let handler = replyHandler {
            return handler(target, event)
        }
        return PPCToolbox.AppleEvent.reply(to: event, directObject: .null)
    }

    func closeAll() async {
        closedCount += 1
    }

    func snapshotSentEvents() -> [(target: AppleScriptTargetSpec, event: PPCToolbox.AppleEvent)] {
        sentEvents
    }
}

@Suite("AppleScriptEngine Tests")
struct AppleScriptEngineTests {

    // MARK: - Lexer & Syntax Highlighter Tests

    @Test("Syntax highlighter covers full UTF-8 range without gaps and classifies all token kinds")
    func syntaxHighlighterClassification() {
        let script = """
        -- Query Classic Mac Finder
        (* Nested (* block *) comment *)
        tell application "Finder" of machine "Power Mac G4"
            set diskNames to name of every disk
            set totalCount to 42 + 3.14
            if totalCount ≠ 0 then
                log "Startup: " & (name of startup disk)
            end if
        end tell
        """
        let tokens = AppleScriptSyntaxHighlighter.tokenize(script, dictionaries: [PPCBuiltinDictionaries.finder])
        #expect(!tokens.isEmpty)

        // Verify contiguous non-overlapping coverage of 0..<utf8.count
        var expectedStart = 0
        for tok in tokens {
            #expect(tok.utf8Range.lowerBound == expectedStart)
            #expect(tok.utf8Range.upperBound > tok.utf8Range.lowerBound)
            expectedStart = tok.utf8Range.upperBound
        }
        #expect(expectedStart == script.utf8.count)

        func slice(_ tok: AppleScriptHighlightToken) -> String {
            let utf8 = script.utf8
            let s = utf8.index(utf8.startIndex, offsetBy: tok.utf8Range.lowerBound)
            let e = utf8.index(utf8.startIndex, offsetBy: tok.utf8Range.upperBound)
            return String(decoding: utf8[s..<e], as: UTF8.self)
        }

        let byText: [(String, AppleScriptHighlightKind, Bool)] = tokens.map { (slice($0), $0.kind, $0.isBold) }
        #expect(byText.contains { $0.0 == "-- Query Classic Mac Finder" && $0.1 == .comment })
        #expect(byText.contains { $0.0 == "(* Nested (* block *) comment *)" && $0.1 == .comment })
        #expect(byText.contains { $0.0 == "tell" && $0.1 == .keyword && $0.2 == true })
        #expect(byText.contains { $0.0 == "application" && $0.1 == .dictionaryTerm })
        #expect(byText.contains { $0.0 == "\"Finder\"" && $0.1 == .string })
        #expect(byText.contains { $0.0 == "diskNames" && $0.1 == .identifier })
        #expect(byText.contains { $0.0 == "startup disk" && $0.1 == .dictionaryTerm })
        #expect(byText.contains { $0.0 == "42" && $0.1 == .number })
        #expect(byText.contains { $0.0 == "3.14" && $0.1 == .number })
        #expect(byText.contains { $0.0 == "≠" && $0.1 == .operatorPunctuation })
    }

    @Test("Syntax highlighter handles incomplete edits gracefully without crashing")
    func syntaxHighlighterFaultTolerance() {
        let incomplete = """
        (* unclosed comment
        tell application "unterminated
        """
        let tokens = AppleScriptSyntaxHighlighter.tokenize(incomplete)
        #expect(!tokens.isEmpty)
        #expect(tokens.first?.utf8Range.lowerBound == 0)
        #expect(tokens.last?.utf8Range.upperBound == incomplete.utf8.count)
        #expect(tokens.first?.kind == .comment)
    }

    @Test("Syntax highlighter highlights custom live 'aete' commands and multi-word terms")
    func syntaxHighlighterLiveAETE() {
        let customDict = AETEDictionary(suites: [
            AETESuite(
                name: "Laser Suite",
                suiteID: "lasr",
                events: [
                    AETEEvent(name: "spool job", eventClass: "lasr", eventID: "spol"),
                    AETEEvent(name: "calibrate", eventClass: "lasr", eventID: "calb"),
                ]
            )
        ])
        let script = "spool job \"Poster.ps\"\ncalibrate"
        let tokens = AppleScriptSyntaxHighlighter.tokenize(script, dictionaries: [customDict])
        let utf8 = script.utf8
        let dictTerms = tokens.filter { $0.kind == .dictionaryTerm }.map { tok -> String in
            let s = utf8.index(utf8.startIndex, offsetBy: tok.utf8Range.lowerBound)
            let e = utf8.index(utf8.startIndex, offsetBy: tok.utf8Range.upperBound)
            return String(decoding: utf8[s..<e], as: UTF8.self)
        }
        #expect(dictTerms.contains("spool job"))
        #expect(dictTerms.contains("calibrate"))
    }

    @Test("Lexer handles line continuation ¬ and reports accurate error locations")
    func lexerContinuationsAndErrors() throws {
        let continued = "set x to 10 + ¬\n  20"
        let result = try AppleScriptParser.parse(continued)
        #expect(result.statements.count == 1)

        let bad = "set x to 1\nset s to \"unterminated"
        let check = AppleScriptParser.checkSyntax(bad)
        guard case .failure(let err) = check else {
            Issue.record("Expected syntax error for unterminated string")
            return
        }
        #expect(err.location?.line == 2)
    }

    // MARK: - Core Language Interpreter Tests

    @Test("Arithmetic, precedence, comparisons, boolean logic, and string concatenation")
    func coreExpressionsAndOperators() async throws {
        let script = """
        set a to 2 + 3 * 4 ^ 2
        set b to (17 div 5) + (17 mod 5)
        set greeting to "Mac OS " & 9 & "." & 2
        set ok to (a = 50) and (b = 5) and (greeting starts with "mac os") and (greeting ends with "9.2") and (greeting contains "OS 9") and (not (a ≠ 50))
        return {a, b, greeting, ok}
        """
        let res = try await AppleScriptInterpreter.run(script)
        #expect(res.value == .list([.real(50.0), .integer(5), .string("Mac OS 9.2"), .boolean(true)]))
        #expect(res.formattedResult == "{50.0, 5, \"Mac OS 9.2\", true}")
    }

    @Test("Lists, records, 1-based indexing, copy value semantics, and coercions")
    func listsRecordsAndCoercions() async throws {
        let script = """
        set nums to {10, 20, 30, 40}
        copy nums to numsCopy
        set item 2 of numsCopy to 99
        set info to {host:"Quadra 800", os:7.6}
        set sub to items 2 thru 3 of nums
        set lastNum to last item of nums
        set hostName to info's host
        set len to count of nums
        set strNum to (42 as string)
        return {item 2 of nums, item 2 of numsCopy, sub, lastNum, hostName, len, strNum}
        """
        let res = try await AppleScriptInterpreter.run(script)
        #expect(res.value == .list([
            .integer(20),
            .integer(99),
            .list([.integer(20), .integer(30)]),
            .integer(40),
            .string("Quadra 800"),
            .integer(4),
            .string("42"),
        ]))
    }

    @Test("Control flow: if/else if/else, all repeat forms, exit repeat, try/on error, and log")
    func controlFlowAndErrorHandling() async throws {
        let script = """
        set total to 0
        repeat with i from 1 to 10 by 2
            set total to total + i
        end repeat

        set count3 to 0
        repeat 3 times
            set count3 to count3 + 1
        end repeat

        set w to 0
        repeat while w < 5
            set w to w + 1
            if w = 3 then exit repeat
        end repeat

        set itemsList to {"A", "B", "C"}
        set joined to ""
        repeat with x in itemsList
            set joined to joined & x
        end repeat

        set caughtNum to 0
        try
            error "boom" number 1234
        on error errMsg number errNum
            log errMsg
            set caughtNum to errNum
        end try

        set branch to ""
        if total < 10 then
            set branch to "small"
        else if total = 25 then
            set branch to "exact"
        else
            set branch to "large"
        end if

        return {total, count3, w, joined, caughtNum, branch}
        """
        let res = try await AppleScriptInterpreter.run(script)
        #expect(res.value == .list([
            .integer(25),
            .integer(3),
            .integer(3),
            .string("ABC"),
            .integer(1234),
            .string("exact"),
        ]))
        #expect(res.logs == ["boom"])
    }

    @Test("User-defined handlers with recursion and delay")
    func handlersAndDelay() async throws {
        let script = """
        on factorial(n)
            if n <= 1 then
                return 1
            end if
            return n * factorial(n - 1)
        end factorial

        delay 0.005
        return factorial(5)
        """
        let res = try await AppleScriptInterpreter.run(script)
        #expect(res.value == .integer(120))
    }

    // MARK: - Live `'aete'` Term Resolution & Object Specifier / Whose Tests

    @Test("Live 'aete' resolver overrides built-in codes and builds nested 'obj ' and 'test' specifiers")
    func termResolverAndWireCodecs() throws {
        let customFinder = AETEDictionary(suites: [
            AETESuite(
                name: "Finder Custom",
                suiteID: "fndr",
                events: [
                    AETEEvent(
                        name: "sleep",
                        eventClass: "fndr",
                        eventID: "snoz"
                    ),
                    AETEEvent(
                        name: "make alias",
                        eventClass: "fndr",
                        eventID: "mkal",
                        parameters: [
                            AETEParameter(name: "at", keyword: "insh", type: "insl")
                        ]
                    ),
                ],
                classes: [
                    AETEClass(
                        name: "disk",
                        classID: "cdis",
                        properties: [
                            AETEProperty(name: "disks", propertyID: "cdis", propertyClass: "cdis", flags: 0x0001),
                            AETEProperty(name: "capacity", propertyID: "capa", propertyClass: "comp"),
                        ]
                    )
                ]
            )
        ])
        let resolver = AppleScriptTermResolver(dictionaries: [customFinder])
        #expect(resolver.resolveVerb(named: "sleep")?.eventID == "snoz")
        #expect(resolver.resolveVerb(named: "make alias")?.eventID == "mkal")
        #expect(resolver.resolveClassCode(named: "disks") == "cdis")
        #expect(resolver.resolvePropertyCode(named: "capacity") == "capa")

        // Build and round-trip a 'cmpd' + 'logi' whose clause through AEDescCodec
        let exmn = PPCToolbox.AEDesc.raw(type: AEConstants.typeObjectBeingExamined, data: Data())
        let c1 = try resolver.makeComparisonDescriptor(
            object1: .objectSpecifier(.property("pnam", of: exmn)),
            operator: .contains,
            object2: .text("Read")
        )
        let c2 = try resolver.makeComparisonDescriptor(
            object1: .objectSpecifier(.property("pvis", of: exmn)),
            operator: .equal,
            object2: .boolean(true)
        )
        let andTest = try resolver.makeLogicalDescriptor(operator: AEConstants.logicalAND, terms: [c1, c2])
        let spec = resolver.makeTestSpecifier(desiredClass: "file", container: .null, testDescriptor: andTest)

        // Encode & decode via Classic PPC Apple Event wire format
        let getEvent = PPCToolbox.AppleEvent.getData(of: spec)
        let wireBytes = try AEDescCodec.encodeClassicPPCAppleEvent(getEvent, expectReply: true)
        let decoded = try AEDescCodec.decodeClassicPPCAppleEvent(wireBytes).event
        guard case .objectSpecifier(let decodedSpec) = decoded.directObject else {
            Issue.record("Expected decoded objectSpecifier in '----'")
            return
        }
        #expect(decodedSpec.desiredClass == "file")
        #expect(decodedSpec.keyForm == AEConstants.formTest)
        guard case .raw(let testType, let testData) = decodedSpec.keyData else {
            Issue.record("Expected 'logi' raw descriptor in test keyData")
            return
        }
        #expect(testType == AEConstants.typeLogicalDescriptor)
        let logiFields = try AEDescCodec.decodeCoercedRecordFields(testData)
        #expect(logiFields.first(where: { $0.keyword == AEConstants.keyAELogicalOperator })?.value == .enumerated(AEConstants.logicalAND))
        guard case .list(let terms) = logiFields.first(where: { $0.keyword == AEConstants.keyAELogicalTerms })?.value else {
            Issue.record("Expected 'term' list inside 'logi'")
            return
        }
        #expect(terms.count == 2)
    }

    // MARK: - End-to-End Mock PPC / Apple Event Interpreter Tests

    @Test("Tell block fetches live 'aete', builds nested 'obj ' specifiers, and decodes replies")
    func tellBlockEndToEndMockPPC() async throws {
        let transport = MockAppleScriptTransport()
        await transport.setDictionaries([PPCBuiltinDictionaries.finder], forApp: "Finder")
        await transport.setReplyHandler { _, event in
            if event.eventClass == AEConstants.classCore && event.eventID == AEConstants.eventGetData,
               case .objectSpecifier(let spec) = event.directObject {
                // `name of every disk`
                if spec.keyForm == AEConstants.formPropertyID,
                   spec.keyData == .type("pnam"),
                   case .objectSpecifier(let parent) = spec.container,
                   parent.desiredClass == "cdis",
                   parent.keyForm == AEConstants.formAbsolutePosition {
                    return PPCToolbox.AppleEvent.reply(to: event, directObject: .list([.text("Macintosh HD"), .text("Backup")]))
                }
                // `version`
                if spec.keyForm == AEConstants.formPropertyID && spec.keyData == .type("vers") {
                    return PPCToolbox.AppleEvent.reply(to: event, directObject: .text("9.2.2"))
                }
                // `name of file "ReadMe" of folder "Documents" of startup disk`
                if spec.keyForm == AEConstants.formPropertyID && spec.keyData == .type("pnam"),
                   case .objectSpecifier(let fileSpec) = spec.container,
                   fileSpec.desiredClass == "file",
                   fileSpec.keyForm == AEConstants.formName,
                   fileSpec.keyData == .text("ReadMe") {
                    return PPCToolbox.AppleEvent.reply(to: event, directObject: .text("ReadMe"))
                }
                // `name of files of startup disk whose name contains "Read"`
                if spec.keyForm == AEConstants.formPropertyID && spec.keyData == .type("pnam"),
                   case .objectSpecifier(let testSpec) = spec.container,
                   testSpec.keyForm == AEConstants.formTest {
                    return PPCToolbox.AppleEvent.reply(to: event, directObject: .list([.text("ReadMe"), .text("ReadFirst")]))
                }
            }
            if event.eventClass == AEConstants.classCore && event.eventID == AEConstants.eventCountElements {
                return PPCToolbox.AppleEvent.reply(to: event, directObject: .int32(2))
            }
            if event.eventClass == AEConstants.classCore && event.eventID == AEConstants.eventExists {
                return PPCToolbox.AppleEvent.reply(to: event, directObject: .boolean(true))
            }
            return PPCToolbox.AppleEvent.reply(to: event, directObject: .null)
        }

        let script = """
        tell application "Finder" of machine "Power Mac G4" of zone "Studio"
            set finderVer to version
            set diskList to name of every disk
            set diskCount to count disks
            set readmeName to name of file "ReadMe" of folder "Documents" of startup disk
            set matchingFiles to name of files of startup disk whose name contains "Read"
            set hasReadme to exists file "ReadMe" of startup disk
            empty trash
            quit saving no
            return {finderVer, diskList, diskCount, readmeName, matchingFiles, hasReadme}
        end tell
        """

        let res = try await AppleScriptInterpreter.run(script, transport: transport)
        #expect(res.value == .list([
            .string("9.2.2"),
            .list([.string("Macintosh HD"), .string("Backup")]),
            .integer(2),
            .string("ReadMe"),
            .list([.string("ReadMe"), .string("ReadFirst")]),
            .boolean(true),
        ]))

        let sent = await transport.snapshotSentEvents()
        #expect(sent.count == 8)
        // Verify target host & zone propagation
        #expect(sent[0].target.application == "Finder")
        #expect(sent[0].target.machine == "Power Mac G4")
        #expect(sent[0].target.zone == "Studio")
        // Verify `empty trash` -> 'fndr'/'empt'
        #expect(sent[6].event.eventClass == AEConstants.classFinder)
        #expect(sent[6].event.eventID == AEConstants.eventEmptyTrash)
        // Verify `quit saving no` -> 'aevt'/'quit' with 'savo' = 'enum'('no  ')
        #expect(sent[7].event.eventClass == AEConstants.classRequired)
        #expect(sent[7].event.eventID == AEConstants.eventQuitApplication)
        #expect(sent[7].event.parameter(for: "savo") == .enumerated("no  "))

        // Verify live 'aete' dictionary was fetched once and logged
        #expect(await transport.fetchCount == 1)
        #expect(res.eventLog.contains { $0.kind == .dictionaryLoaded })
        #expect(res.eventLog.contains { $0.kind == .appleEventSent })
        #expect(res.eventLog.contains { $0.kind == .appleEventReply })
    }

    @Test("Remote Apple Event error ('errn') can be caught by try / on error")
    func remoteAppleEventErrorCatchable() async throws {
        let transport = MockAppleScriptTransport()
        await transport.setReplyHandler { _, event in
            PPCToolbox.AppleEvent.reply(to: event, errorNumber: -1728, errorString: "Can't get disk 99.")
        }

        let script = """
        tell application "Finder" of machine "eppc://192.168.1.50:3031"
            try
                get name of disk 99
            on error msg number num
                return {num, msg contains "Can't get disk 99"}
            end try
        end tell
        """
        let res = try await AppleScriptInterpreter.run(script, transport: transport)
        #expect(res.value == .list([.integer(-1728), .boolean(true)]))
    }

    @Test("Cooperative cancellation stops an infinite repeat loop cleanly")
    func cooperativeCancellation() async {
        let task = Task {
            try await AppleScriptInterpreter.run("""
            set i to 0
            repeat
                set i to i + 1
                delay 0.01
            end repeat
            """)
        }
        try? await Task.sleep(for: .milliseconds(35))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancelled error")
        } catch let err as AppleScriptError {
            #expect(err == .cancelled)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // MARK: - Pretty-Printing & Dictionary Resolution Tests

    @Test("prettyAppleScriptDescription formats primitives, escaped strings, and empty collections")
    func prettyFormatPrimitivesAndEmptyCollections() {
        #expect(AppleScriptValue.null.prettyAppleScriptDescription() == "")
        #expect(AppleScriptValue.missingValue.prettyAppleScriptDescription() == "missing value")
        #expect(AppleScriptValue.boolean(true).prettyAppleScriptDescription() == "true")
        #expect(AppleScriptValue.boolean(false).prettyAppleScriptDescription() == "false")
        #expect(AppleScriptValue.integer(-42).prettyAppleScriptDescription() == "-42")
        #expect(AppleScriptValue.real(7.0).prettyAppleScriptDescription() == "7.0")
        #expect(AppleScriptValue.real(3.25).prettyAppleScriptDescription() == "3.25")
        #expect(AppleScriptValue.list([]).prettyAppleScriptDescription() == "{}")
        #expect(AppleScriptValue.record([]).prettyAppleScriptDescription() == "{}")

        // Escaped strings preserve quotes, backslashes, and control whitespace cleanly
        let escaped = AppleScriptValue.string("Say \"Hi\"\\path\nLine2\r\tTab")
        #expect(escaped.prettyAppleScriptDescription() == "\"Say \\\"Hi\\\"\\\\path\\nLine2\\r\\tTab\"")

        // Existing compact appleScriptDescription stays untouched for backwards compatibility
        let compactRec = AppleScriptValue.record([("x", .integer(1)), ("y", .integer(2))])
        #expect(compactRec.appleScriptDescription == "{x:1, y:2}")
        #expect(compactRec.prettyAppleScriptDescription() == "{x: 1, y: 2}")
    }

    @Test("prettyAppleScriptDescription keeps short primitive lists/records inline and expands long or nested ones")
    func prettyFormatInlineAndMultiLineExpansion() {
        let shortList = AppleScriptValue.list([.string("a"), .string("b")])
        #expect(shortList.prettyAppleScriptDescription() == "{\"a\", \"b\"}")

        let shortRecord = AppleScriptValue.record([("x", .integer(1)), ("y", .integer(2))])
        #expect(shortRecord.prettyAppleScriptDescription() == "{x: 1, y: 2}")

        // Exceeds maxInlineWidth -> expands cleanly with 2-space indent
        let longList = AppleScriptValue.list([
            .string("Macintosh HD"),
            .string("System Backup"),
            .string("Studio Archive"),
            .string("Classic Software"),
        ])
        let expectedLongList = """
        {
          "Macintosh HD",
          "System Backup",
          "Studio Archive",
          "Classic Software"
        }
        """
        #expect(longList.prettyAppleScriptDescription(maxInlineWidth: 48) == expectedLongList)

        // Deeply nested records-in-lists-in-records align every closing brace with its parent
        let nested = AppleScriptValue.record([
            ("host", .string("Power Mac G4")),
            ("volumes", .list([
                .record([
                    ("name", .string("Macintosh HD")),
                    ("tags", .list([.string("boot"), .string("os9")])),
                ]),
                .record([
                    ("name", .string("Data")),
                    ("capacity", .integer(8192)),
                ]),
            ])),
            ("online", .boolean(true)),
        ])
        let expectedNested = """
        {
          host: "Power Mac G4",
          volumes: {
            {
              name: "Macintosh HD",
              tags: {"boot", "os9"}
            },
            {name: "Data", capacity: 8192}
          },
          online: true
        }
        """
        #expect(nested.prettyAppleScriptDescription() == expectedNested)

        // Custom indentStep (4 spaces)
        let fourSpace = AppleScriptValue.record([
            ("items", .list([.integer(1), .integer(2)])),
        ])
        let expectedFourSpace = """
        {
            items: {1, 2}
        }
        """
        #expect(fourSpace.prettyAppleScriptDescription(indentStep: 4) == expectedFourSpace)
    }

    @Test("prettyAppleScriptDescription resolves built-in & live 'aete' classes, properties, enums, and object specifiers")
    func prettyFormatDictionaryAndObjectSpecifiers() throws {
        // Built-in Core/Finder specifier chain: folder "Control Panels" of folder "System Folder" of startup disk
        let startupDisk = AEObjectSpecifier.property("sdsk", of: .null)
        let sysFolder = AEObjectSpecifier.element("cfol", named: "System Folder", of: .objectSpecifier(startupDisk))
        let cpFolder = AEObjectSpecifier.element("cfol", named: "Control Panels", of: .objectSpecifier(sysFolder))

        #expect(cpFolder.prettyDescription() == "folder \"Control Panels\" of folder \"System Folder\" of startup disk")
        #expect(
            AppleScriptValue.objectSpecifier(cpFolder).prettyAppleScriptDescription()
                == "folder \"Control Panels\" of folder \"System Folder\" of startup disk"
        )
        // Type codes & enumerators resolve against built-ins
        #expect(AppleScriptValue.typeCode("cfol").prettyAppleScriptDescription() == "folder")
        #expect(AppleScriptValue.typeCode("pnam").prettyAppleScriptDescription() == "name")
        #expect(AppleScriptValue.enumerated("yes ").prettyAppleScriptDescription() == "yes")

        // Unknown codes fall back cleanly to classic chevron syntax
        #expect(AppleScriptValue.typeCode("zzz9").prettyAppleScriptDescription() == "«class zzz9»")
        #expect(AppleScriptValue.enumerated("zzz8").prettyAppleScriptDescription() == "«constant zzz8»")

        // Custom live 'aete' dictionary resolves app-specific classes, properties, and enumerators
        let customDict = AETEDictionary(suites: [
            AETESuite(
                name: "Spooler Suite",
                suiteID: "spol",
                classes: [
                    AETEClass(
                        name: "print job",
                        classID: "pjob",
                        properties: [
                            AETEProperty(name: "job title", propertyID: "pjnm", propertyClass: "TEXT"),
                        ]
                    ),
                ],
                enumerations: [
                    AETEEnumeration(
                        enumerationID: "qual",
                        enumerators: [
                            AETEEnumerator(name: "photo quality", enumeratorID: "phot"),
                        ]
                    ),
                ]
            ),
        ])

        let customJob = AEObjectSpecifier.element("pjob", named: "Poster.ps", of: .null)
        let customTitleProp = AEObjectSpecifier.property("pjnm", of: .objectSpecifier(customJob))

        // Without custom dictionary -> chevrons
        #expect(customTitleProp.prettyDescription() == "«property pjnm» of «class pjob» \"Poster.ps\"")
        #expect(AppleScriptValue.enumerated("phot").prettyAppleScriptDescription() == "«constant phot»")

        // With custom dictionary -> resolved English terms
        #expect(customTitleProp.prettyDescription(dictionary: customDict) == "job title of print job \"Poster.ps\"")
        #expect(AppleScriptValue.enumerated("phot").prettyAppleScriptDescription(dictionary: customDict) == "photo quality")

        // Raw 4CC record keys resolve to English property names via dictionary
        let rawKeyRec = AppleScriptValue.record([
            ("«class pjnm»", .string("Newsletter")),
            ("«class pnam»", .string("LaserWriter 8")),
        ])
        #expect(
            rawKeyRec.prettyAppleScriptDescription(dictionary: customDict)
                == "{job title: \"Newsletter\", name: \"LaserWriter 8\"}"
        )

        // Ordinal, range, and whose test specifiers format readably
        let resolver = AppleScriptTermResolver(dictionaries: [customDict])
        let everyDisk = try resolver.makeOrdinalSpecifier(className: "disk", ordinal: .every)
        #expect(everyDisk.prettyDescription(resolver: resolver) == "every disk")

        let exmn = PPCToolbox.AEDesc.raw(type: AEConstants.typeObjectBeingExamined, data: Data())
        let cmp = try resolver.makeComparisonDescriptor(
            object1: .objectSpecifier(.property("pnam", of: exmn)),
            operator: .contains,
            object2: .text("Read")
        )
        let testSpec = resolver.makeTestSpecifier(desiredClass: "file", container: .objectSpecifier(startupDisk), testDescriptor: cmp)
        #expect(testSpec.prettyDescription(resolver: resolver) == "every file whose name contains \"Read\" of startup disk")

        let rangeSpec = try resolver.makeRangeSpecifier(
            className: "file",
            startBoundary: .element("file", index: 1),
            stopBoundary: .element("file", index: 3),
            container: .objectSpecifier(startupDisk)
        )
        #expect(rangeSpec.prettyDescription(resolver: resolver) == "file 1 thru 3 of startup disk")
    }

    @Test("prettyAppleScriptDescription formats alias and raw descriptors readably")
    func prettyFormatAliasAndRawDescriptors() {
        #expect(AppleScriptValue.alias(Data()).prettyAppleScriptDescription() == "alias (0 bytes)")

        let smallAlias = Data([0x00, 0x01, 0xDE, 0xAD])
        #expect(AppleScriptValue.alias(smallAlias).prettyAppleScriptDescription() == "alias «data alis0001DEAD»")

        let largeAlias = Data(repeating: 0xAB, count: 142)
        #expect(AppleScriptValue.alias(largeAlias).prettyAppleScriptDescription() == "alias (142 bytes)")

        #expect(AppleScriptValue.raw(type: "utxt", data: Data()).prettyAppleScriptDescription() == "«data utxt (0 bytes)»")

        let smallRaw = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        #expect(AppleScriptValue.raw(type: "rdat", data: smallRaw).prettyAppleScriptDescription() == "«data rdat48656C6C6F»")

        let largeRaw = Data([
            0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
            0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
            0x90, 0xA0,
        ])
        #expect(
            AppleScriptValue.raw(type: "utxt", data: largeRaw).prettyAppleScriptDescription()
                == "«data utxt (18 bytes: 0123456789ABCDEF…)»"
        )
    }

    @Test("Interpreter execution result carries loaded dictionaries and pretty-formats multi-line event log replies")
    func interpreterPrettyResultAndEventLog() async throws {
        let transport = MockAppleScriptTransport()
        await transport.setDictionaries([PPCBuiltinDictionaries.finder], forApp: "Finder")
        await transport.setReplyHandler { _, event in
            let startupDisk = AEObjectSpecifier.property("sdsk", of: .null)
            let sysFolder = AEObjectSpecifier.element("cfol", named: "System Folder", of: .objectSpecifier(startupDisk))
            return PPCToolbox.AppleEvent.reply(
                to: event,
                directObject: .record([
                    AERecordField(keyword: "pnam", value: .text("Macintosh HD")),
                    AERecordField(keyword: "macs", value: .objectSpecifier(sysFolder)),
                    AERecordField(keyword: "capa", value: .int32(4096)),
                    AERecordField(keyword: "frsp", value: .int32(2048)),
                ])
            )
        }

        let res = try await AppleScriptInterpreter.run("""
        tell application "Finder" of machine "Power Mac G4"
            set info to properties of startup disk
            log info
            return info
        end tell
        """, transport: transport)

        #expect(res.dictionaries == [PPCBuiltinDictionaries.finder])
        let pretty = res.prettyFormattedResult()
        #expect(pretty.contains("name: \"Macintosh HD\""))
        #expect(pretty.contains("system folder: folder \"System Folder\" of startup disk"))
        #expect(pretty.contains("\n"))

        // Event log carries readable sent specifier and multi-line pretty reply + log
        let sentEntry = try #require(res.eventLog.first(where: { $0.kind == .appleEventSent }))
        #expect(sentEntry.detail.contains("properties of startup disk"))

        let replyEntry = try #require(res.eventLog.first(where: { $0.kind == .appleEventReply }))
        #expect(replyEntry.detail.contains("system folder: folder \"System Folder\" of startup disk"))

        let logEntry = try #require(res.eventLog.first(where: { $0.kind == .log }))
        #expect(logEntry.detail.contains("name: \"Macintosh HD\""))
    }

    // MARK: - Numeric Limits

    private func evaluate(_ source: String) async throws -> AppleScriptValue {
        try await AppleScriptInterpreter.run(source).value
    }

    @Test("div and mod take reals as they are", arguments: [
        ("7.5 div 2", AppleScriptValue.integer(3)), ("7 div 2.5", .integer(2)), ("-7.5 div 2", .integer(-3)),
        ("7.5 mod 2", .real(1.5)), ("7 div 2", .integer(3)), ("7 mod 2", .integer(1)),
    ])
    func realDivision(expression: String, expected: AppleScriptValue) async throws {
        #expect(try await evaluate("return \(expression)") == expected)
    }

    @Test("A script that fails still reports what it did, and passwords stay out of the log")
    func reportAfterFailure() async throws {
        let program = try AppleScriptParser.parse("""
        tell application "Finder" of machine "eppc://eric:geheim@192.0.2.1"
            log "before"
            empty trash
        end tell
        error "stop" number 42
        """)
        let report = await AppleScriptInterpreter.report(program, transport: MockAppleScriptTransport())
        #expect(throws: AppleScriptError.self) { _ = try report.outcome.get() }
        #expect(report.logs == ["before"])
        #expect(!report.eventLog.isEmpty)
        #expect(!String(describing: report.eventLog).contains("geheim"))
    }

    @Test("'exit repeat' is refused outside a loop", arguments: [
        "exit repeat",
        "repeat 2 times\nf()\nend repeat\non f()\nexit repeat\nend f",
    ])
    func exitRepeatOutsideLoop(source: String) {
        #expect(throws: AppleScriptError.self) { _ = try AppleScriptParser.parse(source) }
    }

    @Test("'some item' picks any item")
    func someItem() async throws {
        var seen: Set<String> = []
        for _ in 0..<200 {
            seen.insert(try await AppleScriptInterpreter.run("some item of {1, 2, 3}").formattedResult)
        }
        #expect(seen == ["1", "2", "3"])
    }

    @Test("'middle item' rounds half the count up", arguments: [
        ("{1}", 1), ("{1, 2}", 1), ("{1, 2, 3}", 2), ("{1, 2, 3, 4}", 2), ("{1, 2, 3, 4, 5}", 3),
    ])
    func middleItem(list: String, expected: Int) async throws {
        #expect(try await AppleScriptInterpreter.run("middle item of \(list)").formattedResult == "\(expected)")
    }

    @Test func listItemWithVariableIndexIsSet() async throws {
        #expect(try await evaluate("""
        set theList to {1, 2, 3}
        repeat with i from 1 to 3
            set item i of theList to i * 10
        end repeat
        set item (1 + 1) of theList to 5
        return theList
        """) == .list([.integer(10), .integer(5), .integer(30)]))
    }

    @Test("Deeply nested data is formatted in time and without using up the stack")
    func deepNestingIsCutOff() async {
        // More than the formatter writes out (100), far more than a script can build (64). Not
        // thousands: releasing the list is recursive too.
        let text = await onSmallStack {
            var value = AppleScriptValue.integer(1)
            for _ in 0..<200 { value = .list([value]) }
            return value.prettyAppleScriptDescription()
        }
        #expect(text.contains("…"))
        var shallow = AppleScriptValue.integer(1)
        for _ in 0..<40 { shallow = .list([shallow, .integer(2)]) }
        #expect(shallow.prettyAppleScriptDescription().contains("2"))
    }

    @Test func integerOverflowBecomesReal() async throws {
        let max = "9223372036854775807"
        #expect(try await evaluate("return \(max) + 1") == .real(9_223_372_036_854_775_808))
        #expect(try await evaluate("return -\(max) - 2") == .real(-9_223_372_036_854_775_808))
        #expect(try await evaluate("return \(max) * 2") == .real(18_446_744_073_709_551_616))
        #expect(try await evaluate("return -(-\(max) - 1)") == .real(9_223_372_036_854_775_808))
        #expect(try await evaluate("return (-\(max) - 1) div -1") == .real(9_223_372_036_854_775_808))
        #expect(try await evaluate("return (-\(max) - 1) mod -1") == .integer(0))
        #expect(try await evaluate("return 2 + 3") == .integer(5))
    }

    @Test func outOfRangeCoercionIsAnOrdinaryScriptError() async throws {
        let value = try await evaluate("""
        try
            return (2 ^ 63) as integer
        on error
            return "caught"
        end try
        """)
        #expect(value == .string("caught"))
    }

    @Test func extremePowersTerminate() async throws {
        #expect(try await evaluate("return 2 ^ 1.0E+30") == .real(.infinity))
        #expect(try await evaluate("return 2 ^ -1.0E+30") == .real(0))
        #expect(try await evaluate("return (2 ^ 1.0E+30) ^ 0.5") == .real(.infinity))
    }

    @Test func repeatLoopEndsAtTheIntegerLimit() async throws {
        let value = try await evaluate("""
        set n to 0
        repeat with i from 9223372036854775806 to 9223372036854775807
            set n to n + 1
        end repeat
        return n
        """)
        #expect(value == .integer(2))
    }

    // MARK: - Operator and Scope Rules

    @Test func isNotInAndNotPrecedence() async throws {
        #expect(try await evaluate("return 3 is not in {1, 2}") == .boolean(true))
        #expect(try await evaluate("return 1 is not in {1, 2}") == .boolean(false))
        #expect(try await evaluate("return 1 is not 2") == .boolean(true))
        #expect(try await evaluate("return not 1 = 2") == .boolean(true))
        #expect(try await evaluate("return not 1 = 1 and false") == .boolean(false))
        #expect(try await evaluate("return not 1 = 2 and not not true") == .boolean(true))
    }

    @Test func globalAndLocalDeclarations() async throws {
        let insideHandler = try await evaluate("""
        set total to 1
        on bump()
            global total
            set total to total + 1
        end bump
        bump()
        bump()
        return total
        """)
        #expect(insideHandler == .integer(3))

        let topLevel = try await evaluate("""
        global total
        set total to 1
        on bump()
            set total to total + 1
        end bump
        bump()
        return total
        """)
        #expect(topLevel == .integer(2))

        let undeclared = try await evaluate("""
        set total to 1
        on shadow()
            local total
            set total to 99
        end shadow
        shadow()
        return total
        """)
        #expect(undeclared == .integer(1))
    }

    // MARK: - Nesting Limits

    /// Parses `source` on a thread with a small stack, and releases the syntax tree there too. Returns the error message, or `nil` if the script is valid.
    private func parseOnSmallStack(_ source: String) async -> String? {
        await onSmallStack {
            switch AppleScriptParser.checkSyntax(source) {
            case .success(let program): program == program ? nil : "unequal"
            case .failure(let error): error.localizedDescription
            }
        }
    }

    /// Scripts that nest one construct `depth` times.
    private static let nestedScripts: [(name: String, make: @Sendable (Int) -> String)] = [
        ("parentheses", { "return " + String(repeating: "(", count: $0) + "1" + String(repeating: ")", count: $0) }),
        ("lists", { "return " + String(repeating: "{", count: $0) + "1" + String(repeating: "}", count: $0) }),
        ("records", { "return " + String(repeating: "{a:", count: $0) + "1" + String(repeating: "}", count: $0) }),
        ("arguments", { "return " + String(repeating: "f(", count: $0) + "1" + String(repeating: ")", count: $0) }),
        ("if blocks", { String(repeating: "if true then\n", count: $0) + "beep\n" + String(repeating: "end if\n", count: $0) }),
        ("one-line ifs", { String(repeating: "if true then ", count: $0) + "beep" }),
        ("repeat blocks", { String(repeating: "repeat 1 times\n", count: $0) + "beep\n" + String(repeating: "end repeat\n", count: $0) }),
        ("tell blocks", { String(repeating: "tell application \"Finder\"\n", count: $0) + "beep\n" + String(repeating: "end tell\n", count: $0) }),
        ("try blocks", { String(repeating: "try\n", count: $0) + "beep\n" + String(repeating: "end try\n", count: $0) }),
        ("not", { "return " + String(repeating: "not ", count: $0) + "true" }),
        ("minus", { "return " + String(repeating: "- ", count: $0) + "1" }),
        ("powers", { "return " + String(repeating: "1 ^ ", count: $0) + "1" }),
        ("get", { "return " + String(repeating: "get ", count: $0) + "1" }),
        ("containers", { "return " + String(repeating: "name of ", count: $0) + "x" }),
        ("whose clauses", {
            "return every file whose " + String(repeating: "(", count: $0) + "name is 1" + String(repeating: ")", count: $0)
        }),
    ]

    @Test(arguments: nestedScripts.indices)
    func nestingLimitIsReportedAndFitsOnASmallStack(index: Int) async {
        let script = Self.nestedScripts[index]
        #expect(await parseOnSmallStack(script.make(12)) == nil, "\(script.name)")
        // Every depth around the limit, so that the deepest accepted script is among them.
        for depth in 13...70 {
            let message = await parseOnSmallStack(script.make(depth))
            #expect(message == nil || message?.contains("nested too deeply") == true, "\(script.name) \(depth)")
        }
        #expect(await parseOnSmallStack(script.make(20_000))?.contains("nested too deeply") == true, "\(script.name)")
    }

    @Test func operatorChainLimitIsReportedAndFitsOnASmallStack() async throws {
        let limit = AppleScriptParser.maxOperatorHeight
        for (first, next) in [("1", " + 1"), ("true", " and true"), ("\"a\"", " & \"b\""), ("x", "'s name")] {
            #expect(await parseOnSmallStack("return " + first + String(repeating: next, count: limit)) == nil)
            #expect(
                await parseOnSmallStack("return " + first + String(repeating: next, count: 100_000))?
                    .contains("too many operators") == true
            )
        }
        // Chains inside parentheses add up when they end in one tall tree, but not between list items.
        let half = String(repeating: " + 1", count: limit / 2 + 1)
        #expect(await parseOnSmallStack("return (1\(half))\(half)")?.contains("too many operators") == true)
        let items = Array(repeating: "1 + 1", count: 2_000).joined(separator: ", ")
        #expect(await parseOnSmallStack("return {\(items)}") == nil)

        if #available(macOS 15.0, iOS 18.0, *) {
            #expect(await evaluateOnSmallStack("return 1" + String(repeating: " + 1", count: limit)) == "\(limit + 1)")
        }
        #expect(try await evaluate("return " + String(repeating: "(", count: 12) + "7" + String(repeating: ")", count: 12)) == .integer(7))
    }

    // MARK: - Values Nested at Run Time

    /// Evaluates `source` on a thread with a small stack, then prints, compares, and releases the
    /// result there too. Returns the printed value or the error message.
    @available(macOS 15.0, iOS 18.0, *)
    private func evaluateOnSmallStack(_ source: String) async -> String {
        // A function of its own: the closure itself may start on another thread.
        await withTaskExecutorPreference(SmallStackExecutor()) { await Self.evaluateAndUse(source) }
    }

    @available(macOS 15.0, iOS 18.0, *)
    private static func evaluateAndUse(_ source: String) async -> String {
        do {
            let result = try await AppleScriptInterpreter.run(source)
            #expect(SmallStackExecutor.isCurrentThread())
            #expect(AppleScriptValue.appleScriptEquals(result.value, result.value))
            #expect(result.value == result.value)
            #expect(!result.prettyFormattedResult().isEmpty)
            #expect(AppleScriptValue.fromAEDesc(result.value.toAEDesc()) == result.value)
            return result.formattedResult
        } catch {
            return error.localizedDescription
        }
    }

    /// Loop bodies that wrap `x`, which starts as a list or record one level deep, in `levels` more levels.
    private static let nestingSteps: [(name: String, start: String, step: String, levels: Int)] = [
        ("list", "{1}", "set x to {x}", 1),
        ("copied list", "{1}", "copy {x} to x", 1),
        ("record", "{a:1}", "set x to {a:x}", 1),
        ("list & list", "{1}", "set x to {} & {x}", 1),
        ("list & record", "{a:1}", "set x to {} & {a:x}", 2),
        ("record & record", "{a:1}", "set x to {b:1} & {a:x}", 1),
        ("set item", "{1}", "set item 1 of x to x", 1),
        ("set record field", "{a:1}", "set a of x to x", 1),
        ("handler result", "{1}", "set x to wrap(x)", 1),
    ]

    private static func nestingScript(_ index: Int, times: Int, then last: String = "return x") -> String {
        let test = nestingSteps[index]
        return """
        on wrap(v)
            return {v}
        end wrap
        set x to \(test.start)
        repeat \(times) times
            \(test.step)
        end repeat
        \(last)
        """
    }

    @available(macOS 15.0, iOS 18.0, *)
    @Test(arguments: nestingSteps.indices)
    func valueNestingLimitIsReportedAndFitsOnASmallStack(index: Int) async {
        let (name, _, _, levels) = Self.nestingSteps[index]
        let deepest = await evaluateOnSmallStack(Self.nestingScript(index, times: 63 / levels))
        #expect(deepest.filter { $0 == "{" }.count == 1 + 63 / levels * levels, "\(name)")
        for last in ["return x = x", "return {x} is in {x}", "return (x as string) = (x as string)", "log x\nreturn true"] {
            #expect(await evaluateOnSmallStack(Self.nestingScript(index, times: 62 / levels, then: last)) == "true", "\(name): \(last)")
        }
        for times in [64, 100_000] {
            #expect(
                await evaluateOnSmallStack(Self.nestingScript(index, times: times)).contains("nested too deeply"),
                "\(name) \(times)"
            )
        }
    }

    @Test func valueNestingErrorCanBeCaughtAndDepthCanShrink() async throws {
        #expect(try await evaluate("""
        set x to {}
        try
            repeat 1000 times
                set x to {x}
            end repeat
        on error number n
            return n
        end try
        """) == .integer(-2706))
        // Replacing the deep item makes the list shallow again.
        #expect(try await evaluate("""
        set deep to {}
        repeat 62 times
            set deep to {deep}
        end repeat
        set x to {deep, 1}
        set item 1 of x to 0
        return {{x}}
        """) == .list([.list([.list([.integer(0), .integer(1)])])]))
    }

    @available(macOS 15.0, iOS 18.0, *)
    @Test func nestedTellTargetsAreLimited() async {
        let message = await evaluateOnSmallStack("""
        on dig(n)
            if n > 0 then
                tell folder "a"
                    \(String(repeating: "tell folder \"a\"\n", count: 40))
                    dig(n - 1)
                    \(String(repeating: "end tell\n", count: 40))
                end tell
            end if
        end dig
        tell application "Finder"
            dig(120)
        end tell
        """)
        #expect(message.contains("nested too deeply"))
    }

    @Test func largeFlatListsStayFast() async throws {
        let start = ContinuousClock.now
        let literal = "{" + (1...100_000).map(String.init).joined(separator: ", ") + "}"
        #expect(try await evaluate("set x to \(literal)\nreturn count of x") == .integer(100_000))
        #expect(try await evaluate("""
        set x to {0}
        repeat 17 times
            set x to x & x
        end repeat
        repeat with i from 1 to 500
            set item 1 of x to i
            set x to x & i
        end repeat
        return {count of x, item 1 of x, last item of x}
        """) == .list([.integer(131_572), .integer(500), .integer(500)]))
        #expect(ContinuousClock.now - start < .seconds(30))
    }
}

/// Runs the jobs of a task on one thread with a small stack.
@available(macOS 15.0, iOS 18.0, *)
private final class SmallStackExecutor: TaskExecutor {
    static func isCurrentThread() -> Bool { Thread.current.stackSize == smallStackSize }

    /// Waiting jobs. Separate from the executor, so that the thread does not keep the executor alive.
    private final class Queue: @unchecked Sendable {
        private let condition = NSCondition()
        private var jobs: [(UnownedJob, SmallStackExecutor)] = []
        private var isClosed = false

        func add(_ job: UnownedJob, for executor: SmallStackExecutor) {
            condition.withLock { jobs.append((job, executor)) }
            condition.signal()
        }

        func close() {
            condition.withLock { isClosed = true }
            condition.signal()
        }

        func next() -> (UnownedJob, SmallStackExecutor)? {
            condition.withLock {
                while jobs.isEmpty && !isClosed { condition.wait() }
                return jobs.isEmpty ? nil : jobs.removeFirst()
            }
        }
    }

    private let queue = Queue()

    init() {
        let thread = Thread { [queue] in
            while let (job, executor) = queue.next() {
                job.runSynchronously(on: executor.asUnownedTaskExecutor())
            }
        }
        thread.stackSize = smallStackSize
        thread.start()
    }

    deinit { queue.close() }

    func enqueue(_ job: consuming ExecutorJob) {
        queue.add(UnownedJob(job), for: self)
    }
}
