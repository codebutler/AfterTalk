// DirectoryListingCacheTests.swift
// AFPProtocolTests

import Testing
import AFPProtocol

@Suite("Listing a folder page by page")
struct DirectoryListingCacheTests {
    private let start = ContinuousClock.now

    @Test("Later pages come from the listing that the first page got")
    func pages() {
        var cache = DirectoryListingCache<String>()
        #expect(cache.items(from: 3, of: 2, now: start) == nil)
        cache.store(["a", "b", "c", "d"], from: 1, of: 2, now: start)
        #expect(cache.items(from: 3, of: 2, now: start) == ["c", "d"])
        #expect(cache.items(from: 5, of: 2, now: start) == [])
        #expect(cache.items(from: 3, of: 9, now: start) == nil)
        cache.remove(2)
        #expect(cache.items(from: 3, of: 2, now: start) == nil)
    }

    @Test("A listing that starts in the middle does not answer for what is before it")
    func startsInTheMiddle() {
        var cache = DirectoryListingCache<String>()
        cache.store(["j", "k"], from: 10, of: 2, now: start)
        #expect(cache.items(from: 9, of: 2, now: start) == nil)
        #expect(cache.items(from: 11, of: 2, now: start) == ["k"])
    }

    @Test("A listing that nobody reads for 30 seconds is forgotten, and so is the oldest of many")
    func limits() {
        var cache = DirectoryListingCache<String>()
        cache.store(["a"], from: 1, of: 2, now: start)
        #expect(cache.items(from: 1, of: 2, now: start + .seconds(20)) != nil)
        #expect(cache.items(from: 1, of: 2, now: start + .seconds(40)) != nil)
        #expect(cache.items(from: 1, of: 2, now: start + .seconds(70)) == nil)

        for folder in 1...9 as ClosedRange<UInt32> {
            cache.store(["a"], from: 1, of: folder, now: start + .seconds(70) + .milliseconds(Int(folder)))
        }
        #expect(cache.items(from: 1, of: 1, now: start + .seconds(71)) == nil)
        #expect(cache.items(from: 1, of: 2, now: start + .seconds(71)) != nil)
    }
}
