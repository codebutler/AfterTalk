// TemporaryValuesTests.swift
// SharedTests

import Shared
import Synchronization
import Testing

@Suite("Values that replace stored ones for a while")
struct TemporaryValuesTests {
    private func begin(_ values: TemporaryValues, _ stored: borrowing Mutex<String?>, _ value: String) {
        let old = stored.withLock { $0 }
        values.begin("key", load: { old }, store: {})
        stored.withLock { $0 = value }
    }

    @Test("Two uses at once give back what was there before the first", arguments: ["saved", nil])
    func overlapping(original: String?) {
        let values = TemporaryValues(), stored = Mutex(original)
        begin(values, stored, "first")
        begin(values, stored, "second")
        values.end("key") { value in stored.withLock { $0 = value } }
        #expect(stored.withLock { $0 } == "second")
        values.end("key") { value in stored.withLock { $0 = value } }
        #expect(stored.withLock { $0 } == original)
    }

    @Test("A value that one of them keeps stays")
    func kept() {
        let values = TemporaryValues(), stored = Mutex<String?>(nil)
        begin(values, stored, "temporary")
        begin(values, stored, "kept")
        values.keep("key", value: "kept")
        values.end("key") { value in stored.withLock { $0 = value } }
        #expect(stored.withLock { $0 } == "kept")
    }
}
