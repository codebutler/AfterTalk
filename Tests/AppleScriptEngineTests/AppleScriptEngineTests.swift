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
        #expect(res.logs == ["Script error (1234): boom"])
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
}
