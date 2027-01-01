import Testing
@testable import AFPServer

@Suite("When a DSI server gives a client up")
struct DSISessionClockTests {
    private let start = ContinuousClock.now
    private let timing = ASPServerTiming()

    @Test("A silent client gets tickles for two minutes and is then closed")
    func silence() {
        var clock = DSISessionClock(now: start)
        clock.isLoggedIn = true
        #expect(clock.nextAction(timing: timing, now: start + .seconds(119)) == .sendTickle)
        #expect(clock.nextAction(timing: timing, now: start + .seconds(120)) == .closeSilent)
        clock.noteActivity(now: start + .seconds(100))
        #expect(clock.nextAction(timing: timing, now: start + .seconds(219)) == .sendTickle)
    }

    @Test("A client that never logs in is closed even when it keeps talking")
    func noLogin() {
        var clock = DSISessionClock(now: start)
        clock.noteActivity(now: start + .seconds(600))
        #expect(clock.nextAction(timing: timing, now: start + .seconds(600)) == .sendTickle)
        #expect(clock.nextAction(timing: timing, now: start + .seconds(601)) == .closeNeverLoggedIn)
    }

    @Test("A sleeping client is left alone until its time is over or it sends a command")
    func sleep() {
        var clock = DSISessionClock(now: start)
        clock.isLoggedIn = true
        clock.setSleep(.seconds(3600), now: start)
        clock.noteActivity(now: start + .seconds(30))
        #expect(clock.nextAction(timing: timing, now: start + .seconds(3599)) == .wait)
        #expect(clock.nextAction(timing: timing, now: start + .seconds(3600)) == .sendTickle)
        #expect(clock.nextAction(timing: timing, now: start + .seconds(3720)) == .closeSilent)

        // It was heard from after its time was over.
        clock.setSleep(.seconds(3600), now: start)
        clock.noteActivity(now: start + .seconds(3900))
        #expect(clock.nextAction(timing: timing, now: start + .seconds(3900)) == .sendTickle)

        clock.setSleep(.seconds(3600), now: start)
        clock.noteActivity(isCommand: true, now: start + .seconds(60))
        #expect(clock.nextAction(timing: timing, now: start + .seconds(180)) == .closeSilent)
    }
}
