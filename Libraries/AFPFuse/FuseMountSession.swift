// FuseMountSession.swift
// AFPFuse
//
// Linux FUSE 3 mount driver using fusermount3/fusermount + SCM_RIGHTS FD passing
// over a Unix domain socketpair, with zero C/libfuse3 dependencies.

import Foundation
import Logging
import AFPProtocol

#if os(Linux)
import Glibc
#endif

/// Information about a currently active AfterTalk FUSE mount parsed from `/proc/mounts`.
public struct FuseMountedVolumeInfo: Sendable, Equatable {
    public let source: String
    public let mountPoint: String
    public let fsType: String
    public let isReadOnly: Bool

    public init(source: String, mountPoint: String, fsType: String, isReadOnly: Bool) {
        self.source = source
        self.mountPoint = mountPoint
        self.fsType = fsType
        self.isReadOnly = isReadOnly
    }
}

public enum FuseMountError: Error, LocalizedError, Sendable {
    case unsupportedPlatform
    case fusermountNotFound
    case fuseDeviceUnavailable(String)
    case mountPointInvalid(String)
    case mountFailed(String)
    case unmountFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "FUSE mounting is only supported on Linux. Use FSKit on macOS."
        case .fusermountNotFound:
            return "fusermount3 (or fusermount) was not found in PATH. Install the fuse3 package."
        case .fuseDeviceUnavailable(let detail):
            return "/dev/fuse is unavailable: \(detail)"
        case .mountPointInvalid(let path):
            return "Mount point does not exist or is not a directory: \(path)"
        case .mountFailed(let detail):
            return "Failed to mount FUSE filesystem: \(detail)"
        case .unmountFailed(let detail):
            return "Failed to unmount FUSE filesystem: \(detail)"
        }
    }
}

/// Manages mounting an `AFPFuseFileSystem` onto a Linux directory via `fusermount3`
/// and running the `/dev/fuse` request/reply loop.
public final class FuseMountSession: @unchecked Sendable {
    public let mountPoint: String
    public let filesystem: AFPFuseFileSystem
    public let fsName: String
    public let allowOther: Bool

    private let logger = Logger(label: "com.codebutler.aftertalk.fuse.mount")
    private let stateLock = NSLock()
    private var fuseFD: Int32 = -1
    private var stopRequested = false

    public init(
        mountPoint: String,
        filesystem: AFPFuseFileSystem,
        fsName: String = "aftertalk",
        allowOther: Bool = false
    ) {
        self.mountPoint = mountPoint
        self.filesystem = filesystem
        self.fsName = fsName
        self.allowOther = allowOther
    }

    // MARK: - Platform Capability & Mount Enumeration

    /// Finds `fusermount3` or `fusermount` on Linux.
    public static func findFusermountBinary() -> String? {
        #if os(Linux)
        let candidates = [
            "/usr/bin/fusermount3",
            "/bin/fusermount3",
            "/usr/local/bin/fusermount3",
            "/usr/bin/fusermount",
            "/bin/fusermount",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
        #else
        return nil
        #endif
    }

    /// True on Linux when both `/dev/fuse` and `fusermount3`/`fusermount` are available.
    public static var isAvailable: Bool {
        #if os(Linux)
        return findFusermountBinary() != nil && FileManager.default.fileExists(atPath: "/dev/fuse")
        #else
        return false
        #endif
    }

    /// Parses `/proc/mounts` lines (`fstab(5)` / `getmntent(3)` 6-field whitespace-delimited format)
    /// for active AfterTalk FUSE mounts (`fuse.aftertalk`).
    ///
    /// Per Linux kernel `fs/proc_namespace.c` (`show_vfsmnt`), each line has the form:
    /// `<source> <mountpoint> <fstype> <options> <dump> <pass>`
    /// where `<source>` and `<mountpoint>` octal-escape whitespace and backslashes via `mangle_path()`.
    public static func parseProcMounts(_ contents: String) -> [FuseMountedVolumeInfo] {
        var results: [FuseMountedVolumeInfo] = []
        for rawLine in contents.split(separator: "\n") {
            let fields = rawLine.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 4 else { continue }
            let fsType = String(fields[2])
            guard fsType == "fuse.aftertalk" else { continue }
            let source = unescapeMountField(String(fields[0]))
            let mountPoint = unescapeMountField(String(fields[1]))
            let options = fields[3].split(separator: ",")
            let readOnly = options.contains("ro")
            results.append(FuseMountedVolumeInfo(
                source: source,
                mountPoint: mountPoint,
                fsType: fsType,
                isReadOnly: readOnly
            ))
        }
        return results
    }

    /// Lists currently mounted `fuse.aftertalk` volumes on Linux by reading `/proc/mounts`.
    public static func listActiveMounts() -> [FuseMountedVolumeInfo] {
        #if os(Linux)
        guard let text = try? String(contentsOfFile: "/proc/mounts", encoding: .utf8) else {
            return []
        }
        return parseProcMounts(text)
        #else
        return []
        #endif
    }

    /// Single-pass octal unescaper for Linux `/proc/mounts` fields (`fs/proc_namespace.c` `mangle_path`
    /// and `getmntent(3)`).
    ///
    /// Decodes 3-digit octal sequences `\OOO` (`'0'...'7'`, value `0...255`, such as `\040` space,
    /// `\011` tab, `\012` LF, `\015` CR, `\043` `#`, and `\134` `\`) directly over UTF-8 bytes in a
    /// single left-to-right pass so escaped backslashes followed by octal digits (e.g. `\134040` ->
    /// literal `\040`) are never double-decoded. Malformed/incomplete backslashes are preserved verbatim.
    static func unescapeMountField(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            // Check for `\` (0x5C) followed by three octal ASCII digits `'0'...'7'` (0x30...0x37).
            if bytes[i] == 0x5C, i + 3 < bytes.count {
                let d0 = bytes[i + 1]
                let d1 = bytes[i + 2]
                let d2 = bytes[i + 3]
                if d0 >= 0x30 && d0 <= 0x37,
                   d1 >= 0x30 && d1 <= 0x37,
                   d2 >= 0x30 && d2 <= 0x37 {
                    let value = (UInt16(d0 - 0x30) << 6)
                        | (UInt16(d1 - 0x30) << 3)
                        | UInt16(d2 - 0x30)
                    if value <= 0xFF {
                        decoded.append(UInt8(value))
                        i += 4
                        continue
                    }
                }
            }
            decoded.append(bytes[i])
            i += 1
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    /// Unmounts a FUSE mount point via `fusermount3 -u` (falling back to lazy `-uz`).
    public static func unmount(mountPoint: String, lazy: Bool = false) throws {
        #if os(Linux)
        guard let binary = findFusermountBinary() else {
            throw FuseMountError.fusermountNotFound
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = [lazy ? "-uz" : "-u", "--", mountPoint]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit status \(proc.terminationStatus)"
            throw FuseMountError.unmountFailed(errText)
        }
        #else
        throw FuseMountError.unsupportedPlatform
        #endif
    }

    // MARK: - Mount & Event Loop

    /// Mounts the filesystem on `mountPoint` and serves FUSE kernel requests until
    /// `stop()` is called, the task is cancelled, or the volume is unmounted externally.
    public func mountAndRun() async throws {
        #if os(Linux)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountPoint, isDirectory: &isDir), isDir.boolValue else {
            throw FuseMountError.mountPointInvalid(mountPoint)
        }
        guard let fusermountPath = Self.findFusermountBinary() else {
            throw FuseMountError.fusermountNotFound
        }
        guard FileManager.default.fileExists(atPath: "/dev/fuse") else {
            throw FuseMountError.fuseDeviceUnavailable("/dev/fuse does not exist")
        }

        let fd = try openFuseFDViaFusermount(binaryPath: fusermountPath)
        stateLock.withLock { fuseFD = fd }
        logger.info("Mounted AFP volume '\(filesystem.config.volumeName)' at \(mountPoint)")

        defer {
            let fdToClose: Int32 = stateLock.withLock {
                let current = fuseFD
                fuseFD = -1
                return current
            }
            if fdToClose >= 0 {
                Glibc.close(fdToClose)
            }
            try? Self.unmount(mountPoint: mountPoint)
        }

        do {
            try await runLoop(fd: fd)
        } catch {
            await filesystem.closeAllOpenForks()
            throw error
        }
        await filesystem.closeAllOpenForks()
        #else
        throw FuseMountError.unsupportedPlatform
        #endif
    }

    /// Requests a graceful shutdown and triggers unmount so any blocked read wakes up.
    public func stop() {
        #if os(Linux)
        stateLock.withLock { stopRequested = true }
        try? Self.unmount(mountPoint: mountPoint)
        #endif
    }

    #if os(Linux)
    private func isStopRequested() -> Bool {
        stateLock.withLock { stopRequested }
    }

    private func runLoop(fd: Int32) async throws {
        let bufSize = FuseProtocolConstants.minReadBufferSize
        var readBuffer = [UInt8](repeating: 0, count: bufSize)

        while !Task.isCancelled && !isStopRequested() {
            // Poll with short timeout so Task cancellation is noticed promptly
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Glibc.poll(&pfd, 1, 250)
            if ready == 0 {
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }

            let bytesRead = readBuffer.withUnsafeMutableBytes { raw -> Int in
                Glibc.read(fd, raw.baseAddress, bufSize)
            }
            if bytesRead < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == ENOENT {
                    continue
                }
                if err == ENODEV {
                    logger.info("FUSE device detached (volume unmounted)")
                    break
                }
                logger.warning("FUSE read error: errno=\(err)")
                break
            }
            if bytesRead == 0 {
                break
            }

            let requestFrame = Data(readBuffer[0..<bytesRead])
            if let replyFrame = await filesystem.handleRequest(requestFrame) {
                let written = replyFrame.withUnsafeBytes { raw -> Int in
                    Glibc.write(fd, raw.baseAddress, replyFrame.count)
                }
                if written < 0 {
                    let err = errno
                    if err == ENODEV { break }
                    if err != ENOENT {
                        logger.debug("FUSE write error: errno=\(err)")
                    }
                }
            }
        }
    }

    /// Launches `fusermount3` with `_FUSE_COMMFD` pointing to a Unix socketpair
    /// and receives the mounted `/dev/fuse` file descriptor via `SCM_RIGHTS`.
    private func openFuseFDViaFusermount(binaryPath: String) throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard Glibc.socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair) == 0 else {
            throw FuseMountError.mountFailed("socketpair failed (errno \(errno))")
        }
        let parentFD = pair[0]
        let childFD = pair[1]
        defer { Glibc.close(parentFD) }

        // Ensure childFD is inherited across exec
        let fdFlags = Glibc.fcntl(childFD, F_GETFD)
        if fdFlags >= 0 {
            _ = Glibc.fcntl(childFD, F_SETFD, fdFlags & ~FD_CLOEXEC)
        }

        var options = ["fsname=\(sanitizeMountOption(fsName))", "subtype=aftertalk"]
        if filesystem.config.readOnly {
            options.append("ro")
        }
        if allowOther {
            options.append("allow_other")
        }

        let argvStrings = [binaryPath, "-o", options.joined(separator: ","), "--", mountPoint]
        var envDict = ProcessInfo.processInfo.environment
        envDict["_FUSE_COMMFD"] = "\(childFD)"
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }

        var argvC: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envC: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for p in argvC { if let p { free(p) } }
            for p in envC { if let p { free(p) } }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, binaryPath, nil, nil, &argvC, &envC)
        Glibc.close(childFD)

        guard spawnStatus == 0 else {
            throw FuseMountError.mountFailed("posix_spawn(\(binaryPath)) failed: \(spawnStatus)")
        }

        let receivedFD = receiveFD(from: parentFD)

        var waitStatus: Int32 = 0
        _ = Glibc.waitpid(pid, &waitStatus, 0)

        guard receivedFD >= 0 else {
            throw FuseMountError.mountFailed("fusermount exited with status \((waitStatus >> 8) & 0xFF) without returning /dev/fuse FD")
        }
        return receivedFD
    }

    private func sanitizeMountOption(_ value: String) -> String {
        value.replacingOccurrences(of: ",", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    /// Receives a single file descriptor over a Unix domain socket via `SCM_RIGHTS`.
    private func receiveFD(from sockFD: Int32) -> Int32 {
        let align = MemoryLayout<Int>.size
        func cmsgAlign(_ n: Int) -> Int { (n + align - 1) & ~(align - 1) }

        let cmsgHeaderSize = cmsgAlign(MemoryLayout<cmsghdr>.size)
        let cmsgSpace = cmsgHeaderSize + cmsgAlign(MemoryLayout<Int32>.size)
        var controlBuf = [UInt8](repeating: 0, count: cmsgSpace)
        var dummyByte: UInt8 = 0

        return withUnsafeMutablePointer(to: &dummyByte) { bytePtr in
            controlBuf.withUnsafeMutableBytes { ctrlRaw in
                var iov = iovec(iov_base: bytePtr, iov_len: 1)
                return withUnsafeMutablePointer(to: &iov) { iovPtr in
                    var msg = msghdr()
                    msg.msg_iov = iovPtr
                    msg.msg_iovlen = 1
                    msg.msg_control = ctrlRaw.baseAddress
                    msg.msg_controllen = ctrlRaw.count

                    let n = Glibc.recvmsg(sockFD, &msg, 0)
                    guard n > 0, msg.msg_controllen >= cmsgHeaderSize + MemoryLayout<Int32>.size,
                          let base = ctrlRaw.baseAddress else {
                        return -1
                    }
                    let hdr = base.assumingMemoryBound(to: cmsghdr.self).pointee
                    guard hdr.cmsg_level == SOL_SOCKET && hdr.cmsg_type == Int32(SCM_RIGHTS) else {
                        return -1
                    }
                    return base.advanced(by: cmsgHeaderSize).load(as: Int32.self)
                }
            }
        }
    }
    #endif
}
