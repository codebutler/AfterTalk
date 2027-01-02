// AFPCatalogCache.swift
// AFPServer
//
// The folder tree that FPCatSearch looks through, shared by all sessions of a server.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import Utilities

/// Everything in a volume at one moment, in the order in which ``AFPSessionHandler`` searches it.
struct AFPCatalogSnapshot: Sendable {
    let items: [ServerFileInfo]
    /// Digest of the tree and of the two counters. A `CatPosition` is valid for this digest only.
    let stamp: UInt64
    /// The counters of changes made through AFP, read before the walk began.
    fileprivate let counters: Counters
    fileprivate let expires: ContinuousClock.Instant

    /// How often the names and contents of the volume had changed when the snapshot was taken.
    fileprivate struct Counters: Sendable {
        let shared: UInt64
        let volume: UInt64
        func includes(_ other: Counters) -> Bool { shared >= other.shared && volume >= other.volume }
    }
}

/// Reads the tree of a volume for FPCatSearch (*AFP Version 2.1* pp. 23-28).
///
/// A volume is walked by one task at a time: a search that begins meanwhile waits for that walk. A
/// tree that took long to read is kept for ten times as long, at most a minute, for the next pages of
/// the search and for other searches. A change made through AFP is always seen at once, a change made
/// on the host when the tree is read next. A small tree is read for every page.
actor AFPCatalogCache {
    /// Trees read faster than this are not kept.
    private let keepingThreshold: Duration
    /// How much is read from a volume of another server.
    private let remoteLimit: AFPTreeLimit
    private var kept: [UInt16: AFPCatalogSnapshot] = [:]
    private var walks: [UInt16: Task<AFPCatalogSnapshot, any Error>] = [:]

    init(keepingThreshold: Duration = .milliseconds(500), remoteLimit: AFPTreeLimit = AFPTreeLimit()) {
        self.keepingThreshold = keepingThreshold
        self.remoteLimit = remoteLimit
    }

    /// The tree of `volume`, no older than the last change made through AFP.
    func snapshot(
        of volume: any AFPServerVolume, encoding: MacScriptEncoding, generation: @Sendable () -> UInt64
    ) async throws -> AFPCatalogSnapshot {
        let wanted = AFPCatalogSnapshot.Counters(shared: generation(), volume: await volume.catalogModificationStamp())
        while true {
            if let snapshot = kept[volume.volumeID], snapshot.counters.includes(wanted), snapshot.expires > .now {
                return snapshot
            }
            if let walk = walks[volume.volumeID] {
                let snapshot = try await walk.value
                if snapshot.counters.includes(wanted) { return snapshot }
                continue
            }
            // Not tied to the session that asks first: others may wait for it too.
            let walk = Task(priority: .utility) {
                defer { walks[volume.volumeID] = nil }
                return try await read(volume, encoding: encoding, counters: wanted)
            }
            walks[volume.volumeID] = walk
            return try await walk.value
        }
    }

    private func read(
        _ volume: any AFPServerVolume, encoding: MacScriptEncoding, counters: AFPCatalogSnapshot.Counters
    ) async throws -> AFPCatalogSnapshot {
        let started = ContinuousClock.now
        let items = try await Self.collect(
            from: volume, encoding: encoding, limit: volume.isRemoteAFP ? remoteLimit : nil
        )
        let stamp = await Self.stamp(counters, of: items)
        let elapsed = ContinuousClock.now - started
        let lifetime = min(elapsed * 10, .seconds(60))
        let snapshot = AFPCatalogSnapshot(items: items, stamp: stamp, counters: counters, expires: .now + lifetime)
        kept[volume.volumeID] = nil
        if elapsed >= keepingThreshold {
            kept[volume.volumeID] = snapshot
            Task { [weak self] in
                try? await Task.sleep(for: lifetime)
                await self?.dropExpired()
            }
        }
        return snapshot
    }

    private func dropExpired() {
        kept = kept.filter { $0.value.expires > .now }
    }

    // MARK: - Deterministic Catalog Traversal & Digest

    /// Traverses the volume catalog breadth-first from root (`dirID = 2`) in a deterministic order
    /// (children sorted by folded MacRoman name, exact name, then `nodeID`).
    ///
    /// A volume of another server has a `limit`, because that server may list new folders for ever.
    ///
    /// Per *AFP Version 2.1* p. 23, unreadable subdirectories (`kFPAccessDenied`) are skipped
    /// rather than aborting the search.
    private static func collect(
        from volume: any AFPServerVolume, encoding: MacScriptEncoding, limit: AFPTreeLimit?
    ) async throws -> [ServerFileInfo] {
        var limit = limit
        var result: [ServerFileInfo] = []
        var queue: [UInt32] = [2]
        var visitedDirs: Set<UInt32> = [2]
        var head = 0

        while head < queue.count {
            let dirID = queue[head]
            head += 1

            let children: [ServerFileInfo]
            do {
                children = try await volume.enumerate(directoryID: dirID, path: "")
            } catch let error as AFPVolumeError
                where error.resultCode == AFPResultCode.accessDenied.rawValue
                || error.resultCode == AFPResultCode.dirNotFound.rawValue
                || error.resultCode == AFPResultCode.objectNotFound.rawValue {
                // Skip inaccessible or concurrently vanished subdirectories (AFP 2.1 p. 23).
                continue
            }

            try limit?.count(items: children.count)
            let sorted = children.sorted { lhs, rhs in
                let lhsFold = encoding.foldKey(lhs.name)
                let rhsFold = encoding.foldKey(rhs.name)
                if lhsFold != rhsFold {
                    return lhsFold.lexicographicallyPrecedes(rhsFold)
                }
                if lhs.name != rhs.name {
                    return lhs.name < rhs.name
                }
                return lhs.nodeID < rhs.nodeID
            }

            for item in sorted {
                result.append(item)
                // A linked folder is in the share under its own path too, so searching it there
                // is enough. Following links could go around a loop of them without end.
                if item.isDirectory && !item.isLink && visitedDirs.insert(item.nodeID).inserted {
                    queue.append(item.nodeID)
                }
            }
        }

        return result
    }

    /// Computes a 64-bit FNV-1a catalog stamp combining server/volume mutation counters with a
    /// structural + metadata digest of `catalog`, detecting both AFP-originated mutations and
    /// external host-filesystem mutations between paginated `FPCatSearch` calls.
    private static func stamp(_ counters: AFPCatalogSnapshot.Counters, of catalog: [ServerFileInfo]) async -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01B3

        @inline(__always)
        func mixByte(_ b: UInt8) {
            hash ^= UInt64(b)
            hash &*= prime
        }
        @inline(__always)
        func mixUInt64(_ v: UInt64) {
            for shift in stride(from: 56, through: 0, by: -8) {
                mixByte(UInt8(truncatingIfNeeded: v >> shift))
            }
        }
        @inline(__always)
        func mixUInt32(_ v: UInt32) {
            for shift in stride(from: 24, through: 0, by: -8) {
                mixByte(UInt8(truncatingIfNeeded: v >> shift))
            }
        }
        @inline(__always)
        func mixUInt16(_ v: UInt16) {
            mixByte(UInt8(truncatingIfNeeded: v >> 8))
            mixByte(UInt8(truncatingIfNeeded: v))
        }

        mixUInt64(counters.shared)
        mixUInt64(counters.volume)
        mixUInt64(UInt64(catalog.count))

        for (index, item) in catalog.enumerated() {
            // Other sessions need this thread too.
            if index % 1_000 == 999 { await Task.yield() }
            mixUInt32(item.parentDirectoryID)
            mixUInt32(item.nodeID)
            mixByte(item.isDirectory ? 1 : 0)
            mixUInt16(item.attributes)
            mixUInt32(item.creationDate)
            mixUInt32(item.modificationDate)
            mixUInt32(item.backupDate)
            mixUInt64(UInt64(bitPattern: item.dataForkLength))
            mixUInt64(UInt64(bitPattern: item.resourceForkLength))
            mixUInt16(item.offspringCount)
            for b in item.name.utf8 { mixByte(b) }
            mixByte(0xFF)
            for b in item.finderInfo.prefix(32) { mixByte(b) }
        }

        return hash
    }
}
