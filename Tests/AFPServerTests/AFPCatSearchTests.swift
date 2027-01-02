// AFPCatSearchTests.swift
// AFPServerTests
//
// Comprehensive unit & session tests for server-side `FPCatSearch` (opcode 43 / 0x2B, AFP 2.1+)
// and `FPCatSearchExt` (opcode 67 / 0x43, AFP 3.0+) (GitHub Issue #351):
// - Wire encode/decode round-trips & strict bounds validation (classic & extended)
// - Exact exclusive `StructLength` & even-alignment reply framing
// - `FPGetVolParms` advertisement of `kSupportsCatSearch` (`0x0008`) on AFP 2.1+ / 3.x only
// - Exact & partial substring MacRoman (`FastRelString`) and UTF-8 (>31 chars, NFC/NFD) name search
// - Masked 32-byte FinderInfo search (Type `'TEXT'`, Creator `'ttxt'`, Finder label)
// - Attributes, ParentDirID, signed Create/Modify/Backup date ranges, 32-bit & 64-bit fork lengths,
//   and directory OffspringCount filtering
// - Multi-page `CatPosition` pagination (ReqMatches & reply quantum caps) ending with `kFPEOFError` (-5009)
// - `kFPCatalogChanged` (-5037) detection on AFP mutations, external host-disk mutations, and cross-volume cursors
// - `AppleTalkPacketDecoder` dissection for opcodes 43, 67, and 76

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
@testable import AppleTalkCore
import ClassicMacFormats
import Utilities

@Suite("AFP FPCatSearch & FPCatSearchExt Server Tests (Issue #351)")
struct AFPCatSearchTests {

    // MARK: - Test Harness

    /// In-memory volume with full control over 64-bit fork lengths, FinderInfo, dates, attributes,
    /// and nested directories (for testing >4 GB sizes and pre-2000 negative AFP timestamps cleanly).
    private actor SyntheticCatalogVolume: AFPServerVolume {
        nonisolated let name: String
        nonisolated let volumeID: UInt16
        nonisolated let isReadOnly: Bool = false

        private var items: [ServerFileInfo]
        private var mutationCount: UInt64 = 0
        /// How often the root folder was read, and how long each read takes.
        private(set) var walks = 0
        private let delay: Duration

        init(name: String = "SearchVol", volumeID: UInt16 = 1, items: [ServerFileInfo], delay: Duration = .zero) {
            self.delay = delay
            self.name = name
            self.volumeID = volumeID
            self.items = items
        }

        func catalogModificationStamp() async -> UInt64 {
            mutationCount
        }

        func getVolumeInfo() async throws -> VolumeInfo {
            var info = VolumeInfo()
            info.freeBytes = 10_000_000_000
            info.totalBytes = 20_000_000_000
            info.blockSize = 4096
            return info
        }

        func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
            if directoryID == 2 { walks += 1 }
            if delay > .zero { try await Task.sleep(for: delay) }
            return items.filter { $0.parentDirectoryID == directoryID }
        }

        func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
            if path.isEmpty && directoryID == 2 {
                var root = ServerFileInfo()
                root.nodeID = 2
                root.parentDirectoryID = 1
                root.isDirectory = true
                root.name = name
                root.offspringCount = UInt16(items.filter { $0.parentDirectoryID == 2 }.count)
                return root
            }
            if path.isEmpty, let dir = items.first(where: { $0.nodeID == directoryID }) {
                return dir
            }
            guard let item = items.first(where: {
                $0.parentDirectoryID == directoryID && MacRomanFastRelString.equal($0.name, path)
            }) else {
                throw AFPVolumeError.objectNotFound
            }
            return item
        }

        func createFile(directoryID: UInt32, name: String) async throws {
            var item = ServerFileInfo()
            item.nodeID = (items.map(\.nodeID).max() ?? 10) + 1
            item.parentDirectoryID = directoryID
            item.isDirectory = false
            item.name = name
            items.append(item)
            mutationCount &+= 1
        }

        func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
            let id = (items.map(\.nodeID).max() ?? 10) + 1
            var item = ServerFileInfo()
            item.nodeID = id
            item.parentDirectoryID = directoryID
            item.isDirectory = true
            item.name = name
            items.append(item)
            mutationCount &+= 1
            return id
        }

        func delete(directoryID: UInt32, path: String) async throws {
            items.removeAll { $0.parentDirectoryID == directoryID && MacRomanFastRelString.equal($0.name, path) }
            mutationCount &+= 1
        }

        func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
            if let idx = items.firstIndex(where: {
                $0.parentDirectoryID == directoryID && MacRomanFastRelString.equal($0.name, oldPath)
            }) {
                items[idx].name = newName
                mutationCount &+= 1
            }
        }

        func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
            throw AFPVolumeError(.callNotSupported)
        }
    }

    private func send(
        _ payload: Data,
        to handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        let before = await session.responses.count
        await session.enqueue(payload)
        await handler.runPending()
        let responses = await session.responses
        #expect(responses.count == before + 1)
        return responses.last ?? AFPServerResponse(errorCode: -9999, payload: Data())
    }

    private func buildGuestLogin(version: String) -> Data {
        var data = Data([0x12]) // FPLogin
        let verBytes = Array(version.utf8)
        data.append(UInt8(verBytes.count))
        data.append(contentsOf: verBytes)
        let uam = Array("No User Authent".utf8)
        data.append(UInt8(uam.count))
        data.append(contentsOf: uam)
        return data
    }

    private func be16(_ v: UInt16) -> [UInt8] {
        [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func buildOpenVol(name: String, bitmap: UInt16 = 0x0021) -> Data {
        var data = Data([0x18, 0x00]) // FPOpenVol + pad
        data.append(contentsOf: be16(bitmap))
        let bytes = Array(name.utf8)
        data.append(UInt8(bytes.count))
        data.append(contentsOf: bytes)
        return data
    }

    private func buildGetVolParms(volumeID: UInt16, bitmap: UInt16) -> Data {
        var data = Data([0x11, 0x00])
        data.append(contentsOf: be16(volumeID))
        data.append(contentsOf: be16(bitmap))
        return data
    }

    private func buildCreateFile(volumeID: UInt16, dirID: UInt32, name: String) -> Data {
        var data = Data([0x07, 0x00])
        data.append(contentsOf: be16(volumeID))
        data.append(contentsOf: be32(dirID))
        data.append(0x02) // kFPLongName
        let bytes = Array(name.utf8)
        data.append(UInt8(bytes.count))
        data.append(contentsOf: bytes)
        return data
    }

    private func makeFinderInfo(type: String = "\0\0\0\0", creator: String = "\0\0\0\0", flags: UInt16 = 0) -> Data {
        var data = Data(count: 32)
        let t = Array(type.utf8)
        let c = Array(creator.utf8)
        for i in 0..<min(4, t.count) { data[i] = t[i] }
        for i in 0..<min(4, c.count) { data[4 + i] = c[i] }
        data[8] = UInt8((flags >> 8) & 0xFF)
        data[9] = UInt8(flags & 0xFF)
        return data
    }

    private func makeFinderInfoMask(type: Bool = false, creator: Bool = false, flagsMask: UInt16 = 0) -> Data {
        var data = Data(count: 32)
        if type { for i in 0..<4 { data[i] = 0xFF } }
        if creator { for i in 4..<8 { data[i] = 0xFF } }
        data[8] = UInt8((flagsMask >> 8) & 0xFF)
        data[9] = UInt8(flagsMask & 0xFF)
        return data
    }

    private func makeSession(
        version: String,
        volumes: [any AFPServerVolume],
        supportsAFP3: Bool = true,
        maxReplyQuantum: Int = 131_072
    ) async -> (AFPSessionHandler, StubSession) {
        let session = StubSession(supportsAFP3: supportsAFP3, maxReplyQuantum: maxReplyQuantum)
        var config = AFPServerConfig(serverName: "CatSearchSrv", enableAppleTalk: false, enableTCP: false)
        for volume in volumes { config.volumeAccess[volume.volumeID] = AFPVolumeAccess(guestReadOnly: false) }
        config.allowGuest = true
        let shared = AFPServerSharedState(users: config.users, volumes: volumes, volumeAccess: config.volumeAccess)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, shared: shared)
        let login = await send(buildGuestLogin(version: version), to: handler, session: session)
        #expect(login.errorCode == 0)
        for vol in volumes {
            let open = await send(buildOpenVol(name: vol.name), to: handler, session: session)
            #expect(open.errorCode == 0)
        }
        return (handler, session)
    }

    // MARK: - 1. Wire Encode/Decode Round-Trip & Strict Validation

    @Test("FPCatSearch (opcode 43) request wire encode/decode round-trip")
    func wireRoundTripClassicCatSearch() throws {
        let spec1 = AFPCatSearchSpec(
            attributes: 0x0020,
            parentDirID: 12,
            creationDate: -157_766_400, // ~1995-01-01 (negative pre-2000 AFP timestamp)
            modificationDate: 100_000,
            backupDate: Int32(bitPattern: 0x8000_0000),
            finderInfo: makeFinderInfo(type: "TEXT", creator: "ttxt", flags: 0x000C),
            longName: "ReadMe",
            dataForkLen: 100,
            rsrcForkLen: 0
        )
        let spec2 = AFPCatSearchSpec(
            attributes: 0x01A0,
            parentDirID: 12,
            creationDate: 500_000_000,
            modificationDate: 900_000_000,
            backupDate: 900_000_000,
            finderInfo: makeFinderInfoMask(type: true, creator: true, flagsMask: 0x000E),
            dataForkLen: 50_000,
            rsrcForkLen: 8_192
        )

        let reqBitmap: UInt32 = AFPCatSearchBitmap.partialName
            | UInt32(AFPCatSearchBitmap.attributes)
            | UInt32(AFPCatSearchBitmap.parentDirID)
            | UInt32(AFPCatSearchBitmap.creationDate)
            | UInt32(AFPCatSearchBitmap.modificationDate)
            | UInt32(AFPCatSearchBitmap.backupDate)
            | UInt32(AFPCatSearchBitmap.finderInfo)
            | UInt32(AFPCatSearchBitmap.longName)
            | UInt32(AFPCatSearchBitmap.dataForkLenOrOffspringCount)
            | UInt32(AFPCatSearchBitmap.rsrcForkLen)

        let original = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 7,
            requestedMatches: 25,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: reqBitmap,
            spec1: spec1,
            spec2: spec2
        )

        let wire = original.encode()
        #expect(wire[0] == 43) // FPCatSearch opcode
        #expect(wire[1] == 0x00) // Pad

        let decoded = try AFPCatSearchRequest.decode(from: wire)
        #expect(decoded.isExtended == false)
        #expect(decoded.volumeID == 7)
        #expect(decoded.requestedMatches == 25)
        #expect(decoded.isPartialNameMatch == true)
        #expect(decoded.spec1.attributes == 0x0020)
        #expect(decoded.spec2.attributes == 0x01A0)
        #expect(decoded.spec1.parentDirID == 12)
        #expect(decoded.spec1.creationDate == -157_766_400)
        #expect(decoded.spec2.creationDate == 500_000_000)
        #expect(decoded.spec1.finderInfo == spec1.finderInfo)
        #expect(decoded.spec2.finderInfo == spec2.finderInfo)
        #expect(decoded.spec1.longName == "ReadMe")
        #expect(decoded.spec1.dataForkLen == 100)
        #expect(decoded.spec2.dataForkLen == 50_000)
        #expect(decoded.spec1.rsrcForkLen == 0)
        #expect(decoded.spec2.rsrcForkLen == 8_192)
    }

    @Test("FPCatSearchExt (opcode 67) request wire encode/decode round-trip with UTF-8 >31 chars & 64-bit fork lengths")
    func wireRoundTripExtendedCatSearch() throws {
        let longUTF8 = "Quarterly_Financial_Summary_2026_Café_Report_Final_Version.pdf"
        #expect(longUTF8.utf8.count > 31)

        let spec1 = AFPCatSearchSpec(
            extDataForkLen: 5_000_000_000, // 5 GB (> UInt32.max)
            utf8Name: longUTF8,
            extRsrcForkLen: 1_024
        )
        let spec2 = AFPCatSearchSpec(
            extDataForkLen: 10_000_000_000,
            extRsrcForkLen: 6_000_000_000
        )

        let reqBitmap: UInt32 = AFPCatSearchBitmap.partialName
            | UInt32(AFPCatSearchBitmap.extDataForkLen)
            | UInt32(AFPCatSearchBitmap.utf8Name)
            | UInt32(AFPCatSearchBitmap.extRsrcForkLen)

        let original = AFPCatSearchRequest(
            isExtended: true,
            volumeID: 3,
            requestedMatches: 10,
            fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name | AFPCatSearchBitmap.extDataForkLen,
            dirResultBitmap: 0,
            requestBitmap: reqBitmap,
            spec1: spec1,
            spec2: spec2
        )

        let wire = original.encode()
        #expect(wire[0] == 67) // FPCatSearchExt opcode

        let decoded = try AFPCatSearchRequest.decode(from: wire)
        #expect(decoded.isExtended == true)
        #expect(decoded.volumeID == 3)
        #expect(decoded.spec1.utf8Name == longUTF8)
        #expect(decoded.spec1.extDataForkLen == 5_000_000_000)
        #expect(decoded.spec2.extDataForkLen == 10_000_000_000)
        #expect(decoded.spec1.extRsrcForkLen == 1_024)
        #expect(decoded.spec2.extRsrcForkLen == 6_000_000_000)
    }

    @Test("FPCatSearch / FPCatSearchExt rejects malformed lengths, invalid bitmaps, and out-of-bounds offsets")
    func wireValidationRejectsMalformedRequests() {
        // Truncated packet -> paramErr
        #expect(throws: AFPCatSearchCodecError.self) {
            _ = try AFPCatSearchRequest.decode(from: Data([43, 0, 0, 1]))
        }

        // Non-zero Reserved -> paramErr
        let badReserved = AFPCatSearchRequest(
            volumeID: 1, requestedMatches: 5, reserved: 1,
            fileResultBitmap: 0x0042, dirResultBitmap: 0, requestBitmap: 0
        ).encode()
        #expect {
            _ = try AFPCatSearchRequest.decode(from: badReserved)
        } throws: { err in
            if case AFPCatSearchCodecError.paramErr = err { return true }
            return false
        }

        // ReqMatches == 0 -> paramErr
        let zeroMatches = AFPCatSearchRequest(
            volumeID: 1, requestedMatches: 0,
            fileResultBitmap: 0x0042, dirResultBitmap: 0, requestBitmap: 0
        ).encode()
        #expect {
            _ = try AFPCatSearchRequest.decode(from: zeroMatches)
        } throws: { err in
            if case AFPCatSearchCodecError.paramErr = err { return true }
            return false
        }

        // Attributes (0x0001) when searching BOTH files and dirs -> bitmapErr (AFP 2.1 p. 25)
        let attrsBoth = AFPCatSearchRequest(
            volumeID: 1, requestedMatches: 5,
            fileResultBitmap: 0x0042, dirResultBitmap: 0x0042,
            requestBitmap: UInt32(AFPCatSearchBitmap.attributes)
        ).encode()
        #expect {
            _ = try AFPCatSearchRequest.decode(from: attrsBoth)
        } throws: { err in
            if case AFPCatSearchCodecError.bitmapErr = err { return true }
            return false
        }

        // Classic FPCatSearch with unsupported result bit (0x0020 FinderInfo) -> bitmapErr
        let badClassicResult = AFPCatSearchRequest(
            isExtended: false, volumeID: 1, requestedMatches: 5,
            fileResultBitmap: 0x0062, dirResultBitmap: 0, requestBitmap: 0
        ).encode()
        #expect {
            _ = try AFPCatSearchRequest.decode(from: badClassicResult)
        } throws: { err in
            if case AFPCatSearchCodecError.bitmapErr = err { return true }
            return false
        }

        // Out-of-bounds Spec1 length (CVE-2026-49389 class check) -> paramErr
        var crafted = AFPCatSearchRequest(
            isExtended: true, volumeID: 1, requestedMatches: 5,
            fileResultBitmap: 0x2002, dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.utf8Name),
            spec1: AFPCatSearchSpec(utf8Name: "test")
        ).encode()
        // Corrupt Spec1 2-byte length at offset 36 to 0x7FFF (way past payload end)
        crafted[36] = 0x7F
        crafted[37] = 0xFF
        #expect {
            _ = try AFPCatSearchRequest.decode(from: crafted)
        } throws: { err in
            if case AFPCatSearchCodecError.paramErr = err { return true }
            return false
        }
    }

    // MARK: - 2. FPGetVolParms kSupportsCatSearch Advertisement & Version Gating

    @Test("FPGetVolParms advertises kSupportsCatSearch (0x0008) on AFP 2.1/2.2/3.2 and omits it on AFP 1.1/2.0")
    func getVolParmsAdvertisesSupportsCatSearch() async throws {
        let vol = SyntheticCatalogVolume(name: "Vol", volumeID: 1, items: [])

        // AFP 1.1: kSupportsCatSearch MUST be 0, and FPCatSearch MUST return -5024
        let (h11, s11) = await makeSession(version: "AFPVersion 1.1", volumes: [vol], supportsAFP3: false)
        let vp11 = await send(buildGetVolParms(volumeID: 1, bitmap: 0x0001), to: h11, session: s11)
        #expect(vp11.errorCode == 0)
        let attrs11 = (UInt16(vp11.payload[2]) << 8) | UInt16(vp11.payload[3])
        #expect((attrs11 & AFPVolumeAttributes.supportsCatSearch) == 0)
        let cs11 = await send(
            AFPCatSearchRequest(volumeID: 1, requestedMatches: 5, fileResultBitmap: 0x0042, dirResultBitmap: 0, requestBitmap: 0).encode(),
            to: h11, session: s11
        )
        #expect(cs11.errorCode == AFPResultCode.callNotSupported.rawValue)

        // AFP 2.0: kSupportsCatSearch MUST be 0, and FPCatSearch MUST return -5024
        let (h20, s20) = await makeSession(version: "AFPVersion 2.0", volumes: [vol], supportsAFP3: false)
        let vp20 = await send(buildGetVolParms(volumeID: 1, bitmap: 0x0001), to: h20, session: s20)
        #expect(vp20.errorCode == 0)
        let attrs20 = (UInt16(vp20.payload[2]) << 8) | UInt16(vp20.payload[3])
        #expect((attrs20 & AFPVolumeAttributes.supportsCatSearch) == 0)
        let cs20 = await send(
            AFPCatSearchRequest(volumeID: 1, requestedMatches: 5, fileResultBitmap: 0x0042, dirResultBitmap: 0, requestBitmap: 0).encode(),
            to: h20, session: s20
        )
        #expect(cs20.errorCode == AFPResultCode.callNotSupported.rawValue)

        // AFP 2.1: kSupportsCatSearch (0x0008) MUST be set; FPCatSearchExt MUST return -5024
        let (h21, s21) = await makeSession(version: "AFPVersion 2.1", volumes: [vol], supportsAFP3: false)
        let vp21 = await send(buildGetVolParms(volumeID: 1, bitmap: 0x0001), to: h21, session: s21)
        #expect(vp21.errorCode == 0)
        let attrs21 = (UInt16(vp21.payload[2]) << 8) | UInt16(vp21.payload[3])
        #expect((attrs21 & AFPVolumeAttributes.supportsCatSearch) == AFPVolumeAttributes.supportsCatSearch)
        let extOn21 = await send(
            AFPCatSearchRequest(isExtended: true, volumeID: 1, requestedMatches: 5, fileResultBitmap: 0x2002, dirResultBitmap: 0, requestBitmap: 0).encode(),
            to: h21, session: s21
        )
        #expect(extOn21.errorCode == AFPResultCode.callNotSupported.rawValue)

        // AFP 3.2: kSupportsCatSearch (0x0008) MUST be set alongside AFP 3.x volume attributes
        let (h32, s32) = await makeSession(version: "AFP3.2", volumes: [vol], supportsAFP3: true)
        let vp32 = await send(buildGetVolParms(volumeID: 1, bitmap: 0x0001), to: h32, session: s32)
        #expect(vp32.errorCode == 0)
        let attrs32 = (UInt16(vp32.payload[2]) << 8) | UInt16(vp32.payload[3])
        #expect((attrs32 & AFPVolumeAttributes.supportsCatSearch) == AFPVolumeAttributes.supportsCatSearch)
        #expect((attrs32 & AFPVolumeAttributes.supportsUTF8Names) == AFPVolumeAttributes.supportsUTF8Names)
    }

    // MARK: - 3. Name Matching (MacRoman FastRelString & UTF-8 >31 chars)

    @Test("FPCatSearch supports exact & partial case-insensitive MacRoman FastRelString name search")
    func classicMacRomanNameSearch() async throws {
        var folder = ServerFileInfo()
        folder.nodeID = 10
        folder.parentDirectoryID = 2
        folder.isDirectory = true
        folder.name = "Documents"
        folder.offspringCount = 3

        var f1 = ServerFileInfo()
        f1.nodeID = 11
        f1.parentDirectoryID = 10
        f1.name = "ReadMe.txt"

        var f2 = ServerFileInfo()
        f2.nodeID = 12
        f2.parentDirectoryID = 10
        f2.name = "My README Notes"

        var f3 = ServerFileInfo()
        f3.nodeID = 13
        f3.parentDirectoryID = 10
        f3.name = "Café\u{00A0}Menu" // é (0x8E) + NBSP (0xCA)

        var f4 = ServerFileInfo()
        f4.nodeID = 14
        f4.parentDirectoryID = 2
        f4.name = "Other.bin"

        let vol = SyntheticCatalogVolume(items: [folder, f1, f2, f3, f4])
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [vol], supportsAFP3: false)

        // 1. Exact case-insensitive MacRoman match ("readme.txt")
        let exactReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: AFPCatSearchBitmap.classicResultMask,
            requestBitmap: UInt32(AFPCatSearchBitmap.longName),
            spec1: AFPCatSearchSpec(longName: "readme.txt")
        )
        let exactResp = await send(exactReq.encode(), to: handler, session: session)
        #expect(exactResp.errorCode == AFPResultCode.eofErr.rawValue)
        let exactReply = try AFPCatSearchReply.decode(from: exactResp.payload, isExtended: false)
        #expect(exactReply.actualCount == 1)
        #expect(exactReply.matches[0].longName == "ReadMe.txt")
        #expect(exactReply.matches[0].parentDirID == 10)
        #expect(exactReply.matches[0].isDirectory == false)

        // Verify exclusive StructLength on the raw wire record:
        // Record starts at byte 24: [StructLength (1B)][FileDirFlag (1B)][ParentDirID (4B)][LongNameOff (2B)][PascalStr (1+10=11B)][Pad (1B)]
        // Params = 4 + 2 + 11 + 1 = 18 bytes (even); StructLength MUST be 18 (NOT 20!).
        #expect(exactResp.payload[24] == 18)
        #expect(exactResp.payload[25] == 0x00)
        #expect(exactResp.payload.count == 24 + 2 + 18)

        // 2. Partial substring match (bit 31 = 0x80000000) for "readme" -> finds both ReadMe.txt & My README Notes
        let partialReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.longName),
            spec1: AFPCatSearchSpec(longName: "readme")
        )
        let partialResp = await send(partialReq.encode(), to: handler, session: session)
        #expect(partialResp.errorCode == AFPResultCode.eofErr.rawValue)
        let partialReply = try AFPCatSearchReply.decode(from: partialResp.payload, isExtended: false)
        #expect(Set(partialReply.matches.compactMap(\.longName)) == ["ReadMe.txt", "My README Notes"])

        // 3. Authentic FastRelString folding: MacRoman Table D-2 É (0x83) <-> é (0x8E) AND NBSP (0xCA) <-> Space (0x20)
        let foldReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.longName),
            spec1: AFPCatSearchSpec(longName: "CAFÉ MENU")
        )
        let foldResp = await send(foldReq.encode(), to: handler, session: session)
        let foldReply = try AFPCatSearchReply.decode(from: foldResp.payload, isExtended: false)
        #expect(foldReply.actualCount == 1)
        #expect(foldReply.matches[0].longName == "Café\u{00A0}Menu")
    }

    @Test("FPCatSearch does not follow folder links, even when they form a loop", .timeLimit(.minutes(1)))
    func linkedFoldersAreNotSearchedTwice() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (folder, other) in [("A", "B"), ("B", "A")] {
            let url = dir.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url.appendingPathComponent("Note \(folder)"))
            for link in ["Link 1", "Link 2"] {
                try FileManager.default.createSymbolicLink(
                    atPath: url.appendingPathComponent(link).path, withDestinationPath: "../\(other)")
            }
        }
        let volume = LocalFilesystemVolume(name: "SearchVol", volumeID: 1, rootPath: dir, readOnly: false)
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [volume], supportsAFP3: false)

        for (text, expected) in [("note", ["Note A", "Note B"]), ("link", ["Link 1", "Link 1", "Link 2", "Link 2"])] {
            let request = AFPCatSearchRequest(
                isExtended: false,
                volumeID: 1,
                requestedMatches: 20,
                fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
                dirResultBitmap: AFPCatSearchBitmap.classicResultMask,
                requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.longName),
                spec1: AFPCatSearchSpec(longName: text)
            )
            let response = await send(request.encode(), to: handler, session: session)
            #expect(response.errorCode == AFPResultCode.eofErr.rawValue)
            let reply = try AFPCatSearchReply.decode(from: response.payload, isExtended: false)
            #expect(reply.matches.compactMap(\.longName).sorted() == expected)
        }
    }

    @Test("FPCatSearchExt supports UTF-8 >31-char names, NFD/NFC equivalence, and 2-byte StructLength")
    func extendedUTF8NameSearch() async throws {
        let longName1 = "Annual_Engineering_Architecture_Review_Café_2026_Draft.md"
        let longName2 = "Annual_Engineering_Budget_Spreadsheet_2026.xlsx"
        let shortName = "Short.txt"

        var i1 = ServerFileInfo(); i1.nodeID = 20; i1.parentDirectoryID = 2; i1.name = longName1; i1.dataForkLength = 4096
        var i2 = ServerFileInfo(); i2.nodeID = 21; i2.parentDirectoryID = 2; i2.name = longName2; i2.dataForkLength = 8192
        var i3 = ServerFileInfo(); i3.nodeID = 22; i3.parentDirectoryID = 2; i3.name = shortName; i3.dataForkLength = 128

        let vol = SyntheticCatalogVolume(items: [i1, i2, i3])
        let (handler, session) = await makeSession(version: "AFP3.2", volumes: [vol], supportsAFP3: true)

        // Partial UTF-8 search using decomposed NFD "cafe\u{0301}" matching NFC "Café" in >31-char filename
        let partialReq = AFPCatSearchRequest(
            isExtended: true,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.nodeID | AFPCatSearchBitmap.utf8Name | AFPCatSearchBitmap.extDataForkLen,
            dirResultBitmap: 0,
            requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.utf8Name),
            spec1: AFPCatSearchSpec(utf8Name: "architecture_review_cafe\u{0301}")
        )
        let resp = await send(partialReq.encode(), to: handler, session: session)
        #expect(resp.errorCode == AFPResultCode.eofErr.rawValue)

        // Verify 2-byte exclusive StructLength in FPCatSearchExt reply record (starts at byte 24)
        let structLen = Int((UInt16(resp.payload[24]) << 8) | UInt16(resp.payload[25]))
        #expect(resp.payload[26] == 0x00) // FileDirFlag = File
        #expect(resp.payload[27] == 0x00) // Pad
        #expect(structLen % 2 == 0)
        #expect(resp.payload.count == 24 + 4 + structLen)

        let reply = try AFPCatSearchReply.decode(from: resp.payload, isExtended: true)
        #expect(reply.actualCount == 1)
        #expect(reply.matches[0].nodeID == 20)
        #expect(reply.matches[0].extDataForkLen == 4096)
        // Reply encodes UTF8Name in NFD; compare canonically
        #expect(reply.matches[0].utf8Name?.precomposedStringWithCanonicalMapping == longName1)

        // Exact UTF-8 match on >31-char filename
        let exactReq = AFPCatSearchRequest(
            isExtended: true,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.utf8Name),
            spec1: AFPCatSearchSpec(utf8Name: longName2.lowercased())
        )
        let exactResp = await send(exactReq.encode(), to: handler, session: session)
        let exactReply = try AFPCatSearchReply.decode(from: exactResp.payload, isExtended: true)
        #expect(exactReply.actualCount == 1)
        #expect(exactReply.matches[0].utf8Name?.precomposedStringWithCanonicalMapping == longName2)
    }

    // MARK: - 4. FinderInfo Masked Search (Type / Creator / Label)

    @Test("FPCatSearch filters by masked 32-byte FinderInfo (File Type 'TEXT', Creator 'ttxt', and Finder label)")
    func finderInfoMaskedSearch() async throws {
        var sub = ServerFileInfo(); sub.nodeID = 10; sub.parentDirectoryID = 2; sub.isDirectory = true; sub.name = "SubFolder"

        var doc1 = ServerFileInfo(); doc1.nodeID = 11; doc1.parentDirectoryID = 2; doc1.name = "Notes"
        doc1.finderInfo = makeFinderInfo(type: "TEXT", creator: "ttxt", flags: 0x000C) // label 6

        var doc2 = ServerFileInfo(); doc2.nodeID = 12; doc2.parentDirectoryID = 10; doc2.name = "Manual"
        doc2.finderInfo = makeFinderInfo(type: "TEXT", creator: "MSWD", flags: 0x0004) // label 2

        var app = ServerFileInfo(); app.nodeID = 13; app.parentDirectoryID = 2; app.name = "SimpleText"
        app.finderInfo = makeFinderInfo(type: "APPL", creator: "ttxt", flags: 0x000C)

        let vol = SyntheticCatalogVolume(items: [sub, doc1, doc2, app])
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [vol], supportsAFP3: false)

        // 1. Find all 'TEXT' files regardless of Creator
        let textReq = AFPCatSearchRequest(
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.finderInfo),
            spec1: AFPCatSearchSpec(finderInfo: makeFinderInfo(type: "TEXT")),
            spec2: AFPCatSearchSpec(finderInfo: makeFinderInfoMask(type: true))
        )
        let textResp = await send(textReq.encode(), to: handler, session: session)
        let textReply = try AFPCatSearchReply.decode(from: textResp.payload, isExtended: false)
        #expect(Set(textReply.matches.compactMap(\.longName)) == ["Notes", "Manual"])

        // 2. Find all items with Creator 'ttxt' (SimpleText doc + SimpleText app)
        let creatorReq = AFPCatSearchRequest(
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.finderInfo),
            spec1: AFPCatSearchSpec(finderInfo: makeFinderInfo(creator: "ttxt")),
            spec2: AFPCatSearchSpec(finderInfo: makeFinderInfoMask(creator: true))
        )
        let creatorResp = await send(creatorReq.encode(), to: handler, session: session)
        let creatorReply = try AFPCatSearchReply.decode(from: creatorResp.payload, isExtended: false)
        #expect(Set(creatorReply.matches.compactMap(\.longName)) == ["Notes", "SimpleText"])

        // 3. Find all 'TEXT' files with Creator 'ttxt' AND Finder label 0x000C (mask 0x000E)
        let combinedReq = AFPCatSearchRequest(
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.finderInfo),
            spec1: AFPCatSearchSpec(finderInfo: makeFinderInfo(type: "TEXT", creator: "ttxt", flags: 0x000C)),
            spec2: AFPCatSearchSpec(finderInfo: makeFinderInfoMask(type: true, creator: true, flagsMask: 0x000E))
        )
        let combinedResp = await send(combinedReq.encode(), to: handler, session: session)
        let combinedReply = try AFPCatSearchReply.decode(from: combinedResp.payload, isExtended: false)
        #expect(combinedReply.matches.compactMap(\.longName) == ["Notes"])
    }

    // MARK: - 5. Dates, Fork Lengths (32-bit & 64-bit), Attributes, ParentDirID, OffspringCount

    @Test("FPCatSearch & FPCatSearchExt filter by signed date ranges, 32-bit/64-bit fork lengths, attributes, parentDirID, and offspringCount")
    func metadataRangesAndAttributeFilters() async throws {
        var dirSmall = ServerFileInfo()
        dirSmall.nodeID = 10; dirSmall.parentDirectoryID = 2; dirSmall.isDirectory = true
        dirSmall.name = "Emptyish"; dirSmall.offspringCount = 1; dirSmall.attributes = 0x0100 // DeleteInhibit

        var dirBig = ServerFileInfo()
        dirBig.nodeID = 11; dirBig.parentDirectoryID = 2; dirBig.isDirectory = true
        dirBig.name = "Crowded"; dirBig.offspringCount = 12; dirBig.attributes = 0x0000

        var oldSmall = ServerFileInfo()
        oldSmall.nodeID = 20; oldSmall.parentDirectoryID = 10; oldSmall.name = "Mac1995.txt"
        oldSmall.creationDate = UInt32(bitPattern: Int32(-150_000_000)) // 1995 (negative signed AFP date)
        oldSmall.modificationDate = UInt32(bitPattern: Int32(-140_000_000))
        oldSmall.backupDate = UInt32(bitPattern: Int32(50_000))
        oldSmall.dataForkLength = 512
        oldSmall.resourceForkLength = 2_048
        oldSmall.attributes = 0x0020 // WriteInhibit

        var midFile = ServerFileInfo()
        midFile.nodeID = 21; midFile.parentDirectoryID = 11; midFile.name = "Report2020.pdf"
        midFile.creationDate = UInt32(bitPattern: Int32(631_152_000)) // 2020
        midFile.modificationDate = UInt32(bitPattern: Int32(631_200_000))
        midFile.backupDate = 0x8000_0000 // never backed up
        midFile.dataForkLength = 10_000
        midFile.resourceForkLength = 0
        midFile.attributes = 0x0000

        var hugeFile = ServerFileInfo()
        hugeFile.nodeID = 22; hugeFile.parentDirectoryID = 11; hugeFile.name = "Backup.sparsebundle"
        hugeFile.creationDate = UInt32(bitPattern: Int32(800_000_000)) // 2025
        hugeFile.modificationDate = UInt32(bitPattern: Int32(800_050_000))
        hugeFile.backupDate = UInt32(bitPattern: Int32(800_100_000))
        hugeFile.dataForkLength = 6_000_000_000 // 6 GB (> 4 GB)
        hugeFile.resourceForkLength = 5_000_000_000 // 5 GB (> 4 GB)
        hugeFile.attributes = 0x00A0 // WriteInhibit | RenameInhibit

        let vol = SyntheticCatalogVolume(items: [dirSmall, dirBig, oldSmall, midFile, hugeFile])
        let (handler, session) = await makeSession(version: "AFP3.2", volumes: [vol], supportsAFP3: true)

        // 1. Pre-2000 signed CreationDate range [-200_000_000, 0] -> only Mac1995.txt
        let dateReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.creationDate),
            spec1: AFPCatSearchSpec(creationDate: -200_000_000),
            spec2: AFPCatSearchSpec(creationDate: 0)
        )
        let dateReply = try AFPCatSearchReply.decode(
            from: await send(dateReq.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(dateReply.matches.compactMap(\.longName) == ["Mac1995.txt"])

        // 2. BackupDate range [1, 100_000] -> only Mac1995.txt (excludes 0x80000000 "never" and 800_100_000)
        let bdateReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.backupDate),
            spec1: AFPCatSearchSpec(backupDate: 1),
            spec2: AFPCatSearchSpec(backupDate: 100_000)
        )
        let bdateReply = try AFPCatSearchReply.decode(
            from: await send(bdateReq.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(bdateReply.matches.compactMap(\.longName) == ["Mac1995.txt"])

        // 3. 32-bit DataForkLen [1_000, 50_000] & RsrcForkLen [0, 0] -> only Report2020.pdf
        let size32Req = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.dataForkLenOrOffspringCount | AFPCatSearchBitmap.rsrcForkLen),
            spec1: AFPCatSearchSpec(dataForkLen: 1_000, rsrcForkLen: 0),
            spec2: AFPCatSearchSpec(dataForkLen: 50_000, rsrcForkLen: 0)
        )
        let size32Reply = try AFPCatSearchReply.decode(
            from: await send(size32Req.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(size32Reply.matches.compactMap(\.longName) == ["Report2020.pdf"])

        // 4. 64-bit ExtDataForkLen [5 GB, 10 GB] & ExtRsrcForkLen [4 GB, 6 GB] -> only Backup.sparsebundle
        let size64Req = AFPCatSearchRequest(
            isExtended: true,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name | AFPCatSearchBitmap.extDataForkLen | AFPCatSearchBitmap.extRsrcForkLen,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.extDataForkLen | AFPCatSearchBitmap.extRsrcForkLen),
            spec1: AFPCatSearchSpec(extDataForkLen: 5_000_000_000, extRsrcForkLen: 4_000_000_000),
            spec2: AFPCatSearchSpec(extDataForkLen: 10_000_000_000, extRsrcForkLen: 6_000_000_000)
        )
        let size64Reply = try AFPCatSearchReply.decode(
            from: await send(size64Req.encode(), to: handler, session: session).payload,
            isExtended: true
        )
        #expect(size64Reply.matches.compactMap(\.utf8Name) == ["Backup.sparsebundle"])
        #expect(size64Reply.matches[0].extDataForkLen == 6_000_000_000)
        #expect(size64Reply.matches[0].extRsrcForkLen == 5_000_000_000)

        // 5. Masked Attributes search (WriteInhibit 0x0020 set) -> Mac1995.txt & Backup.sparsebundle
        let attrReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.attributes),
            spec1: AFPCatSearchSpec(attributes: 0x0020),
            spec2: AFPCatSearchSpec(attributes: 0x0020)
        )
        let attrReply = try AFPCatSearchReply.decode(
            from: await send(attrReq.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(Set(attrReply.matches.compactMap(\.longName)) == ["Mac1995.txt", "Backup.sparsebundle"])

        // 6. ParentDirID == 11 (exact match with Spec2 == 0) -> Report2020.pdf & Backup.sparsebundle
        let parentReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.parentDirID),
            spec1: AFPCatSearchSpec(parentDirID: 11),
            spec2: AFPCatSearchSpec(parentDirID: 0)
        )
        let parentReply = try AFPCatSearchReply.decode(
            from: await send(parentReq.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(Set(parentReply.matches.compactMap(\.longName)) == ["Report2020.pdf", "Backup.sparsebundle"])

        // 7. Directory OffspringCount [5, 20] -> only Crowded (12 offspring)
        let offReq = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 1,
            requestedMatches: 20,
            fileResultBitmap: 0,
            dirResultBitmap: AFPCatSearchBitmap.classicResultMask,
            requestBitmap: UInt32(AFPCatSearchBitmap.dataForkLenOrOffspringCount),
            spec1: AFPCatSearchSpec(offspringCount: 5),
            spec2: AFPCatSearchSpec(offspringCount: 20)
        )
        let offReply = try AFPCatSearchReply.decode(
            from: await send(offReq.encode(), to: handler, session: session).payload,
            isExtended: false
        )
        #expect(offReply.matches.count == 1)
        #expect(offReply.matches[0].isDirectory == true)
        #expect(offReply.matches[0].longName == "Crowded")
    }

    // MARK: - 6. Multi-Page CatPosition Pagination & kFPEOFError (-5009)

    @Test("Multi-page CatPosition pagination (ReqMatches = 2 across 5 matches -> 3 pages ending with kFPEOFError, zero duplicates, zero missed)")
    func multiPagePagination() async throws {
        var items: [ServerFileInfo] = []
        for idx in 1...5 {
            var match = ServerFileInfo()
            match.nodeID = UInt32(100 + idx)
            match.parentDirectoryID = 2
            match.name = "Match_\(idx).txt"
            items.append(match)
        }
        // Interleave non-matching files to verify cursor advancement skips them accurately
        for idx in 1...3 {
            var other = ServerFileInfo()
            other.nodeID = UInt32(200 + idx)
            other.parentDirectoryID = 2
            other.name = "Ignore_\(idx).bin"
            items.append(other)
        }

        let vol = SyntheticCatalogVolume(items: items)
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [vol], supportsAFP3: false)

        var catPosition = AFPCatSearchRequest.initialCatPosition
        var collectedNames: [String] = []
        var pageCount = 0
        var lastError: Int32 = 0

        repeat {
            let req = AFPCatSearchRequest(
                isExtended: false,
                volumeID: 1,
                requestedMatches: 2,
                catPosition: catPosition,
                fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
                dirResultBitmap: 0,
                requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.longName),
                spec1: AFPCatSearchSpec(longName: "match_")
            )
            let resp = await send(req.encode(), to: handler, session: session)
            lastError = resp.errorCode
            #expect(lastError == 0 || lastError == AFPResultCode.eofErr.rawValue)

            let reply = try AFPCatSearchReply.decode(from: resp.payload, isExtended: false)
            collectedNames.append(contentsOf: reply.matches.compactMap(\.longName))
            catPosition = reply.catPosition
            pageCount += 1
        } while lastError == 0 && pageCount < 10

        #expect(pageCount == 3)
        #expect(lastError == AFPResultCode.eofErr.rawValue)
        #expect(collectedNames.count == 5)
        #expect(Set(collectedNames) == ["Match_1.txt", "Match_2.txt", "Match_3.txt", "Match_4.txt", "Match_5.txt"])
    }

    @Test("Pagination respects small transport reply quantum without dropping or duplicating matches")
    func replyQuantumPagination() async throws {
        var items: [ServerFileInfo] = []
        for idx in 1...6 {
            var item = ServerFileInfo()
            item.nodeID = UInt32(50 + idx)
            item.parentDirectoryID = 2
            item.name = "QuantumItem_\(idx).txt"
            items.append(item)
        }

        let vol = SyntheticCatalogVolume(items: items)
        // Each classic record is ~26 bytes; header is 24 bytes -> quantum of 80 bytes fits 2 records/page!
        let (handler, session) = await makeSession(
            version: "AFPVersion 2.1",
            volumes: [vol],
            supportsAFP3: false,
            maxReplyQuantum: 80
        )

        var catPosition = AFPCatSearchRequest.initialCatPosition
        var collected: [String] = []
        var pages = 0
        var lastCode: Int32 = 0

        repeat {
            let req = AFPCatSearchRequest(
                isExtended: false,
                volumeID: 1,
                requestedMatches: 100,
                catPosition: catPosition,
                fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
                dirResultBitmap: 0,
                requestBitmap: 0
            )
            let resp = await send(req.encode(), to: handler, session: session)
            #expect(resp.payload.count <= 80)
            lastCode = resp.errorCode
            let reply = try AFPCatSearchReply.decode(from: resp.payload, isExtended: false)
            collected.append(contentsOf: reply.matches.compactMap(\.longName))
            catPosition = reply.catPosition
            pages += 1
        } while lastCode == 0 && pages < 10

        #expect(pages >= 3)
        #expect(lastCode == AFPResultCode.eofErr.rawValue)
        #expect(collected.count == 6)
        #expect(Set(collected).count == 6)
    }

    // MARK: - 7. kFPCatalogChanged (-5037) Detection (AFP Mutation & Disk Mutation)

    @Test("Mutating the catalog via AFP between pages returns kFPCatalogChanged (-5037) with empty payload")
    func catalogChangedDetectedOnAFPMutation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for idx in 1...4 {
            try Data("hello".utf8).write(to: dir.appendingPathComponent("Item_\(idx).txt"))
        }

        let vol = LocalFilesystemVolume(name: "DiskVol", volumeID: 1, rootPath: dir, readOnly: false)
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [vol], supportsAFP3: false)

        // Page 1: fetch 2 matches
        let page1Req = AFPCatSearchRequest(
            volumeID: 1,
            requestedMatches: 2,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: 0
        )
        let page1Resp = await send(page1Req.encode(), to: handler, session: session)
        #expect(page1Resp.errorCode == 0)
        let page1Reply = try AFPCatSearchReply.decode(from: page1Resp.payload, isExtended: false)
        #expect(page1Reply.actualCount == 2)

        // Mutate volume via FPCreateFile before Page 2
        let createResp = await send(buildCreateFile(volumeID: 1, dirID: 2, name: "NewFile.txt"), to: handler, session: session)
        #expect(createResp.errorCode == 0)

        // Page 2 with Page 1's CatPosition -> MUST return kFPCatalogChanged (-5037) with empty payload!
        let page2Req = AFPCatSearchRequest(
            volumeID: 1,
            requestedMatches: 2,
            catPosition: page1Reply.catPosition,
            fileResultBitmap: AFPCatSearchBitmap.classicResultMask,
            dirResultBitmap: 0,
            requestBitmap: 0
        )
        let page2Resp = await send(page2Req.encode(), to: handler, session: session)
        #expect(page2Resp.errorCode == AFPResultCode.catalogChanged.rawValue)
        #expect(page2Resp.payload.isEmpty)
    }

    @Test("Mutating the host directory externally between pages returns kFPCatalogChanged (-5037)")
    func catalogChangedDetectedOnExternalDiskMutation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for idx in 1...4 {
            try Data("data".utf8).write(to: dir.appendingPathComponent("Doc_\(idx).txt"))
        }

        let vol = LocalFilesystemVolume(name: "ExternalVol", volumeID: 1, rootPath: dir, readOnly: false)
        let (handler, session) = await makeSession(version: "AFP3.2", volumes: [vol], supportsAFP3: true)

        let page1Resp = await send(
            AFPCatSearchRequest(
                isExtended: true,
                volumeID: 1,
                requestedMatches: 2,
                fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name,
                dirResultBitmap: 0,
                requestBitmap: 0
            ).encode(),
            to: handler,
            session: session
        )
        #expect(page1Resp.errorCode == 0)
        let page1Reply = try AFPCatSearchReply.decode(from: page1Resp.payload, isExtended: true)

        // External host-side filesystem mutation (bypasses AFP entirely!)
        try Data("surprise".utf8).write(to: dir.appendingPathComponent("ExternalAdded.txt"))

        let page2Resp = await send(
            AFPCatSearchRequest(
                isExtended: true,
                volumeID: 1,
                requestedMatches: 2,
                catPosition: page1Reply.catPosition,
                fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name,
                dirResultBitmap: 0,
                requestBitmap: 0
            ).encode(),
            to: handler,
            session: session
        )
        #expect(page2Resp.errorCode == AFPResultCode.catalogChanged.rawValue)
        #expect(page2Resp.payload.isEmpty)
    }

    @Test("Searches that run together share one walk of the volume, and a slow one is kept until something changes")
    func sharedWalk() async throws {
        var file = ServerFileInfo()
        file.name = "Report"
        file.nodeID = 16
        file.parentDirectoryID = 2
        let volume = SyntheticCatalogVolume(items: [file], delay: .milliseconds(100))
        let cache = AFPCatalogCache(keepingThreshold: .milliseconds(50))
        func snapshot(generation: UInt64 = 0) async throws -> AFPCatalogSnapshot {
            try await cache.snapshot(of: volume, encoding: .macRoman) { generation }
        }

        let stamps = try await withThrowingTaskGroup(of: UInt64.self) { group in
            for _ in 0..<12 { group.addTask { try await snapshot().stamp } }
            return try await group.reduce(into: Set<UInt64>()) { $0.insert($1) }
        }
        #expect(stamps.count == 1)
        #expect(await volume.walks == 1)

        // A change made through AFP is seen at once, whoever counts it.
        #expect(try await snapshot(generation: 1).stamp != stamps.first)
        #expect(await volume.walks == 2)
        try await volume.createFile(directoryID: 2, name: "New")
        #expect(try await snapshot(generation: 1).items.count == 2)
        #expect(await volume.walks == 3)
    }

    @Test("Writing to a file makes the next search read the volume again")
    func writesAreSeen() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("hello".utf8).write(to: dir.appendingPathComponent("Report"))
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: dir, readOnly: false)
        let (handler, session) = await makeSession(version: "AFPVersion 2.1", volumes: [volume], supportsAFP3: false)
        let shared = await handler.shared
        var seen = [shared.searchGeneration(for: 1)]

        let open = Data([26, 0] + be16(1) + be32(2) + be16(0) + be16(3) + [2, 6] + Array("Report".utf8))
        let opened = await send(open, to: handler, session: session)
        try #require(opened.errorCode == 0)
        let fork = Array(opened.payload.dropFirst(2).prefix(2))
        let write = Data([33, 0] + fork + be32(5) + be32(3))
        #expect(await handler.handleWrite(write, writeData: Data("abc".utf8)).errorCode == 0)
        seen.append(shared.searchGeneration(for: 1))
        #expect(await handler.handleSetForkParms(Data([31, 0] + fork + be16(0x0200) + be32(2))).errorCode == 0)
        seen.append(shared.searchGeneration(for: 1))
        #expect(await handler.handleCloseFork(Data([4, 0] + fork)).errorCode == 0)
        seen.append(shared.searchGeneration(for: 1))
        #expect(seen == seen.sorted() && Set(seen).count == 4)
        // The listing of a folder that is read in several parts stays as it is.
        #expect(shared.catalogGeneration(for: 1) == 0)
    }

    @Test("A volume that is quick to read is read for every page")
    func quickWalkIsNotKept() async throws {
        let volume = SyntheticCatalogVolume(items: [])
        let cache = AFPCatalogCache(keepingThreshold: .seconds(30))
        for _ in 0..<2 { _ = try await cache.snapshot(of: volume, encoding: .macRoman) { 0 } }
        #expect(await volume.walks == 2)
    }

    // MARK: - 8. PacketDecoder+AFP Dissection

    @Test("AppleTalkPacketDecoder decodes FPCatSearch (43), FPCatSearchExt (67), and names FPSpotlightRPC (76)")
    func packetDecoderDecodesCatSearch() {
        #expect(AppleTalkPacketDecoder.afpCommandName(43) == "FPCatSearch")
        #expect(AppleTalkPacketDecoder.afpCommandName(67) == "FPCatSearchExt")
        #expect(AppleTalkPacketDecoder.afpCommandName(76) == "FPSpotlightRPC")

        let classicWire = AFPCatSearchRequest(
            isExtended: false,
            volumeID: 2,
            requestedMatches: 16,
            fileResultBitmap: 0x0042,
            dirResultBitmap: 0x0042,
            requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.longName),
            spec1: AFPCatSearchSpec(longName: "hello")
        ).encode()
        let classicDecoded = AppleTalkPacketDecoder.decodeAFPCommand(classicWire, baseOffset: 0)
        #expect(classicDecoded.summary.contains("FPCatSearch"))
        #expect(classicDecoded.summary.contains("vol=2"))
        #expect(classicDecoded.summary.contains("max=16"))
        #expect(classicDecoded.redactedRanges.isEmpty)

        let extWire = AFPCatSearchRequest(
            isExtended: true,
            volumeID: 5,
            requestedMatches: 50,
            catPosition: Data([0x00, 0x01] + Array(repeating: UInt8(0), count: 14)),
            fileResultBitmap: 0x2002,
            dirResultBitmap: 0,
            requestBitmap: UInt32(AFPCatSearchBitmap.utf8Name),
            spec1: AFPCatSearchSpec(utf8Name: "notes")
        ).encode()
        let extDecoded = AppleTalkPacketDecoder.decodeAFPCommand(extWire, baseOffset: 0)
        #expect(extDecoded.summary.contains("FPCatSearchExt"))
        #expect(extDecoded.summary.contains("cont"))
    }
}

#endif
