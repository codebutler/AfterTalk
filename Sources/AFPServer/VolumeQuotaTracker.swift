// VolumeQuotaTracker.swift
// AFPServer
//
// Counts the space that a shared folder with a size limit uses.

#if !os(WASI)
import Foundation
import AFPProtocol
import Utilities

/// Thread-safe O(1) volume quota tracker shared between ``LocalFilesystemVolume`` and its open
/// ``LocalForkHandle`` instances.
///
/// Tracks logical bytes stored inside `rootPath` (including `.sparsebundle` bands and `._*`
/// AppleDouble sidecars) so `FPWrite`, `FPWriteExt`, and `FPSetForkParms` enforce volume quotas
/// in O(1) time without rescanning the directory tree on every write packet, while
/// `FPGetVolParms` refreshes the exact usage from disk so external changes are reflected.
final class VolumeQuotaTracker: Sendable {
    /// Bytes per megabyte (1 MiB = 1,048,576 bytes, matching AFP/Netatalk `vol size limit`).
    static let bytesPerMegabyte: UInt64 = 1_048_576

    private struct State {
        var quotaBytes: UInt64?
        var usedBytes: UInt64?
        var lastScan: ContinuousClock.Instant?
        /// Everything reserved by ``reserveGrowth(_:)`` so far.
        var grown: UInt64 = 0
    }

    private let rootPath: URL
    private let state: Locked<State>

    init(rootPath: URL, quotaMegabytes: UInt64?) {
        self.rootPath = rootPath
        self.state = Locked(State(quotaBytes: Self.quotaBytes(forMegabytes: quotaMegabytes)))
    }

    static func quotaBytes(forMegabytes megabytes: UInt64?) -> UInt64? {
        guard let mb = megabytes, mb > 0 else { return nil }
        let (bytes, overflow) = mb.multipliedReportingOverflow(by: bytesPerMegabyte)
        return overflow ? UInt64.max : bytes
    }

    /// Update the active quota limit in megabytes (`nil` or `0` disables quota enforcement).
    func setQuotaMegabytes(_ megabytes: UInt64?) {
        state.withLock { state in
            state.quotaBytes = Self.quotaBytes(forMegabytes: megabytes)
        }
    }

    /// Current quota cap in bytes, or `nil` if unlimited.
    var quotaBytes: UInt64? {
        state.withLock { $0.quotaBytes }
    }

    /// Recompute exact bytes used under `rootPath` and cache the result.
    ///
    /// Walks `rootPath` including hidden files and `.sparsebundle` band subdirectories,
    /// skipping symbolic links so external targets are never counted.
    @discardableResult
    func refreshUsedBytesFromDisk() -> UInt64 {
        let grownBefore = state.withLock { $0.grown }
        let computed = Self.computeDirectoryUsedBytes(at: rootPath)
        return state.withLock { state in
            // Forks grow on their own queues meanwhile. The scan may have missed that, and counting
            // it twice only lasts until the next scan.
            let used = computed &+ (state.grown &- grownBefore)
            state.usedBytes = used
            state.lastScan = .now
            return used
        }
    }

    /// The usage for `FPGetVolParms`, which the Finder asks for all the time. Between scans of the
    /// disk, at most one per `maxAge`, it is kept up to date by ``reserveGrowth(_:)`` and
    /// ``recordShrink(_:)``.
    func usedBytes(maxAge: Duration = .seconds(30)) -> UInt64 {
        let known = state.withLock { state -> UInt64? in
            guard let used = state.usedBytes, let lastScan = state.lastScan, .now - lastScan < maxAge else { return nil }
            return used
        }
        return known ?? refreshUsedBytesFromDisk()
    }

    /// Atomically check and reserve `delta` bytes of growth before extending a fork.
    ///
    /// Throws ``AFPVolumeError/diskFull`` (`kFPDiskFull -5008`) without mutating tracked usage
    /// when a quota is active and `usedBytes + delta > quotaBytes`.
    func reserveGrowth(_ delta: UInt64) throws {
        guard delta > 0 else { return }
        let activeQuota = state.withLock { $0.quotaBytes }
        guard activeQuota != nil else { return }

        // Lazily initialize baseline usage from disk once when a quota is active.
        let needsInit = state.withLock { $0.usedBytes == nil }
        if needsInit {
            let scanned = Self.computeDirectoryUsedBytes(at: rootPath)
            state.withLock { state in
                if state.usedBytes == nil {
                    state.usedBytes = scanned
                }
            }
        }

        try state.withLock { state in
            guard let currentLimit = state.quotaBytes else { return }
            let currentUsed = state.usedBytes ?? 0
            let (projected, overflow) = currentUsed.addingReportingOverflow(delta)
            if overflow || projected > currentLimit {
                throw AFPVolumeError(.diskFull, "Volume quota (\(currentLimit) bytes) exceeded")
            }
            state.usedBytes = projected
            state.grown &+= delta
        }
    }

    /// Subtract `delta` bytes when a fork is truncated, a file is deleted, or a reserved write fails.
    func recordShrink(_ delta: UInt64) {
        guard delta > 0 else { return }
        state.withLock { state in
            if let current = state.usedBytes {
                state.usedBytes = current > delta ? (current - delta) : 0
            }
        }
    }

    /// Invalidate cached usage so the next quota check rescans disk (e.g. after directory removal).
    func markDirty() {
        state.withLock { $0.usedBytes = nil }
    }

    /// Compute total regular-file bytes inside `rootURL` (including hidden files and subdirectories,
    /// excluding symlinks).
    static func computeDirectoryUsedBytes(at rootURL: URL) -> UInt64 {
        let fm = FileManager.default
        let resolvedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize,
                  size > 0 else {
                continue
            }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(size))
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    /// Compute quota-capped `(totalBytes, freeBytes)` given raw host volume capacity and current
    /// logical usage inside the share.
    ///
    /// Pure function exposed for unit testing of `FPGetVolParms` 32-bit & 64-bit reporting.
    static func applyQuota(
        hostTotal: UInt64,
        hostFree: UInt64,
        usedBytes: UInt64,
        quotaMegabytes: UInt64?
    ) -> (totalBytes: UInt64, freeBytes: UInt64) {
        guard let limit = quotaBytes(forMegabytes: quotaMegabytes) else {
            return (hostTotal, hostFree)
        }
        let effectiveTotal = hostTotal > 0 ? min(limit, hostTotal) : limit
        let quotaRemaining = usedBytes >= effectiveTotal ? 0 : (effectiveTotal - usedBytes)
        let effectiveFree = hostTotal > 0 ? min(quotaRemaining, hostFree) : quotaRemaining
        return (effectiveTotal, effectiveFree)
    }
}

#endif // !os(WASI)
