import Foundation
import PPCToolbox
import Testing
@testable import AppleScriptEngine

/// Answers every event and keeps what was sent.
private actor RecordingTransport: AppleScriptSessionTransport {
    private(set) var sent: [PPCToolbox.AppleEvent] = []
    private let failure: (any Error)?

    init(failure: (any Error)? = nil) { self.failure = failure }

    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] { [] }

    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent, to target: AppleScriptTargetSpec, expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        sent.append(event)
        if let failure { throw failure }
        switch (event.eventID, event.directObject) {
        case (AEConstants.eventCountElements, _):
            return .reply(to: event, directObject: .int32(42))
        case (AEConstants.eventGetData, .objectSpecifier(let object)?) where object.keyForm != AEConstants.formPropertyID:
            let files = ["A", "B"].map { PPCToolbox.AEDesc.objectSpecifier(.element("file", named: $0, of: .null)) }
            return .reply(to: event, directObject: .list(files))
        default:
            return .reply(to: event, directObject: .text("REMOTE"))
        }
    }

    func closeAll() async {}
}

@Suite("AppleScript language rules")
struct AppleScriptSemanticsTests {
    @Test("Local expressions", arguments: [
        // `as` binds less tightly than arithmetic and `&`, more tightly than comparisons.
        ("7 / 2 as integer", "4"),
        ("10 & 5 as string", #""105""#),
        (#""3" as integer + 1"#, "4"),
        (#""3" as integer = 3"#, "true"),
        (#""2" as integer ^ 3 ^ 1 * 2"#, "16.0"),
        // Paragraphs end with a return, a linefeed or both.
        ("count paragraphs of (\"a\" & return & linefeed & \"b\" & return & \"c\" & linefeed & \"d\")", "4"),
        ("paragraph 2 of (\"a\" & return & linefeed & \"b\")", #""b""#),
        // Numbers
        ("3.7 as number", "3.7"),
        (#""3.7" as number"#, "3.7"),
        (#""3" as number"#, "3"),
        (#""3.0" as integer"#, "3"),
        ("(6 / 2) as string", #""3.0""#),
        ("((6 / 2) as string) as integer", "3"),
        ("(10 ^ 308.2) > (10 ^ 308)", "true"),
        // Concatenation
        ("1 & 2", "{1, 2}"),
        (#"1 & "a""#, #"{1, "a"}"#),
        (#""a" & 1"#, #""a1""#),
        ("1 & {2, 3}", "{1, 2, 3}"),
        // Containment
        ("{1, 2, 3} contains {2, 3}", "true"),
        ("{1, 2, 3} contains {1, 3}", "false"),
        ("{2} is in {1, 2, 3}", "true"),
        ("{1, 2, 3} contains {}", "true"),
        ("{a:1, b:2} contains {b:2}", "true"),
        ("{a:1, b:2} contains {b:3}", "false"),
        ("{12, 3} starts with 1", "false"),
        ("{12, 3} starts with 12", "true"),
        ("{12, 3, 4} ends with {3, 4}", "true"),
        ("{a:1, b:2} = {b:2, a:1}", "true"),
        ("{a:1, b:2} = {b:2, a:2}", "false"),
        // Values of this script need no `tell`.
        (#"word 1 of ("a b" & " c")"#, #""a""#),
        (#"count words of "one two three""#, "3"),
    ])
    func localExpression(source: String, expected: String) async throws {
        let result = try await AppleScriptInterpreter.run("return \(source)")
        #expect(result.value.appleScriptDescription == expected)
    }

    @Test("A handler called inside a reference runs once")
    func handlerInReferenceRunsOnce() async throws {
        let handler = "global n\nset n to 0\non f()\nglobal n\nset n to n + 1\nreturn {7, 8}\nend f\n"
        for (expression, expected) in [("item 1 of f()", "{7, 1}"), ("last item of f()", "{8, 1}"), ("(get item 1 of f())", "{7, 1}"), ("count items of f()", "{2, 1}")] {
            let result = try await AppleScriptInterpreter.run(handler + "set x to \(expression)\nreturn {x, n}")
            #expect(result.value.appleScriptDescription == expected)
        }
    }

    @Test("Count items of a list variable")
    func countLocalList() async throws {
        for expression in ["count items of L", "count of items of L", "count of L"] {
            let result = try await AppleScriptInterpreter.run("set L to {1, 2, 3}\nreturn \(expression)")
            #expect(result.value.appleScriptDescription == "3")
        }
    }

    /// Runs one statement in a `tell` block and returns the result and the events.
    private func tell(_ body: String) async throws -> (value: String, sent: [PPCToolbox.AppleEvent]) {
        let transport = RecordingTransport()
        let script = "tell application \"Finder\" of machine \"m\"\n\(body)\nend tell"
        let result = try await AppleScriptInterpreter.run(script, transport: transport)
        return (result.value.appleScriptDescription, await transport.sent)
    }

    @Test("Counting a filter or a range counts the elements that match", arguments: [
        #"count of (every file of desktop whose name contains "Read")"#,
        "count of files 1 thru 3 of desktop",
    ])
    func countSelection(body: String) async throws {
        let (value, sent) = try await tell(body)
        #expect(value == "2")
        #expect(sent.map(\.eventID) == [AEConstants.eventGetData])
    }

    @Test("Counting one object counts the items in it")
    func countOneObject() async throws {
        let (value, sent) = try await tell(#"count of folder "Docs" of startup disk"#)
        #expect(value == "42")
        let event = try #require(sent.first)
        guard case .objectSpecifier(let object)? = event.directObject else {
            Issue.record("No object in \(event)")
            return
        }
        #expect(object.keyForm == AEConstants.formName)
        let counted = event.parameters.first { $0.keyword == AEConstants.keyAEObjectClass }
        #expect(counted?.value == .type(AEConstants.classItem))
    }

    @Test("Counting every element of a class names its container")
    func countEvery() async throws {
        let (_, sent) = try await tell("count of every file of desktop")
        let counted = sent.first?.parameters.first { $0.keyword == AEConstants.keyAEObjectClass }
        #expect(counted?.value == .type("file"))
    }

    @Test("Set changes a property of the application, unless the name is a variable")
    func setProperty() async throws {
        let (_, sent) = try await tell("tell folder \"A\" of desktop\nset name to \"B\"\nend tell")
        #expect(sent.map(\.eventID) == [AEConstants.eventSetData])

        let (value, none) = try await tell("local name\nset name to \"B\"\nreturn name")
        #expect(value == #""B""#)
        #expect(none.isEmpty)
    }

    @Test("Items of a local list are looked up here, not by the application")
    func localListInTell() async throws {
        let list = "set ff to every file of desktop\n"
        for body in ["get name of item 1 of ff", "tell item 1 of ff\nget name\nend tell"] {
            let (_, sent) = try await tell(list + body)
            guard case .objectSpecifier(let property)? = sent.last?.directObject,
                  case .objectSpecifier(let file) = property.container else {
                Issue.record("\(body) sent \(sent)")
                continue
            }
            #expect(file.keyForm == AEConstants.formName, "\(body)")
        }

        let (_, sent) = try await tell("set n to {\"a\", \"b\"}\nset i to 1\nget every file of desktop whose name is (item i of n)")
        guard case .objectSpecifier(let files)? = sent.first?.directObject, case .raw(_, let filter) = files.keyData else {
            Issue.record("No filter in \(sent)")
            return
        }
        #expect(filter.range(of: Data("TEXT".utf8) + [0, 0, 0, 1] + Data("a".utf8)) != nil)
        #expect(sent.count == 1)
    }

    @Test("A script can tell a timeout from other errors")
    func timeoutNumber() async throws {
        let script = """
        tell application "Finder" of machine "m"
        try
        get name of desktop
        on error m number n
        return n
        end try
        end tell
        """
        let result = try await AppleScriptInterpreter.run(script, transport: RecordingTransport(failure: PPCError.timedOut))
        #expect(result.value.appleScriptDescription == "-1712")
    }

    @Test("An endless loop lets other tasks on the same thread run, and can be stopped")
    @MainActor
    func loopLetsOthersRun() async throws {
        for script in ["repeat\nset x to 1\nend repeat", "on f()\nend f\nrepeat\nf()\nend repeat"] {
            let run = Task { try await AppleScriptInterpreter.run(script) }
            try await Task.sleep(for: .milliseconds(100))
            run.cancel()
            await #expect(throws: (any Error).self) { try await run.value }
        }
    }
}
