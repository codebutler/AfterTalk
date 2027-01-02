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
        ("5 as Unicode text", "\"5\""), ("5 as Unicode text & \"!\"", "\"5!\""),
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
        // Text with a whole number counts as one.
        (#""3" + 4"#, "7"), (#""3" * 2"#, "6"), (#"2 - "3""#, "-1"), (#""3.5" + 1"#, "4.5"), ("3.0 + 4", "7.0"),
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
        (#"words 1 thru 2 of "a b c""#, #"{"a", "b"}"#),
        (#"paragraphs 2 thru -1 of ("a" & return & "b" & return & "c")"#, #"{"b", "c"}"#),
        // An empty line is a paragraph too.
        (#"paragraphs 2 thru 3 of ("a" & return & return & "c")"#, #"{"", "c"}"#),
        (#"count paragraphs of ("a" & return)"#, "2"),
        // Ranges that count from the end
        ("items 2 thru -1 of {1, 2, 3}", "{2, 3}"),
        ("items -2 thru -1 of {1, 2, 3}", "{2, 3}"),
        ("item -1 of {1, 2, 3}", "3"),
        (#"characters 1 thru -2 of "abc""#, #"{"a", "b"}"#),
        (#"text 2 thru -1 of "abc""#, #""bc""#),
    ])
    func localExpression(source: String, expected: String) async throws {
        let result = try await AppleScriptInterpreter.run("return \(source)")
        #expect(result.value.appleScriptDescription == expected)
    }

    @Test("Parts of lists and records in a variable can be set", arguments: [
        ("{1, 2, 3}", "set last item of x to 9", "{1, 2, 9}"),
        ("{1, 2, 3}", "set first item of x to 9", "{9, 2, 3}"),
        ("{1, 2, 3}", "set item -2 of x to 9", "{1, 9, 3}"),
        ("{{1, 2}, 3}", "set item 1 of item 1 of x to 9", "{{9, 2}, 3}"),
        ("{a:{1, 2}}", "set item 1 of a of x to 9", "{a:{9, 2}}"),
        ("{a:{b:1}}", "set b of a of x to 9", "{a:{b:9}}"),
        ("{{a:1}, 2}", "set a of item 1 of x to 9", "{{a:9}, 2}"),
        ("{{1}, 2}", "set end of item 1 of x to 9", "{{1, 9}, 2}"),
        ("{1, 2}", "set beginning of x to 9", "{9, 1, 2}"),
        ("{1, 2, 3}", "repeat with i in x\nset contents of i to 0\nend repeat", "{0, 0, 0}"),
        // A loop variable stands for the item, also when its list is itself an item.
        ("{{1, 2}, {3}}", "repeat with r in x\nrepeat with c in r\nset contents of c to 0\nend repeat\nend repeat", "{{0, 0}, {0}}"),
        ("{{1, 2}, {3}}", "repeat with r in x\nset item 1 of r to 9\nend repeat", "{{9, 2}, {9}}"),
        ("{{1, 2}}", "repeat with r in x\nset item 2 of item 1 of x to 9\nset item 1 of r to 7\nend repeat", "{{7, 9}}"),
        // The same name again and again
        ("{a:1}", "repeat 20000 times\nrepeat with x in x\nend repeat\nend repeat", "{a:1}"),
        ("{{1, 2}, {3}}", "repeat with r in x\nset r to {5}\nset item 1 of r to 9\nend repeat", "{{1, 2}, {3}}"),
        ("{1, 2, 3}", "set n to 0\nset item (next()) of x to 9", "{9, 2, 3}"),
    ])
    func setPart(value: String, statement: String, expected: String) async throws {
        // `next` must run only once.
        let handler = "global n\non next()\nglobal n\nset n to n + 1\nreturn n\nend next\n"
        let result = try await AppleScriptInterpreter.run("\(handler)set x to \(value)\n\(statement)\nreturn x")
        #expect(result.value.appleScriptDescription == expected)
    }

    @Test("Loop variables that stand for one another without end are an error, not a change that gets lost")
    func endlessLoopVariables() async throws {
        let error = await #expect(throws: AppleScriptError.self) {
            try await AppleScriptInterpreter.run("""
            set x to {{{1}}}
            repeat 100 times
            repeat with r in x
            repeat with x in r
            end repeat
            set contents of r to 0
            end repeat
            set item 1 of x to {{1}}
            end repeat
            """)
        }
        #expect(error?.localizedDescription.contains("nested too deeply") == true, "\(String(describing: error))")
    }

    @Test("Setting an item that isn't there is an error", arguments: ["item 4", "item 0", "item -4"])
    func setMissingItem(item: String) async throws {
        await #expect(throws: (any Error).self) {
            try await AppleScriptInterpreter.run("set x to {1, 2, 3}\nset \(item) of x to 9\nreturn x")
        }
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

    /// Describes an event as its ID, its direct object and its other parameters.
    private func describe(_ event: PPCToolbox.AppleEvent?) -> String {
        guard let event else { return "nothing sent" }
        func text(_ value: PPCToolbox.AEDesc) -> String {
            AppleScriptValue.fromAEDesc(value, termResolver: AppleScriptTermResolver()).appleScriptDescription
        }
        let object = event.directObject.map { " " + text($0) } ?? ""
        let others = event.parameters.filter { $0.keyword != AEConstants.keyDirectObject }
        return "\(event.eventID)\(object)" + others.map { " \($0.keyword)=\(text($0.value))" }.joined()
    }

    @Test("A command names exactly the objects that the script names", arguments: [
        // `whose` belongs to the files, not to the folder that holds them.
        (#"delete every file of folder "Docs" whose name contains "tmp""#, #"delo every «class file» whose (...) of «class cfol» "Docs""#),
        (#"delete (every file of folder "Docs" whose name contains "tmp")"#, #"delo every «class file» whose (...) of «class cfol» "Docs""#),
        (#"delete every file whose name contains "tmp" of folder "Docs""#, #"delo every «class file» whose (...) of «class cfol» "Docs""#),
        (#"get every file of folder "A" of disk "HD" whose name contains "tmp""#, #"getd every «class file» whose (...) of «class cfol» "A" of «class cdis» "HD""#),
        (#"get name of every file of folder "Docs" whose name contains "tmp""#, #"getd property «pnam» of every «class file» whose (...) of «class cfol» "Docs""#),
        (#"count files of folder "Docs" whose name contains "tmp""#, #"getd every «class file» whose (...) of «class cfol» "Docs""#),
        (#"delete every file of (every folder whose name contains "tmp")"#, #"delo every «class file» of every «class cfol» whose (...)"#),
        // `in` means `of`.
        (#"delete every file in folder "Old""#, #"delo every «class file» of «class cfol» "Old""#),
        (#"delete every file in folder "Old" whose name contains "tmp""#, #"delo every «class file» whose (...) of «class cfol» "Old""#),
        (#"move every file in folder "A" to folder "B" in disk "HD""#, #"move every «class file» of «class cfol» "A" insh=«class cfol» "B" of «class cdis» "HD""#),
        (#"open file "x" in folder "A""#, #"odoc «class file» "x" of «class cfol» "A""#),
        (#"save document 1 in file "Copy""#, #"save «class docu» 1 kfil=«class file» "Copy""#),
        (#"save (document 1 in window 1) in file "Copy""#, #"save «class docu» 1 of «class cwin» 1 kfil=«class file» "Copy""#),
        (#"make new document with data "Hello""#, #"crel kocl=«class docu» data="Hello""#),
        (#"save document 1 in file "Copy" in folder "Docs""#, #"save «class docu» 1 kfil=«class file» "Copy" of «class cfol» "Docs""#),
        // One of the matches, not all of them
        (#"delete first file of desktop whose name contains "x""#, #"delo first «class file» of every «class file» whose (...) of property «desk»"#),
        (#"delete last file whose name contains "x""#, #"delo last «class file» of every «class file» whose (...)"#),
        (#"delete file 2 of desktop whose name contains "x""#, #"delo «class file» 2 of every «class file» whose (...) of property «desk»"#),
        // `make` has a class and no direct object.
        ("make new folder", #"crel kocl=«class cfol»"#),
        ("make folder at desktop", #"crel kocl=«class cfol» insh=property «desk»"#),
        (#"set f to make new alias file at desktop with properties {name:"X"}"#, #"crel kocl=«class alia» insh=property «desk» prdt={name:"X"}"#),
        // Parameters to switch on or off
        (#"move file "a" to folder "B" with replacing"#, #"move «class file» "a" insh=«class cfol» "B" alrp=true"#),
        (#"duplicate file "a" to folder "B" without replacing"#, #"clon «class file» "a" insh=«class cfol» "B" alrp=false"#),
        (#"move file "a" to folder "B" replacing true"#, #"move «class file» "a" insh=«class cfol» "B" alrp=true"#),
        // A command before a parenthesis
        (#"open (file "x")"#, #"odoc «class file» "x""#),
        (#"if file "x" exists then beep"#, #"doex «class file» "x""#),
        (#"get file "x" does not exist"#, #"doex «class file» "x""#),
        ("if files exists then beep", #"doex every «class file»"#),
        ("get files does not exist", #"doex every «class file»"#),
        (#"get name in file "Report""#, #"getd property «pnam» of «class file» "Report""#),
    ])
    func commandObjects(body: String, expected: String) async throws {
        let transport = RecordingTransport()
        // An error after the first event is fine here: only what was sent matters.
        _ = try? await AppleScriptInterpreter.run(
            "tell application \"Finder\" of machine \"m\"\n\(body)\nend tell", transport: transport
        )
        let sent = describe(await transport.sent.first)
        #expect(sent == expected)
    }

    @Test("A variable in a test does not take the container of the tested files", arguments: ["in", "of"])
    func variableInTest(preposition: String) async throws {
        func sent(_ test: String) async -> [PPCToolbox.AppleEvent] {
            let transport = RecordingTransport()
            _ = try? await AppleScriptInterpreter.run(
                "global target\nset target to \"Report\"\nfind(\"Report\")\non find(wanted)\n"
                    + "tell application \"Finder\" of machine \"m\"\n"
                    + "get every file whose name is \(test) \(preposition) folder \"Docs\"\nend tell\nend find",
                transport: transport
            )
            return await transport.sent
        }
        let text = await sent("\"Report\"")
        // `wanted` is a parameter of the handler, `target` a variable.
        for name in ["wanted", "target"] {
            let variable = await sent(name)
            #expect(variable.count == 1)
            #expect(variable.first?.directObject == text.first?.directObject)
        }
        #expect(describe(text.first) == #"getd every «class file» whose (...) of «class cfol» "Docs""#)
    }

    @Test("A variable named like an expression does not replace the expression in a test")
    func expressionInTest() async throws {
        let transport = RecordingTransport()
        _ = try? await AppleScriptInterpreter.run(
            "set length to 20\ntell application \"Finder\" of machine \"m\"\n"
                + "get (every file of folder \"Docs\" whose size is length of \"Report\")\nend tell",
            transport: transport
        )
        #expect(describe(await transport.sent.first) == #"getd every «class file» whose (...) of «class cfol» "Docs""#)
    }

    @Test("A handler's parameter is no variable outside of it")
    func parameterOutsideHandler() async throws {
        let transport = RecordingTransport()
        _ = try await AppleScriptInterpreter.run(
            "set theRecord to {wanted:\"Report\"}\ntell application \"Finder\" of machine \"m\"\n"
                + "get every file of desktop whose name is wanted of theRecord\nend tell\n"
                + "on helper(wanted)\nreturn wanted\nend helper",
            transport: transport
        )
        #expect(await transport.sent.count == 1)
    }

    @Test("A script that cannot be sent as written sends nothing", arguments: [
        // `delete` has no such parameter, and without it the command would mean more files.
        #"delete every file using folder "Old""#,
        #"delete every file at folder "Old""#,
        #"delete every file with replacing"#,
        #"delete (get every file of desktop) using folder "Old""#,
        #"get every file whose name is "a" whose name is "b""#,
        "make new nonsense at desktop",
        "make new",
    ])
    func refusedCommand(body: String) async throws {
        let transport = RecordingTransport()
        await #expect(throws: AppleScriptError.self) {
            _ = try await AppleScriptInterpreter.run(
                "tell application \"Finder\" of machine \"m\"\n\(body)\nend tell", transport: transport
            )
        }
        #expect(await transport.sent.isEmpty)
    }

    @Test("A handler of the script goes before a command of the same name")
    func handlerNamedLikeCommand() async throws {
        let result = try await AppleScriptInterpreter.run("open(3)\non open(n)\nreturn n + 1\nend open\nreturn open(4)")
        #expect(result.value.appleScriptDescription == "5")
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

    @Test("A network error ends the log and has a number")
    func networkErrorIsLogged() async throws {
        let script = "tell application \"Finder\" of machine \"m\" to get name of desktop"
        let report = await AppleScriptInterpreter.report(
            try AppleScriptParser.parse(script), transport: RecordingTransport(failure: PPCError.sessionClosed)
        )
        #expect(throws: AppleScriptError.transportError(message: PPCError.sessionClosed.localizedDescription)) {
            try report.outcome.get()
        }
        #expect(report.eventLog.last?.kind == .error)
        #expect(report.eventLog.last?.summary == "Error (-906)")
    }

    @Test("Text that Mac OS has no characters for is refused and keeps the connection", arguments: [
        "set name of file 1 to \"日本.txt\"", "delete every file whose name contains \"日\"",
    ])
    func unencodableText(command: String) async throws {
        let application = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false, port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
            ),
            handler: { AppleEvent.reply(to: $0, directObject: .text("ok")) }
        )
        let responder = try await EPPCResponder.start(port: 0, applications: [application], users: ["e": "p"])
        let transport = PPCAppleScriptTransport(defaultTarget: .init(
            host: "eppc://127.0.0.1:\(responder.boundPort)", auth: .registeredUser(username: "e", password: "p")
        ))
        let result = try await AppleScriptInterpreter.run("""
        tell application "Finder"
        try
        \(command)
        on error m number n
        set failure to n
        end try
        {failure, name of file 1}
        end tell
        """, transport: transport)
        #expect(result.value.appleScriptDescription == #"{-1700, "ok"}"#)
        await responder.stop()
    }

    @Test("A handler whose name stands between bars doesn't take the place of a program's command")
    func barredHandlerInTell() async throws {
        let transport = RecordingTransport()
        let script = """
        on |open|(x)
        return 1
        end |open|
        tell application "Finder" of machine "m" to open (file 1 of desktop)
        """
        _ = try await AppleScriptInterpreter.run(script, transport: transport)
        #expect(await transport.sent.map(\.eventID) == ["odoc"])
    }

    @Test("A name between bars is a variable, whatever word it is", arguments: [
        ("set |name| to 1\nset |end| to 2\nreturn |name| + |end|", "3"),
        ("set |total| to 1\nreturn total", "1"),
        ("on |make|(|in|)\nreturn |in| * 2\nend |make|\nreturn |make|(4)", "8"),
        ("set r to {|size|:3}\nset |size| of r to 4\nreturn |size| of r", "4"),
        ("repeat with |file| from 1 to 3\nend repeat\nreturn |file|", "3"),
    ])
    func barredNames(body: String, expected: String) async throws {
        #expect(try await AppleScriptInterpreter.run(body).value.appleScriptDescription == expected)
        // With a program whose properties and classes have these names.
        guard !body.hasPrefix("on ") else { return }
        let (value, sent) = try await tell(body)
        #expect(value == expected)
        #expect(sent.isEmpty)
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
