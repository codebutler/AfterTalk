// ANASession+CopyItems.swift
// AppleNetworkAssistant
//
// Copies files and folders to a Mac.

import Foundation
import Utilities
import AppleTalkCore

// MARK: - ANASession Copy Items Push Implementation (`0x28` / `0x0F` / `0x2A` / `0x02` / `0x2B`)

extension ANASession {

    /// Push a single dual-fork Classic Mac file or folder to the remote workstation via the
    /// authentic ANA 4.0 / ARD 1.x Copy Items protocol (`0x28` → `0x02` → `0x0F` / `0x2A` → `0x02`),
    /// working even when AppleShare File Sharing is completely disabled.
    ///
    /// Protocol sequence (verified against `ARD Agent` & Classic `PROC_1002.bin`):
    /// 1. Send `0x28` Session Start (`574` B Classic format, valid on both DDP 582 B and UDP 1450 B)
    ///    and await `0x02 sub=0x3E` Init Status (re-probing via `0x2A` while `0x11` Wait).
    /// 2. If the receiver reports `-5` (`itemAlreadyExists`), apply `conflictPolicy` (or invoke
    ///    `conflictHandler`): `.replace` proceeds to Window 1 (receiver moves existing to Trash in
    ///    `FUN_00038e30`); `.cancel` sends `0x0F sub=3` abort and throws.
    /// 3. Walk the item tree in preorder: for each directory/file send `0x0F sub=4` metadata in its
    ///    own single-packet window (`packetIndex = 0, maxPacketIndex = 0`), then for files stream
    ///    Data Fork (`forkType = 1`) followed by Resource Fork (`forkType = 2`) in `0x0F sub=5`
    ///    windows (up to `24` packets per window), probing via `0x2A` and selectively retransmitting
    ///    only packets whose bit is set in `0x02 sub=0x3D` `missingBitmask`.
    /// 4. Send `0x0F sub=2` End-of-Transfer and await its `0x0000` RPC reply (`echoedOpcode = 0x0F`),
    ///    committing the item into `destination` and launching it if `copyAndOpen == true`.
    public func copyItem(
        _ item: ANACopyItem,
        to destination: ANACopyDestination = .desktop,
        conflictPolicy: ANACopyConflictPolicy = .cancel,
        copyAndOpen: Bool = false,
        windowSize: Int = ANACopyConstants.defaultWindowSize,
        includeChecksum: Bool = false,
        onProgress: (@Sendable (ANACopyProgressUpdate) -> Void)? = nil,
        conflictHandler: (@Sendable (String) async -> ANACopyConflictResolution)? = nil
    ) async throws -> ANACopyResult {
        // One transfer at a time, in the order asked for. The acknowledgements of a session arrive in
        // one queue with one waiter, so two transfers would take each other's.
        if isCopyingItem {
            await withCheckedContinuation { copyItemTurns.append($0) }
        }
        isCopyingItem = true
        defer {
            // Hands the turn on directly, with `isCopyingItem` still set, so nobody gets in between.
            if copyItemTurns.isEmpty {
                isCopyingItem = false
            } else {
                copyItemTurns.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let clampedWindow = max(1, min(ANACopyConstants.maxWindowSize, windowSize))
        let chunkSize = (transport.transportKind == .udpIPv4)
            ? ANACopyConstants.udpChunkSize
            : ANACopyConstants.ddpChunkSize
        let stats = item.transferStats()
        let sessionID = allocateFileTransferSessionID()

        fileTransferAckQueue.removeAll()
        defer {
            self.fileTransferAckWaiter?.resume(returning: nil)
            self.fileTransferAckWaiter = nil
            self.fileTransferAckQueue.removeAll()
        }

        let transfer = CopyTransfer(
            sessionID: sessionID,
            topItemName: item.name,
            totals: stats,
            chunkSize: chunkSize,
            windowSize: clampedWindow,
            includeChecksum: includeChecksum,
            onProgress: onProgress
        )
        transfer.report(.connecting, CopyCounters(), name: item.name)

        // Step 1: Send `0x28` Session Start (574 B Classic format, valid on DDP & UDP).
        let startModel = ANACopySessionStart(
            sessionID: sessionID,
            clientIndex: 0,
            windowMaxPacketIndex: UInt16(clampedWindow - 1),
            targetCount: 1,
            stats: stats,
            destination: destination,
            copyAndOpen: copyAndOpen,
            replaceMode: false,
            adminAddress: transport.localNetAddress,
            topLevelItemName: MacFileName.name(for: item.name)
        )
        let startPayload = ANACopyWireCodec.encodeSessionStart(startModel, extended: false)
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStart, payload: startPayload))

        // Step 2: Await `0x02 sub=0x3E` Init Status (re-probing via `0x2A` carrying the 574 B init
        // block per `FUN_00036388` & `FUN_0003e910` until receiver exits `0x11` Wait).
        let initAck = try await awaitInitAck(
            sessionID: sessionID,
            startPayload: startPayload
        )

        var replacedExisting = false
        if initAck.status == .error {
            try await resolveInitError(
                initAck, of: transfer, conflictPolicy: conflictPolicy, conflictHandler: conflictHandler
            )
            replacedExisting = true
        }

        // Step 3: Stream items (metadata `0x0F sub=4`, then Data Fork `forkType=1`, then Resource Fork `forkType=2`).
        var counters = CopyCounters()

        // Flatten item tree in preorder paired with each item's `directoryDepth` (`0` = top-level).
        var flattened: [(item: ANACopyItem, macName: String, depth: UInt16)] = []
        Self.flattenCopyTree([item], depth: 0, into: &flattened)

        do {
            for entry in flattened {
                try await sendCopyEntry(entry, of: transfer, &counters)
            }

            // Step 4: Send `0x0F sub=2` End-of-Transfer commit and await `0x0000` RPC reply (`echoedOpcode = 0x0F`;
            // note `Handler_0x0f` returns a 1-byte RPC ACK body `*param_6 = 1`, NOT a 2-byte status code).
            transfer.report(.finishing, counters, name: item.name)

            let finishPayload = ANACopyWireCodec.encodeFinishTransfer(
                sessionID: sessionID,
                windowID: counters.windowID,
                packetIndex: 0,
                maxPacketIndex: 0,
                flagByte: 0
            )
            // The reply body is always the byte 1 (`Handler_0x0f`, `*param_6 = 1`), whatever happened. A problem
            // while moving the items into place, such as a full disk, comes as a `0x02` error instead.
            _ = try await sendRPC(handlerID: ANAOpcodes.fileTransferData, payload: finishPayload)
            counters.windowsSent += 1
            if let failure = fileTransferAckQueue.first(where: { $0.sessionID == sessionID && $0.status == .error }) {
                let detail = ANACopyErrorCode(rawValue: failure.errorCode)?.description
                    ?? "Workstation transfer error \(failure.errorCode)"
                throw ANAClientError.remoteError(ANAStatusCode(rawValue: failure.errorCode), detail)
            }

            transfer.report(.completed, counters, name: item.name)

            return ANACopyResult(
                itemsCopied: counters.itemsCompleted,
                totalDataForkBytes: counters.dataForkBytes,
                totalResourceForkBytes: counters.resourceForkBytes,
                totalBytesTransferred: counters.bytesSent,
                windowsSent: counters.windowsSent,
                retransmittedPackets: counters.retransmittedPackets,
                destination: destination.displayName,
                openedAfterCopy: copyAndOpen,
                replacedExisting: replacedExisting
            )
        } catch {
            // Best-effort abort `0x0F sub=3` if transfer failed mid-stream so remote agent cleans up.
            if !isClosed {
                let abortPayload = ANACopyWireCodec.encodeAbortTransfer(sessionID: sessionID, windowID: counters.windowID)
                try? await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: abortPayload))
            }
            throw error
        }
    }

    /// What stays the same during one call of ``copyItem``.
    private struct CopyTransfer {
        let sessionID: UInt16
        let topItemName: String
        let totals: ANACopyTransferStats
        let chunkSize: Int
        let windowSize: Int
        let includeChecksum: Bool
        let onProgress: (@Sendable (ANACopyProgressUpdate) -> Void)?

        func report(_ phase: ANACopyProgressUpdate.Phase, _ counters: CopyCounters, name: String) {
            onProgress?(ANACopyProgressUpdate(
                phase: phase,
                currentItemName: name,
                bytesTransferred: counters.bytesSent,
                totalBytes: totals.logicalBytes,
                itemsCompleted: counters.itemsCompleted,
                totalItems: Int(totals.itemCount),
                retransmittedPackets: counters.retransmittedPackets
            ))
        }
    }

    /// How far one call of ``copyItem`` has got.
    private struct CopyCounters {
        /// Number of the next window.
        var windowID: Int32 = 1
        var dataForkBytes: UInt64 = 0
        var resourceForkBytes: UInt64 = 0
        var itemsCompleted = 0
        var windowsSent = 0
        var retransmittedPackets = 0

        var bytesSent: UInt64 { dataForkBytes &+ resourceForkBytes }
    }

    /// Decides what to do when the workstation refuses the start of a copy. Returns when the item there
    /// is to be replaced; otherwise ends the copy on the workstation and throws.
    private func resolveInitError(
        _ initAck: ANAFileTransferAck,
        of transfer: CopyTransfer,
        conflictPolicy: ANACopyConflictPolicy,
        conflictHandler: (@Sendable (String) async -> ANACopyConflictResolution)?
    ) async throws {
        let reason = ANACopyErrorCode(rawValue: initAck.errorCode)
        // Makes the workstation release its temp directory (`FUN_00014658`).
        func abort() async {
            let payload = ANACopyWireCodec.encodeAbortTransfer(sessionID: transfer.sessionID, windowID: 1)
            _ = try? await sendRPC(handlerID: ANAOpcodes.fileTransferData, payload: payload)
        }
        guard reason == .itemAlreadyExists else {
            await abort()
            let detail = reason?.description ?? "File transfer init rejected (code \(initAck.errorCode))"
            throw ANAClientError.remoteError(ANAStatusCode(rawValue: initAck.errorCode), detail)
        }

        let resolution: ANACopyConflictResolution
        switch conflictPolicy {
        case .replace:
            resolution = .replace
        case .cancel:
            resolution = .cancel
        case .ask:
            resolution = await conflictHandler?(transfer.topItemName) ?? .cancel
        }
        if resolution == .cancel {
            await abort()
            transfer.report(.canceled, CopyCounters(), name: transfer.topItemName)
            throw ANAClientError.remoteError(
                ANAStatusCode(rawValue: initAck.errorCode),
                ANACopyErrorCode.itemAlreadyExists.description
            )
        }
    }

    /// Sends one file or folder of the tree: its metadata, its data fork, then its resource fork.
    private func sendCopyEntry(
        _ entry: (item: ANACopyItem, macName: String, depth: UInt16),
        of transfer: CopyTransfer,
        _ counters: inout CopyCounters
    ) async throws {
        let current = entry.item

        // 3a. Send `0x0F sub=4` metadata as its own single-packet window (`packetIndex = 0, maxPacketIndex = 0`,
        // matching `ARD Agent` `FUN_000157f0` / `FUN_00015a54`).
        let metaModel = ANACopyMetadataPacket(
            sessionID: transfer.sessionID,
            windowID: counters.windowID,
            packetIndex: 0,
            maxPacketIndex: 0,
            item: current,
            macName: entry.macName,
            directoryDepth: entry.depth
        )
        let metaPayload = ANACopyWireCodec.encodeMetadataPacket(
            metaModel,
            extended: false,
            includeChecksum: transfer.includeChecksum
        )
        let metaRetransmits = try await sendWindowWithARQ(
            sessionID: transfer.sessionID,
            windowID: counters.windowID,
            packets: [metaPayload]
        )
        counters.retransmittedPackets += metaRetransmits
        counters.windowsSent += 1
        counters.windowID += 1

        // 3b. The data fork first, then the resource fork, matching `FUN_000150e0` & `FUN_0001a518`.
        if !current.isDirectory {
            if current.dataForkSize > 0 {
                try await sendFork(
                    try await current.loadedDataFork(), ANACopyConstants.dataForkType,
                    bytesSent: \.dataForkBytes, of: current, transfer, &counters
                )
            }
            if !current.resourceFork.isEmpty {
                try await sendFork(
                    current.resourceFork, ANACopyConstants.resourceForkType,
                    bytesSent: \.resourceForkBytes, of: current, transfer, &counters
                )
            }
        }

        counters.itemsCompleted += 1
        transfer.report(.transferring, counters, name: current.name)
    }

    /// Sends one fork and reports the progress after each window.
    private func sendFork(
        _ fork: Data,
        _ forkType: UInt16,
        bytesSent: WritableKeyPath<CopyCounters, UInt64>,
        of item: ANACopyItem,
        _ transfer: CopyTransfer,
        _ counters: inout CopyCounters
    ) async throws {
        var windowID = counters.windowID
        defer { counters.windowID = windowID }
        _ = try await sendForkWithARQ(
            forkData: fork,
            forkType: forkType,
            itemName: item.name,
            sessionID: transfer.sessionID,
            windowID: &windowID,
            chunkSize: transfer.chunkSize,
            windowSize: transfer.windowSize,
            includeChecksum: transfer.includeChecksum,
            onWindowCompleted: { bytesInWindow, retransmitted in
                counters[keyPath: bytesSent] &+= bytesInWindow
                counters.retransmittedPackets += retransmitted
                counters.windowsSent += 1
                transfer.report(.transferring, counters, name: item.name)
            }
        )
    }

    /// Push multiple items sequentially to the workstation using `copyItem`.
    public func copyItems(
        _ items: [ANACopyItem],
        to destination: ANACopyDestination = .desktop,
        conflictPolicy: ANACopyConflictPolicy = .cancel,
        copyAndOpen: Bool = false,
        windowSize: Int = ANACopyConstants.defaultWindowSize,
        includeChecksum: Bool = false,
        onProgress: (@Sendable (ANACopyProgressUpdate) -> Void)? = nil,
        conflictHandler: (@Sendable (String) async -> ANACopyConflictResolution)? = nil
    ) async throws -> ANACopyResult {
        guard !items.isEmpty else {
            throw ANAClientError.transportError("No items specified for Copy Items.")
        }
        var totalItems = 0
        var totalData: UInt64 = 0
        var totalRsrc: UInt64 = 0
        var totalBytes: UInt64 = 0
        var totalWindows = 0
        var totalRetx = 0
        var anyReplaced = false

        for item in items {
            let res = try await copyItem(
                item,
                to: destination,
                conflictPolicy: conflictPolicy,
                copyAndOpen: copyAndOpen,
                windowSize: windowSize,
                includeChecksum: includeChecksum,
                onProgress: onProgress,
                conflictHandler: conflictHandler
            )
            totalItems += res.itemsCopied
            totalData &+= res.totalDataForkBytes
            totalRsrc &+= res.totalResourceForkBytes
            totalBytes &+= res.totalBytesTransferred
            totalWindows += res.windowsSent
            totalRetx += res.retransmittedPackets
            anyReplaced = anyReplaced || res.replacedExisting
        }

        return ANACopyResult(
            itemsCopied: totalItems,
            totalDataForkBytes: totalData,
            totalResourceForkBytes: totalRsrc,
            totalBytesTransferred: totalBytes,
            windowsSent: totalWindows,
            retransmittedPackets: totalRetx,
            destination: destination.displayName,
            openedAfterCopy: copyAndOpen,
            replacedExisting: anyReplaced
        )
    }

    // MARK: - Internal ARQ State Machine Helpers

    private func allocateFileTransferSessionID() -> UInt16 {
        let id = nextFileTransferSessionID
        nextFileTransferSessionID = (id == 0xFFFF) ? 1 : (id &+ 1)
        return id == 0 ? 1 : id
    }

    /// Lists the items of one folder and everything inside them, with the name each one gets on the Mac.
    private static func flattenCopyTree(
        _ items: [ANACopyItem],
        depth: UInt16,
        into out: inout [(item: ANACopyItem, macName: String, depth: UInt16)]
    ) {
        for (item, macName) in zip(items, MacFileName.names(for: items.map(\.name))) {
            out.append((item, macName, depth))
            if item.isDirectory {
                flattenCopyTree(item.children, depth: depth &+ 1, into: &out)
            }
        }
    }

    /// The pauses after "wait" (`0x11`) answers of a Mac that is busy with its disk.
    ///
    /// Such a Mac is there and works on the copy, so its answers don't count as failed tries. A floppy, a disk
    /// that has to spin up or a network volume can take many seconds.
    private struct ReceiverPatience {
        let limit: Duration
        private var firstWait: ContinuousClock.Instant?
        private var nextPause = Duration.milliseconds(50)

        init(limit: Duration) { self.limit = limit }

        /// Sleeps before the next probe, longer each time up to half a second. Returns `false` once the limit
        /// has passed since the first "wait".
        mutating func pause() async throws -> Bool {
            let start = firstWait ?? .now
            firstWait = start
            guard ContinuousClock.now - start < limit else { return false }
            try await Task.sleep(for: nextPause)
            nextPause = min(nextPause * 2, .milliseconds(500))
            return true
        }
    }

    /// Wait for the receiver's `0x02 sub=0x3E` Init Status reply, re-probing with `0x2A` (carrying
    /// the `0x28` init payload per `ARD Agent` `FUN_00036388` & `FUN_0003e910`) if the receiver
    /// replies `0x11` (Wait) while checking disk space / creating its temp directory, or on packet loss.
    private func awaitInitAck(
        sessionID: UInt16,
        startPayload: Data
    ) async throws -> ANAFileTransferAck {
        let maxProbes = 20
        var attempt = 0
        var patience = ReceiverPatience(limit: copyWaitLimit)
        while attempt < maxProbes {
            let waitDuration: Duration = (attempt < 4) ? .milliseconds(250) : .milliseconds(500)
            if let ack = await nextMatchingAck(
                sessionID: sessionID,
                expectedSubcommand: 0x003E,
                expectedWindowID: 0,
                timeout: waitDuration
            ) {
                switch ack.status {
                case .ack, .error:
                    return ack
                case .wait, .throttle:
                    // Receiver is still running `FUN_00039cac` (disk space / temp dir prep).
                    guard try await patience.pause() else {
                        throw ANAClientError.timeout("the Mac to get ready for the copy (session \(sessionID))")
                    }
                case .nack, .resync:
                    try await Task.sleep(for: .milliseconds(100))
                    attempt += 1
                }
            } else {
                attempt += 1
            }
            // Send `0x2A` Init Probe carrying the same 574 B init block (`Handler_0x2a` `windowID == 0`).
            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: startPayload))
        }
        throw ANAClientError.timeout("0x02 file transfer init status (session \(sessionID))")
    }

    /// Stream an entire fork (Data Fork `1` or Resource Fork `2`) in windows of up to `windowSize`
    /// `0x0F sub=5` packets with per-window `0x2A` probing and `0x02` selective NACK retransmission.
    private func sendForkWithARQ(
        forkData: Data,
        forkType: UInt16,
        itemName: String,
        sessionID: UInt16,
        windowID: inout Int32,
        chunkSize: Int,
        windowSize: Int,
        includeChecksum: Bool,
        onWindowCompleted: (UInt64, Int) -> Void
    ) async throws -> Int {
        let totalLen = forkData.count
        let totalBlocks = (totalLen + chunkSize - 1) / chunkSize
        var blockSeq: Int32 = 0
        var offset = 0
        var totalRetx = 0

        while offset < totalLen {
            let remainingBlocks = totalBlocks - Int(blockSeq)
            let countInWindow = min(windowSize, remainingBlocks)
            let maxIdx = UInt16(countInWindow - 1)

            var windowPackets: [Data] = []
            windowPackets.reserveCapacity(countInWindow)
            var bytesInWindow: UInt64 = 0

            for pktIdx in 0..<countInWindow {
                let end = min(totalLen, offset + chunkSize)
                let slice = Data(forkData[(forkData.startIndex + offset)..<(forkData.startIndex + end)])
                let isLastBlock = (end == totalLen)
                let pkt = ANACopyWireCodec.encodeForkDataBlock(
                    sessionID: sessionID,
                    windowID: windowID,
                    packetIndex: UInt16(pktIdx),
                    maxPacketIndex: maxIdx,
                    blockSequence: blockSeq,
                    forkType: forkType,
                    isLastBlockOfFork: isLastBlock,
                    payload: slice,
                    includeChecksum: includeChecksum
                )
                windowPackets.append(pkt)
                bytesInWindow &+= UInt64(slice.count)
                offset = end
                blockSeq += 1
            }

            let retx = try await sendWindowWithARQ(
                sessionID: sessionID,
                windowID: windowID,
                packets: windowPackets
            )
            totalRetx += retx
            windowID += 1
            onWindowCompleted(bytesInWindow, retx)
        }
        return totalRetx
    }

    /// Transmit one window of `0x0F` packets (`0...packets.count-1`), probe with `0x2A`, and
    /// selectively retransmit only packets marked in `0x02 sub=0x3D` `missingBitmask` until ACKed.
    private func sendWindowWithARQ(
        sessionID: UInt16,
        windowID: Int32,
        packets: [Data]
    ) async throws -> Int {
        guard !packets.isEmpty, packets.count <= ANACopyConstants.maxWindowSize else {
            throw ANAClientError.wireError(.invalidField("Invalid ARQ window size \(packets.count)"))
        }
        // A cancelled copy ends between two windows. The caller then tells the workstation to discard it.
        try Task.checkCancellation()
        let maxIdx = UInt16(packets.count - 1)
        let probePayload = ANAWireCodec.encodeFileTransferProbe(
            sessionID: sessionID,
            windowID: windowID,
            maxPacketIndex: maxIdx
        )

        // Transmit every packet in the window once.
        for pkt in packets {
            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: pkt))
        }
        // Send `0x2A` Window Probe (`FUN_00015cf0` / `FUN_00036660`) to guarantee a prompt `0x02` reply.
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))

        var retransmitted = 0
        let maxRounds = 24
        var round = 0
        var patience = ReceiverPatience(limit: copyWaitLimit)
        while round < maxRounds {
            let waitDur: Duration = (round < 4) ? .milliseconds(250) : .milliseconds(450)
            if let ack = await nextMatchingAck(
                sessionID: sessionID,
                expectedSubcommand: 0x003D,
                expectedWindowID: windowID,
                timeout: waitDur
            ) {
                switch ack.status {
                case .ack:
                    return retransmitted
                case .wait, .throttle:
                    // Receiver is flushing 64 KB buffer to disk (`PBWriteAsync`).
                    guard try await patience.pause() else {
                        throw ANAClientError.timeout("the Mac to write window \(windowID) to its disk")
                    }
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .resync:
                    round += 1
                    try await Task.sleep(for: .milliseconds(50))
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .nack:
                    round += 1
                    // Selectively retransmit ONLY packet indices whose bit is set in `missingBitmask`
                    // (`1 << idx`; verified in `ARD Agent` `FUN_000363f8` & `FUN_00017d9c`).
                    let mask = ack.missingBitmask
                    var sentAny = false
                    for idx in 0..<packets.count {
                        if (mask & (UInt32(1) << UInt32(idx))) != 0 {
                            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: packets[idx]))
                            retransmitted += 1
                            sentAny = true
                        }
                    }
                    if !sentAny {
                        // Fallback if peer sent NACK with zero mask: retransmit entire window.
                        for pkt in packets {
                            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: pkt))
                            retransmitted += 1
                        }
                    }
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .error:
                    let copyErr = ANACopyErrorCode(rawValue: ack.errorCode)
                    let detail = copyErr?.description ?? "Workstation transfer error \(ack.errorCode)"
                    throw ANAClientError.remoteError(ANAStatusCode(rawValue: ack.errorCode), detail)
                }
            } else {
                // No `0x02` arrived within window timeout — re-probe via `0x2A` (`FUN_00036660`).
                round += 1
                try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
            }
        }
        throw ANAClientError.timeout("0x02 file transfer ACK for window \(windowID)")
    }

    /// Receive the next `0x02` ACK/NACK matching `sessionID`, `expectedSubcommand`, and `expectedWindowID`
    /// (also accepting ACKs with `windowID > expectedWindowID` when receiver already advanced).
    private func nextMatchingAck(
        sessionID: UInt16,
        expectedSubcommand: UInt16,
        expectedWindowID: Int32,
        timeout: Duration
    ) async -> ANAFileTransferAck? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return nil }
            guard let ack = await dequeueAck(timeout: remaining) else { return nil }
            guard ack.sessionID == sessionID else { continue }
            if ack.subcommand != expectedSubcommand && ack.status != .error {
                continue
            }
            if expectedWindowID == 0 {
                if ack.windowID == 0 { return ack }
            } else {
                if ack.windowID == expectedWindowID { return ack }
                if ack.status == .ack && ack.windowID > expectedWindowID { return ack }
            }
        }
        return nil
    }

    private func dequeueAck(timeout: Duration) async -> ANAFileTransferAck? {
        if !fileTransferAckQueue.isEmpty {
            return fileTransferAckQueue.removeFirst()
        }
        guard !isClosed else { return nil }

        let timerTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.cancelAckWaiterIfPending()
        }
        defer { timerTask.cancel() }

        return await withCheckedContinuation { cont in
            if !self.fileTransferAckQueue.isEmpty {
                cont.resume(returning: self.fileTransferAckQueue.removeFirst())
            } else if self.isClosed {
                cont.resume(returning: nil)
            } else {
                self.fileTransferAckWaiter = cont
            }
        }
    }

    private func cancelAckWaiterIfPending() {
        if let waiter = fileTransferAckWaiter {
            fileTransferAckWaiter = nil
            waiter.resume(returning: nil)
        }
    }

    private static let maxQueuedAcks = 256

    /// Dispatch an incoming opcode `0x02` File Transfer ACK/NACK datagram from `ANASession.dispatchIncoming`.
    internal func handleIncomingFileTransferAck(_ payload: Data) {
        guard let ack = try? ANAWireCodec.decodeFileTransferAck(payload) else { return }
        if let waiter = fileTransferAckWaiter {
            fileTransferAckWaiter = nil
            waiter.resume(returning: ack)
        } else if isCopyingItem {
            // Only the newest matter, and the workstation decides how many it sends.
            if fileTransferAckQueue.count >= Self.maxQueuedAcks { fileTransferAckQueue.removeFirst() }
            fileTransferAckQueue.append(ack)
        }
    }

    /// Dispatch an incoming opcode `0x2B` File Copy Progress / Conflict datagram from `ANASession.dispatchIncoming`.
    internal func handleIncomingFileCopyProgress(_ payload: Data) {
        guard let progress = try? ANAWireCodec.decodeFileCopyProgress(payload) else { return }
        fileCopyProgressContinuation?.yield(progress)
    }
}
