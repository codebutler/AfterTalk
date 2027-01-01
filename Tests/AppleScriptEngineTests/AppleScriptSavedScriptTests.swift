import Foundation
import Testing
@testable import AppleScriptEngine
@testable import PPCToolbox

/// Keeps what was sent, and takes a moment to close.
private actor SlowTransport: AppleScriptSessionTransport {
    private(set) var sent: [String] = []
    private(set) var isClosed = false

    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] { [] }

    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent, to target: AppleScriptTargetSpec, expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        sent.append("\(event.eventClass)/\(event.eventID)")
        return .reply(to: event, directObject: .text("REMOTE"))
    }

    func closeAll() async {
        try? await Task.sleep(for: .milliseconds(100))
        isClosed = true
    }
}

@Suite("AppleScript: scripts as Script Editor saves them")
struct AppleScriptSavedScriptTests {
    private func run(_ script: String) async throws -> (result: String, logs: [String], sent: [String]) {
        let transport = SlowTransport()
        let result = try await AppleScriptInterpreter.run(script, transport: transport)
        #expect(await transport.isClosed, "The report came back before the connections were closed")
        return (result.formattedResult, result.logs, await transport.sent)
    }

    @Test("What stands in `on run` is carried out, once")
    func runHandler() async throws {
        let run = try await run("on run\nlog \"ran\"\ntell application \"Finder\" to empty trash\nreturn 5\nend run")
        #expect(run.result == "5")
        #expect(run.logs == ["\"ran\""] || run.logs == ["ran"])
        #expect(run.sent == ["fndr/empt"])
        #expect(try await self.run("on run\nlog 1\nend run\nrun").logs == ["1"])
        await #expect(throws: AppleScriptError.self) { try await self.run("on run\nerror \"must fail\"\nend run") }
    }

    @Test("A raw event is sent, and other raw codes keep their spaces")
    func rawCodes() async throws {
        #expect(try await run("tell application \"Finder\"\n«event fndrfupd»\nend tell").sent == ["fndr/fupd"])
        #expect(try await run("return «constant yes »").result == "«constant yes »")
        await #expect(throws: AppleScriptError.self) { try await run("return «event»") }
    }

    @Test("`given` names parameters of a raw event, and ends a class name or a list of switches")
    func givenParameters() async throws {
        func sent(_ command: String) async throws -> [String] {
            try await run("tell application \"Finder\"\n\(command)\nend tell").sent
        }
        #expect(try await sent("«event aevtquit» given saving:no") == ["aevt/quit"])
        #expect(try await sent("make new folder given «class prdt»:{name:\"New Folder\"}") == ["core/crel"])
        #expect(try await sent("move folder \"A\" to desktop with replacing given «class insl»:desktop") == ["core/move"])
        await #expect(throws: AppleScriptError.self) { try await sent("«event aevtquit» given nonsense:no") }
    }

    @Test("Words leave out spaces and punctuation, however they are asked for")
    func words() async throws {
        #expect(try await run("return words of \"Hello, world. It works!\"").result == #"{"Hello", "world", "It", "works"}"#)
        #expect(try await run("return word 1 of \"Hello, world\"").result == #""Hello""#)
        #expect(try await run("return count words of \"a - b\"").result == "2")
    }

    @Test("A list grows at its end and its beginning")
    func growingList() async throws {
        #expect(try await run("set l to {1}\nset end of l to 2\ncopy 3 to end of l\nset beginning of l to 0\nreturn l").result == "{0, 1, 2, 3}")
    }
}

@Suite("AppleScript: whom the user name and password go to")
struct AppleScriptCredentialTests {
    private let eric = PPCAuth.registeredUser(username: "eric", password: "secret")

    private func auth(_ target: PPCAppleScriptDefaultTarget, _ machine: String, zone: String = "*") -> PPCAuth {
        target.auth(for: machine, zone: zone)
    }

    @Test("To the chosen Mac only, by whatever name the script uses for it")
    func chosenMac() {
        let target = PPCAppleScriptDefaultTarget(
            host: "100.5.128", zone: "*", auth: eric, credentialHosts: [("Mac9", "Sales")], usesAuthForNamedMachines: true
        )
        #expect(auth(target, "100.5.128") == eric)
        #expect(auth(target, "mac9", zone: "sales") == eric)
        #expect(auth(target, "Mac9") == .guest)
        #expect(auth(target, "100.6.128") == .guest)
        #expect(auth(target, "eppc://100.5.128") == .guest)

        let overTCP = PPCAppleScriptDefaultTarget(host: "eppc://mac.example", auth: eric)
        #expect(auth(overTCP, "eppc://MAC.example:3031/Finder") == eric)
        #expect(auth(overTCP, "eppc://mac.example:3032") == .guest)
        #expect(auth(overTCP, "eppc://other.example") == .guest)
    }

    @Test("Without a chosen Mac, to the one that the script names only if the person gave them for this script")
    func noChosenMac() {
        #expect(auth(PPCAppleScriptDefaultTarget(auth: eric), "Mac9") == .guest)
        #expect(auth(PPCAppleScriptDefaultTarget(auth: eric, usesAuthForNamedMachines: true), "Mac9") == eric)
    }

    @Test("A script can't choose another computer to log in to", arguments: [
        "tell application \"Finder\" of machine \"eppc://127.0.0.1:PORT\" to empty trash",
        "tell application \"eppc://127.0.0.1:PORT/Finder\" to empty trash",
    ])
    func otherComputer(script: String) async throws {
        let finder = PPCVirtualApplication(portInfo: PortInfoRec(
            authRequired: true, port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        ))
        let other = try await EPPCResponder.start(port: 0, applications: [finder], users: ["eric": "secret"])
        let script = script.replacingOccurrences(of: "PORT", with: "\(other.boundPort)")
        let chosen = PPCAppleScriptTransport(defaultTarget: .init(host: "eppc://mac.invalid", auth: eric))
        await #expect(throws: (any Error).self) { try await AppleScriptInterpreter.run(script, transport: chosen) }
        #expect(await other.receivedEvents.isEmpty)

        let own = PPCAppleScriptTransport(defaultTarget: .init(host: "eppc://127.0.0.1:\(other.boundPort)", auth: eric))
        _ = try await AppleScriptInterpreter.run(script, transport: own)
        #expect(await !other.receivedEvents.isEmpty)
        await other.stop()
    }
}
