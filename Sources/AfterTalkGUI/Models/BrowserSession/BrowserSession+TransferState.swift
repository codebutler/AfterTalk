// BrowserSession+TransferState.swift
// AfterTalkGUI
//
// One start, progress report and end for every copy, download, upload and archive action.

import Foundation

/// Reports progress: the current file's name, bytes done and total bytes.
typealias TransferStatusHandler = @Sendable (_ name: String, _ done: Int64, _ total: Int64) -> Void

extension BrowserSession {
    /// Tells the user that a copy can't start because another one of this window is running. Files can be
    /// dropped on the window or on the Network Map at any time.
    func refuseIfTransferring() -> Bool {
        guard isTransferring else { return false }
        onError?("\"\(volumeName)\" is still copying, so nothing more was copied. Try again when it has finished.")
        return true
    }

    /// Run `operation` off the main actor as this window's transfer. The progress panel shows what
    /// it reports, and an error it throws is shown to the user. Callers check `isTransferring` first.
    ///
    /// - Parameter refreshWhenCancelled: for work that changes the server, where a cancelled
    ///   transfer may already have written some items.
    /// - Parameter operation: must not wait for the main actor: Quit waits on the main thread until
    ///   a cancelled transfer has tidied up (``AppState/disconnectAll()``). Use a `Task` there.
    func startTransfer(
        _ label: String,
        fileName: String,
        totalBytes: Int64,
        refreshWhenCancelled: Bool = false,
        operation: @escaping @Sendable (@escaping TransferStatusHandler) async throws -> Void
    ) {
        isTransferring = true
        operationError = ""
        transferStatusLabel = label
        transferFileName = fileName
        transferDetailText = ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = totalBytes
        transferRateBytesPerSec = 0

        let startTime = Date()
        let onStatus: TransferStatusHandler = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let fraction = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = fraction
            }
        }

        let work = Task.detached(priority: .userInitiated) { try await operation(onStatus) }
        transferWork = work
        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            var failure: String?
            var cancelled = false
            do {
                try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                failure = error.localizedDescription
            }
            await self?.finishTransfer(failure: failure, refresh: (cancelled || failure != nil) && refreshWhenCancelled)
        }
    }

    private func finishTransfer(failure: String?, refresh needsRefresh: Bool) {
        if needsRefresh, isOpen { refresh() }
        if let failure {
            operationError = failure
            onError?(failure)
        }
        isTransferring = false
        transferDetailText = ""
        transferTask = nil
        transferWork = nil
        transferSource = nil
    }
}
