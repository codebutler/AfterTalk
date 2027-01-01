// AFPFuseReconnectAndMountTests.swift
// AFPFuseTests
//
// Cross-platform (macOS & Linux) unit tests for:
// - /proc/mounts parser edge cases (escaped spaces, tabs, backslashes, comments, CRLF)
// - Linux FUSE environment probe (/dev/fuse existence/access + fusermount3/fusermount PATH lookup)
// - AFPFuseReconnect error classification, backoff policy, and single-flight controller
// - End-to-end AFPFuseFileSystem auto-reconnect, volume-ID rotation, open-fork invalidation/reopen,
//   concurrent single-flight coalescing, mutation recovery, and bounded retry exhaustion.

import Foundation
import Testing
import AFPFuse
import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import Utilities

// MARK: - Fault-Injecting Loopback AFP Transport

private actor FaultServerSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 1
    nonisolated let clientDescription: String = "fault-injecting-fuse-test"
    nonisolated let workstationAddress: AppleTalkAddress? = nil

    private var queue: [AFPIncomingCommand] = []
    private var responses: [AFPServerResponse] = []

    func enqueue(_ command: AFPIncomingCommand) {
        queue.append(command)
    }

    func popResponse() -> AFPServerResponse? {
        responses.isEmpty ? nil : responses.removeFirst()
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queue.isEmpty else { throw CancellationError() }
        return queue.removeFirst()
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        responses.append(response)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func beginDrain(reply: Int32) async {}
    func close() async {}
}

/// Real in-process AFP transport that can inject connection drops and simulate server restarts
/// (closing all previous server-side forks and rotating the AFP volume ID on each reconnect).
private actor FaultInjectingAFPTransport: AFPTransport {
    private let rootDir: URL
    private let serverName: String
    private var volumeIDCounter: UInt16 = 0
    private var session: FaultServerSession?
    private var handler: AFPSessionHandler?

    private var dropped = false
    private var dropError: any Error = DSIError.connectionClosed
    private var remainingConnectFailures: Int = 0
    private var connectFailureError: any Error = DSIError.connectionClosed
    private var reconnectDelay: Duration = .zero
    private var commandInFlight = false
    private var commandQueue: [CheckedContinuation<Void, Never>] = []

    public private(set) var openSessionCount: Int = 0
    public private(set) var connectAttemptCount: Int = 0

    init(rootDir: URL, serverName: String = "ReconnectTestMac") {
        self.rootDir = rootDir
        self.serverName = serverName
    }

    func simulateDisconnect(error: any Error = DSIError.connectionClosed) {
        dropped = true
        dropError = error
    }

    func setConnectFailures(_ count: Int, error: any Error = DSIError.connectionClosed) {
        remainingConnectFailures = count
        connectFailureError = error
    }

    func setReconnectDelay(_ delay: Duration) {
        reconnectDelay = delay
    }

    func connect() async throws {
        connectAttemptCount += 1
        if reconnectDelay > .zero && openSessionCount > 0 {
            try? await Task.sleep(for: reconnectDelay)
        }
        if remainingConnectFailures > 0 {
            remainingConnectFailures -= 1
            throw connectFailureError
        }
    }

    func disconnect() async {
        if let h = handler {
            await h.close()
        }
        handler = nil
        session = nil
    }

    func getServerStatus() async throws -> Data {
        let headerSize = 10
        let nameBytes = Data(serverName.utf8.prefix(31))
        let namePascal = Data([UInt8(nameBytes.count)]) + nameBytes
        let machineBytes = Data("Macintosh".utf8)
        let machinePascal = Data([UInt8(machineBytes.count)]) + machineBytes
        let verBytes = Data("AFPVersion 2.1".utf8)
        let versionsData = Data([1, UInt8(verBytes.count)]) + verBytes
        let uamBytes = Data("No User Authent".utf8)
        let uamData = Data([1, UInt8(uamBytes.count)]) + uamBytes

        let machineOff = UInt16(headerSize + namePascal.count)
        let versionsOff = machineOff + UInt16(machinePascal.count)
        let uamOff = versionsOff + UInt16(versionsData.count)

        var out = Data()
        for v: UInt16 in [machineOff, versionsOff, uamOff, 0, 0] {
            out.append(UInt8(v >> 8))
            out.append(UInt8(v & 0xFF))
        }
        out.append(namePascal)
        out.append(machinePascal)
        out.append(versionsData)
        out.append(uamData)
        return out
    }

    func openSession() async throws {
        // Rotate volume ID on every new session to verify AFPFuse updates currentVolumeID
        volumeIDCounter &+= 1
        let vol = LocalFilesystemVolume(name: "Macintosh HD", volumeID: volumeIDCounter, rootPath: rootDir, readOnly: false)
        let s = FaultServerSession()
        let h = AFPSessionHandler(session: s, serverName: serverName, volumes: [vol],
            volumeAccess: [volumeIDCounter: AFPVolumeAccess(guestReadOnly: false)])
        self.session = s
        self.handler = h
        self.dropped = false
        self.openSessionCount += 1
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await execute(commandData: commandData, writeData: nil)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await execute(commandData: commandData, writeData: writeData)
    }

    private func acquireCommandSlot() async {
        if !commandInFlight {
            commandInFlight = true
            return
        }
        await withCheckedContinuation { cont in
            commandQueue.append(cont)
        }
    }

    private func releaseCommandSlot() {
        if !commandQueue.isEmpty {
            let next = commandQueue.removeFirst()
            next.resume()
        } else {
            commandInFlight = false
        }
    }

    private func execute(commandData: Data, writeData: Data?) async throws -> Data {
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        if dropped {
            throw dropError
        }
        guard let s = session, let h = handler else {
            throw DSIError.notConnected
        }
        guard let code = commandData.first else {
            throw AFPError.protocolError("Empty AFP command")
        }
        await s.enqueue(AFPIncomingCommand(commandCode: code, payload: commandData, writeData: writeData))
        await h.runPending()
        guard let resp = await s.popResponse() else {
            throw AFPError.protocolError("No AFP response produced")
        }
        if resp.errorCode != 0 {
            throw AFPError.afpError(code: resp.errorCode, payload: resp.payload)
        }
        return resp.payload
    }
}

private struct ReconnectTestRig {
    let tempDir: URL
    let transport: FaultInjectingAFPTransport
    let client: AFPClient
    let fs: AFPFuseFileSystem

    static func create(
        maxAttempts: Int = 3,
        initialBackoff: Duration = .zero
    ) async throws -> ReconnectTestRig {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("afpfuse-reconnect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let transport = FaultInjectingAFPTransport(rootDir: dir)
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Macintosh HD")
        let config = AFPFuseConfiguration(
            volumeID: volID,
            volumeName: "Macintosh HD",
            readOnly: false,
            uid: 1000,
            gid: 1000,
            credentials: AFPFuseReconnectCredentials(isGuest: true),
            reconnectPolicy: AFPFuseReconnectPolicy(
                maxAttempts: maxAttempts,
                initialBackoff: initialBackoff,
                maxBackoff: initialBackoff * 4
            )
        )
        let fs = AFPFuseFileSystem(client: client, config: config, reconnectSleep: { _ in })
        return ReconnectTestRig(tempDir: dir, transport: transport, client: client, fs: fs)
    }

    func tearDown() async {
        await fs.closeAllOpenForks()
        let activeVol = await fs.activeVolumeID
        try? await client.closeVolume(activeVol)
        await client.disconnect()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private func buildFuseFrame(
    opcode: FuseOpcode,
    unique: UInt64,
    nodeid: UInt64 = FuseProtocolConstants.rootNodeID,
    payload: Data = Data()
) -> Data {
    FuseInHeader(len: UInt32(FuseInHeader.size + payload.count), opcode: opcode.rawValue, unique: unique, nodeid: nodeid)
        .encode(payload: payload)
}

private func cStr(_ strings: String...) -> Data {
    var d = Data()
    for s in strings {
        d.append(contentsOf: s.utf8)
        d.append(0)
    }
    return d
}

private func decodeFuseReply(_ raw: Data?) throws -> (header: FuseOutHeader, body: Data) {
    let data = try #require(raw)
    let hdr = try #require(FuseOutHeader.decode(from: data))
    let body = data.count > FuseOutHeader.size ? Data(data[FuseOutHeader.size...]) : Data()
    return (hdr, body)
}

// MARK: - /proc/mounts & Linux FUSE Environment Probe Tests

@Suite("AFPFuse /proc/mounts Parser & Environment Probe")
struct AFPFuseMountDiscoveryTests {
    @Test("The name of any volume can be read back from the source of its mount")
    func sourceOfMount() throws {
        for name in ["Macintosh HD", "Disk #2", "What?", "100%", "a/b", "Schlüssel"] {
            let url = try #require(URL(string: FuseMountSession.sourceName(host: "server", volume: name)))
            #expect(url.host == "server" && url.lastPathComponent == name || name == "a/b")
            #expect(url.path(percentEncoded: true).split(separator: "/").last?.removingPercentEncoding == name)
        }
    }

    @Test("parseProcMounts handles escaped spaces, tabs, backslashes, comments, CRLF, and ro/rw flags")
    func parseProcMountsEdgeCases() throws {
        let sample = """
        # Comment line should be ignored
        /dev/nvme0n1p2 / ext4 rw,relatime 0 0\r
        aft://192.168.1.10/Macintosh\\040HD /home/eric/AfterTalk/Macintosh\\040HD fuse.aftertalk rw,nosuid,nodev,relatime,user_id=1000 0 0\r
        aft://65280.226.251/Back\\134Slash\\040Vol /mnt/tab\\011path\\012line fuse.aftertalk ro,nosuid,nodev 0 0
        aft://10.0.0.5/Literal\\134040Name /home/eric/Literal\\134040Dir fuse.aftertalk rw 0 0
        shortline onlythreefields fuse.aftertalk
        aft://ignored /mnt/other fuse.aftertalk.extra rw 0 0
        gvfsd-fuse /run/user/1000/gvfs fuse.gvfsd-fuse rw 0 0
        \t
        aft://mac9/Tabbed\t/home/eric/Tabbed\tfuse.aftertalk\tro\t0\t0
        """

        let mounts = FuseMountSession.parseProcMounts(sample)
        try #require(mounts.count == 4)

        #expect(mounts[0].source == "aft://192.168.1.10/Macintosh HD")
        #expect(mounts[0].mountPoint == "/home/eric/AfterTalk/Macintosh HD")
        #expect(mounts[0].fsType == "fuse.aftertalk")
        #expect(mounts[0].isReadOnly == false)

        #expect(mounts[1].source == "aft://65280.226.251/Back\\Slash Vol")
        #expect(mounts[1].mountPoint == "/mnt/tab\tpath\nline")
        #expect(mounts[1].isReadOnly == true)

        // Single-pass octal decoding must NOT turn `\134040` into a space!
        #expect(mounts[2].source == "aft://10.0.0.5/Literal\\040Name")
        #expect(mounts[2].mountPoint == "/home/eric/Literal\\040Dir")
        #expect(mounts[2].isReadOnly == false)

        #expect(mounts[3].source == "aft://mac9/Tabbed")
        #expect(mounts[3].mountPoint == "/home/eric/Tabbed")
        #expect(mounts[3].isReadOnly == true)
    }

    @Test("probeEnvironment detects /dev/fuse existence/access and fusermount3/fusermount via PATH")
    func probeEnvironmentVariants() {
        let ready = FuseMountSession.probeEnvironment(
            pathEnv: "/usr/local/bin:/usr/bin",
            fileExists: { $0 == "/dev/fuse" },
            isReadWriteAccessible: { $0 == "/dev/fuse" },
            isExecutable: { $0 == "/usr/bin/fusermount3" }
        )
        #expect(ready.isReady == true)
        #expect(ready.fuseDeviceExists == true)
        #expect(ready.fuseDeviceAccessible == true)
        #expect(ready.fusermountPath == "/usr/bin/fusermount3")
        #expect(ready.fusermountBinaryName == "fusermount3")

        // Fallback to legacy fusermount in custom PATH
        let customPath = FuseMountSession.probeEnvironment(
            pathEnv: "/opt/fuse/bin",
            fileExists: { $0 == "/dev/fuse" },
            isReadWriteAccessible: { $0 == "/dev/fuse" },
            isExecutable: { $0 == "/opt/fuse/bin/fusermount" }
        )
        #expect(customPath.isReady == true)
        #expect(customPath.fusermountPath == "/opt/fuse/bin/fusermount")
        #expect(customPath.fusermountBinaryName == "fusermount")

        // Missing /dev/fuse
        let noDev = FuseMountSession.probeEnvironment(
            fileExists: { _ in false },
            isReadWriteAccessible: { _ in true },
            isExecutable: { $0 == "/usr/bin/fusermount3" }
        )
        #expect(noDev.isReady == false)
        #expect(noDev.fuseDeviceExists == false)
        #expect(noDev.fuseDeviceAccessible == false)

        // /dev/fuse exists but user lacks rw permission
        let denied = FuseMountSession.probeEnvironment(
            fileExists: { $0 == "/dev/fuse" },
            isReadWriteAccessible: { _ in false },
            isExecutable: { $0 == "/usr/bin/fusermount3" }
        )
        #expect(denied.isReady == false)
        #expect(denied.fuseDeviceExists == true)
        #expect(denied.fuseDeviceAccessible == false)

        // Missing fusermount3 and fusermount
        let noBinary = FuseMountSession.probeEnvironment(
            pathEnv: "/usr/bin",
            fileExists: { $0 == "/dev/fuse" },
            isReadWriteAccessible: { $0 == "/dev/fuse" },
            isExecutable: { _ in false }
        )
        #expect(noBinary.isReady == false)
        #expect(noBinary.fusermountPath == nil)
        #expect(noBinary.fusermountBinaryName == nil)
    }
}

// MARK: - Reconnect Classifier, Backoff Policy & Controller Tests

@Suite("AFPFuse Reconnect Controller & Policy")
struct AFPFuseReconnectControllerTests {
    @Test("AFPConnectionLoss distinguishes transport/session drops from normal AFP errors")
    func connectionLossClassifier() {
        // Transport/session loss errors -> true
        #expect(AFPConnectionLoss.isLoss(DSIError.connectionClosed) == true)
        #expect(AFPConnectionLoss.isLoss(DSIError.sessionClosed) == true)
        #expect(AFPConnectionLoss.isLoss(DSIError.notConnected) == true)
        #expect(AFPConnectionLoss.isLoss(DSIError.connectionCancelled) == true)
        #expect(AFPConnectionLoss.isLoss(DSIError.incompleteRead) == true)
        #expect(AFPConnectionLoss.isLoss(DSIError.timeout) == true)
        #expect(AFPConnectionLoss.isLoss(ATPResponseTimeout(attempts: 8)) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.notConnected) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.connectionFailed(underlying: DSIError.connectionClosed)) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.sessClsd.rawValue)) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.serverGoingDown.rawValue)) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.noServer.rawValue)) == true)
        #expect(AFPConnectionLoss.isLoss(AFPError.protocolError("ASP session not open")) == true)
        #expect(AFPConnectionLoss.isLoss(POSIXError(.ECONNRESET)) == true)
        #expect(AFPConnectionLoss.isLoss(POSIXError(.EPIPE)) == true)
        #expect(AFPConnectionLoss.isLoss(POSIXError(.ETIMEDOUT)) == true)

        // Normal AFP / filesystem errors -> false
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.eofErr.rawValue)) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.objectExists.rawValue)) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.afpError(code: AFPResultCode.diskFull.rawValue)) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.readOnlyMode) == false)
        #expect(AFPConnectionLoss.isLoss(AFPError.authenticationFailed("Bad password")) == false)
        #expect(AFPConnectionLoss.isLoss(POSIXError(.ENOENT)) == false)
    }

    @Test("backoffDuration doubles exponentially and caps at maxBackoff")
    func backoffCalculation() {
        let policy = AFPFuseReconnectPolicy(
            maxAttempts: 5,
            initialBackoff: .milliseconds(100),
            maxBackoff: .milliseconds(500)
        )
        #expect(policy.backoffDuration(forAttempt: 1) == .milliseconds(100))
        #expect(policy.backoffDuration(forAttempt: 2) == .milliseconds(200))
        #expect(policy.backoffDuration(forAttempt: 3) == .milliseconds(400))
        #expect(policy.backoffDuration(forAttempt: 4) == .milliseconds(500))
        #expect(policy.backoffDuration(forAttempt: 5) == .milliseconds(500))
    }

    @Test("Single-flight controller coalesces concurrent callers and deduplicates stale generations")
    func singleFlightCoalescingAndDeduplication() async throws {
        actor Counter {
            var runs = 0
            func increment() -> Int {
                runs += 1
                return runs
            }
        }
        let counter = Counter()
        let controller = AFPFuseReconnectController<Int>(
            policy: AFPFuseReconnectPolicy(maxAttempts: 2, initialBackoff: .zero, maxBackoff: .zero),
            sleep: { _ in }
        )

        // Fire 6 simultaneous reconnect calls at generation 0
        let outcomes = try await withThrowingTaskGroup(of: AFPFuseReconnectOutcome<Int>.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await controller.reconnect(seenGeneration: 0) {
                        try await Task.sleep(for: .milliseconds(40))
                        return await counter.increment()
                    }
                }
            }
            var results: [AFPFuseReconnectOutcome<Int>] = []
            for try await o in group { results.append(o) }
            return results
        }

        #expect(outcomes.count == 6)
        #expect(await counter.runs == 1)
        #expect(await controller.reconnectCount == 1)
        for o in outcomes {
            #expect(o.generation == 1)
            #expect(o.value == 1)
        }

        // A late caller arriving with stale seenGeneration=0 must reuse generation 1 without reconnecting
        let deduped = try await controller.reconnect(seenGeneration: 0) {
            await counter.increment()
        }
        #expect(deduped.generation == 1)
        #expect(deduped.value == 1)
        #expect(await counter.runs == 1)
    }

    @Test("Controller retries with exponential backoff until success, and throws after maxAttempts")
    func retryBackoffAndExhaustion() async throws {
        actor Recorder {
            var sleeps: [Duration] = []
            var failuresRemaining = 2
            func recordSleep(_ d: Duration) { sleeps.append(d) }
            func shouldFail() -> Bool {
                if failuresRemaining > 0 {
                    failuresRemaining -= 1
                    return true
                }
                return false
            }
            func setFailures(_ n: Int) { failuresRemaining = n }
        }
        let recorder = Recorder()
        let policy = AFPFuseReconnectPolicy(
            maxAttempts: 3,
            initialBackoff: .milliseconds(50),
            maxBackoff: .milliseconds(150)
        )
        let controller = AFPFuseReconnectController<UInt16>(
            policy: policy,
            sleep: { d in await recorder.recordSleep(d) }
        )

        // Succeeds on attempt 3
        let outcome = try await controller.reconnect(seenGeneration: 0) {
            if await recorder.shouldFail() {
                throw DSIError.connectionClosed
            }
            return 42
        }
        #expect(outcome.generation == 1)
        #expect(outcome.value == 42)
        #expect(await controller.attemptCount == 3)
        #expect(await recorder.sleeps == [.milliseconds(50), .milliseconds(100), .milliseconds(150)])

        // Exhausts all 3 attempts when server stays offline
        await recorder.setFailures(10)
        do {
            _ = try await controller.reconnect(seenGeneration: 1) {
                if await recorder.shouldFail() {
                    throw DSIError.timeout
                }
                return 99
            }
            Issue.record("Expected reconnectExhausted error")
        } catch let err as AFPFuseReconnectError {
            if case .reconnectExhausted(let attempts, _) = err {
                #expect(attempts == 3)
            } else {
                Issue.record("Unexpected AFPFuseReconnectError case: \(err)")
            }
        }

        // Recovers on next call once server comes back online
        await recorder.setFailures(0)
        let recovered = try await controller.reconnect(seenGeneration: 1) {
            return 77
        }
        #expect(recovered.generation == 2)
        #expect(recovered.value == 77)
    }
}

// MARK: - End-to-End AFPFuseFileSystem Auto-Reconnect Tests

@Suite("AFPFuseFileSystem Auto-Reconnect Resilience")
struct AFPFuseEndToEndReconnectTests {
    @Test("Metadata, READ, and STATFS survive disconnect with volume-ID rotation and fork reopen")
    func metadataAndOpenFileReadRecoverAcrossDisconnect() async throws {
        let rig = try await ReconnectTestRig.create()
        defer { Task { await rig.tearDown() } }

        // Seed a file via FUSE CREATE + WRITE + RELEASE
        var createPayload = Data()
        createPayload.appendLE32(FuseProtocolConstants.oRdWr)
        createPayload.appendLE32(0o100644)
        createPayload.appendLE32(0o022)
        createPayload.appendLE32(0)
        createPayload.append(cStr("Resilient.txt"))
        let (crHdr, crBody) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .create, unique: 1, nodeid: 1, payload: createPayload))
        )
        #expect(crHdr.error == 0)
        let nodeID = crBody.readLE64(at: 0)
        let createFH = crBody.readLE64(at: FuseEntryOut.size)

        let payloadBytes = Data("Auto-reconnected AFP FUSE content!".utf8)
        var writePayload = Data()
        writePayload.appendLE64(createFH)
        writePayload.appendLE64(0)
        writePayload.appendLE32(UInt32(payloadBytes.count))
        writePayload.appendLE32(0)
        writePayload.appendLE64(0)
        writePayload.appendLE32(0)
        writePayload.appendLE32(0)
        writePayload.append(payloadBytes)
        let (wrHdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .write, unique: 2, nodeid: nodeID, payload: writePayload))
        )
        #expect(wrHdr.error == 0)

        var relPayload = Data(count: FuseReleaseIn.size)
        relPayload.replaceSubrange(0..<8, with: withUnsafeBytes(of: createFH.littleEndian) { Data($0) })
        _ = try decodeFuseReply(await rig.fs.handleRequest(buildFuseFrame(opcode: .release, unique: 3, nodeid: nodeID, payload: relPayload)))

        // Open the file read-only (holds open server fork on volumeID 1)
        var openPayload = Data()
        openPayload.appendLE32(FuseProtocolConstants.oRdOnly)
        openPayload.appendLE32(0)
        let (openHdr, openBody) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .open, unique: 4, nodeid: nodeID, payload: openPayload))
        )
        #expect(openHdr.error == 0)
        let readFH = openBody.readLE64(at: 0)
        #expect(await rig.fs.activeVolumeID == 1)
        #expect(await rig.fs.activeOpenForkCount == 1)

        // Simulate abrupt transport drop (e.g. TCP RST / DSI disconnect)
        await rig.transport.simulateDisconnect(error: DSIError.connectionClosed)

        // READ on the already-open handle must auto-reconnect, clear stale forks, reopen the fork on volumeID 2, and succeed!
        var readPayload = Data()
        readPayload.appendLE64(readFH)
        readPayload.appendLE64(0)
        readPayload.appendLE32(4096)
        readPayload.appendLE32(0)
        readPayload.appendLE64(0)
        readPayload.appendLE32(0)
        readPayload.appendLE32(0)

        let (readHdr, readBody) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .read, unique: 5, nodeid: nodeID, payload: readPayload))
        )
        #expect(readHdr.error == 0)
        #expect(readBody == payloadBytes)
        #expect(await rig.fs.activeVolumeID == 2)
        #expect(await rig.fs.currentReconnectGeneration == 1)
        #expect(await rig.fs.reconnectCount() == 1)
        #expect(await rig.fs.activeOpenForkCount == 1)

        // Simulate a second drop via ATP timeout -> GETATTR, OPENDIR, and STATFS recover seamlessly
        await rig.transport.simulateDisconnect(error: ATPResponseTimeout(attempts: 8))
        let (attrHdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .getattr, unique: 6, nodeid: nodeID))
        )
        #expect(attrHdr.error == 0)
        #expect(await rig.fs.activeVolumeID == 3)
        // Stale fork from generation 1 was cleared by the getattr reconnect!
        #expect(await rig.fs.activeOpenForkCount == 0)

        // Subsequent READ transparently reopens the fork on generation 2 (volumeID 3)
        let (read2Hdr, read2Body) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .read, unique: 7, nodeid: nodeID, payload: readPayload))
        )
        #expect(read2Hdr.error == 0)
        #expect(read2Body == payloadBytes)
        #expect(await rig.fs.activeOpenForkCount == 1)

        // STATFS after another disconnect (broken pipe)
        await rig.transport.simulateDisconnect(error: POSIXError(.EPIPE))
        let (statHdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .statfs, unique: 8, nodeid: 1))
        )
        #expect(statHdr.error == 0)
        #expect(await rig.fs.activeVolumeID == 4)
        #expect(await rig.fs.reconnectCount() == 3)
    }

    @Test("An open file that was replaced while the session was away gives ESTALE, not the new file's data")
    func replacedFileIsStale() async throws {
        let rig = try await ReconnectTestRig.create()
        defer { Task { await rig.tearDown() } }
        let url = rig.tempDir.appendingPathComponent("Notes")
        try Data("mine".utf8).write(to: url)
        let (_, entry) = try decodeFuseReply(await rig.fs.handleRequest(buildFuseFrame(opcode: .lookup, unique: 1, nodeid: 1, payload: cStr("Notes"))))
        let node = entry.readLE64(at: 0)
        let (openHeader, openBody) = try decodeFuseReply(await rig.fs.handleRequest(buildFuseFrame(opcode: .open, unique: 2, nodeid: node, payload: Data(count: 8))))
        #expect(openHeader.error == 0)

        await rig.transport.simulateDisconnect()
        // A request for the root starts the new session. The handle has no fork in it yet.
        _ = await rig.fs.handleRequest(buildFuseFrame(opcode: .statfs, unique: 10, nodeid: 1))
        #expect(await rig.fs.activeOpenForkCount == 0)
        // Creation dates have a resolution of one second.
        try await Task.sleep(for: .milliseconds(2100))
        // Another AFP client deletes the file and makes a new one, which gets a new file ID.
        let volume = await rig.fs.activeVolumeID
        try await rig.client.delete(volumeID: volume, directoryID: 2, path: "Notes")
        try await rig.client.createFile(volumeID: volume, directoryID: 2, name: "Notes")
        try Data("other".utf8).write(to: url)

        var read = Data()
        read.appendLE64(openBody.readLE64(at: 0))
        read.appendLE64(0)
        read.appendLE32(100)
        read.append(Data(count: 20))
        let (header, body) = try decodeFuseReply(await rig.fs.handleRequest(buildFuseFrame(opcode: .read, unique: 3, nodeid: node, payload: read)))
        #expect(header.error == -FuseErrno.estale.rawValue)
        #expect(body.isEmpty)
    }

    @Test("Concurrent FUSE requests during disconnect coalesce into a single reconnect")
    func concurrentFuseRequestsSingleFlight() async throws {
        let rig = try await ReconnectTestRig.create()
        defer { Task { await rig.tearDown() } }

        // Ensure root is live, then add slight delay to reconnect so concurrent requests overlap in flight
        await rig.transport.setReconnectDelay(.milliseconds(40))
        await rig.transport.simulateDisconnect(error: DSIError.sessionClosed)

        let results = try await withThrowingTaskGroup(of: Int32.self) { group in
            for i in 1...6 {
                group.addTask {
                    let opcode: FuseOpcode = (i % 2 == 0) ? .statfs : .opendir
                    let reply = await rig.fs.handleRequest(buildFuseFrame(opcode: opcode, unique: UInt64(100 + i), nodeid: 1))
                    let (hdr, _) = try decodeFuseReply(reply)
                    return hdr.error
                }
            }
            var errors: [Int32] = []
            for try await e in group { errors.append(e) }
            return errors
        }

        #expect(results == [0, 0, 0, 0, 0, 0])
        #expect(await rig.fs.reconnectCount() == 1)
        #expect(await rig.fs.activeVolumeID == 2)
    }

    @Test("Mutation on disconnect heals session, returns EIO once, and subsequent writes succeed")
    func mutationDisconnectHealsWithoutWedging() async throws {
        let rig = try await ReconnectTestRig.create()
        defer { Task { await rig.tearDown() } }

        // Create and keep open a writable file
        var createPayload = Data()
        createPayload.appendLE32(FuseProtocolConstants.oRdWr)
        createPayload.appendLE32(0o100644)
        createPayload.appendLE32(0o022)
        createPayload.appendLE32(0)
        createPayload.append(cStr("WriteRecover.txt"))
        let (crHdr, crBody) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .create, unique: 20, nodeid: 1, payload: createPayload))
        )
        #expect(crHdr.error == 0)
        let nodeID = crBody.readLE64(at: 0)
        let fh = crBody.readLE64(at: FuseEntryOut.size)

        // Drop connection right before WRITE
        await rig.transport.simulateDisconnect(error: DSIError.connectionClosed)

        let data1 = Data("First attempt".utf8)
        var write1 = Data()
        write1.appendLE64(fh)
        write1.appendLE64(0)
        write1.appendLE32(UInt32(data1.count))
        write1.appendLE32(0)
        write1.appendLE64(0)
        write1.appendLE32(0)
        write1.appendLE32(0)
        write1.append(data1)

        // Must NOT silently repeat an uncertain mutation: returns -EIO, but heals session & clears stale fork!
        let (wr1Hdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .write, unique: 21, nodeid: nodeID, payload: write1))
        )
        #expect(wr1Hdr.error == -FuseErrno.eio.rawValue)
        #expect(await rig.fs.reconnectCount() == 1)
        #expect(await rig.fs.activeVolumeID == 2)
        #expect(await rig.fs.activeOpenForkCount == 0)

        // Very next WRITE on the same FUSE fh transparently reopens the fork on volumeID 2 and succeeds!
        let data2 = Data("Recovered write!".utf8)
        var write2 = Data()
        write2.appendLE64(fh)
        write2.appendLE64(0)
        write2.appendLE32(UInt32(data2.count))
        write2.appendLE32(0)
        write2.appendLE64(0)
        write2.appendLE32(0)
        write2.appendLE32(0)
        write2.append(data2)

        let (wr2Hdr, wr2Body) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .write, unique: 22, nodeid: nodeID, payload: write2))
        )
        #expect(wr2Hdr.error == 0)
        #expect(wr2Body.readLE32(at: 0) == UInt32(data2.count))

        // Verify written bytes via READ
        var readReq = Data()
        readReq.appendLE64(fh)
        readReq.appendLE64(0)
        readReq.appendLE32(1024)
        readReq.appendLE32(0)
        readReq.appendLE64(0)
        readReq.appendLE32(0)
        readReq.appendLE32(0)
        let (rdHdr, rdBody) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .read, unique: 23, nodeid: nodeID, payload: readReq))
        )
        #expect(rdHdr.error == 0)
        #expect(rdBody == data2)
    }

    @Test("Exhausting max reconnect attempts returns EIO and later requests recover when server returns")
    func reconnectExhaustionAndLaterRecovery() async throws {
        let rig = try await ReconnectTestRig.create(maxAttempts: 2, initialBackoff: .zero)
        defer { Task { await rig.tearDown() } }

        // Keep server unreachable across both reconnect attempts
        await rig.transport.simulateDisconnect(error: DSIError.connectionClosed)
        await rig.transport.setConnectFailures(5, error: DSIError.timeout)

        let (failHdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .statfs, unique: 30, nodeid: 1))
        )
        #expect(failHdr.error == -FuseErrno.eio.rawValue)
        #expect(await rig.fs.reconnectCount() == 0)
        #expect(await rig.fs.reconnectAttemptCount() == 2)

        // Server comes back online -> next FUSE request heals and succeeds!
        await rig.transport.setConnectFailures(0)
        let (okHdr, _) = try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: .statfs, unique: 31, nodeid: 1))
        )
        #expect(okHdr.error == 0)
        #expect(await rig.fs.reconnectCount() == 1)
        #expect(await rig.fs.activeVolumeID == 2)
    }
}

// MARK: - Names that differ only in case

@Suite("Files whose names differ only in case")
struct AFPFuseCaseTwinTests {
    private let rig: ReconnectTestRig

    init() async throws {
        rig = try await ReconnectTestRig.create()
        try Data("UPPER".utf8).write(to: rig.tempDir.appendingPathComponent("README"))
        try Data("lower".utf8).write(to: rig.tempDir.appendingPathComponent("readme"))
    }

    private func request(
        _ opcode: FuseOpcode, node: UInt64 = FuseProtocolConstants.rootNodeID, _ payload: Data
    ) async throws -> (header: FuseOutHeader, body: Data) {
        try decodeFuseReply(
            await rig.fs.handleRequest(buildFuseFrame(opcode: opcode, unique: 1, nodeid: node, payload: payload))
        )
    }

    private func lookup(_ name: String) async throws -> UInt64 {
        let reply = try await request(.lookup, cStr(name))
        #expect(reply.header.error == 0)
        return reply.body.readLE64(at: 0)
    }

    /// Whether the disk under the server tells case apart. macOS usually does not, and then there is one file.
    private var hasTwins: Bool {
        (try? String(contentsOf: rig.tempDir.appendingPathComponent("README"), encoding: .utf8)) == "UPPER"
    }

    @Test("After one is renamed, a write goes to the other")
    func rename() async throws {
        guard hasTwins else { return await rig.tearDown() }
        _ = try await lookup("README")
        let lower = try await lookup("readme")
        var rename = Data()
        rename.appendLE64(FuseProtocolConstants.rootNodeID)
        rename.append(cStr("README", "OLD"))
        #expect(try await request(.rename, rename).header.error == 0)

        // The kernel still knows `readme` by its node ID and does not look it up again.
        var open = Data()
        open.appendLE32(FuseProtocolConstants.oWrOnly | FuseProtocolConstants.oTrunc)
        open.appendLE32(0)
        let opened = try await request(.open, node: lower, open)
        #expect(opened.header.error == 0)
        var write = Data()
        write.appendLE64(opened.body.readLE64(at: 0))
        write.appendLE64(0)
        write.appendLE32(3)
        write.append(Data(count: 20))
        write.append(Data("new".utf8))
        #expect(try await request(.write, node: lower, write).header.error == 0)
        await rig.fs.closeAllOpenForks()
        #expect(try String(contentsOf: rig.tempDir.appendingPathComponent("OLD"), encoding: .utf8) == "UPPER")
        #expect(try String(contentsOf: rig.tempDir.appendingPathComponent("readme"), encoding: .utf8) == "new")
        await rig.tearDown()
    }

    @Test("After one is deleted, the other still opens")
    func delete() async throws {
        guard hasTwins else { return await rig.tearDown() }
        _ = try await lookup("README")
        let lower = try await lookup("readme")
        #expect(try await request(.unlink, cStr("README")).header.error == 0)
        #expect(try await request(.open, node: lower, Data(count: 8)).header.error == 0)
        await rig.tearDown()
    }
}
