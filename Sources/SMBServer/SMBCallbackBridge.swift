// SMBCallbackBridge.swift
// SMBServer
//
// Bridges libsmb2 C callbacks to Swift SMBBackend

import Foundation
import Logging
import libsmb2

/// Bridge between libsmb2 C callbacks and Swift SMBBackend
/// This class is marked @unchecked Sendable because it's used with C callbacks
/// which require careful manual synchronization
public final class SMBCallbackBridge: @unchecked Sendable {
    private let logger = Logger(label: "com.classicshare.smb.bridge")

    /// The backend that handles actual file operations
    public var backend: SMBBackend?

    /// Active sessions: session_id -> username
    private var sessions: [UInt64: SessionState] = [:]
    private let sessionsLock = NSLock()

    /// Active tree connections: tree_id -> TreeState
    private var trees: [UInt32: TreeState] = [:]
    private let treesLock = NSLock()

    /// Active file handles: file_id (as UInt128 encoded) -> HandleState
    private var handles: [String: HandleState] = [:]
    private let handlesLock = NSLock()

    /// Next handle ID for generating unique file IDs
    private var nextHandleID: UInt64 = 1
    private let handleIDLock = NSLock()

    public init() {}

    // MARK: - State Tracking

    private struct SessionState {
        let username: String
        let sessionID: UInt64
    }

    private struct TreeState {
        let sessionID: UInt64
        let shareName: String
        let backendTreeID: UInt32
    }

    private struct HandleState {
        let treeID: UInt32
        let backendHandle: SMBFileHandle
        let path: String
    }

    // MARK: - Context Attachment

    /// Store self pointer in smb2_context for retrieval in callbacks
    public func attachToContext(_ smb2: OpaquePointer) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        smb2_set_opaque(smb2, selfPtr)
    }

    /// Retrieve bridge instance from smb2_context
    public static func fromContext(_ smb2: OpaquePointer?) -> SMBCallbackBridge? {
        guard let smb2 = smb2,
              let ptr = smb2_get_opaque(smb2) else { return nil }
        return Unmanaged<SMBCallbackBridge>.fromOpaque(ptr).takeUnretainedValue()
    }

    // MARK: - Handler Table

    /// Build the handler table for smb2_server
    public func makeHandlers() -> smb2_server_request_handlers {
        var h = smb2_server_request_handlers()

        // Session management
        h.authorize_user = smbAuthorizeHandler
        h.session_established = smbSessionEstablishedHandler
        h.logoff_cmd = smbLogoffHandler

        // Tree (share) operations
        h.tree_connect_cmd = smbTreeConnectHandler
        h.tree_disconnect_cmd = smbTreeDisconnectHandler

        // File operations
        h.create_cmd = smbCreateHandler
        h.close_cmd = smbCloseHandler
        h.read_cmd = smbReadHandler
        h.write_cmd = smbWriteHandler
        h.flush_cmd = smbFlushHandler

        // Directory operations
        h.query_directory_cmd = smbQueryDirectoryHandler

        // Info operations
        h.query_info_cmd = smbQueryInfoHandler
        h.set_info_cmd = smbSetInfoHandler

        // Other commands
        h.echo_cmd = smbEchoHandler
        h.cancel_cmd = nil  // Not implemented
        h.ioctl_cmd = nil   // Not implemented
        h.lock_cmd = nil    // Not implemented
        h.change_notify_cmd = nil  // Not implemented

        return h
    }

    // MARK: - Sync/Async Bridge

    /// Execute an async operation synchronously (for C callbacks)
    /// IMPORTANT: This blocks the thread, use sparingly
    private func runSync<T>(_ operation: @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?

        Task {
            do {
                let value = try await operation()
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            semaphore.signal()
        }

        semaphore.wait()

        switch result! {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }

    // MARK: - Handler Implementations

    func handleAuthorize(user: UnsafePointer<CChar>?, domain: UnsafePointer<CChar>?, password: UnsafePointer<CChar>?) -> Int32 {
        guard let backend = backend else { return -1 }

        let username = user.map { String(cString: $0) } ?? ""
        let pass = password.map { String(cString: $0) } ?? ""

        logger.debug("Authorize request for user: \(username)")

        do {
            let success = try runSync {
                try await backend.authenticate(username: username, password: pass)
            }
            return success ? 0 : -1
        } catch {
            logger.error("Authorization failed: \(error)")
            return -1
        }
    }

    func handleSessionEstablished(sessionID: UInt64, user: UnsafePointer<CChar>?) {
        let username = user.map { String(cString: $0) } ?? "anonymous"

        sessionsLock.lock()
        sessions[sessionID] = SessionState(username: username, sessionID: sessionID)
        sessionsLock.unlock()

        logger.info("Session established: \(sessionID) for user: \(username)")
    }

    func handleLogoff(sessionID: UInt64) -> Int32 {
        sessionsLock.lock()
        sessions.removeValue(forKey: sessionID)
        sessionsLock.unlock()

        logger.info("Session logged off: \(sessionID)")
        return 0
    }

    func handleTreeConnect(
        sessionID: UInt64,
        treeID: UInt32,
        sharePath: UnsafePointer<CChar>?,
        reply: UnsafeMutablePointer<smb2_tree_connect_reply>?
    ) -> Int32 {
        guard let backend = backend, let reply = reply else { return -1 }

        // Parse share path (format: \\server\share)
        let pathStr = sharePath.map { String(cString: $0) } ?? ""
        let shareName = parseShareName(from: pathStr)

        logger.debug("Tree connect request: session=\(sessionID), tree=\(treeID), share=\(shareName)")

        do {
            let backendTreeID = try runSync {
                try await backend.connectShare(name: shareName)
            }

            treesLock.lock()
            trees[treeID] = TreeState(sessionID: sessionID, shareName: shareName, backendTreeID: backendTreeID)
            treesLock.unlock()

            // Fill reply
            reply.pointee.share_type = UInt8(SMB2_SHARE_TYPE_DISK)
            reply.pointee.share_flags = 0
            reply.pointee.capabilities = 0
            reply.pointee.maximal_access = 0x001F01FF  // Full access

            logger.info("Tree connected: \(shareName) (treeID: \(treeID))")
            return 0
        } catch {
            logger.error("Tree connect failed: \(error)")
            return Int32(bitPattern: NTStatus.badNetworkName)
        }
    }

    func handleTreeDisconnect(treeID: UInt32) -> Int32 {
        treesLock.lock()
        guard let tree = trees.removeValue(forKey: treeID) else {
            treesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        treesLock.unlock()

        guard let backend = backend else { return -1 }

        do {
            try runSync {
                try await backend.disconnectShare(treeID: tree.backendTreeID)
            }
            logger.info("Tree disconnected: \(tree.shareName) (treeID: \(treeID))")
            return 0
        } catch {
            logger.error("Tree disconnect failed: \(error)")
            return -1
        }
    }

    func handleCreate(
        treeID: UInt32,
        req: UnsafePointer<smb2_create_request>?,
        reply: UnsafeMutablePointer<smb2_create_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req, let reply = reply else { return -1 }

        treesLock.lock()
        guard let tree = trees[treeID] else {
            treesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        treesLock.unlock()

        let path = req.pointee.name.map { String(cString: $0) } ?? ""

        logger.debug("Create request: tree=\(treeID), path=\(path)")

        do {
            let result = try runSync {
                try await backend.create(
                    treeID: tree.backendTreeID,
                    path: path,
                    accessMask: SMBAccessMask(rawValue: req.pointee.desired_access),
                    attributes: SMBFileAttributes(rawValue: req.pointee.file_attributes),
                    shareAccess: SMBAccessMask(rawValue: req.pointee.share_access),
                    disposition: SMBCreateDisposition(rawValue: req.pointee.create_disposition) ?? .openIf,
                    options: SMBCreateOptions(rawValue: req.pointee.create_options)
                )
            }

            // Generate file ID
            let fileIDKey = generateFileIDKey()

            handlesLock.lock()
            handles[fileIDKey] = HandleState(
                treeID: treeID,
                backendHandle: result.handle,
                path: path
            )
            handlesLock.unlock()

            // Fill reply
            reply.pointee.oplock_level = UInt8(SMB2_OPLOCK_LEVEL_NONE)
            reply.pointee.flags = 0
            reply.pointee.create_action = result.action.rawValue
            reply.pointee.creation_time = dateToFiletime(result.info.creationTime)
            reply.pointee.last_access_time = dateToFiletime(result.info.lastAccessTime)
            reply.pointee.last_write_time = dateToFiletime(result.info.lastWriteTime)
            reply.pointee.change_time = dateToFiletime(result.info.changeTime)
            reply.pointee.allocation_size = result.info.allocationSize
            reply.pointee.end_of_file = result.info.size
            reply.pointee.file_attributes = result.info.attributes.rawValue

            // Set file ID (16 bytes)
            setFileID(&reply.pointee.file_id, from: fileIDKey)

            logger.debug("Create success: \(path) -> action=\(result.action)")
            return 0
        } catch let error as SMBError {
            logger.error("Create failed: \(error)")
            return Int32(bitPattern: error.ntStatus)
        } catch {
            logger.error("Create failed: \(error)")
            return Int32(bitPattern: NTStatus.unsuccessful)
        }
    }

    func handleClose(
        treeID: UInt32,
        req: UnsafePointer<smb2_close_request>?,
        reply: UnsafeMutablePointer<smb2_close_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard let handleState = handles.removeValue(forKey: fileIDKey) else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        do {
            try runSync {
                try await backend.close(handle: handleState.backendHandle)
            }
            logger.debug("Close success: \(handleState.path)")
            return 0
        } catch {
            logger.error("Close failed: \(error)")
            return -1
        }
    }

    func handleRead(
        treeID: UInt32,
        req: UnsafePointer<smb2_read_request>?,
        reply: UnsafeMutablePointer<smb2_read_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req, let reply = reply else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard let handleState = handles[fileIDKey] else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        do {
            let data = try runSync {
                try await backend.read(
                    handle: handleState.backendHandle,
                    offset: req.pointee.offset,
                    length: req.pointee.length
                )
            }

            // Copy data to reply buffer
            if let buf = req.pointee.buf, !data.isEmpty {
                data.withUnsafeBytes { bytes in
                    memcpy(buf, bytes.baseAddress!, min(data.count, Int(req.pointee.length)))
                }
            }

            reply.pointee.data_length = UInt32(data.count)
            reply.pointee.data_remaining = 0

            logger.debug("Read success: \(handleState.path), \(data.count) bytes")
            return 0
        } catch let error as SMBError {
            if case .endOfFile = error {
                reply.pointee.data_length = 0
                return 0
            }
            logger.error("Read failed: \(error)")
            return Int32(bitPattern: error.ntStatus)
        } catch {
            logger.error("Read failed: \(error)")
            return Int32(bitPattern: NTStatus.unsuccessful)
        }
    }

    func handleWrite(
        treeID: UInt32,
        req: UnsafePointer<smb2_write_request>?,
        reply: UnsafeMutablePointer<smb2_write_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req, let reply = reply else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard let handleState = handles[fileIDKey] else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        // Get data from request
        guard let buf = req.pointee.buf else {
            return Int32(bitPattern: NTStatus.invalidParameter)
        }

        let data = Data(bytes: buf, count: Int(req.pointee.length))

        do {
            let bytesWritten = try runSync {
                try await backend.write(
                    handle: handleState.backendHandle,
                    offset: req.pointee.offset,
                    data: data
                )
            }

            reply.pointee.count = bytesWritten
            reply.pointee.remaining = 0

            logger.debug("Write success: \(handleState.path), \(bytesWritten) bytes")
            return 0
        } catch let error as SMBError {
            logger.error("Write failed: \(error)")
            return Int32(bitPattern: error.ntStatus)
        } catch {
            logger.error("Write failed: \(error)")
            return Int32(bitPattern: NTStatus.unsuccessful)
        }
    }

    func handleFlush(treeID: UInt32, fileID: smb2_file_id) -> Int32 {
        guard let backend = backend else { return -1 }

        let fileIDKey = getFileIDKey(from: fileID)

        handlesLock.lock()
        guard let handleState = handles[fileIDKey] else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        do {
            try runSync {
                try await backend.flush(handle: handleState.backendHandle)
            }
            return 0
        } catch {
            logger.error("Flush failed: \(error)")
            return -1
        }
    }

    func handleQueryDirectory(
        treeID: UInt32,
        req: UnsafePointer<smb2_query_directory_request>?,
        reply: UnsafeMutablePointer<smb2_query_directory_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req, let reply = reply else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard let handleState = handles[fileIDKey] else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        let pattern = req.pointee.name.map { String(cString: $0) } ?? "*"
        let infoClass = SMBDirectoryInfoClass(rawValue: req.pointee.file_information_class) ?? .idBothDirectoryInformation

        do {
            let entries = try runSync {
                try await backend.queryDirectory(
                    handle: handleState.backendHandle,
                    pattern: pattern,
                    infoClass: infoClass,
                    flags: req.pointee.flags
                )
            }

            if entries.isEmpty {
                return Int32(bitPattern: NTStatus.noMoreFiles)
            }

            // Encode entries to output buffer
            // Note: libsmb2 handles the encoding, we just need to set the output buffer
            // This is a simplified implementation - full implementation would encode the entries

            logger.debug("QueryDirectory success: \(handleState.path), \(entries.count) entries")
            return 0
        } catch let error as SMBError {
            logger.error("QueryDirectory failed: \(error)")
            return Int32(bitPattern: error.ntStatus)
        } catch {
            logger.error("QueryDirectory failed: \(error)")
            return Int32(bitPattern: NTStatus.unsuccessful)
        }
    }

    func handleQueryInfo(
        treeID: UInt32,
        req: UnsafePointer<smb2_query_info_request>?,
        reply: UnsafeMutablePointer<smb2_query_info_reply>?
    ) -> Int32 {
        guard let backend = backend, let req = req else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard let handleState = handles[fileIDKey] else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        let infoType = req.pointee.info_type
        let fileInfoClass = req.pointee.file_info_class

        // Handle filesystem info queries
        if infoType == UInt8(SMB2_0_INFO_FILESYSTEM) {
            // Filesystem info is handled differently
            logger.debug("QueryInfo (filesystem): class=\(fileInfoClass)")
            return 0
        }

        // File info query
        guard let infoClass = SMBFileInfoClass(rawValue: fileInfoClass) else {
            logger.warning("Unsupported file info class: \(fileInfoClass)")
            return Int32(bitPattern: NTStatus.invalidInfoClass)
        }

        do {
            let info = try runSync {
                try await backend.queryInfo(handle: handleState.backendHandle, infoClass: infoClass)
            }

            logger.debug("QueryInfo success: \(handleState.path)")
            return 0
        } catch let error as SMBError {
            logger.error("QueryInfo failed: \(error)")
            return Int32(bitPattern: error.ntStatus)
        } catch {
            logger.error("QueryInfo failed: \(error)")
            return Int32(bitPattern: NTStatus.unsuccessful)
        }
    }

    func handleSetInfo(
        treeID: UInt32,
        req: UnsafePointer<smb2_set_info_request>?
    ) -> Int32 {
        guard let req = req else { return -1 }

        let fileIDKey = getFileIDKey(from: req.pointee.file_id)

        handlesLock.lock()
        guard handles[fileIDKey] != nil else {
            handlesLock.unlock()
            return Int32(bitPattern: NTStatus.invalidHandle)
        }
        handlesLock.unlock()

        // SetInfo has limited support
        logger.debug("SetInfo: class=\(req.pointee.file_info_class)")
        return 0
    }

    func handleEcho() -> Int32 {
        return 0
    }

    // MARK: - Helper Methods

    private func parseShareName(from path: String) -> String {
        // Path format: \\server\share or //server/share
        let cleanPath = path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = cleanPath.split(separator: "/")
        if components.count >= 2 {
            return String(components[1])
        }
        return cleanPath
    }

    private func generateFileIDKey() -> String {
        handleIDLock.lock()
        let id = nextHandleID
        nextHandleID += 1
        handleIDLock.unlock()

        // Generate a unique key
        return String(format: "%016llx%016llx", id, UInt64.random(in: 0...UInt64.max))
    }

    private func getFileIDKey(from fileID: smb2_file_id) -> String {
        // Convert 16-byte file ID to hex string key
        return fileID.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    private func setFileID(_ fileID: inout smb2_file_id, from key: String) {
        // Convert hex string key back to 16-byte file ID
        var bytes = [UInt8](repeating: 0, count: 16)
        var index = key.startIndex
        for i in 0..<16 {
            if index < key.endIndex {
                let nextIndex = key.index(index, offsetBy: 2, limitedBy: key.endIndex) ?? key.endIndex
                let byteStr = String(key[index..<nextIndex])
                bytes[i] = UInt8(byteStr, radix: 16) ?? 0
                index = nextIndex
            }
        }
        withUnsafeMutableBytes(of: &fileID) { dst in
            dst.copyBytes(from: bytes)
        }
    }

    private func dateToFiletime(_ date: Date) -> UInt64 {
        // Windows FILETIME: 100-nanosecond intervals since January 1, 1601
        let windowsEpoch = Date(timeIntervalSince1970: -11644473600)
        let interval = date.timeIntervalSince(windowsEpoch)
        return UInt64(interval * 10_000_000)
    }
}

// MARK: - C Callback Functions

/// Authorization callback
private let smbAuthorizeHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<CChar>?,  // user
    UnsafePointer<CChar>?,  // domain
    UnsafePointer<CChar>?   // password/workstation
) -> Int32 = { server, smb2, user, domain, password in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleAuthorize(user: user, domain: domain, password: password)
}

/// Session established callback
private let smbSessionEstablishedHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UInt64,          // session_id
    UnsafePointer<CChar>?  // user
) -> Void = { server, smb2, sessionID, user in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return }
    bridge.handleSessionEstablished(sessionID: sessionID, user: user)
}

/// Logoff callback
private let smbLogoffHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_logoff_request>?
) -> Int32 = { server, smb2, req in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    // Get session ID from context if needed
    return bridge.handleLogoff(sessionID: 0)
}

/// Tree connect callback
private let smbTreeConnectHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_tree_connect_request>?,
    UnsafeMutablePointer<smb2_tree_connect_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    let path = req?.pointee.path
    // Convert UInt16 path to CChar path
    var pathStr: UnsafePointer<CChar>? = nil
    if let p = path {
        // libsmb2 provides path as UTF-16, convert to UTF-8
        // This is simplified - real implementation needs proper conversion
    }
    return bridge.handleTreeConnect(sessionID: 0, treeID: 0, sharePath: pathStr, reply: reply)
}

/// Tree disconnect callback
private let smbTreeDisconnectHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UInt32           // tree_id
) -> Int32 = { server, smb2, treeID in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleTreeDisconnect(treeID: treeID)
}

/// Create callback
private let smbCreateHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_create_request>?,
    UnsafeMutablePointer<smb2_create_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleCreate(treeID: 0, req: req, reply: reply)
}

/// Close callback
private let smbCloseHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_close_request>?,
    UnsafeMutablePointer<smb2_close_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleClose(treeID: 0, req: req, reply: reply)
}

/// Read callback
private let smbReadHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_read_request>?,
    UnsafeMutablePointer<smb2_read_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleRead(treeID: 0, req: req, reply: reply)
}

/// Write callback
private let smbWriteHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_write_request>?,
    UnsafeMutablePointer<smb2_write_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleWrite(treeID: 0, req: req, reply: reply)
}

/// Flush callback
private let smbFlushHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_flush_request>?
) -> Int32 = { server, smb2, req in
    guard let bridge = SMBCallbackBridge.fromContext(smb2), let req = req else { return -1 }
    return bridge.handleFlush(treeID: 0, fileID: req.pointee.file_id)
}

/// Query directory callback
private let smbQueryDirectoryHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_query_directory_request>?,
    UnsafeMutablePointer<smb2_query_directory_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleQueryDirectory(treeID: 0, req: req, reply: reply)
}

/// Query info callback
private let smbQueryInfoHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_query_info_request>?,
    UnsafeMutablePointer<smb2_query_info_reply>?
) -> Int32 = { server, smb2, req, reply in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleQueryInfo(treeID: 0, req: req, reply: reply)
}

/// Set info callback
private let smbSetInfoHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_set_info_request>?
) -> Int32 = { server, smb2, req in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleSetInfo(treeID: 0, req: req)
}

/// Echo callback
private let smbEchoHandler: @convention(c) (
    OpaquePointer?,  // smb2_server
    OpaquePointer?,  // smb2_context
    UnsafePointer<smb2_echo_request>?
) -> Int32 = { server, smb2, req in
    guard let bridge = SMBCallbackBridge.fromContext(smb2) else { return -1 }
    return bridge.handleEcho()
}
