import Foundation
import Testing
@testable import AppleScriptEngine
@testable import PPCToolbox

@Suite("AppleScript connections after a failed event")
struct AppleScriptSessionRecoveryTests {
    @Test("The event after a timeout gets a new connection")
    func eventAfterTimeout() async throws {
        let application = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false, port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
            ),
            handler: { event in
                // Longer than any timeout here; ends when the responder stops.
                if event.eventID == "slow" { try? await Task.sleep(for: .seconds(5)) }
                return AppleEvent.reply(to: event, directObject: .text("ok"))
            }
        )
        let responder = try await EPPCResponder.start(port: 0, applications: [application], users: ["e": "p"])
        let host = "eppc://127.0.0.1:\(responder.boundPort)"
        let target = AppleScriptTargetSpec(
            application: "Finder", machine: nil, zone: "*", auth: .registeredUser(username: "e", password: "p")
        )
        let impatient = PPCAppleScriptTransport(defaultTarget: .init(host: host, replyTimeout: .seconds(1)))
        _ = try await impatient.sendAppleEvent(AppleEvent(eventClass: "test", eventID: "fast"), to: target, expectReply: true)
        await #expect(throws: PPCError.timedOut) {
            try await impatient.sendAppleEvent(AppleEvent(eventClass: "test", eventID: "slow"), to: target, expectReply: true)
        }
        let reply = try await impatient.sendAppleEvent(
            AppleEvent(eventClass: "test", eventID: "fast"), to: target, expectReply: true
        )
        #expect(reply?.directObject == .text("ok"))
        await impatient.closeAll()
        await responder.stop()
    }
}
