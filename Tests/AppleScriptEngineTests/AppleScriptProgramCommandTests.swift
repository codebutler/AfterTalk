import Foundation
import Testing
@testable import AppleScriptEngine
@testable import PPCToolbox

/// A Mac with our chat program, which has the commands of `classic/chat/Chat.r`, and other programs with none.
private actor ChatTransport: AppleScriptSessionTransport {
    private(set) var sent: [String] = []
    private(set) var events: [PPCToolbox.AppleEvent] = []
    private let reply: PPCToolbox.AEDesc

    init(reply: PPCToolbox.AEDesc = .text("Ada, Bob")) { self.reply = reply }

    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] {
        guard target.application == "AfterTalk Chat" else { return [] }
        let text = AEConstants.typeChar
        return [AETEDictionary(suites: [AETESuite(name: "AfterTalk Chat Suite", suiteID: "ATch", events: [
            AETEEvent(name: "list rooms", eventClass: "ATch", eventID: "LRoo"),
            AETEEvent(name: "join room", eventClass: "ATch", eventID: "Join",
                      parameters: [AETEParameter(name: "nickname", keyword: "Nick", type: text)]),
            AETEEvent(name: "send message", eventClass: "ATch", eventID: "Send", parameters: [
                AETEParameter(name: "in room", keyword: "Room", type: text),
                AETEParameter(name: "to person", keyword: "Pers", type: text),
            ]),
            AETEEvent(name: "list people", eventClass: "ATch", eventID: "LPeo"),
            AETEEvent(name: "run script", eventClass: "ATch", eventID: "RScr"),
            AETEEvent(name: "refresh", eventClass: "ATch", eventID: "Refr"),
            // A standard command with parameters of the program's own, as in the Finder.
            AETEEvent(name: "move", eventClass: "core", eventID: "move", parameters: [
                AETEParameter(name: "to", keyword: "insh", type: "insl"),
                AETEParameter(name: "positioned at", keyword: "mvpl", type: "QDpt"),
            ]),
        ], classes: [
            AETEClass(name: "room", classID: "ARoo"), AETEClass(name: "chat window", classID: "AWin"),
        ])])]
    }

    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent, to target: AppleScriptTargetSpec, expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        events.append(event)
        let parameters = event.parameters.map { " \($0.keyword)=\($0.value.displayString)" }.joined()
        sent.append("\(event.eventID)\(parameters)")
        return .reply(to: event, directObject: reply)
    }

    func closeAll() async {}
}

@Suite("AppleScript: a program's own commands")
struct AppleScriptProgramCommandTests {
    private func run(_ script: String) async throws -> (result: String, sent: [String]) {
        let transport = ChatTransport()
        let result = try await AppleScriptInterpreter.run(script, transport: transport)
        return (result.formattedResult, await transport.sent)
    }

    private func run(_ script: String, reply: PPCToolbox.AEDesc) async throws -> String {
        try await AppleScriptInterpreter.run(script, transport: ChatTransport(reply: reply)).formattedResult
    }

    private func chat(_ lines: String) async throws -> (result: String, sent: [String]) {
        try await run("tell application \"AfterTalk Chat\"\n\(lines)\nend tell")
    }

    @Test("Names of several words, with and without parameters")
    func commands() async throws {
        #expect(try await chat("list people").sent == ["LPeo"])
        #expect(try await run("tell application \"AfterTalk Chat\" to list people").result == "\"Ada, Bob\"")
        #expect(try await chat("list people \"Lobby\"").sent.map { $0.contains("Lobby") } == [true])
        let sent = try await chat("set r to \"Lobby\"\nsend message \"Hi\" & \"!\" in room r to person \"Bob\"").sent
        #expect(sent.count == 1)
        #expect(sent[0].contains("----=") && sent[0].contains("Hi!"), "\(sent)")
        #expect(sent[0].contains("Room=") && sent[0].contains("Lobby") && sent[0].contains("Pers="), "\(sent)")
        #expect(try await chat("join room \"Lobby\" nickname \"Ada\"").sent.map { $0.contains("Nick=") } == [true])
        #expect(try await chat("run script \"x\"\nrefresh").sent.map { String($0.prefix(4)) } == ["RScr", "Refr"])
    }

    @Test("A command's result in an expression, and commands inside blocks")
    func expressions() async throws {
        #expect(try await chat("set p to list people\nreturn p").result == "\"Ada, Bob\"")
        #expect(try await chat("if (list people) contains \"Bob\" then\nrefresh\nend if").sent == ["LPeo", "Refr"])
        #expect(try await chat("repeat 2 times\ntry\nrefresh\non error\nlist people\nend try\nend repeat\nreturn list people").sent
            == ["Refr", "Refr", "LPeo"])
        let nested = "tell application \"Finder\"\nactivate\ntell application \"AfterTalk Chat\" to list rooms\nend tell"
        #expect(try await run(nested).sent.last == "LRoo")
        let named = "set a to \"AfterTalk Chat\"\ntell application a\nlist people\nend tell"
        #expect(try await run(named).sent == ["LPeo"])
    }

    @Test("What follows a command without parameters belongs to the statement around it")
    func boundaries() async throws {
        #expect(try await chat("copy list people to p\nreturn p").result == "\"Ada, Bob\"")
        #expect(try await chat("return {list people, list rooms}").result == "{\"Ada, Bob\", \"Ada, Bob\"}")
        #expect(try await chat("if list people contains \"Bob\" then refresh").sent == ["LPeo", "Refr"])
        #expect(try await chat("return list people & \"!\"").result == "\"Ada, Bob!\"")
        let copied = try await chat("copy send message \"Hi\" to person \"Bob\" to p\nreturn p")
        #expect(copied.result == "\"Ada, Bob\"" && copied.sent.first?.contains("Pers=") == true, "\(copied)")
        #expect(try await chat("send message \"Hi\" given in room:\"Lobby\", «class Pers»:\"Bob\"").sent
            .map { $0.contains("Room=") && $0.contains("Pers=") } == [true])
    }

    @Test("A block with unknown words ends where its own 'end' is")
    func blockEnds() async throws {
        let inner = "if true then tell application \"Finder\"\nactivate\nend tell"
        #expect(try await chat("list rooms\n\(inner)\nlist people").sent.map { String($0.prefix(4)) } == ["LRoo", "actv", "LPeo"])
        #expect(try await chat("if true then\nlist rooms\nelse\nrefresh\nend\nif true then refresh").sent == ["LRoo", "Refr"])
        // No dictionary can explain a wrong `end`, also if a variable names the program.
        for target in ["application \"AfterTalk Chat\"", "application a"] {
            #expect(throws: AppleScriptError.self, "\(target)") { try AppleScriptParser.parse("tell \(target)\nlist people\nend if") }
        }
        #expect(throws: AppleScriptError.self) {
            try AppleScriptParser.parse("tell application a\nrepeat\nlist people\nend try\nend tell")
        }
    }

    @Test("A mistake is found before anything is sent")
    func mistakes() async throws {
        let bad = [
            "lisst people", "send message \"Hi\" in rooom \"Lobby\"", "send message \"Hi\" given in rooom:\"Lobby\"",
            "send message \"Hi\" with sownd", "disconect",
        ]
        for bad in bad {
            let transport = ChatTransport()
            let script = "tell application \"Finder\" to empty trash\ntell application \"AfterTalk Chat\"\nrefresh\n\(bad)\nend tell"
            await #expect(throws: AppleScriptError.self, "\(bad)") { try await AppleScriptInterpreter.run(script, transport: transport) }
            #expect(await transport.sent.isEmpty, "\(bad)")
        }
        // Without a connection, and outside of a `tell application` block, nothing can explain the words.
        await #expect(throws: AppleScriptError.self) {
            try await AppleScriptInterpreter.run("tell application \"AfterTalk Chat\" to list people")
        }
        #expect(throws: AppleScriptError.self) { try AppleScriptParser.parse("list people") }
        #expect(throws: AppleScriptError.self) { try AppleScriptParser.parse("tell application \"AfterTalk Chat\"\nlist people") }
    }

    @Test("A syntax check names the lines that wait for the dictionary")
    func syntaxCheck() throws {
        let program = try AppleScriptParser.parse("log 1\ntell application \"AfterTalk Chat\"\nlist people\nend tell\nlog 2")
        #expect(program.statements.count == 3)
        #expect(program.uncheckedLocations.map(\.line) == [3])
        #expect(program.uncheckedNote?.contains("line 3") == true)
        #expect(try AppleScriptParser.parse("tell application \"Finder\" to empty trash").uncheckedNote == nil)
    }

    @Test("Operators work behind a command that could also take a parameter")
    func operators() async throws {
        #expect(try await chat("set p to list people as string\nreturn p").result == "\"Ada, Bob\"")
        #expect(try await chat("set p to list people & \"!\"\nreturn p").result == "\"Ada, Bob!\"")
        #expect(try await chat("set p to list people contains \"Bob\"\nreturn p").result == "true")
    }

    @Test("Parameters that a program adds to a standard command")
    func addedParameters() async throws {
        let sent = try await chat("move room \"Lobby\" to room \"Attic\" positioned at {10, 20}").sent
        #expect(sent.count == 1)
        #expect(sent.first?.contains("insh=obj") == true && sent.first?.contains("mvpl=[10, 20]") == true, "\(sent)")
    }

    @Test("Classes of the program, by name, number and range")
    func elements() async throws {
        #expect(try await chat("get room \"Lobby\"").sent.first?.contains("want: 'ARoo', form: 'name'") == true)
        #expect(try await chat("get name of chat window 1").sent.first?.contains("want: 'AWin', form: 'indx'") == true)
        #expect(try await chat("get every room").sent.first?.contains("want: 'ARoo'") == true)
        // A result of a division is a real, but still a number of an element.
        let second = try await run("tell application \"Finder\" to get file (4 / 2)").sent
        #expect(second.first?.contains("form: 'indx', seld: 2") == true, "\(second)")
        await #expect(throws: AppleScriptError.self) { try await run("tell application \"Finder\" to get file (5 / 2)") }
        // Both ends of a range stand in the container of the range.
        let finder = ChatTransport()
        _ = try await AppleScriptInterpreter.run("tell application \"Finder\" to get files 1 thru (4 / 2)", transport: finder)
        guard case .objectSpecifier(let files)? = await finder.events.first?.directObject,
              case .raw(type: AEConstants.typeRangeDescriptor, let range) = files.keyData else {
            Issue.record("No range was sent")
            return
        }
        #expect(String(decoding: range, as: UTF8.self).components(separatedBy: "ccnt").count == 3)
        let kind = try await run("tell application \"Finder\" to get document file \"Read Me\"").sent
        #expect(kind.first?.contains("want: 'docf', form: 'name'") == true, "\(kind)")
    }

    @Test("Text with a language or styles, and dates")
    func replies() async throws {
        let script = "tell application \"Finder\" to get name of startup disk"
        // Script 0 (Roman), language 0; 0x8E is é in Mac OS Roman.
        #expect(try await run(script, reply: .raw(type: "itxt", data: Data([0, 0, 0, 0, 0x43, 0x61, 0x66, 0x8E]))) == "\"Café\"")
        func date(_ seconds: Int64) -> PPCToolbox.AEDesc {
            .raw(type: "ldt ", data: withUnsafeBytes(of: seconds.bigEndian) { Data($0) })
        }
        #expect(try await run(script, reply: date(0)) == "date \"Friday, January 1, 1904 12:00:00 AM\"")
        #expect(try await run(script, reply: date(3_029_529_600 + 13 * 3_600 + 5)) == "date \"Saturday, January 1, 2000 1:00:05 PM\"")
        #expect(try await run("\(script) as string", reply: date(0)) == "\"Friday, January 1, 1904 12:00:00 AM\"")
        // A number that is no date must not stop the program.
        for seconds in [Int64.min, .max] { #expect(try await !run(script, reply: date(seconds)).contains("January")) }
    }
}
