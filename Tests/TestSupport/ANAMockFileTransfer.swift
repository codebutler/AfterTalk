// ANAMockFileTransfer.swift
// TestSupport
//
// Authentic `'TRAN'` Copy Items (`0x28` / `0x0F` / `0x2A` / `0x02`) & Quit Applications (`0x41`)
// receiver state machine for `ANAMockClientAgent`, enabling unit & loopback testing of:
// - Dual-fork file and nested folder reassembly (Data Fork `forkType=1`, Resource Fork `forkType=2`)
// - Exact `FInfo` / `FXInfo` / timestamp / Finder-flag preservation
// - Selective NACK retransmission via 32-bit `missingBitmask` (`0x02 sub=0x3D`)
// - Conflict detection (`0x02 sub=0x3E error=-5`) with cancel (`0x0F sub=3`) vs replace continuation
// - Copy and Open automatic application launch upon `0x0F sub=2` commit
// - Authentic Quit Applications (`0x41`) clearing non-Finder running apps and error injection

public import AppleNetworkAssistant
import Foundation

/// Configuration overrides for mock Copy Items and Quit Applications tests.
public struct ANAMockCopyQuitConfig: Sendable {
    /// Item names already present at the destination (triggers authentic `0x02 sub=0x3E error=-5`).
    public var existingItemNames: Set<String>
    /// Optional forced `0x02 sub=0x3E` init error code (e.g., `-6` insufficient disk space).
    public var forcedInitError: Int16?
    /// Packet indices (`(windowID, packetIndex)`) to drop once on first arrival to exercise
    /// authentic `0x02 sub=0x3D` `status = 0x12` NACK `missingBitmask` selective retransmission.
    public var dropOncePackets: Set<ANAMockDropKey>
    /// Optional forced `0x41` Quit Applications status code (e.g., `0x000E` modal dialog open).
    public var forcedQuitStatus: ANAStatusCode?

    public init(
        existingItemNames: Set<String> = [],
        forcedInitError: Int16? = nil,
        dropOncePackets: Set<ANAMockDropKey> = [],
        forcedQuitStatus: ANAStatusCode? = nil
    ) {
        self.existingItemNames = existingItemNames
        self.forcedInitError = forcedInitError
        self.dropOncePackets = dropOncePackets
        self.forcedQuitStatus = forcedQuitStatus
    }
}

/// Identifies a specific `(windowID, packetIndex)` packet to drop once during mock ARQ testing.
public struct ANAMockDropKey: Hashable, Sendable {
    public let windowID: Int32
    public let packetIndex: UInt16

    public init(windowID: Int32, packetIndex: UInt16) {
        self.windowID = windowID
        self.packetIndex = packetIndex
    }
}

/// Recorded completed Copy Items transfer captured by `ANAMockClientAgent`.
public struct ANAMockCopiedTransfer: Sendable, Equatable {
    public let sessionID: UInt16
    public let destination: ANACopyDestination
    public let copyAndOpen: Bool
    public let replacedExisting: Bool
    public let items: [ANACopyItem]
    public let retransmittedCount: Int

    public init(
        sessionID: UInt16,
        destination: ANACopyDestination,
        copyAndOpen: Bool,
        replacedExisting: Bool,
        items: [ANACopyItem],
        retransmittedCount: Int
    ) {
        self.sessionID = sessionID
        self.destination = destination
        self.copyAndOpen = copyAndOpen
        self.replacedExisting = replacedExisting
        self.items = items
        self.retransmittedCount = retransmittedCount
    }
}

/// Internal per-session Copy Items receiver state inside `ANAMockClientAgent`.
internal struct ANAMockFileTransferState: Sendable {
    var activeStart: ANACopySessionStart?
    var expectedWindowID: Int32 = 1
    var windowMaxPacketIndex: UInt16 = 0
    var windowPackets: [UInt16: Data] = [:]
    var alreadyDropped: Set<ANAMockDropKey> = []
    var replacedExisting: Bool = false
    var retransmittedCount: Int = 0

    /// Items assembled during the active transfer (flat preorder list; reconstructed on finish).
    var assembledEntries: [(depth: UInt16, item: ANACopyItem)] = []
    var activeItemIndex: Int?
    var activeDataForkBlocks: [Int32: Data] = [:]
    var activeResourceForkBlocks: [Int32: Data] = [:]

    mutating func reset() {
        activeStart = nil
        expectedWindowID = 1
        windowMaxPacketIndex = 0
        windowPackets.removeAll()
        replacedExisting = false
        retransmittedCount = 0
        assembledEntries.removeAll()
        activeItemIndex = nil
        activeDataForkBlocks.removeAll()
        activeResourceForkBlocks.removeAll()
    }

    mutating func flushActiveFileForks() {
        guard let idx = activeItemIndex, idx < assembledEntries.count else { return }
        if !activeDataForkBlocks.isEmpty {
            var data = Data()
            for key in activeDataForkBlocks.keys.sorted() {
                if let chunk = activeDataForkBlocks[key] { data.append(chunk) }
            }
            assembledEntries[idx].item.dataFork = data
            activeDataForkBlocks.removeAll()
        }
        if !activeResourceForkBlocks.isEmpty {
            var rsrc = Data()
            for key in activeResourceForkBlocks.keys.sorted() {
                if let chunk = activeResourceForkBlocks[key] { rsrc.append(chunk) }
            }
            assembledEntries[idx].item.resourceFork = rsrc
            activeResourceForkBlocks.removeAll()
        }
    }

    /// Reconstruct nested folder hierarchy from flat preorder `(depth, item)` entries.
    mutating func finalizeItems() -> [ANACopyItem] {
        flushActiveFileForks()
        var roots: [ANACopyItem] = []
        var idx = 0
        func collect(expectedDepth: UInt16) -> [ANACopyItem] {
            var result: [ANACopyItem] = []
            while idx < assembledEntries.count && assembledEntries[idx].depth == expectedDepth {
                var entry = assembledEntries[idx].item
                idx += 1
                if entry.isDirectory {
                    entry.children = collect(expectedDepth: expectedDepth &+ 1)
                }
                result.append(entry)
            }
            return result
        }
        roots = collect(expectedDepth: 0)
        return roots
    }
}

extension ANAMockClientAgent {

    /// Handle `0x28` File Transfer Session Start (`ARD Agent` `Handler_0x28 @ 0x0003821c`).
    internal func handleMockFileTransferStart(_ payload: Data, from peer: PeerKey) async {
        guard let start = try? ANACopyWireCodec.decodeSessionStart(payload) else {
            return
        }

        // Verify privileges (`naprivs & 0x80000004`, plus `0x80000020` for Copy & Open; `FUN_00039cac`).
        let hasCopyPriv = config.privileges.contains(.copyInstall)
        let hasOpenPriv = !start.copyAndOpen || config.privileges.contains(.openQuitLogout)
        if !hasCopyPriv || !hasOpenPriv {
            let ack = ANAFileTransferAck(
                subcommand: 0x003E,
                sessionID: start.sessionID,
                clientIndex: start.clientIndex,
                windowID: 0,
                status: .error,
                errorCode: ANACopyErrorCode.notAuthorized.rawValue
            )
            await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
            return
        }

        if let forced = copyQuitConfig.forcedInitError {
            let ack = ANAFileTransferAck(
                subcommand: 0x003E,
                sessionID: start.sessionID,
                clientIndex: start.clientIndex,
                windowID: 0,
                status: .error,
                errorCode: forced
            )
            await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
            return
        }

        fileTransferState.reset()
        fileTransferState.activeStart = start
        fileTransferState.expectedWindowID = 1

        // Authentic conflict detection (`FUN_00017174` + `FUN_000360d0`):
        // If item already exists, reply `0x02 sub=0x3E` with `status = .error`, `errorCode = -5`,
        // while keeping the session armed at `windowID = 1` so the admin may proceed to replace!
        let exists = copyQuitConfig.existingItemNames.contains(start.topLevelItemName)
        if exists {
            fileTransferState.replacedExisting = true
            let errCode: Int16 = config.privileges.contains(.deleteItems)
                ? ANACopyErrorCode.itemAlreadyExists.rawValue
                : ANACopyErrorCode.notAuthorizedToReplace.rawValue
            let ack = ANAFileTransferAck(
                subcommand: 0x003E,
                sessionID: start.sessionID,
                clientIndex: start.clientIndex,
                windowID: 0,
                status: .error,
                errorCode: errCode
            )
            await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
            return
        }

        let ack = ANAFileTransferAck(
            subcommand: 0x003E,
            sessionID: start.sessionID,
            clientIndex: start.clientIndex,
            windowID: 0,
            status: .ack,
            errorCode: 0
        )
        await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
    }

    /// Handle `0x0F` File Transfer Data/Metadata/Finish/Abort block (`ARD Agent` `Handler_0x0f`).
    internal func handleMockFileTransferData(_ payload: Data, from peer: PeerKey) async {
        guard payload.count >= 20 else { return }
        let sub = readBE16(payload, at: 0x00)
        let sessionID = readBE16(payload, at: 0x02)
        let windowID = Int32(bitPattern: readBE32(payload, at: 0x0C))
        let packetIndex = readBE16(payload, at: 0x10)
        let maxPacketIndex = readBE16(payload, at: 0x12)

        guard let start = fileTransferState.activeStart, start.sessionID == sessionID else {
            if sub == ANACopyConstants.subcommandFinish || sub == ANACopyConstants.subcommandAbort {
                await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.fileTransferData, body: Data([0x00])), to: peer)
            }
            return
        }

        // Verify optional checksum when non-zero (`FUN_0002bd30`).
        let wireChecksum = readBE16(payload, at: 0x04)
        if wireChecksum != 0 {
            var zeroed = payload
            zeroed.replaceSubrange(zeroed.startIndex + 0x04 ..< zeroed.startIndex + 0x04 + 2, with: [0, 0])
            let computed = ANACopyWireCodec.computeBlockChecksum(zeroed)
            guard computed == wireChecksum else { return } // silently drop corrupted packet -> NACK!
        }

        if sub == ANACopyConstants.subcommandAbort {
            fileTransferState.reset()
            log.abortedCopyTransferCount += 1
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.fileTransferData, body: Data([0x00])), to: peer)
            return
        }

        if sub == ANACopyConstants.subcommandFinish {
            let items = fileTransferState.finalizeItems()
            let transfer = ANAMockCopiedTransfer(
                sessionID: start.sessionID,
                destination: start.destination,
                copyAndOpen: start.copyAndOpen,
                replacedExisting: fileTransferState.replacedExisting,
                items: items,
                retransmittedCount: fileTransferState.retransmittedCount
            )
            log.copiedTransfers.append(transfer)
            if start.copyAndOpen, let first = items.first {
                desktopState.frontmostApplication = first.name
                if !runningApps.contains(where: { $0.caseInsensitiveCompare(first.name) == .orderedSame }) {
                    runningApps.append(first.name)
                }
            }
            fileTransferState.reset()
            // Authentic 1-byte RPC reply body (`Handler_0x0f` `*param_6 = 1`).
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.fileTransferData, body: Data([0x00])), to: peer)
            return
        }

        // Simulate packet drop once when configured for selective NACK testing.
        let dropKey = ANAMockDropKey(windowID: windowID, packetIndex: packetIndex)
        if copyQuitConfig.dropOncePackets.contains(dropKey) && !fileTransferState.alreadyDropped.contains(dropKey) {
            fileTransferState.alreadyDropped.insert(dropKey)
            return
        }

        guard windowID == fileTransferState.expectedWindowID else { return }
        if fileTransferState.windowPackets[packetIndex] == nil && fileTransferState.alreadyDropped.contains(dropKey) {
            fileTransferState.retransmittedCount += 1
        }
        fileTransferState.windowPackets[packetIndex] = payload
        fileTransferState.windowMaxPacketIndex = maxPacketIndex
    }

    /// Handle `0x2A` File Transfer Probe (`ARD Agent` `Handler_0x2a @ 0x0002e02c` & `FUN_000363f8`).
    internal func handleMockFileTransferProbe(_ payload: Data, from peer: PeerKey) async {
        guard payload.count >= 20 else { return }
        let sessionID = readBE16(payload, at: 0x02)
        let windowID = Int32(bitPattern: readBE32(payload, at: 0x0C))
        let maxIdx = readBE16(payload, at: 0x10)

        if windowID == 0 {
            await handleMockFileTransferStart(payload, from: peer)
            return
        }

        guard let start = fileTransferState.activeStart, start.sessionID == sessionID else { return }

        if windowID < fileTransferState.expectedWindowID {
            let ack = ANAFileTransferAck(
                subcommand: 0x003D,
                sessionID: sessionID,
                clientIndex: start.clientIndex,
                windowID: windowID,
                status: .ack,
                errorCode: 0,
                missingBitmask: 0
            )
            await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
            return
        }

        fileTransferState.windowMaxPacketIndex = maxIdx
        var missingMask: UInt32 = 0
        for idx in 0...Int(maxIdx) {
            if fileTransferState.windowPackets[UInt16(idx)] == nil {
                missingMask |= (UInt32(1) << UInt32(idx))
            }
        }

        if missingMask != 0 {
            let nack = ANAFileTransferAck(
                subcommand: 0x003D,
                sessionID: sessionID,
                clientIndex: start.clientIndex,
                windowID: fileTransferState.expectedWindowID,
                status: .nack,
                errorCode: 0,
                missingBitmask: missingMask
            )
            await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(nack)), to: peer)
            return
        }

        // All packets in this window arrived — apply them in index order and advance windowID!
        for idx in 0...Int(maxIdx) {
            guard let pkt = fileTransferState.windowPackets[UInt16(idx)] else { continue }
            applyMockWindowPacket(pkt)
        }
        let ackedWindow = fileTransferState.expectedWindowID
        fileTransferState.expectedWindowID += 1
        fileTransferState.windowPackets.removeAll()

        let ack = ANAFileTransferAck(
            subcommand: 0x003D,
            sessionID: sessionID,
            clientIndex: start.clientIndex,
            windowID: ackedWindow,
            status: .ack,
            errorCode: 0,
            missingBitmask: 0
        )
        await send(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: ANAWireCodec.encodeFileTransferAck(ack)), to: peer)
    }

    private func applyMockWindowPacket(_ payload: Data) {
        let sub = readBE16(payload, at: 0x00)
        if sub == ANACopyConstants.subcommandMetadata {
            fileTransferState.flushActiveFileForks()
            guard let meta = try? ANACopyWireCodec.decodeMetadataPacket(payload) else { return }
            let fileType = readBE32(meta.fInfo, at: 0)
            let creator = readBE32(meta.fInfo, at: 4)
            let fFlags = readBE16(meta.fInfo, at: 8)
            let item: ANACopyItem
            if meta.isDirectory {
                item = ANACopyItem(
                    directoryName: meta.name,
                    finderFlags: fFlags,
                    extendedFinderInfo: meta.fxInfo,
                    creationDateMac: meta.creationDateMac,
                    modificationDateMac: meta.modificationDateMac,
                    backupDateMac: meta.backupDateMac,
                    isLocked: (meta.hfsAttributes & 0x01) != 0
                )
            } else {
                item = ANACopyItem(
                    name: meta.name,
                    dataFork: Data(),
                    resourceFork: Data(),
                    fileType: fileType,
                    creator: creator,
                    finderFlags: fFlags,
                    extendedFinderInfo: meta.fxInfo,
                    creationDateMac: meta.creationDateMac,
                    modificationDateMac: meta.modificationDateMac,
                    backupDateMac: meta.backupDateMac,
                    isLocked: (meta.hfsAttributes & 0x01) != 0
                )
            }
            fileTransferState.assembledEntries.append((meta.directoryDepth, item))
            fileTransferState.activeItemIndex = fileTransferState.assembledEntries.count - 1
        } else if sub == ANACopyConstants.subcommandDataBlock {
            guard let block = try? ANAWireCodec.decodeFileTransferBlock(payload) else { return }
            if block.forkType == ANACopyConstants.dataForkType {
                fileTransferState.activeDataForkBlocks[block.blockSequence] = block.payload
            } else if block.forkType == ANACopyConstants.resourceForkType {
                fileTransferState.activeResourceForkBlocks[block.blockSequence] = block.payload
            }
        }
    }

    /// Handle authentic `0x41` Quit Applications / Log Out (`PROC_1003.bin`, `Handler_0x41`).
    internal func handleMockQuitApplications(from peer: PeerKey) async {
        guard config.privileges.contains(.openQuitLogout) else {
            await sendStatus(.noPrivileges, forOpcode: ANAOpcodes.logoutUser, to: peer)
            return
        }
        if let forced = copyQuitConfig.forcedQuitStatus, forced != .ok {
            await sendStatus(forced, forOpcode: ANAOpcodes.logoutUser, to: peer)
            return
        }
        if desktopState.isScreenLocked {
            await sendStatus(.screenLocked, forOpcode: ANAOpcodes.logoutUser, to: peer)
            return
        }
        log.logoutUserCount += 1
        log.quitApplicationsCount += 1
        // Authentic Classic Mac OS 9 behavior (`PROC_1003.bin`): quits all user apps, leaving Finder frontmost.
        runningApps = ["Finder"]
        desktopState.frontmostApplication = "Finder"
        await sendStatus(.ok, forOpcode: ANAOpcodes.logoutUser, to: peer)
    }
}

private func readBE16(_ data: Data, at offset: Int) -> UInt16 {
    UInt16(truncatingIfNeeded: readBE(data, at: offset, count: 2))
}

private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
    readBE(data, at: offset, count: 4)
}

private func readBE(_ data: Data, at offset: Int, count: Int) -> UInt32 {
    data.dropFirst(offset).prefix(count).reduce(0) { $0 << 8 | UInt32($1) }
}
