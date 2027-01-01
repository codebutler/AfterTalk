import Testing
@testable import AppleScriptEngine
@testable import PPCToolbox

/// A Mac with our chat program, which has the commands of `classic/chat/Chat.r`, and other programs with none.
private actor ChatTransport: AppleScriptSessionTransport {
    private(set) var sent: [String] = []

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
        ])])]
    }

    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent, to target: AppleScriptTargetSpec, expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        let parameters = event.parameters.map { " \($0.keyword)=\($0.value.displayString)" }.joined()
        sent.append("\(event.eventID)\(parameters)")
        return .reply(to: event, directObject: .text("Ada, Bob"))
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
            "send message \"Hi\" with sownd",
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
}
