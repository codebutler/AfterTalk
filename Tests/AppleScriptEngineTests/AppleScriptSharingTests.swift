import Foundation
import PPCToolbox
import Testing
@testable import AppleScriptEngine

/// A program whose dictionary can't be read.
private actor BrokenDictionaryTransport: AppleScriptSessionTransport {
    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] { [] }
    func dictionaryProblem(for target: AppleScriptTargetSpec) async -> String? { "The data ends too early." }
    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent, to target: AppleScriptTargetSpec, expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? { .reply(to: event, directObject: .text("Done")) }
    func closeAll() async {}
}

@Suite("AppleScript: shared lists, logs, record keys and names")
struct AppleScriptSharingTests {
    /// *AppleScript Language Guide*, Ch. 7, "Set" and "Copy".
    @Test("set shares a list or record, copy duplicates it", arguments: [
        ("set a to {1, 2}\nset b to a\nset end of b to 3\nreturn a", "{1, 2, 3}"),
        ("set a to {1, 2}\nset b to a\nset item 1 of a to 9\nreturn b", "{9, 2}"),
        ("set a to {1, 2}\ncopy a to b\nset end of b to 3\nreturn a", "{1, 2}"),
        ("set a to {1, 2}\nset b to a\nset b to {5}\nreturn a", "{1, 2}"),
        ("set a to {size:1}\nset b to a\nset size of b to 2\nreturn size of a", "2"),
        ("on add(x)\nset end of x to 3\nend add\nset a to {1, 2}\nadd(a)\nreturn a", "{1, 2, 3}"),
        ("on add(x)\nset x to {3}\nend add\nset a to {1, 2}\nadd(a)\nreturn a", "{1, 2}"),
        ("set a to 1\nset b to a\nset b to 2\nreturn a", "1"),
    ])
    func sharing(script: String, expected: String) async throws {
        #expect(try await AppleScriptInterpreter.run(script, transport: nil).formattedResult == expected)
    }

    @Test("A variable with the name of a class can be used in a subtraction", arguments: ["line", "process", "window"])
    func subtraction(name: String) async throws {
        #expect(try await AppleScriptInterpreter.run("set \(name) to 5\nreturn \(name) - 1", transport: nil).formattedResult == "4")
        #expect(try await AppleScriptInterpreter.run("set x to {1, 2, 3}\nreturn item -1 of x", transport: nil).formattedResult == "3")
    }

    @Test("The log shows the items of a list")
    func listLog() async throws {
        let report = await AppleScriptInterpreter.report(
            try AppleScriptParser.parse("log {1, 2, 3}\nlog {\"a\", \"b\"}\nlog \"text\""), transport: nil
        )
        #expect(report.logs == ["{1, 2, 3}", "{\"a\", \"b\"}", "text"])
    }

    /// The plural is a second class with the same code, marked by the property `c@#!`.
    @Test("An object is named in the singular")
    func plural() {
        let dictionary = AETEDictionary(suites: [AETESuite(name: "Finder", suiteID: "fndr", classes: [
            AETEClass(name: "folder", classID: "cfol"),
            AETEClass(name: "folders", classID: "cfol", properties: [
                AETEProperty(name: "", propertyID: "c@#!", propertyClass: "type", flags: 1),
            ]),
        ])])
        let folder = AEObjectSpecifier.element("cfol", named: "X", of: .null)
        #expect(folder.prettyDescription(dictionaries: [dictionary]) == "folder \"X\"")
        #expect(AppleScriptTermResolver(dictionaries: [dictionary]).resolveClassCode(named: "folders") == "cfol")
    }

    @Test("Record keys are names unless they are written as codes")
    func recordKeys() async throws {
        let script = "return {city:\"Paris\", country:\"France\", «class abcd»:1, name:\"N\"}"
        let value = try await AppleScriptInterpreter.run(script, transport: nil).value
        let resolver = AppleScriptTermResolver()
        guard case .record(let fields) = value.toAEDesc(termResolver: resolver) else {
            Issue.record("not a record")
            return
        }
        #expect(fields.map(\.keyword) == ["abcd", "pnam", "usrf"])
        #expect(fields.last?.value == .list([.text("city"), .text("Paris"), .text("country"), .text("France")]))
        // The answer of a program comes back with the same keys.
        let back = AppleScriptValue.fromAEDesc(.record(fields), termResolver: resolver)
        #expect(AppleScriptValue.appleScriptEquals(back, value))
        #expect(try await AppleScriptInterpreter.run(
            "set r to {«class abcd»:7}\nreturn «class abcd» of r", transport: nil
        ).formattedResult == "7")
        #expect(try await AppleScriptInterpreter.run(
            "set r to {«class abcd»:1, «class ABCD»:2}\nset City of r to 3\nreturn {«class ABCD» of r, city of r}", transport: nil
        ).formattedResult == "{2, 3}")
        #expect(try await AppleScriptInterpreter.run(
            "set r to {«class abcd»:1}\nset «CLASS abcd» of r to 2\nreturn {«property abcd» of r, count of r}", transport: nil
        ).formattedResult == "{2, 1}")
    }

    @Test("A dictionary that can't be read is named in the log and in the error for an unknown word")
    func brokenDictionary() async throws {
        let works = await AppleScriptInterpreter.report(
            try AppleScriptParser.parse("tell application \"Chat\" to get name"), transport: BrokenDictionaryTransport()
        )
        #expect(try works.outcome.get().formattedResult == "\"Done\"")
        #expect(works.eventLog.contains { $0.detail.contains("The data ends too early.") })

        let fails = await AppleScriptInterpreter.report(
            try AppleScriptParser.parse("tell application \"Chat\"\nlist people \"Lobby\"\nend tell"),
            transport: BrokenDictionaryTransport()
        )
        #expect(throws: (any Error).self) { try fails.outcome.get() }
        if case .failure(let error) = fails.outcome {
            #expect(error.localizedDescription.contains("can't read the dictionary of Chat: The data ends too early."))
        }
    }
}
