// TemporaryValuesTests.swift
// SharedTests

import Shared
import Testing

@Suite("Values that replace stored ones for a while")
struct TemporaryValuesTests {
    private final class Stored {
        var value: String?
        init(_ value: String?) { self.value = value }
    }

    private func begin(_ values: TemporaryValues, _ stored: Stored, _ value: String) -> Bool {
        values.begin("key", value: value, load: { stored.value }, store: { stored.value = value })
    }

    private func end(_ values: TemporaryValues, _ stored: Stored) {
        values.end("key") { stored.value = $0 }
    }

    @Test("Two uses at once give back what was there before the first", arguments: ["saved", nil])
    func overlapping(original: String?) {
        let values = TemporaryValues(), stored = Stored(original)
        #expect(begin(values, stored, "temporary") && begin(values, stored, "temporary"))
        end(values, stored)
        #expect(stored.value == "temporary")
        end(values, stored)
        #expect(stored.value == original)
    }

    @Test("A different value waits until the first is no longer used")
    func different() {
        let values = TemporaryValues(), stored = Stored("saved")
        #expect(begin(values, stored, "first"))
        #expect(!begin(values, stored, "second"))
        #expect(stored.value == "first")
        end(values, stored)
        #expect(begin(values, stored, "second"))
        end(values, stored)
        #expect(stored.value == "saved")
    }

    @Test("A value that one of them keeps stays, whichever ends first", arguments: [true, false])
    func kept(keepsFirst: Bool) {
        let values = TemporaryValues(), stored = Stored("saved")
        #expect(begin(values, stored, "kept") && begin(values, stored, "kept"))
        if keepsFirst { values.keep("key") }
        end(values, stored)
        if !keepsFirst { values.keep("key") }
        #expect(stored.value == "kept")
    }
}
