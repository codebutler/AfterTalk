// WASIFSAccessVolume.swift
// AfterTalkGUI
//
// WASI/Browser File System Access API (`window.showDirectoryPicker()`) async host bridge
// and full `AFPServerVolume` backend (`WASIFSAccessVolume`) serving real local user folders
// over AFP 2.2 on `WASIVirtualEnvironment.node` with RFC 1740 AppleDouble (`._*`) resource
// fork and 32-byte HFS FinderInfo sidecar persistence.

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import Utilities
import HostPolledExecutor

// MARK: - Async JS Bridge Models & Errors

/// Decoded directory entry or file metadata returned by `scripts/wasm/demo/fs-access-bridge.mjs`.
///
/// Maps browser `FileSystemHandle` / `File` metadata plus parsed RFC 1740 AppleDouble (`._*`)
/// sidecar attributes (resource fork length and 32-byte HFS `FinderInfo`) into Swift values
/// suitable for building AFP `ServerFileInfo` records (*Inside AppleTalk, 2nd Ed.* Ch. 13,
/// pp. 13-16–13-24).
struct WASIFSEntry: Decodable, Sendable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let mtime: Double
    let offspringCount: Int?
    let resourceForkSize: Int64?
    /// Base64-encoded 32-byte HFS `FinderInfo` parsed from the sibling `._<name>` AppleDouble sidecar.
    let finderInfo: String?

    /// Decodes the 32-byte Classic Mac `FinderInfo` (`FInfo`+`FXInfo` or `DInfo`+`DXInfo`),
    /// returning `nil` when no sidecar FinderInfo is stored.
    var finderInfoData: Data? {
        guard let b64 = finderInfo, !b64.isEmpty,
              let raw = Data(base64Encoded: b64), !raw.isEmpty else {
            return nil
        }
        if raw.count >= 32 {
            return raw.prefix(32)
        }
        var padded = Data(raw)
        padded.append(Data(count: 32 - raw.count))
        return padded
    }
}

/// Result of a completed `window.showDirectoryPicker()` selection returned by JS.
struct WASIFSPickedDirectory: Sendable {
    /// Opaque handle identifier (`fsa://<id>/<dirName>`) owned by `FileSystemAccessBridge`.
    let handleID: String
    /// Display folder name reported by `FileSystemDirectoryHandle.name`.
    let name: String
    /// Whether the directory was opened in `'read'` mode (`true`) or `'readwrite'` mode (`false`).
    let readOnly: Bool
}

/// Raw completion payload delivered by the browser host via `wasi_fs_complete`.
struct WASIFSAccessResponse: Sendable {
    let json: Data
    let payload: Data
}

/// Structured error returned by `scripts/wasm/demo/fs-access-bridge.mjs`.
struct WASIFSAccessBridgeError: Error, Sendable {
    let code: String
    let message: String

    /// Translates browser File System Access error codes into exact AFP result codes
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13, Table 13-1 / pp. 13-155–13-157).
    func toAFPVolumeError() -> AFPVolumeError {
        switch code {
        case "NOT_FOUND":
            return .objectNotFound
        case "EXISTS":
            return .objectExists
        case "DIR_NOT_EMPTY":
            return .dirNotEmpty
        case "READ_ONLY":
            return .volLocked
        case "NOT_ALLOWED":
            return .accessDenied
        case "TYPE_MISMATCH":
            return AFPVolumeError(.objectTypeErr, message)
        case "INVALID_PATH":
            return AFPVolumeError(.paramErr, message)
        default:
            return AFPVolumeError(.miscErr, message)
        }
    }
}

/// Why a file could not be used, as the page's JavaScript reports it.
private struct WASIFSErrorPayload: Decodable {
    let code: String?
    let message: String?
}

/// The folder that the user picked, as the page's JavaScript reports it.
private struct WASIFSPickResponse: Decodable {
    let cancelled: Bool?
    let handleId: String?
    let name: String?
    let readOnly: Bool?
}

/// The content of a folder, as the page's JavaScript reports it.
private struct WASIFSListDirResponse: Decodable {
    let entries: [WASIFSEntry]
}

/// The result of writing to a file, as the page's JavaScript reports it.
private struct WASIFSWriteResponse: Decodable {
    let newSize: Int64
}

// MARK: - Singleton WASI <-> JS Request/Response Coordinator

/// Asks the page's JavaScript to read and write the files of a folder that the user picked.
///
/// Coordinates asynchronous File System Access API RPC requests between Swift (`ReactorExecutor`)
/// and `scripts/wasm/demo/fs-access-bridge.mjs` over the two-import (`wasi_fs_is_supported`,
/// `wasi_fs_request`) / one-export (`wasi_fs_complete`) WASM ABI.
///
/// WASI executes single-threaded cooperatively on `ReactorExecutor`, so dictionary access
/// is race-free; JS always delivers `wasi_fs_complete` from a Promise continuation (never
/// re-entrantly inside `wasi_fs_request`).
final class WASIFSAccessBridge: @unchecked Sendable {
    static let shared = WASIFSAccessBridge()

    private var nextRequestID: UInt32 = 1
    private var pendingCallbacks: [UInt32: (Result<WASIFSAccessResponse, WASIFSAccessBridgeError>) -> Void] = [:]
    private var registeredHandles: Set<String> = []

    private init() {}

    /// Dynamically checks whether `window.showDirectoryPicker` is available in the host browser.
    var isSupported: Bool {
        wasi_fs_is_supported() != 0
    }

    /// Returns `true` if `handleID` corresponds to a live directory handle picked in this session.
    func hasHandle(_ handleID: String) -> Bool {
        registeredHandles.contains(handleID)
    }

    /// Invokes `window.showDirectoryPicker()` synchronously on the current call stack so Chromium
    /// preserves transient user activation from clicking `Add...`, delivering the selected folder
    /// asynchronously on `@MainActor`.
    @MainActor
    func startPickSharedDirectory(
        readOnly: Bool,
        completion: @escaping @MainActor (Result<WASIFSPickedDirectory?, any Error>) -> Void
    ) {
        let params: [String: Any] = ["readOnly": readOnly]
        let jsonBytes = encodeJSONObject(params)
        sendRawRequest(op: "pickDirectory", json: jsonBytes, payload: Data()) { [weak self] result in
            Task { @MainActor in
                switch result {
                case .failure(let err):
                    completion(.failure(err))
                case .success(let resp):
                    do {
                        let decoded = try JSONDecoder().decode(WASIFSPickResponse.self, from: resp.json)
                        if decoded.cancelled == true {
                            completion(.success(nil))
                            return
                        }
                        guard let handleID = decoded.handleId, !handleID.isEmpty else {
                            completion(.success(nil))
                            return
                        }
                        self?.registeredHandles.insert(handleID)
                        let picked = WASIFSPickedDirectory(
                            handleID: handleID,
                            name: decoded.name ?? "Shared",
                            readOnly: decoded.readOnly ?? readOnly
                        )
                        completion(.success(picked))
                    } catch {
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    /// Dispatches a typed async request to `FileSystemAccessBridge.dispatchWasmRequest` in JS.
    func request(op: String, params: [String: Any], payload: Data = Data()) async throws -> WASIFSAccessResponse {
        let jsonBytes = encodeJSONObject(params)
        return try await withCheckedThrowingContinuation { continuation in
            sendRawRequest(op: op, json: jsonBytes, payload: payload) { result in
                switch result {
                case .success(let resp):
                    continuation.resume(returning: resp)
                case .failure(let err):
                    continuation.resume(throwing: err.toAFPVolumeError())
                }
            }
        }
    }

    /// Completes an in-flight RPC call from the WASM export `wasi_fs_complete`.
    func completeRequest(
        reqID: UInt32,
        statusCode: Int32,
        json: Data,
        payload: Data
    ) {
        guard let callback = pendingCallbacks.removeValue(forKey: reqID) else { return }
        if statusCode == 0 {
            callback(.success(WASIFSAccessResponse(json: json, payload: payload)))
        } else {
            let parsed = try? JSONDecoder().decode(WASIFSErrorPayload.self, from: json)
            let err = WASIFSAccessBridgeError(
                code: parsed?.code ?? "MISC",
                message: parsed?.message ?? "File System Access error"
            )
            callback(.failure(err))
        }
    }

    // MARK: - Typed Filesystem Operations

    func listDir(handleID: String, relPath: String) async throws -> [WASIFSEntry] {
        let resp = try await request(op: "listDir", params: [
            "handleId": handleID,
            "relPath": relPath,
        ])
        let decoded = try JSONDecoder().decode(WASIFSListDirResponse.self, from: resp.json)
        return decoded.entries
    }

    func stat(handleID: String, relPath: String) async throws -> WASIFSEntry {
        let resp = try await request(op: "stat", params: [
            "handleId": handleID,
            "relPath": relPath,
        ])
        return try JSONDecoder().decode(WASIFSEntry.self, from: resp.json)
    }

    func readFile(handleID: String, relPath: String, offset: Int64, length: Int32) async throws -> Data {
        let resp = try await request(op: "readFile", params: [
            "handleId": handleID,
            "relPath": relPath,
            "offset": offset,
            "length": Int(length),
        ])
        return resp.payload
    }

    func writeFile(handleID: String, relPath: String, offset: Int64, data: Data, truncate: Bool) async throws -> Int64 {
        let resp = try await request(
            op: "writeFile",
            params: [
                "handleId": handleID,
                "relPath": relPath,
                "offset": offset,
                "truncate": truncate,
            ],
            payload: data
        )
        let decoded = try JSONDecoder().decode(WASIFSWriteResponse.self, from: resp.json)
        return decoded.newSize
    }

    func readResourceFork(handleID: String, relPath: String, offset: Int64, length: Int32) async throws -> Data {
        let resp = try await request(op: "readResourceFork", params: [
            "handleId": handleID,
            "relPath": relPath,
            "offset": offset,
            "length": Int(length),
        ])
        return resp.payload
    }

    func writeResourceFork(handleID: String, relPath: String, offset: Int64, data: Data, truncate: Bool) async throws -> Int64 {
        let resp = try await request(
            op: "writeResourceFork",
            params: [
                "handleId": handleID,
                "relPath": relPath,
                "offset": offset,
                "truncate": truncate,
            ],
            payload: data
        )
        let decoded = try JSONDecoder().decode(WASIFSWriteResponse.self, from: resp.json)
        return decoded.newSize
    }

    func setFinderInfo(handleID: String, relPath: String, finderInfo: Data) async throws {
        _ = try await request(
            op: "setFinderInfo",
            params: [
                "handleId": handleID,
                "relPath": relPath,
            ],
            payload: finderInfo
        )
    }

    func createFile(handleID: String, relPath: String) async throws {
        _ = try await request(op: "createFile", params: [
            "handleId": handleID,
            "relPath": relPath,
        ])
    }

    func createDir(handleID: String, relPath: String) async throws {
        _ = try await request(op: "createDir", params: [
            "handleId": handleID,
            "relPath": relPath,
        ])
    }

    func deleteEntry(handleID: String, relPath: String) async throws {
        _ = try await request(op: "deleteEntry", params: [
            "handleId": handleID,
            "relPath": relPath,
        ])
    }

    func renameEntry(handleID: String, oldRelPath: String, newRelPath: String) async throws {
        _ = try await request(op: "renameEntry", params: [
            "handleId": handleID,
            "oldRelPath": oldRelPath,
            "newRelPath": newRelPath,
        ])
    }

    // MARK: - Low-Level WASM Dispatch

    private func sendRawRequest(
        op: String,
        json: Data,
        payload: Data,
        completion: @escaping (Result<WASIFSAccessResponse, WASIFSAccessBridgeError>) -> Void
    ) {
        let reqID = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 { nextRequestID = 1 }
        pendingCallbacks[reqID] = completion

        let opBytes = Array(op.utf8)
        opBytes.withUnsafeBytes { opBuf in
            json.withUnsafeBytes { jsonBuf in
                payload.withUnsafeBytes { payloadBuf in
                    wasi_fs_request(
                        reqID,
                        opBuf.baseAddress,
                        Int32(opBuf.count),
                        jsonBuf.baseAddress,
                        Int32(jsonBuf.count),
                        payloadBuf.baseAddress,
                        Int32(payloadBuf.count)
                    )
                }
            }
        }
    }

    private func encodeJSONObject(_ dict: [String: Any]) -> Data {
        // Minimal deterministic JSON serializer (avoids Foundation Objective-C bridging overhead on WASI).
        func escape(_ s: String) -> String {
            var out = "\""
            // By scalar: "\r\n" is one Character, and JSON allows no control character in a string (RFC 8259, Section 7).
            for ch in s.unicodeScalars {
                switch ch {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case _ where ch.value < 0x20:
                    let hex = String(ch.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                default: out.unicodeScalars.append(ch)
                }
            }
            out += "\""
            return out
        }
        var parts: [String] = []
        parts.reserveCapacity(dict.count)
        for (k, v) in dict {
            let encodedVal: String
            switch v {
            case let s as String:
                encodedVal = escape(s)
            case let b as Bool:
                encodedVal = b ? "true" : "false"
            case let i as Int:
                encodedVal = "\(i)"
            case let i64 as Int64:
                encodedVal = "\(i64)"
            case let u32 as UInt32:
                encodedVal = "\(u32)"
            default:
                encodedVal = "null"
            }
            parts.append("\(escape(k)):\(encodedVal)")
        }
        return Data(("{" + parts.joined(separator: ",") + "}").utf8)
    }
}

// MARK: - Mutable Volume Metadata Box

/// The name and write protection of a shared folder, which can change while it is shared.
///
/// Mutable live metadata box shared with `WASIFSAccessVolume` so live renames and read-only
/// toggles via `AFPServerCore.updateVolume(volumeID:name:isReadOnly:access:)` update volume
/// attributes and write guards without reallocating the volume actor or discarding CNIDs.
private final class WASIFSVolumeMetadataBox: @unchecked Sendable { // The browser module has one thread.
    var name: String
    var isReadOnly: Bool

    init(name: String, isReadOnly: Bool) {
        self.name = name
        self.isReadOnly = isReadOnly
    }
}

// MARK: - File System Access Fork Handle

/// AFP fork handle (`ForkHandle`) backed by a browser `FileSystemDirectoryHandle` via
/// `WASIFSAccessBridge`.
///
/// - Data forks (`isResourceFork == false`) read and write the underlying file directly.
/// - Resource forks (`isResourceFork == true`) read and write Entry ID 2 of the sibling
///   RFC 1740 AppleDouble v2 (`._<name>`) sidecar while preserving 32-byte `FinderInfo`
///   (Entry ID 9).
actor WASIFSAccessForkHandle: ForkHandle {
    private let bridge: WASIFSAccessBridge
    private let handleID: String
    /// Knows where the file is now. It can be renamed or moved, also by another Mac, while the fork is open.
    private let volume: WASIFSAccessVolume
    /// The volume's number for this open fork (``WASIFSAccessVolume/path(ofOpenFork:)``).
    private let openID: UInt32
    private let readOnly: Bool
    private let isResourceFork: Bool

    init(
        bridge: WASIFSAccessBridge,
        handleID: String,
        volume: WASIFSAccessVolume,
        openID: UInt32,
        readOnly: Bool,
        isResourceFork: Bool
    ) {
        self.bridge = bridge
        self.handleID = handleID
        self.volume = volume
        self.openID = openID
        self.readOnly = readOnly
        self.isResourceFork = isResourceFork
    }

    /// Reads up to `length` bytes starting at `offset` (`FPRead` / `FPReadExt`,
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-123–13-124). Returns empty `Data` at/past EOF.
    func read(offset: Int64, length: Int32) async throws -> Data {
        let relPath = try await volume.path(ofOpenFork: openID)
        if isResourceFork {
            return try await bridge.readResourceFork(handleID: handleID, relPath: relPath, offset: offset, length: length)
        }
        return try await bridge.readFile(handleID: handleID, relPath: relPath, offset: offset, length: length)
    }

    /// Writes `data` at `offset` and returns the ending byte offset (`FPWrite` / `FPWriteExt`,
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-147–13-148).
    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard !readOnly else { throw AFPVolumeError.accessDenied }
        let end = try await newLength(offset: offset, adding: data.count)
        let relPath = try await volume.path(ofOpenFork: openID)
        if isResourceFork {
            _ = try await bridge.writeResourceFork(
                handleID: handleID,
                relPath: relPath,
                offset: offset,
                data: data,
                truncate: false
            )
        } else {
            _ = try await bridge.writeFile(
                handleID: handleID,
                relPath: relPath,
                offset: offset,
                data: data,
                truncate: false
            )
        }
        return end
    }

    /// Checks where a write or a new fork length ends.
    ///
    /// `FPWriteExt` and `FPSetForkParms` (*AFP 3.x*) carry 64-bit values, and the page fills the gap
    /// between the old end and the new offset with zeros in memory. A fork may therefore grow by at
    /// most the free space the volume reports, else `kFPDiskFull` (*Inside AppleTalk* p. 13-148).
    private func newLength(offset: Int64, adding count: Int) async throws -> Int64 {
        let (end, overflow) = max(0, offset).addingReportingOverflow(Int64(count))
        guard !overflow else { throw AFPVolumeError.diskFull }
        if end > WASIFSAccessVolume.reportedFreeBytes {
            let current = try await getLength()
            guard end - current <= WASIFSAccessVolume.reportedFreeBytes else { throw AFPVolumeError.diskFull }
        }
        return end
    }

    /// Queries the current fork length in bytes (`FPGetForkParms`, *Inside AppleTalk* p. 13-96).
    func getLength() async throws -> Int64 {
        let st = try await bridge.stat(handleID: handleID, relPath: await volume.path(ofOpenFork: openID))
        return isResourceFork ? (st.resourceForkSize ?? 0) : st.size
    }

    /// Truncates or zero-extends the fork to `length` bytes (`FPSetForkParms`,
    /// *Inside AppleTalk* p. 13-141).
    func setLength(_ length: Int64) async throws {
        guard !readOnly else { throw AFPVolumeError.accessDenied }
        let clamped = try await newLength(offset: length, adding: 0)
        let relPath = try await volume.path(ofOpenFork: openID)
        if isResourceFork {
            _ = try await bridge.writeResourceFork(
                handleID: handleID,
                relPath: relPath,
                offset: clamped,
                data: Data(),
                truncate: true
            )
        } else {
            _ = try await bridge.writeFile(
                handleID: handleID,
                relPath: relPath,
                offset: clamped,
                data: Data(),
                truncate: true
            )
        }
    }

    func close() async throws {
        await volume.didCloseFork(openID)
    }
}

// MARK: - WASI File System Access AFP Volume

/// A shared volume that is a real folder which the user picked in the browser.
///
/// Live `AFPServerVolume` backed by a Chromium File System Access API
/// `FileSystemDirectoryHandle` (`window.showDirectoryPicker()`), sharing a real local
/// user folder over EtherTalk Phase 2 / AFP 2.2 in the browser demo.
///
/// Implements the AFP 2.x volume model (*Inside AppleTalk, Second Edition* (1990), Ch. 13):
/// - Root directory is always NodeID (`CNID`) `2` with parent `1` (p. 13-11).
/// - MacRoman case-insensitive path matching uses ASIP 6.2.0 `MacRomanFastRelString` (`s1[0x2904c]`).
/// - `/` ↔ `:` boundary translation ensures Classic Mac filenames containing `/` never
///   become host path separators.
/// - Resource forks and 32-byte HFS `FinderInfo` persist to standard RFC 1740 AppleDouble v2
///   (`._<name>`) sidecar files when writable; `._*` sidecars are hidden from `FPEnumerate`.
actor WASIFSAccessVolume: AFPServerVolume {
    private nonisolated let metadata: WASIFSVolumeMetadataBox
    nonisolated var name: String { metadata.name }
    nonisolated let volumeID: UInt16
    nonisolated var isReadOnly: Bool { metadata.isReadOnly }

    /// Opaque handle identifier (`fsa://<id>/<dirName>`) owned by `FileSystemAccessBridge`.
    nonisolated let handleID: String
    private let bridge: WASIFSAccessBridge

    // Node ID tracking (keyed by ASIP 6.2.0 MacRoman FastRelString folded path bytes).
    private var pathToNodeID: [[UInt8]: UInt32] = [:]
    private var nodeIDToPath: [UInt32: String] = [:]
    private var finderInfoCache: [[UInt8]: Data] = [:]
    private var proDOSInfoCache: [[UInt8]: AFPProDOSInfo] = [:]
    private var attributesCache: [[UInt8]: UInt16] = [:]
    private var openForks = WriteCoalescingForks()
    /// The path of each open fork. Not looked up by CNID: names that differ only in case, which some of
    /// the shared folders allow, have one CNID here.
    private var openForkPaths: [UInt32: String] = [:]
    private var nextOpenID: UInt32 = 1
    private var nextNodeID: UInt32 = 3 // 2 is always the AFP volume root.
    private let createdAtAFP: UInt32

    init(
        name: String,
        volumeID: UInt16,
        handleID: String,
        readOnly: Bool = false,
        bridge: WASIFSAccessBridge = .shared
    ) {
        self.metadata = WASIFSVolumeMetadataBox(name: name, isReadOnly: readOnly)
        self.volumeID = volumeID
        self.handleID = handleID
        self.bridge = bridge
        self.createdAtAFP = Self.afpTimestamp(fromUnixSeconds: Date().timeIntervalSince1970)
        // Root directory is always CNID 2 (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-11).
        self.pathToNodeID[Self.foldedPathKey("")] = 2
        self.nodeIDToPath[2] = ""
    }

    /// Updates live advertised volume name and read-only flag without reallocating CNIDs.
    nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        if let name { metadata.name = name }
        if let isReadOnly { metadata.isReadOnly = isReadOnly }
    }

    // MARK: - AFPServerVolume Conformance

    /// Free space reported to Macs, and the most that one write may add to a fork.
    static let reportedFreeBytes: Int64 = 256 * 1024 * 1024

    /// Reports AFP volume parameters (`FPGetVolParms`, *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-102).
    ///
    /// Uses a 512 MiB Classic-Mac-safe capacity because File System Access does not expose raw
    /// host volume geometry and System 7.5.5 Finder requires 32-bit `BytesFree`/`BytesTotal` (< 2 GiB).
    func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()
        info.attributes = isReadOnly ? 0x0001 : 0x0000 // Bit 0: ReadOnly
        info.creationDate = createdAtAFP
        info.modificationDate = Self.afpTimestamp(fromUnixSeconds: Date().timeIntervalSince1970)
        info.totalBytes = 512 * 1024 * 1024
        info.freeBytes = isReadOnly ? 0 : UInt64(Self.reportedFreeBytes)
        info.blockSize = 4096
        return info
    }

    /// Enumerates visible children of `(directoryID, path)` (`FPEnumerate`, *Inside AppleTalk* pp. 13-75–13-78).
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let dirPath = try await resolveExistingPath(directoryID: directoryID, path: path)
        let entries = try await bridge.listDir(handleID: handleID, relPath: dirPath)
        let listed = Set(Self.listed(entries.map(\.name)).map { Array($0.utf8) })
        let parentNodeID = getOrCreateNodeID(for: dirPath)

        return entries.compactMap { entry -> ServerFileInfo? in
            guard listed.contains(Array(entry.name.utf8)) else { return nil }
            return buildFileInfo(entry: entry, parentID: parentNodeID, basePath: dirPath)
        }
    }

    /// Returns file or directory parameters (`FPGetFileDirParms`, *Inside AppleTalk* pp. 13-91–13-94).
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: path)

        let st: WASIFSEntry?
        do {
            st = relativePath.isEmpty ? nil : try await bridge.stat(handleID: handleID, relPath: relativePath)
        } catch {
            // Mac OS 7 occasionally queries root by passing the volume name as the path
            // (ASIP 6.2.0 `s1[0x2904c]`). An item with that name goes first.
            guard directoryID == 2, MacRomanFastRelString.equal(path, name) else { throw error }
            st = nil
        }

        guard let st else {
            let rootStat = try? await bridge.stat(handleID: handleID, relPath: "")
            var info = ServerFileInfo()
            info.nodeID = 2
            info.parentDirectoryID = 1
            info.isDirectory = true
            info.name = name
            let rootKey = Self.foldedPathKey("")
            info.attributes = attributesCache[rootKey] ?? 0
            // The Finder keeps the position and view of the volume's window here (`FinderInfo`, p. 13-17).
            if let finderInfo = finderInfoCache[rootKey] { info.finderInfo = finderInfo }
            info.proDOSInfo = (proDOSInfoCache[rootKey] ?? AFPProDOSInfo.defaultDirectory).wireData
            info.creationDate = createdAtAFP
            info.modificationDate = rootStat.map { Self.afpTimestamp(fromUnixMs: $0.mtime) }
                ?? Self.afpTimestamp(fromUnixSeconds: Date().timeIntervalSince1970)
            info.offspringCount = UInt16(min(Int(UInt16.max), rootStat?.offspringCount ?? 0))
            return info
        }

        let parentPath = parentDirectoryPath(of: relativePath)
        let parentNodeID = getOrCreateNodeID(for: parentPath)
        return buildFileInfo(entry: st, parentID: parentNodeID, basePath: parentPath)
    }

    /// Creates a new empty file (`FPCreateFile`, *Inside AppleTalk* pp. 13-68–13-69).
    func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let hostLeaf = try AFPBrowserFolderName.element(name)
        guard let dirPath = nodeIDToPath[directoryID] else { throw AFPVolumeError.dirNotFound }
        if try await findMatchingChild(in: dirPath, macName: name) != nil {
            throw AFPVolumeError.objectExists
        }
        let targetRel = joinPath(dirPath, hostLeaf)
        try await bridge.createFile(handleID: handleID, relPath: targetRel)
        _ = getOrCreateNodeID(for: targetRel)
    }

    /// Creates a new empty directory and returns its assigned CNID (`FPCreateDir`, *Inside AppleTalk* p. 13-67).
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let hostLeaf = try AFPBrowserFolderName.element(name)
        guard let dirPath = nodeIDToPath[directoryID] else { throw AFPVolumeError.dirNotFound }
        if try await findMatchingChild(in: dirPath, macName: name) != nil {
            throw AFPVolumeError.objectExists
        }
        let targetRel = joinPath(dirPath, hostLeaf)
        try await bridge.createDir(handleID: handleID, relPath: targetRel)
        return getOrCreateNodeID(for: targetRel)
    }

    /// Deletes a file or empty directory and its AppleDouble `._*` sidecar (`FPDelete`, *Inside AppleTalk* p. 13-71).
    func delete(directoryID: UInt32, path: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: path)
        guard !relativePath.isEmpty else { throw AFPVolumeError.accessDenied }

        let foldedKey = Self.foldedPathKey(relativePath)
        // Enforce DeleteInhibit (bit 8 `0x0100`; Inside AppleTalk p. 13-71).
        if let attrs = attributesCache[foldedKey], (attrs & 0x0100) != 0 {
            throw AFPVolumeError(.objectLocked, "DeleteInhibit set")
        }

        try await bridge.deleteEntry(handleID: handleID, relPath: relativePath)

        if let removedID = pathToNodeID.removeValue(forKey: foldedKey) {
            nodeIDToPath.removeValue(forKey: removedID)
        }
        openForkPaths = openForkPaths.filter { $0.value != relativePath }
        finderInfoCache.removeValue(forKey: foldedKey)
        proDOSInfoCache.removeValue(forKey: foldedKey)
        attributesCache.removeValue(forKey: foldedKey)
    }

    /// Renames a file or directory within its parent (`FPRename`, *Inside AppleTalk* p. 13-130).
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let newHostLeaf = try AFPBrowserFolderName.element(newName)
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: oldPath)
        guard !relativePath.isEmpty else { throw AFPVolumeError(.cantRename) }

        let parentPath = parentDirectoryPath(of: relativePath)
        let oldLeaf = leafName(of: relativePath)
        let isSameEntry = MacRomanFastRelString.equal(AFPBrowserFolderName.macName(oldLeaf), newName)
        if !isSameEntry {
            if try await findMatchingChild(in: parentPath, macName: newName) != nil {
                throw AFPVolumeError.objectExists
            }
        } else if oldLeaf == newHostLeaf {
            throw AFPVolumeError.objectExists
        }

        let oldKey = Self.foldedPathKey(relativePath)
        // Enforce RenameInhibit (bit 7 `0x0080`; Inside AppleTalk p. 13-130).
        if let attrs = attributesCache[oldKey], (attrs & 0x0080) != 0 {
            throw AFPVolumeError(.objectLocked, "RenameInhibit set")
        }

        let newRelative = joinPath(parentPath, newHostLeaf)
        // Clients were already told that these writes succeeded.
        try await openForks.writePending()
        let otherCaseForks = await forksOpenedInOtherCase(of: relativePath)
        try await bridge.renameEntry(handleID: handleID, oldRelPath: relativePath, newRelPath: newRelative)
        relocateCachedSubtree(from: relativePath, to: newRelative)
        await relocateForksOpenedInOtherCase(otherCaseForks, from: relativePath, to: newRelative)
    }

    /// Moves and optionally renames a file or directory (`FPMoveAndRename`, *Inside AppleTalk* pp. 13-112–13-114).
    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: path)
        guard !relativePath.isEmpty else { throw AFPVolumeError.objectNotFound }
        guard let destinationDir = nodeIDToPath[destinationID] else { throw AFPVolumeError.dirNotFound }

        let sourceMacName = AFPBrowserFolderName.macName(leafName(of: relativePath))
        // A Finder that drags an item with a mangled name sends that name along. It is not a new name.
        let keepsName = AFPLongNameMangler.isMangledMoveWithoutRename(
            sourceHostMacName: sourceMacName,
            sourceNodeID: getOrCreateNodeID(for: relativePath),
            clientSourceName: path,
            clientNewName: newName
        )
        let targetMacName = keepsName ? sourceMacName : newName ?? sourceMacName
        let leaf = keepsName ? leafName(of: relativePath) : try AFPBrowserFolderName.element(targetMacName)
        let newPath = joinPath(destinationDir, leaf)
        // Prevent moving a directory into itself or any of its descendants.
        if destinationDir == relativePath || destinationDir.hasPrefix(relativePath + "/") {
            throw AFPVolumeError(.cantMove)
        }
        if newPath == relativePath { return }

        if try await findMatchingChild(in: destinationDir, macName: targetMacName) != nil {
            throw AFPVolumeError.objectExists
        }

        // Clients were already told that these writes succeeded.
        try await openForks.writePending()
        let otherCaseForks = await forksOpenedInOtherCase(of: relativePath)
        try await bridge.renameEntry(handleID: handleID, oldRelPath: relativePath, newRelPath: newPath)
        relocateCachedSubtree(from: relativePath, to: newPath)
        await relocateForksOpenedInOtherCase(otherCaseForks, from: relativePath, to: newPath)
    }

    /// Persists AFP file/directory parameters (`FPSetFileDirParms` `0x23`, `FPSetFileParms` `0x1E`,
    /// `FPSetDirParms` `0x1D`; *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-132–13-138).
    ///
    /// Writes 32-byte HFS `FinderInfo` directly into the sibling AppleDouble `._<name>` sidecar
    /// via `WASIFSAccessBridge.setFinderInfo` so Classic Mac Type/Creator and Finder flags persist
    /// on the user's real local disk alongside any resource fork.
    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: path)
        let st = try await bridge.stat(handleID: handleID, relPath: relativePath)
        let foldedKey = Self.foldedPathKey(relativePath)

        let settingFinderInfo = (params.bitmap & SettableFileDirParams.finderInfoBit != 0) && params.finderInfo.count == 32
        let settingProDOSInfo = (params.bitmap & SettableFileDirParams.proDOSInfoBit != 0) && params.proDOSInfo.count == AFPProDOSInfo.wireLength
        var parsedProDOS: AFPProDOSInfo?
        if settingProDOSInfo {
            guard let decoded = AFPProDOSInfo(wireData: params.proDOSInfo) else {
                throw AFPVolumeError(.paramErr, "invalid ProDOS info")
            }
            if st.isDirectory && (decoded.fileType != AFPProDOSInfo.directoryFileType || decoded.fileTypeHigh != 0) {
                throw AFPVolumeError.accessDenied
            }
            parsedProDOS = decoded
        }

        // Bit 0 (0x0001): Attributes with Set/Clear bit 15 (Inside AppleTalk pp. 13-17, 13-20–13-21).
        if params.bitmap & SettableFileDirParams.attributesBit != 0 {
            let mask = params.attributes & 0x7FFF
            var current = attributesCache[foldedKey] ?? 0
            if (params.attributes & 0x8000) != 0 {
                current |= mask
            } else {
                current &= ~mask
            }
            attributesCache[foldedKey] = current
        }

        let previousFinderInfo = finderInfoCache[foldedKey] ?? st.finderInfoData ?? Data(count: 32)

        // Bit 5 (0x0020): 32-byte FinderInfo -> cache + AppleDouble `._<name>` sidecar.
        if settingFinderInfo {
            finderInfoCache[foldedKey] = params.finderInfo
            if !relativePath.isEmpty {
                try await bridge.setFinderInfo(handleID: handleID, relPath: relativePath, finderInfo: params.finderInfo)
            }
            if !settingProDOSInfo && !st.isDirectory {
                if previousFinderInfo.prefix(8) != params.finderInfo.prefix(8) {
                    let existingAux = proDOSInfoCache[foldedKey]?.auxType ?? 0
                    proDOSInfoCache[foldedKey] = AFPProDOSInfo.derivedFromFinderInfo(
                        params.finderInfo,
                        existingAuxType: existingAux
                    )
                }
            }
        }

        // Bit 13 (0x2000): 6-byte ProDOS Info (Inside AppleTalk pp. 13-18–13-20).
        if let pd = parsedProDOS {
            proDOSInfoCache[foldedKey] = pd
            if !settingFinderInfo && !st.isDirectory {
                let derivedFinderInfo = pd.applyingToFinderInfo(previousFinderInfo)
                finderInfoCache[foldedKey] = derivedFinderInfo
                if !relativePath.isEmpty {
                    try await bridge.setFinderInfo(handleID: handleID, relPath: relativePath, finderInfo: derivedFinderInfo)
                }
            }
        }
    }

    /// Opens a data or resource fork on `(directoryID, path)` (`FPOpenFork`, *Inside AppleTalk* pp. 13-117–13-119).
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let relativePath = try await resolveExistingPath(directoryID: directoryID, path: path)
        let st = try await bridge.stat(handleID: handleID, relPath: relativePath)
        guard !st.isDirectory else { throw AFPVolumeError(.objectTypeErr) }

        let wantsWrite = (accessMode & 0x0002) != 0
        if wantsWrite && isReadOnly {
            throw AFPVolumeError.volLocked
        }
        let forkReadOnly = isReadOnly || !wantsWrite
        // Enforce WriteInhibit (bit 5 `0x0020`; Inside AppleTalk p. 13-118).
        if !forkReadOnly, let attrs = attributesCache[Self.foldedPathKey(relativePath)], (attrs & 0x0020) != 0 {
            throw AFPVolumeError(.objectLocked, "WriteInhibit set")
        }

        let openID = nextOpenID
        nextOpenID += 1
        openForkPaths[openID] = relativePath
        let fork = WASIFSAccessForkHandle(
            bridge: bridge,
            handleID: handleID,
            volume: self,
            openID: openID,
            readOnly: forkReadOnly,
            isResourceFork: resourceFork
        )
        // The browser copies the whole file for each write, so small ones are joined first.
        return forkReadOnly ? fork : openForks.open(fork)
    }

    /// Where an open file is now.
    fileprivate func path(ofOpenFork openID: UInt32) throws -> String {
        guard let path = openForkPaths[openID] else { throw AFPVolumeError.objectNotFound }
        return path
    }

    fileprivate func didCloseFork(_ openID: UInt32) {
        openForkPaths[openID] = nil
    }

    /// Writes out what open forks have collected (`FPFlush`, *Inside AppleTalk* p. 13-77).
    func flush() async throws {
        try await openForks.writePending()
    }

    // MARK: - Path, NodeID & Metadata Helpers

    private func joinPath(_ dir: String, _ name: String) -> String {
        dir.isEmpty ? name : "\(dir)/\(name)"
    }

    private func parentDirectoryPath(of relPath: String) -> String {
        guard let slash = relPath.lastIndex(of: "/") else { return "" }
        return String(relPath[..<slash])
    }

    private func leafName(of relPath: String) -> String {
        guard let slash = relPath.lastIndex(of: "/") else { return relPath }
        return String(relPath[relPath.index(after: slash)...])
    }

    private static func foldedPathKey(_ relativePath: String) -> [UInt8] {
        guard !relativePath.isEmpty else { return [] }
        var key: [UInt8] = []
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        for (idx, part) in parts.enumerated() {
            if idx > 0 { key.append(0x00) }
            key.append(contentsOf: MacRomanFastRelString.foldKey(AFPBrowserFolderName.macName(String(part))))
        }
        return key
    }

    private func findMatchingChild(in dirPath: String, macName: String) async throws -> String? {
        let entries = try await bridge.listDir(handleID: handleID, relPath: dirPath)
        return Self.listed(entries.map(\.name)).first {
            MacRomanFastRelString.equal(AFPBrowserFolderName.macName($0), macName)
        }
    }

    private static func listed(_ names: [String]) -> [String] {
        AFPHostName.listed(names, macName: AFPBrowserFolderName.macName, hostName: AFPBrowserFolderName.hostName)
    }

    private func resolveExistingPath(directoryID: UInt32, path: String) async throws -> String {
        guard let basePath = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        if path.isEmpty {
            return basePath
        }
        let hostLeaf = try AFPBrowserFolderName.element(path)
        let direct = joinPath(basePath, hostLeaf)
        // Fast path: exact match on host filesystem.
        if (try? await bridge.stat(handleID: handleID, relPath: direct)) != nil {
            return direct
        }
        // Fallback: authentic ASIP 6.2.0 MacRoman FastRelString case-insensitive scan.
        if let matched = try? await findMatchingChild(in: basePath, macName: path) {
            return joinPath(basePath, matched)
        }
        // AFP 2.x clients get `name#ID.ext` for a name they can't show (`AFPLongNameMangler`).
        let mangled = AFPLongNameMangler.nodeID(forMangledName: path) { nodeID in
            guard let candidate = nodeIDToPath[nodeID], !candidate.isEmpty,
                  parentDirectoryPath(of: candidate) == basePath else { return nil }
            return AFPBrowserFolderName.macName(leafName(of: candidate))
        }
        return mangled.flatMap { nodeIDToPath[$0] } ?? direct
    }

    private func getOrCreateNodeID(for path: String) -> UInt32 {
        let key = Self.foldedPathKey(path)
        if let existing = pathToNodeID[key] {
            return existing
        }
        let id = nextNodeID
        nextNodeID += 1
        pathToNodeID[key] = id
        nodeIDToPath[id] = path
        return id
    }

    /// Open forks whose path is `prefix`, or a path in it, in another case, and exists.
    ///
    /// A folder that ignores case also opens `Draft` as `draft`, and the fork then has that path. In other
    /// folders these are two files. Which it is shows in ``relocateForksOpenedInOtherCase(_:from:to:)``.
    private func forksOpenedInOtherCase(of prefix: String) async -> [UInt32: String] {
        let parts = prefix.split(separator: "/")
        let key = Self.foldedPathKey(prefix)
        var forks: [UInt32: String] = [:]
        for (openID, path) in openForkPaths {
            let start = path.split(separator: "/").prefix(parts.count)
            guard start != parts[...], Self.foldedPathKey(start.joined(separator: "/")) == key,
                  (try? await bridge.stat(handleID: handleID, relPath: path)) != nil else { continue }
            forks[openID] = path
        }
        return forks
    }

    /// Of `forks`, found before the move, those whose path is gone after it had the moved file open.
    private func relocateForksOpenedInOtherCase(
        _ forks: [UInt32: String], from oldPrefix: String, to newPrefix: String
    ) async {
        let depth = oldPrefix.split(separator: "/").count
        for (openID, path) in forks {
            guard (try? await bridge.stat(handleID: handleID, relPath: path)) == nil,
                  openForkPaths[openID] == path else { continue }
            let rest = path.split(separator: "/").dropFirst(depth)
            openForkPaths[openID] = ([Substring(newPrefix)] + rest).joined(separator: "/")
        }
    }

    private func relocateCachedSubtree(from oldPrefix: String, to newPrefix: String) {
        for (openID, path) in openForkPaths where path == oldPrefix || path.hasPrefix(oldPrefix + "/") {
            openForkPaths[openID] = newPrefix + path.dropFirst(oldPrefix.count)
        }
        let snapshot = nodeIDToPath
        for (nodeID, oldPath) in snapshot where oldPath == oldPrefix || oldPath.hasPrefix(oldPrefix + "/") {
            let moved = newPrefix + oldPath.dropFirst(oldPrefix.count)
            let oldKey = Self.foldedPathKey(oldPath)
            let newKey = Self.foldedPathKey(moved)
            pathToNodeID.removeValue(forKey: oldKey)
            pathToNodeID[newKey] = nodeID
            nodeIDToPath[nodeID] = moved
            if let fi = finderInfoCache.removeValue(forKey: oldKey) {
                finderInfoCache[newKey] = fi
            }
            if let pd = proDOSInfoCache.removeValue(forKey: oldKey) {
                proDOSInfoCache[newKey] = pd
            }
            if let attrs = attributesCache.removeValue(forKey: oldKey) {
                attributesCache[newKey] = attrs
            }
        }
    }

    private func buildFileInfo(entry: WASIFSEntry, parentID: UInt32, basePath: String) -> ServerFileInfo {
        let relativePath = joinPath(basePath, entry.name)
        let nodeID = getOrCreateNodeID(for: relativePath)
        let foldedKey = Self.foldedPathKey(relativePath)
        let ts = Self.afpTimestamp(fromUnixMs: entry.mtime)

        var info = ServerFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.name = AFPBrowserFolderName.macName(entry.name)
        info.isDirectory = entry.isDirectory
        info.creationDate = ts
        info.modificationDate = ts
        info.attributes = attributesCache[foldedKey] ?? 0

        if let cachedFI = finderInfoCache[foldedKey], cachedFI.count == 32 {
            info.finderInfo = cachedFI
        } else if let sidecarFI = entry.finderInfoData {
            info.finderInfo = sidecarFI
        }

        if entry.isDirectory {
            info.proDOSInfo = (proDOSInfoCache[foldedKey] ?? AFPProDOSInfo.defaultDirectory).wireData
            info.offspringCount = UInt16(min(Int(UInt16.max), entry.offspringCount ?? 0))
        } else {
            info.dataForkLength = max(0, entry.size)
            info.resourceForkLength = max(0, entry.resourceForkSize ?? 0)
            if let cachedProDOS = proDOSInfoCache[foldedKey] {
                info.proDOSInfo = cachedProDOS.wireData
            } else {
                info.proDOSInfo = AFPProDOSInfo.derivedFromFinderInfo(info.finderInfo).wireData
            }
        }

        return info
    }

    private static func afpTimestamp(fromUnixMs ms: Double) -> UInt32 {
        afpTimestamp(fromUnixSeconds: ms / 1000.0)
    }

    /// Converts Unix epoch seconds (1970-01-01) to signed 32-bit AFP epoch seconds (2000-01-01 UTC;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-17).
    private static func afpTimestamp(fromUnixSeconds unixSeconds: TimeInterval) -> UInt32 {
        let afpEpoch: TimeInterval = 946_684_800
        let delta = Int64((unixSeconds - afpEpoch).rounded())
        return UInt32(bitPattern: Int32(clamping: delta))
    }
}

// MARK: - File System Access WASM Host Imports & C-ABI Export

/// Returns `1` if the host browser exposes the File System Access API (`window.showDirectoryPicker`),
/// or `0` otherwise (e.g. Firefox/Safari where in-memory drag-and-drop sharing is used).
@_extern(wasm, module: "aftertalk_gui", name: "wasi_fs_is_supported")
func wasi_fs_is_supported() -> Int32

/// Dispatches an asynchronous File System Access directory/file operation to
/// `scripts/wasm/demo/fs-access-bridge.mjs`; JS completes the request asynchronously via
/// `wasi_fs_complete`.
@_extern(wasm, module: "aftertalk_gui", name: "wasi_fs_request")
func wasi_fs_request(
    _ reqId: UInt32,
    _ opPtr: UnsafeRawPointer?,
    _ opLen: Int32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32,
    _ payloadPtr: UnsafeRawPointer?,
    _ payloadLen: Int32
)

/// Delivers the asynchronous result of a `wasi_fs_request` call from
/// `scripts/wasm/demo/fs-access-bridge.mjs`, resumes the awaiting Swift continuation,
/// and pumps `ReactorExecutor` so AFP replies leave without waiting for the next rAF.
@_expose(wasm, "wasi_fs_complete")
@_cdecl("wasi_fs_complete")
func wasi_fs_complete(
    _ reqId: UInt32,
    _ statusCode: Int32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32,
    _ payloadPtr: UnsafeRawPointer?,
    _ payloadLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let jsonData: Data = (jsonPtr != nil && jsonLen > 0)
        ? Data(bytes: jsonPtr!, count: Int(jsonLen))
        : Data()
    let payloadData: Data = (payloadPtr != nil && payloadLen > 0)
        ? Data(bytes: payloadPtr!, count: Int(payloadLen))
        : Data()
    WASIFSAccessBridge.shared.completeRequest(
        reqID: reqId,
        statusCode: statusCode,
        json: jsonData,
        payload: payloadData
    )
    _ = ReactorExecutor.shared.poll(budget: 4_000)
}

#endif
