// TimeMachineAFPTests.swift
// AFPServerTests
//
// Comprehensive unit tests for Native Time Machine AFP target (`_adisk._tcp`)
// for Mac OS X 10.5–10.7 (Issue #355):
// - `_adisk._tcp.` TXT record formatting (single & multi-volume, MAC formatting,
//   deterministic fallback MAC, `adVF` `0x81`/`0xa1`, `adVU`, RFC 6763 wire encoding)
// - Live `AFPServerCore` `_adisk._tcp.` updates on add/update/remove/read-only toggle
// - Volume quota calculation (`FPGetVolParms` 32-bit & 64-bit `extBytesTotal`/`extBytesFree`)
//   and `kFPDiskFull (-5008)` enforcement on `FPWrite`, `FPWriteExt`, and `FPSetForkParms`
// - `FPSyncDir` (`0x4E`) and `FPSyncFork` (`0x4F`) durability and validation semantics
// - `FPGetSrvrInfo` & `FPGetVolParms` AFP 3.2 capability flags
// - `AFPSharedVolumeConfig` settings persistence & legacy JSON backwards compatibility

#if !os(WASI)

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import Utilities

@Suite("Time Machine AFP Target (_adisk._tcp) Tests (Issue #355)")
struct TimeMachineAFPTests {

    // MARK: - Helpers

    private actor StubSession: AFPServerSession {
        nonisolated let sessionID: UInt8 = 1
        nonisolated let clientDescription: String = "tm-test"
        nonisolated let sessionOrigin: AFPSessionOrigin = .localLAN
        nonisolated let supportsAFP3: Bool
        nonisolated let maxReplyQuantum: Int = 131_072
        private var queue: [AFPIncomingCommand] = []
        private(set) var responses: [AFPServerResponse] = []

        init(supportsAFP3: Bool = true) {
            self.supportsAFP3 = supportsAFP3
        }

        func enqueue(_ payload: Data, writeData: Data? = nil) {
            queue.append(AFPIncomingCommand(commandCode: payload[0], payload: payload, writeData: writeData))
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
        func close() async {}
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func send(
        _ payload: Data,
        writeData: Data? = nil,
        to handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        await session.enqueue(payload, writeData: writeData)
        await handler.runPending()
        return await session.responses.last!
    }

    private func pstr(_ s: String) -> [UInt8] {
        let encoded = Array(s.utf8)
        return [UInt8(encoded.count)] + encoded
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    private func be64(_ v: UInt64) -> [UInt8] {
        [
            UInt8((v >> 56) & 0xFF), UInt8((v >> 48) & 0xFF),
            UInt8((v >> 40) & 0xFF), UInt8((v >> 32) & 0xFF),
            UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF),
        ]
    }
    private func be64Signed(_ v: Int64) -> [UInt8] { be64(UInt64(bitPattern: v)) }

    private func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        guard offset >= 0, data.count - offset >= 2 else {
            Issue.record("Reply of \(data.count) bytes has no 16-bit field at \(offset)")
            return 0
        }
        let b = data.startIndex + offset
        return (UInt16(data[b]) << 8) | UInt16(data[b + 1])
    }

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        guard offset >= 0, data.count - offset >= 4 else {
            Issue.record("Reply of \(data.count) bytes has no 32-bit field at \(offset)")
            return 0
        }
        let b = data.startIndex + offset
        return (UInt32(data[b]) << 24) | (UInt32(data[b + 1]) << 16) | (UInt32(data[b + 2]) << 8) | UInt32(data[b + 3])
    }

    private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }

    private func utf8Path(_ path: String, hint: UInt32 = 0x0800_0103) -> [UInt8] {
        let utf8 = Array(path.utf8)
        var out: [UInt8] = [0x03]
        out.append(contentsOf: be32(hint))
        out.append(contentsOf: be16(UInt16(utf8.count)))
        out.append(contentsOf: utf8)
        return out
    }

    private func guestLogin(
        version: String = "AFP3.2",
        handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        var req: [UInt8] = [0x12] // FPLogin
        req.append(contentsOf: pstr(version))
        req.append(contentsOf: pstr("No User Authent"))
        return await send(Data(req), to: handler, session: session)
    }

    private func openVol(
        name: String,
        bitmap: UInt16 = 0x0021,
        handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        var req: [UInt8] = [0x18, 0x00]
        req.append(contentsOf: be16(bitmap))
        req.append(contentsOf: pstr(name))
        return await send(Data(req), to: handler, session: session)
    }

    // MARK: - 1. Bonjour `_adisk._tcp.` TXT Record Formatting

    @Test("_adisk._tcp TXT builder returns empty when no Time Machine volumes are configured")
    func emptyVolumesProducesNoAdiskTXT() {
        #expect(AFPTimeMachineAdvertisement.serviceType == "_adisk._tcp.")
        #expect(AFPTimeMachineAdvertisement.port == 9)
        #expect(AFPTimeMachineAdvertisement.txtRecords(macAddress: "00:11:22:33:44:55", volumes: []).isEmpty)
        #expect(AFPTimeMachineAdvertisement.txtRecordDictionary(macAddress: "00:11:22:33:44:55", volumes: [:].map { AFPTimeMachineVolumeTarget(volumeName: $0.key) }).isEmpty)
        #expect(AFPTimeMachineAdvertisement.encodeTXTRecordWireData(macAddress: "00:11:22:33:44:55", volumes: []).isEmpty)
    }

    @Test("_adisk._tcp TXT builder formats single and multi-volume targets with exact adVF flags")
    func singleAndMultiVolumeAdiskTXTRecords() {
        // Single AFP-only volume (AfterTalk default: no AFP ACLs/UUIDs -> adVF=0x81)
        let single = AFPTimeMachineAdvertisement.txtRecords(
            macAddress: "AA:BB:CC:DD:EE:FF",
            volumes: [AFPTimeMachineVolumeTarget(volumeName: "Time Machine Backups")]
        )
        #expect(single.count == 2)
        #expect(single[0].key == "sys")
        #expect(single[0].value == "waMA=aa:bb:cc:dd:ee:ff,adVF=0x100")
        #expect(single[1].key == "dk0")
        #expect(single[1].value == "adVN=Time Machine Backups,adVF=0x81")

        // Multi-volume including one UUID-capable volume (adVF=0xa1 + adVU) and one standard AFP volume (adVF=0x81)
        let uuid = "12345678-90AB-CDEF-1234-567890ABCDEF"
        let multi = AFPTimeMachineAdvertisement.txtRecords(
            macAddress: "00-1A-2B-3C-4D-5E",
            volumes: [
                AFPTimeMachineVolumeTarget(volumeName: "Backups A"),
                AFPTimeMachineVolumeTarget(volumeName: "Backups B", supportsUUIDs: true, volumeUUID: uuid),
                AFPTimeMachineVolumeTarget(volumeName: "PowerBook, Backup"),
            ]
        )
        #expect(multi.count == 4)
        #expect(multi[0].key == "sys")
        #expect(multi[0].value == "waMA=00:1a:2b:3c:4d:5e,adVF=0x100")
        #expect(multi[1].key == "dk0")
        #expect(multi[1].value == "adVN=Backups A,adVF=0x81")
        #expect(multi[2].key == "dk1")
        #expect(multi[2].value == "adVN=Backups B,adVF=0xa1,adVU=\(uuid)")
        // Commas stripped from adVN so Apple's comma-delimited parser stays unambiguous
        #expect(multi[3].key == "dk2")
        #expect(multi[3].value == "adVN=PowerBook Backup,adVF=0x81")

        // Verify exact adVF flag bitmask definitions
        #expect(AFPTimeMachineAdvertisement.systemFlagTimeMachine == 0x100)
        #expect(AFPTimeMachineAdvertisement.volumeFlagAFP == 0x01)
        #expect(AFPTimeMachineAdvertisement.volumeFlagSupportsUUIDs == 0x20)
        #expect(AFPTimeMachineAdvertisement.volumeFlagTimeMachine == 0x80)
        #expect(AFPTimeMachineAdvertisement.volumeFlagsAFPOnly == 0x81)
        #expect(AFPTimeMachineAdvertisement.volumeFlagsAFPWithUUIDs == 0xA1)
    }

    @Test("MAC normalization, deterministic stable fallback MAC, and RFC 6763 wire TXT encoding")
    func macFormattingAndWireTXTEncoding() {
        #expect(AFPTimeMachineAdvertisement.formatMACAddress([0x02, 0x0a, 0xbc, 0x00, 0x10, 0xff]) == "02:0a:bc:00:10:ff")
        #expect(AFPTimeMachineAdvertisement.formatMACAddress([0x01, 0x02]) == nil)
        #expect(AFPTimeMachineAdvertisement.normalizeMACAddress("A:B:C:D:E:F") == "0a:0b:0c:0d:0e:0f")
        #expect(AFPTimeMachineAdvertisement.normalizeMACAddress("00:00:00:00:00:00") == nil)
        #expect(AFPTimeMachineAdvertisement.normalizeMACAddress("not-a-mac") == nil)

        // Deterministic locally-administered unicast fallback MAC
        let mac1 = AFPTimeMachineAdvertisement.deterministicStableMAC(serverName: "PowerMac G4")
        let mac2 = AFPTimeMachineAdvertisement.deterministicStableMAC(serverName: "PowerMac G4")
        let mac3 = AFPTimeMachineAdvertisement.deterministicStableMAC(serverName: "iMac G3")
        #expect(mac1 == mac2)
        #expect(mac1 != mac3)
        let firstOctet = UInt8(mac1.prefix(2), radix: 16)!
        #expect((firstOctet & 0x02) == 0x02) // locally-administered bit set
        #expect((firstOctet & 0x01) == 0x00) // unicast bit clear

        // Invalid input MAC falls back cleanly to deterministic stable MAC
        let wire = AFPTimeMachineAdvertisement.encodeTXTRecordWireData(
            macAddress: "",
            volumes: [AFPTimeMachineVolumeTarget(volumeName: String(repeating: "X", count: 300))],
            fallbackServerName: "PowerMac G4"
        )
        // Parse RFC 6763 length-prefixed TXT entries
        var entries: [String] = []
        var cursor = wire.startIndex
        while cursor < wire.endIndex {
            let len = Int(wire[cursor])
            cursor += 1
            #expect(len <= 255)
            let end = cursor + len
            #expect(end <= wire.endIndex)
            entries.append(String(decoding: wire[cursor..<end], as: UTF8.self))
            cursor = end
        }
        #expect(entries.count == 2)
        #expect(entries[0] == "sys=waMA=\(mac1),adVF=0x100")
        #expect(entries[1].hasPrefix("dk0=adVN="))
        #expect(entries[1].hasSuffix(",adVF=0x81"))
        #expect(entries[1].utf8.count <= 255)
    }

    @Test("AFPServerCore dynamically reflects Time Machine volume add, update, read-only toggle, and remove")
    func serverCoreLiveTimeMachineTXTUpdates() async throws {
        let dir1 = try makeTempDir()
        let dir2 = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
        }

        let vol1 = LocalFilesystemVolume(
            name: "Shared",
            volumeID: 1,
            rootPath: dir1,
            readOnly: false,
            isTimeMachineTarget: false
        )
        let cfg = AFPServerConfig(
            serverName: "TMHost",
            enableAppleTalk: false,
            enableTCP: true,
            tcpPort: 0,
            enableBonjour: false,
            enableSLP: false
        )
        let server = try await AFPServerCore(config: cfg, volumes: [vol1])

        // Initially no Time Machine volumes
        #expect(await server.timeMachineTXTRecords().isEmpty)

        // Add a Time Machine volume live
        let vol2 = LocalFilesystemVolume(
            name: "Leopard Backups",
            volumeID: 2,
            rootPath: dir2,
            readOnly: false,
            isTimeMachineTarget: true,
            quotaMegabytes: 256_000
        )
        _ = await server.addVolume(vol2)
        let txt1 = await server.timeMachineTXTRecords()
        #expect(txt1.count == 2)
        #expect(txt1[0].key == "sys")
        #expect(txt1[0].value.hasSuffix(",adVF=0x100"))
        #expect(txt1[1] == (key: "dk0", value: "adVN=Leopard Backups,adVF=0x81"))

        let snaps = await server.activeVolumes()
        #expect(snaps.first(where: { $0.volumeID == 2 })?.isTimeMachineTarget == true)
        #expect(snaps.first(where: { $0.volumeID == 2 })?.quotaMegabytes == 256_000)

        // Renaming and toggling read-only excludes the read-only volume from `_adisk._tcp.`
        #expect(await server.updateVolume(volumeID: 2, name: "Snow Leopard Backups", isReadOnly: true) == true)
        #expect(await server.timeMachineTXTRecords().isEmpty)

        // Restoring read-write brings the renamed volume back into `_adisk._tcp.`
        #expect(await server.updateVolume(volumeID: 2, isReadOnly: false) == true)
        let txt2 = await server.timeMachineTXTRecords()
        #expect(txt2.count == 2)
        #expect(txt2[1] == (key: "dk0", value: "adVN=Snow Leopard Backups,adVF=0x81"))

        // Removing the volume clears `_adisk._tcp.`
        #expect(await server.removeVolume(volumeID: 2) == true)
        #expect(await server.timeMachineTXTRecords().isEmpty)
    }

    // MARK: - 2. Volume Quota Calculation & `kFPDiskFull (-5008)` Enforcement

    @Test("VolumeQuotaTracker.applyQuota accurately caps total and free bytes across edge cases")
    func quotaMathEdgeCases() {
        let hostTotal: UInt64 = 1_000 * 1_048_576 // 1000 MiB
        let hostFree: UInt64 = 600 * 1_048_576    // 600 MiB

        // Unlimited
        let unlimited = VolumeQuotaTracker.applyQuota(
            hostTotal: hostTotal, hostFree: hostFree, usedBytes: 10 * 1_048_576, quotaMegabytes: nil
        )
        #expect(unlimited.totalBytes == hostTotal)
        #expect(unlimited.freeBytes == hostFree)

        // Quota < hostFree (100 MiB quota, 25 MiB used -> total=100 MiB, free=75 MiB)
        let normal = VolumeQuotaTracker.applyQuota(
            hostTotal: hostTotal, hostFree: hostFree, usedBytes: 25 * 1_048_576, quotaMegabytes: 100
        )
        #expect(normal.totalBytes == 100 * 1_048_576)
        #expect(normal.freeBytes == 75 * 1_048_576)

        // Quota > hostFree (800 MiB quota, 50 MiB used -> remaining=750 MiB, clamped by hostFree=600 MiB)
        let hostBound = VolumeQuotaTracker.applyQuota(
            hostTotal: hostTotal, hostFree: hostFree, usedBytes: 50 * 1_048_576, quotaMegabytes: 800
        )
        #expect(hostBound.totalBytes == 800 * 1_048_576)
        #expect(hostBound.freeBytes == hostFree)

        // Quota > hostTotal (2000 MiB quota on 1000 MiB disk -> clamped to hostTotal)
        let diskBound = VolumeQuotaTracker.applyQuota(
            hostTotal: hostTotal, hostFree: hostFree, usedBytes: 100 * 1_048_576, quotaMegabytes: 2000
        )
        #expect(diskBound.totalBytes == hostTotal)
        #expect(diskBound.freeBytes == hostFree)

        // Usage >= quota -> 0 free bytes (never underflows)
        let full = VolumeQuotaTracker.applyQuota(
            hostTotal: hostTotal, hostFree: hostFree, usedBytes: 120 * 1_048_576, quotaMegabytes: 100
        )
        #expect(full.totalBytes == 100 * 1_048_576)
        #expect(full.freeBytes == 0)
    }

    @Test("FPGetVolParms reports quota-capped 32/64-bit space and FPWrite/FPWriteExt/FPSetForkParms enforce kFPDiskFull")
    func volumeQuotaReportingAndWriteEnforcement() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        // 1 MiB (1,048,576 byte) quota
        let oneMiB: UInt64 = 1_048_576
        let volume = LocalFilesystemVolume(
            name: "TMBackup",
            volumeID: 1,
            rootPath: rootDir,
            readOnly: false,
            isTimeMachineTarget: true,
            quotaMegabytes: 1
        )
        let config = AFPServerConfig(
            serverName: "TimeCapsule",
            enableAppleTalk: false,
            enableTCP: true,
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess)
        let session = StubSession(supportsAFP3: true)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)

        #expect(await guestLogin(version: "AFP3.2", handler: handler, session: session).errorCode == 0)
        #expect(await openVol(name: "TMBackup", bitmap: 0x0021, handler: handler, session: session).errorCode == 0)

        // Helper to query FPGetVolParms for both 32-bit (0x00C0) and 64-bit (0x0600) capacity
        func queryVolSizes() async -> (free32: UInt32, total32: UInt32, free64: UInt64, total64: UInt64) {
            var req: [UInt8] = [0x11, 0x00]
            req.append(contentsOf: be16(1))
            req.append(contentsOf: be16(0x06C0)) // BytesFree + BytesTotal + ExtBytesFree + ExtBytesTotal
            let resp = await send(Data(req), to: handler, session: session)
            #expect(resp.errorCode == 0)
            let free32 = readBE32(resp.payload, at: 2)
            let total32 = readBE32(resp.payload, at: 6)
            let free64 = readBE64(resp.payload, at: 10)
            let total64 = readBE64(resp.payload, at: 18)
            return (free32, total32, free64, total64)
        }

        // Empty share reports full 1 MiB total and free in both 32-bit and 64-bit fields
        let initial = await queryVolSizes()
        #expect(initial.total64 == oneMiB)
        #expect(initial.free64 == oneMiB)
        #expect(initial.total32 == UInt32(oneMiB))
        #expect(initial.free32 == UInt32(oneMiB))

        // Create and open a file for read/write
        var createReq: [UInt8] = [0x07, 0x00]
        createReq.append(contentsOf: be16(1))
        createReq.append(contentsOf: be32(2))
        createReq.append(contentsOf: utf8Path("band0.bin"))
        #expect(await send(Data(createReq), to: handler, session: session).errorCode == 0)

        var openForkReq: [UInt8] = [0x1A, 0x00]
        openForkReq.append(contentsOf: be16(1))
        openForkReq.append(contentsOf: be32(2))
        openForkReq.append(contentsOf: be16(0x0000))
        openForkReq.append(contentsOf: be16(0x0003)) // read + write
        openForkReq.append(contentsOf: utf8Path("band0.bin"))
        let openForkResp = await send(Data(openForkReq), to: handler, session: session)
        #expect(openForkResp.errorCode == 0)
        let forkRef = readBE16(openForkResp.payload, at: 2)

        // Write 768 KiB via FPWriteExt (0x3D) -> succeeds
        let chunk768K = Data(repeating: 0xAA, count: 768 * 1024)
        var writeExt1: [UInt8] = [0x3D, 0x00]
        writeExt1.append(contentsOf: be16(forkRef))
        writeExt1.append(contentsOf: be64Signed(0))
        writeExt1.append(contentsOf: be64Signed(Int64(chunk768K.count)))
        let writeExt1Resp = await send(Data(writeExt1), writeData: chunk768K, to: handler, session: session)
        #expect(writeExt1Resp.errorCode == 0)

        let after768K = await queryVolSizes()
        #expect(after768K.total64 == oneMiB)
        #expect(after768K.free64 == 256 * 1024)

        // Attempt to write 300 KiB past EOF via FPWriteExt -> exceeds 1 MiB quota -> kFPDiskFull (-5008)
        let chunk300K = Data(repeating: 0xBB, count: 300 * 1024)
        var writeExtOver: [UInt8] = [0x3D, 0x00]
        writeExtOver.append(contentsOf: be16(forkRef))
        writeExtOver.append(contentsOf: be64Signed(Int64(chunk768K.count)))
        writeExtOver.append(contentsOf: be64Signed(Int64(chunk300K.count)))
        let writeExtOverResp = await send(Data(writeExtOver), writeData: chunk300K, to: handler, session: session)
        #expect(writeExtOverResp.errorCode == AFPServerResultCode.diskFull.rawValue)

        // Fill remaining 256 KiB exactly via classic FPWrite (0x21) -> succeeds
        let chunk256K = Data(repeating: 0xCC, count: 256 * 1024)
        var writeExact: [UInt8] = [0x21, 0x00]
        writeExact.append(contentsOf: be16(forkRef))
        writeExact.append(contentsOf: be32(UInt32(chunk768K.count)))
        writeExact.append(contentsOf: be32(UInt32(chunk256K.count)))
        #expect(await send(Data(writeExact), writeData: chunk256K, to: handler, session: session).errorCode == 0)

        let atFull = await queryVolSizes()
        #expect(atFull.free64 == 0)

        // Overwriting 16 bytes inside existing EOF still succeeds at 100% quota
        var overwriteReq: [UInt8] = [0x21, 0x00]
        overwriteReq.append(contentsOf: be16(forkRef))
        overwriteReq.append(contentsOf: be32(0))
        overwriteReq.append(contentsOf: be32(16))
        #expect(await send(Data(overwriteReq), writeData: Data(repeating: 0x55, count: 16), to: handler, session: session).errorCode == 0)

        // Writing 1 byte past EOF via FPWrite (0x21) fails with kFPDiskFull (-5008)
        var writeOneOver: [UInt8] = [0x21, 0x00]
        writeOneOver.append(contentsOf: be16(forkRef))
        writeOneOver.append(contentsOf: be32(UInt32(oneMiB)))
        writeOneOver.append(contentsOf: be32(1))
        #expect(await send(Data(writeOneOver), writeData: Data([0xFF]), to: handler, session: session).errorCode == AFPServerResultCode.diskFull.rawValue)

        // Extending fork via FPSetForkParms (0x1F) past quota fails with kFPDiskFull (-5008)
        var growForkReq: [UInt8] = [0x1F, 0x00]
        growForkReq.append(contentsOf: be16(forkRef))
        growForkReq.append(contentsOf: be16(0x0800)) // ExtDataForkLen
        growForkReq.append(contentsOf: be64Signed(Int64(oneMiB + 4096)))
        #expect(await send(Data(growForkReq), to: handler, session: session).errorCode == AFPServerResultCode.diskFull.rawValue)

        // Truncating fork to 512 KiB reclaims 512 KiB of quota
        var shrinkForkReq: [UInt8] = [0x1F, 0x00]
        shrinkForkReq.append(contentsOf: be16(forkRef))
        shrinkForkReq.append(contentsOf: be16(0x0800))
        shrinkForkReq.append(contentsOf: be64Signed(512 * 1024))
        #expect(await send(Data(shrinkForkReq), to: handler, session: session).errorCode == 0)

        let afterShrink = await queryVolSizes()
        #expect(afterShrink.free64 == 512 * 1024)

        // Close & delete reclaims full 1 MiB
        var closeForkReq: [UInt8] = [0x04, 0x00]
        closeForkReq.append(contentsOf: be16(forkRef))
        #expect(await send(Data(closeForkReq), to: handler, session: session).errorCode == 0)

        var delReq: [UInt8] = [0x08, 0x00]
        delReq.append(contentsOf: be16(1))
        delReq.append(contentsOf: be32(2))
        delReq.append(contentsOf: utf8Path("band0.bin"))
        #expect(await send(Data(delReq), to: handler, session: session).errorCode == 0)

        let afterDelete = await queryVolSizes()
        #expect(afterDelete.free64 == oneMiB)
    }

    // MARK: - 3. `FPSyncDir` (`0x4E`), `FPSyncFork` (`0x4F`), & AFP 3.2 Flags

    @Test("FPSyncDir and FPSyncFork enforce AFP 3.x gating, validate IDs, and durably sync real files/directories")
    func syncDirAndSyncForkDurabilityAndValidation() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(
            name: "TMVol",
            volumeID: 1,
            rootPath: rootDir,
            readOnly: false,
            isTimeMachineTarget: true
        )
        let config = AFPServerConfig(
            serverName: "TMServer",
            enableAppleTalk: false,
            enableTCP: true,
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess)

        // 1. AFP 3.2 session: verify FPGetVolParms attributes match Time Machine expectations
        let s32 = StubSession(supportsAFP3: true)
        let h32 = AFPSessionHandler(session: s32, id: 1, config: config, volumes: [volume], shared: shared)
        #expect(await guestLogin(version: "AFP3.2", handler: h32, session: s32).errorCode == 0)
        let openResp = await openVol(name: "TMVol", bitmap: 0x0021, handler: h32, session: s32)
        #expect(openResp.errorCode == 0)
        let volAttrs = readBE16(openResp.payload, at: 2)
        #expect((volAttrs & AFPVolumeAttributes.supportsUnixPrivs) != 0)
        #expect((volAttrs & AFPVolumeAttributes.supportsUTF8Names) != 0)
        #expect((volAttrs & AFPVolumeAttributes.noExchangeFiles) != 0)
        // ACLs are NOT advertised, consistent with `_adisk._tcp.` `adVF=0x81`
        #expect((volAttrs & AFPVolumeAttributes.supportsACLs) == 0)

        // Create a sparsebundle directory and file inside it
        var mkDirReq: [UInt8] = [0x06, 0x00]
        mkDirReq.append(contentsOf: be16(1))
        mkDirReq.append(contentsOf: be32(2))
        mkDirReq.append(contentsOf: utf8Path("Mac.sparsebundle"))
        let mkDirResp = await send(Data(mkDirReq), to: h32, session: s32)
        #expect(mkDirResp.errorCode == 0)
        let bundleDirID = readBE32(mkDirResp.payload, at: 0)
        #expect(bundleDirID >= 3)

        // FPSyncDir on root (2) and created subdirectory both succeed
        var syncRoot: [UInt8] = [0x4E, 0x00]
        syncRoot.append(contentsOf: be16(1))
        syncRoot.append(contentsOf: be32(2))
        #expect(await send(Data(syncRoot), to: h32, session: s32).errorCode == 0)

        var syncSub: [UInt8] = [0x4E, 0x00]
        syncSub.append(contentsOf: be16(1))
        syncSub.append(contentsOf: be32(bundleDirID))
        #expect(await send(Data(syncSub), to: h32, session: s32).errorCode == 0)

        // FPSyncDir with dirID < 2 returns kFPParamErr (-5019); unknown dirID returns kFPDirNotFound (-5006)
        var syncBadID: [UInt8] = [0x4E, 0x00]
        syncBadID.append(contentsOf: be16(1))
        syncBadID.append(contentsOf: be32(1))
        #expect(await send(Data(syncBadID), to: h32, session: s32).errorCode == AFPServerResultCode.paramErr.rawValue)

        var syncMissingDir: [UInt8] = [0x4E, 0x00]
        syncMissingDir.append(contentsOf: be16(1))
        syncMissingDir.append(contentsOf: be32(9999))
        #expect(await send(Data(syncMissingDir), to: h32, session: s32).errorCode == AFPServerResultCode.dirNotFound.rawValue)

        // Create Info.plist inside bundle, write via FPWriteExt, and durably sync via FPSyncFork (0x4F)
        var createFile: [UInt8] = [0x07, 0x00]
        createFile.append(contentsOf: be16(1))
        createFile.append(contentsOf: be32(bundleDirID))
        createFile.append(contentsOf: utf8Path("Info.plist"))
        #expect(await send(Data(createFile), to: h32, session: s32).errorCode == 0)

        var openForkReq: [UInt8] = [0x1A, 0x00]
        openForkReq.append(contentsOf: be16(1))
        openForkReq.append(contentsOf: be32(bundleDirID))
        openForkReq.append(contentsOf: be16(0x0000))
        openForkReq.append(contentsOf: be16(0x0003))
        openForkReq.append(contentsOf: utf8Path("Info.plist"))
        let openForkResp = await send(Data(openForkReq), to: h32, session: s32)
        #expect(openForkResp.errorCode == 0)
        let forkRef = readBE16(openForkResp.payload, at: 2)

        let plistBytes = Data("<plist><dict/></plist>".utf8)
        var writeReq: [UInt8] = [0x3D, 0x00]
        writeReq.append(contentsOf: be16(forkRef))
        writeReq.append(contentsOf: be64Signed(0))
        writeReq.append(contentsOf: be64Signed(Int64(plistBytes.count)))
        #expect(await send(Data(writeReq), writeData: plistBytes, to: h32, session: s32).errorCode == 0)

        // FPSyncFork (0x4F) on valid open fork succeeds; unknown forkRef returns kFPParamErr
        var syncForkReq: [UInt8] = [0x4F, 0x00]
        syncForkReq.append(contentsOf: be16(forkRef))
        #expect(await send(Data(syncForkReq), to: h32, session: s32).errorCode == 0)

        var syncBadFork: [UInt8] = [0x4F, 0x00]
        syncBadFork.append(contentsOf: be16(999))
        #expect(await send(Data(syncBadFork), to: h32, session: s32).errorCode == AFPServerResultCode.paramErr.rawValue)

        // Verify bytes were persisted on disk
        let writtenOnDisk = try Data(contentsOf: rootDir.appendingPathComponent("Mac.sparsebundle/Info.plist"))
        #expect(writtenOnDisk == plistBytes)

        // 2. AFP 2.1 session rejects FPSyncDir & FPSyncFork with kFPCallNotSupported (-5024)
        let s21 = StubSession(supportsAFP3: false)
        let h21 = AFPSessionHandler(session: s21, id: 2, config: config, volumes: [volume], shared: shared)
        #expect(await guestLogin(version: "AFPVersion 2.1", handler: h21, session: s21).errorCode == 0)
        #expect(await openVol(name: "TMVol", bitmap: 0x0020, handler: h21, session: s21).errorCode == 0)
        #expect(await send(Data(syncRoot), to: h21, session: s21).errorCode == AFPServerResultCode.callNotSupported.rawValue)
        #expect(await send(Data(syncForkReq), to: h21, session: s21).errorCode == AFPServerResultCode.callNotSupported.rawValue)
    }

    @Test("FPGetSrvrInfo over TCP advertises AFP3.2 and required Time Machine server flags")
    func serverInfoFlagsForTimeMachine() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "TMVol", volumeID: 1, rootPath: rootDir, isTimeMachineTarget: true)
        let cfg = AFPServerConfig(
            serverName: "BackupMac",
            enableAppleTalk: false,
            enableTCP: true,
            tcpPort: 548,
            enableBonjour: false,
            enableSLP: false
        )
        let server = try await AFPServerCore(config: cfg, volumes: [volume])
        let infoData = await server.dsiServerInfo(tcpPort: 548)
        let decoded = try AFPServerInfo(data: infoData)

        #expect(decoded.afpVersions.contains("AFP3.2"))
        #expect(decoded.serverFlags.contains(.supportsTCP))
        #expect(decoded.serverFlags.contains(.supportsServerSignature))
        #expect(decoded.serverFlags.contains(.supportsUTF8ServerName))
        #expect(decoded.utf8ServerName == "BackupMac")
    }

    // MARK: - 4. Settings & Config Persistence

    @Test("AFPSharedVolumeConfig persists Time Machine & quota settings and decodes legacy JSON cleanly")
    func sharedVolumeConfigPersistenceAndLegacyDecode() throws {
        let vol = AFPSharedVolumeConfig(
            name: "Time Machine",
            path: "/Volumes/Backups",
            p2pAudience: .localLANOnly,
            isReadOnly: false,
            isTimeMachineTarget: true,
            quotaMegabytes: 512_000 // 500 GiB
        )
        #expect(vol.quotaGigabytesText == "500")
        #expect(vol.quotaDisplayLabel == "500 GB")
        #expect(AFPSharedVolumeConfig.quotaMegabytes(fromGigabytesText: "500") == 512_000)
        #expect(AFPSharedVolumeConfig.quotaMegabytes(fromGigabytesText: "0") == nil)
        #expect(AFPSharedVolumeConfig.quotaMegabytes(fromGigabytesText: "") == nil)

        // Sub-GB & fractional GB labels
        let halfGB = AFPSharedVolumeConfig(name: "Small", path: "/tmp/s", quotaMegabytes: 512)
        #expect(halfGB.quotaDisplayLabel == "512 MB")
        let oneAndHalfGB = AFPSharedVolumeConfig(name: "Med", path: "/tmp/m", quotaMegabytes: 1536)
        #expect(oneAndHalfGB.quotaDisplayLabel == "1.5 GB")

        // Round-trip via JSONEncoder/JSONDecoder (same codec used by FileSharingService UserDefaults)
        let encoded = try JSONEncoder().encode([vol])
        let decoded = try JSONDecoder().decode([AFPSharedVolumeConfig].self, from: encoded)
        #expect(decoded == [vol])

        // Legacy persisted JSON without `isTimeMachineTarget` or `quotaMegabytes` keys decodes cleanly
        let legacyJSON = """
        [{
            "id": "11111111-2222-3333-4444-555555555555",
            "name": "Classic Shared",
            "path": "/Users/test/Shared",
            "p2pAudience": "local_only",
            "isReadOnly": false
        }]
        """
        let legacyDecoded = try JSONDecoder().decode([AFPSharedVolumeConfig].self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.count == 1)
        #expect(legacyDecoded[0].name == "Classic Shared")
        #expect(legacyDecoded[0].isTimeMachineTarget == false)
        #expect(legacyDecoded[0].quotaMegabytes == nil)
        #expect(legacyDecoded[0].quotaGigabytesText == "")
        #expect(legacyDecoded[0].quotaDisplayLabel == nil)
    }
}

#endif
