// ServiceRunnerTests.swift
// AfterTalkGUITests

import Foundation
import Testing
@testable import AfterTalkGUI

/// A server whose start and stop take until the test says so.
@MainActor
private final class FakeServer {
    /// Holds callers back until it is opened.
    @MainActor
    final class Gate {
        private var isOpen: Bool
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(isOpen: Bool) { self.isOpen = isOpen }

        func pass() async {
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }

        func open() {
            isOpen = true
            for caller in waiting { caller.resume() }
            waiting = []
        }
    }

    let starting: Gate
    let stopping: Gate
    private(set) var log: [String] = []
    /// Servers that are up. Two at once would fight over the port.
    private(set) var open = 0
    private(set) var mostOpen = 0

    init(startsAtOnce: Bool = true, stopsAtOnce: Bool = true) {
        starting = Gate(isOpen: startsAtOnce)
        stopping = Gate(isOpen: stopsAtOnce)
    }

    func note(_ line: String) { log.append(line) }

    /// Starts this server in `runner` the way a service does.
    func start(in runner: ServiceRunner, name: String, failing: Bool = false) {
        runner.start { run in
            var isUp = false
            run.onStop {
                await self.stopping.pass()
                if isUp { self.open -= 1 }
                isUp = false
            }
            self.note("\(name) starts")
            await self.starting.pass()
            if failing { throw StartProblem("no port") }
            isUp = true
            self.open += 1
            self.mostOpen = max(self.mostOpen, self.open)
            try run.checkWanted()
            self.note("\(name) runs")
            await run.untilStopped()
        } ended: { error in
            self.note("\(name) ended\(error.map { ", \($0.localizedDescription)" } ?? "")")
        }
    }

    func wait(for line: String) async throws { try await waitUntil { self.log.contains(line) } }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Nothing happened for 10 seconds.")
        try await Task.sleep(for: .milliseconds(1))
    }
}

@MainActor
@Suite("Starting and stopping one service")
struct ServiceRunnerTests {
    @Test("A stop during a slow start wins")
    func stopDuringStart() async throws {
        let runner = ServiceRunner(), server = FakeServer(startsAtOnce: false)
        server.start(in: runner, name: "A")
        try await server.wait(for: "A starts")
        runner.stop { server.note("off") }
        #expect(!runner.isActive)
        server.starting.open()
        try await server.wait(for: "off")
        #expect(server.log == ["A starts", "off"])
        #expect(server.open == 0)
    }

    @Test("A stop reaches the server while it is still starting")
    func stopReachesStartingServer() async throws {
        let runner = ServiceRunner(), gate = FakeServer.Gate(isOpen: false)
        var hasBegun = false
        runner.start { run in
            // The start only returns because the server is told to stop.
            run.onStop { gate.open() }
            hasBegun = true
            await gate.pass()
            try run.checkWanted()
        } ended: { _ in Issue.record("The run was stopped, it did not end.") }
        try await waitUntil { hasBegun }
        runner.stop()
        await runner.waitUntilStopped()
    }

    @Test("A start during a slow stop waits for it")
    func startDuringStop() async throws {
        let runner = ServiceRunner(), server = FakeServer(stopsAtOnce: false)
        server.start(in: runner, name: "A")
        try await server.wait(for: "A runs")
        runner.stop { server.note("off") }
        server.start(in: runner, name: "B")
        #expect(runner.isActive)
        try await Task.sleep(for: .milliseconds(20))
        #expect(server.log == ["A starts", "A runs"])
        server.stopping.open()
        try await server.wait(for: "B runs")
        // The first stop is out of date, so it must not say that the service is off.
        #expect(server.log == ["A starts", "A runs", "B starts", "B runs"])
        #expect(server.open == 1 && server.mostOpen == 1)
        runner.stop()
        await runner.waitUntilStopped()
        #expect(server.open == 0)
    }

    @Test("After three quick toggles only the last start counts")
    func quickToggles() async throws {
        let runner = ServiceRunner(), server = FakeServer()
        for name in ["A", "B", "C"] {
            server.start(in: runner, name: name)
            runner.stop { server.note("off") }
        }
        server.start(in: runner, name: "D")
        try await server.wait(for: "D runs")
        #expect(server.log == ["D starts", "D runs"])
        #expect(server.mostOpen == 1)
        runner.stop { server.note("off") }
        await runner.waitUntilStopped()
        #expect(server.log.last == "off" && server.open == 0)
    }

    @Test("Quitting waits until a stopped service has closed its ports")
    func waitsForStops() async throws {
        let runner = ServiceRunner()
        let server = FakeServer(stopsAtOnce: false)
        server.start(in: runner, name: "A")
        while server.open == 0 { try await Task.sleep(for: .milliseconds(5)) }
        runner.stop()
        let waiting = Task {
            await ServiceRunner.waitUntilAllStopped()
            return server.open
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(server.open == 1)
        server.stopping.open()
        #expect(await waiting.value == 0)
    }

    @Test("Starting a running service restarts it")
    func restart() async throws {
        let runner = ServiceRunner(), server = FakeServer()
        server.start(in: runner, name: "A")
        try await server.wait(for: "A runs")
        server.start(in: runner, name: "B")
        try await server.wait(for: "B runs")
        #expect(server.log == ["A starts", "A runs", "B starts", "B runs"])
        #expect(server.open == 1 && server.mostOpen == 1)
        runner.stop()
        await runner.waitUntilStopped()
    }

    @Test("A failed start says why once everything is stopped, and the next one works")
    func failingStart() async throws {
        let runner = ServiceRunner(), server = FakeServer(stopsAtOnce: false)
        server.start(in: runner, name: "A", failing: true)
        try await server.wait(for: "A starts")
        try await Task.sleep(for: .milliseconds(20))
        #expect(server.log == ["A starts"] && runner.isActive)
        server.stopping.open()
        try await server.wait(for: "A ended, no port")
        #expect(!runner.isActive)
        server.start(in: runner, name: "B")
        try await server.wait(for: "B runs")
        runner.stop()
        await runner.waitUntilStopped()
    }

    @Test("A failure after the stop is not shown")
    func failureAfterStop() async throws {
        let runner = ServiceRunner(), server = FakeServer(startsAtOnce: false)
        server.start(in: runner, name: "A", failing: true)
        try await server.wait(for: "A starts")
        runner.stop { server.note("off") }
        server.starting.open()
        await runner.waitUntilStopped()
        #expect(server.log == ["A starts", "off"])
    }

    @Test("What a poll read before the stop is not shown after it")
    func pollAfterStop() async throws {
        let runner = ServiceRunner(), gate = FakeServer.Gate(isOpen: false)
        var reads = 0, shown = 0
        runner.start { run in
            await run.poll(every: .milliseconds(1)) {
                reads += 1
                if reads == 3 { await gate.pass() }
                return reads
            } show: { shown = $0 }
        } ended: { _ in Issue.record("The run was stopped, it did not end.") }
        try await waitUntil { reads == 3 }
        runner.stop()
        gate.open()
        await runner.waitUntilStopped()
        #expect(reads == 3 && shown == 2)
    }

    @Test("A stop doesn't wait for the pause between two polls")
    func stopDuringPause() async throws {
        let runner = ServiceRunner()
        var shown = 0
        runner.start { run in
            await run.poll(every: .seconds(3600)) { 1 } show: { shown = $0 }
        } ended: { _ in }
        try await waitUntil { shown == 1 }
        runner.stop()
        await runner.waitUntilStopped()
    }

    @Test("A run can end by itself")
    func endsByItself() async throws {
        let runner = ServiceRunner()
        var current: ServiceRunner.Run?
        var log: [String] = []
        runner.start { run in
            run.onStop { log.append("stopped") }
            current = run
            await run.untilStopped()
        } ended: { error in log.append(error == nil ? "ended" : "failed") }
        try await waitUntil { current != nil }
        current?.end()
        await runner.waitUntilStopped()
        #expect(log == ["stopped", "ended"] && !runner.isActive)
    }

    @Test("The parts of a run stop in the opposite order")
    func partsStopInReverse() async throws {
        let runner = ServiceRunner()
        var log: [Int] = []
        runner.start { run in
            for part in 1...3 { run.onStop { log.append(part) } }
        } ended: { _ in }
        await runner.waitUntilStopped()
        #expect(log == [3, 2, 1])
    }

    @Test("A part is never stopped twice at the same time")
    func partsStopOneAtATime() async throws {
        let runner = ServiceRunner(), gate = FakeServer.Gate(isOpen: false)
        var stopping = 0, mostStopping = 0, hasBegun = false
        runner.start { run in
            run.onStop {
                stopping += 1
                mostStopping = max(mostStopping, stopping)
                await gate.pass()
                stopping -= 1
            }
            hasBegun = true
            // Returns at the stop, so the end of the run and the stop both stop the part.
            await run.untilStopped()
        } ended: { _ in }
        try await waitUntil { hasBegun }
        runner.stop()
        try await waitUntil { stopping > 0 }
        try await Task.sleep(for: .milliseconds(20))
        gate.open()
        await runner.waitUntilStopped()
        #expect(mostStopping == 1 && stopping == 0)
    }

    @Test("A stopped server is released, even if it reports to its run")
    func releasesServer() async throws {
        final class Server { var onUpdate: (() -> Bool)? }
        let runner = ServiceRunner()
        weak var latest: Server?
        for stopsItself in [false, true] {
            var hasBegun = false
            runner.start { run in
                let server = Server()
                server.onUpdate = { run.isWanted }
                run.onStop { _ = server }
                latest = server
                hasBegun = true
                if !stopsItself { await run.untilStopped() }
            } ended: { _ in }
            try await waitUntil { hasBegun }
            if !stopsItself { runner.stop() }
            await runner.waitUntilStopped()
            try await waitUntil { latest == nil }
        }
    }
}
