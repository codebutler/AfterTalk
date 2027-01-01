// LockedTests.swift
// UtilitiesTests

import Testing
import Utilities

@Suite struct LockedTests {
    @Test func countsFromManyTasks() async {
        let count = Locked(0)
        await withTaskGroup { group in
            for _ in 0..<50 {
                group.addTask { for _ in 0..<1_000 { count.withLock { $0 += 1 } } }
            }
        }
        #expect(count.withLock { $0 } == 50_000)
    }

    @Test func passesErrorsOnAndLetsGo() {
        struct Refused: Error {}
        let value = Locked("a")
        #expect(throws: Refused.self) {
            try value.withLock { text in
                text = "b"
                throw Refused()
            }
        }
        #expect(value.withLock { $0 } == "b")
    }
}
