// RemoteInputQueueTests.swift
// AfterTalkGUITests

import Testing
@testable import AfterTalkGUI

@Suite("Input to remote screens")
struct RemoteInputQueueTests {
    private actor Mac {
        var events: [Int] = []
        func take(_ event: Int) async {
            // A suspension lets a sender that doesn't wait overtake.
            await Task.yield()
            events.append(event)
        }
    }

    @Test("Events arrive in the order in which they were made", .timeLimit(.minutes(1)))
    func order() async {
        let mac = Mac()
        let queue = RemoteInputQueue()
        for event in 0..<1000 { queue.add { await mac.take(event) } }
        await withCheckedContinuation { done in queue.add { done.resume() } }
        #expect(await mac.events == Array(0..<1000))
    }
}
