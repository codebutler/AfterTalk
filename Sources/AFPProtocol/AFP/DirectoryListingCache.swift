// DirectoryListingCache.swift
// AFPProtocol

/// Keeps the listing of a folder while a program reads it page by page.
///
/// macOS asks a file system for one buffer of entries at a time and says where to go on. `FPEnumerate` can start at
/// an index too (*Inside AppleTalk, 2nd Ed.*, Ch. 13), but asking again for every page reads the rest of the folder
/// each time, and the indexes move when a file is deleted in between, so that others are left out.
public struct DirectoryListingCache<Item> {
    /// What the server listed for one folder.
    private struct Listing {
        /// The server's index of the first item, counted from 1.
        let firstIndex: Int
        let items: [Item]
        var lastRead: ContinuousClock.Instant
    }

    /// How long the next page may take. A program that stopped in the middle does not say so.
    private static var lifetime: Duration { .seconds(30) }
    private static var maxListings: Int { 8 }

    private var listings: [UInt32: Listing] = [:]

    public init() {}

    /// Keeps what the server listed for a folder from `index` on, in place of an earlier listing.
    public mutating func store(_ items: [Item], from index: Int, of folder: UInt32, now: ContinuousClock.Instant = .now) {
        removeExpired(now: now)
        listings[folder] = nil
        if listings.count >= Self.maxListings, let oldest = listings.min(by: { $0.value.lastRead < $1.value.lastRead }) {
            listings[oldest.key] = nil
        }
        listings[folder] = Listing(firstIndex: index, items: items, lastRead: now)
    }

    /// The items of a folder from `index` on, or `nil` if the server has to be asked.
    public mutating func items(from index: Int, of folder: UInt32, now: ContinuousClock.Instant = .now) -> [Item]? {
        removeExpired(now: now)
        guard let listing = listings[folder], index >= listing.firstIndex else { return nil }
        listings[folder]?.lastRead = now
        return Array(listing.items.dropFirst(index - listing.firstIndex))
    }

    /// Forgets a folder that was read to its end.
    public mutating func remove(_ folder: UInt32) {
        listings[folder] = nil
    }

    public mutating func removeAll() {
        listings.removeAll()
    }

    private mutating func removeExpired(now: ContinuousClock.Instant) {
        listings = listings.filter { now - $0.value.lastRead < Self.lifetime }
    }
}
