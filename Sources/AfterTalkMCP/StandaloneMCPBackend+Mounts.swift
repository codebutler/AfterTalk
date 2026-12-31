// StandaloneMCPBackend+Mounts.swift
// AfterTalkMCP
//
// OS filesystem volume mounting (`mount_list`, `mount_volume`, `unmount_volume`)
// via `AFPFuse` (Linux FUSE 3) or macOS FSKit (`mount -F -t aft`).

#if !os(WASI)
import AFPFuse
import AFPProtocol
import AFPSession
public import AfterTalkDaemon
import Dispatch
import Foundation
public import MCP
#if os(Linux)
import Glibc
#endif

extension StandaloneMCPBackend {

    // MARK: - OS Mounts (`AFPFuse` on Linux / FSKit on macOS)

    public func listMounts() async -> Value {
        #if os(Linux)
        let status = FuseMountSession.probeEnvironment()
        let active: [Value] = fuseMounts.map { mp, entry in
            .object([
                "mount_point": .string(mp),
                "volume": .string(entry.volumeName),
                "host": .string(entry.host),
                "backend": .string("fuse3"),
            ])
        }
        return .object([
            "platform": .string("linux_fuse3"),
            "fuse_available": .bool(status.isReady),
            "mounts": .array(active),
        ])
        #else
        var mounts: [Value] = []
        let procRes = await Self.runSubprocessWithStatus("/sbin/mount", args: [])
        if procRes.exitCode == 0 {
            for line in procRes.output.split(separator: "\n") where line.contains("(aft,") || line.contains("aft://") {
                mounts.append(.object(["raw": .string(String(line)), "backend": .string("fskit")]))
            }
        }
        return .object([
            "platform": .string("macos_fskit"),
            "mounts": .array(mounts),
        ])
        #endif
    }

    public func mountVolume(
        mountPoint: String,
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool
    ) async throws -> Value {
        let resolvedMP = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(mountPoint)).standardizedFileURL.path
        try FileManager.default.createDirectory(atPath: resolvedMP, withIntermediateDirectories: true)

        #if os(Linux)
        let connVal = try await connectAFP(
            savedServer: savedServer,
            transport: transport,
            credentials: credentials,
            volume: volume,
            readOnly: readOnly,
            openInGUI: false,
            uam: nil
        )
        guard let sid = connVal.objectValue?["session_id"]?.stringValue,
              let managed = sessions.removeValue(forKey: sid),
              let volName = await managed.session.volumeName,
              let volID = await managed.session.currentVolumeID else {
            throw AfterTalkMCPError.operationFailed("Could not open AFP volume for Linux FUSE mount.")
        }
        let client = await managed.session.afpClient
        let cfg = AFPFuseConfiguration(
            volumeID: volID,
            volumeName: volName,
            readOnly: readOnly,
            uid: UInt32(Glibc.getuid()),
            gid: UInt32(Glibc.getgid())
        )
        let fs = AFPFuseFileSystem(client: client, config: cfg)
        let fuseSession = FuseMountSession(mountPoint: resolvedMP, filesystem: fs, fsName: "aft://\(managed.hostDescription)/\(volName)")
        let task = Task<Void, Never> { _ = try? await fuseSession.mountAndRun() }
        fuseMounts[resolvedMP] = (fuseSession, client, volID, volName, managed.hostDescription, task)
        return .object([
            "mount_point": .string(resolvedMP),
            "volume": .string(volName),
            "backend": .string("fuse3"),
            "mounted": .bool(true),
        ])
        #else
        try Self.requireOneAFPTarget(savedServer: savedServer, transport: transport)
        let saved = savedServer.flatMap { name in
            loadSavedServersSafe().first { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }
        }
        let host = transport?.host ?? saved?.host ?? ""
        guard !host.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Provide 'saved_server' or 'transport.host' for macOS FSKit mount.")
        }
        let port = transport?.port ?? saved?.port ?? 548
        let resolvedCreds = credentials?.resolve(serverKey: saved?.key)
        let user = resolvedCreds?.username ?? saved?.username ?? "guest"
        let volPath = volume.map { "/\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0)" } ?? "/"
        let urlStr = "aft://\(user)@\(host):\(port)\(volPath)"
        var args = ["-F", "-t", "aft"]
        if readOnly {
            args.append(contentsOf: ["-o", "rdonly"])
        }
        args.append(contentsOf: [urlStr, resolvedMP])
        let procRes = await Self.runSubprocessWithStatus("/sbin/mount", args: args)
        if procRes.exitCode != 0 {
            throw AfterTalkMCPError.operationFailed("FSKit mount failed (exit \(procRes.exitCode)): \(procRes.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .object([
            "mount_point": .string(resolvedMP),
            "url": .string(urlStr),
            "backend": .string("fskit"),
            "mounted": .bool(true),
            "output": .string(procRes.output),
        ])
        #endif
    }

    public func unmountVolume(mountPoint: String) async throws -> Value {
        let resolvedMP = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(mountPoint)).standardizedFileURL.path
        #if os(Linux)
        if let entry = fuseMounts.removeValue(forKey: resolvedMP) {
            await entry.session.stopAsync()
            entry.task.cancel()
            try? await entry.client.closeVolume(entry.volumeID)
            await entry.client.disconnect()
            return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        }
        try await FuseMountSession.unmountAsync(mountPoint: resolvedMP)
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #else
        let procRes = await Self.runSubprocessWithStatus("/sbin/umount", args: [resolvedMP])
        if procRes.exitCode != 0 {
            throw AfterTalkMCPError.operationFailed("Unmount failed (exit \(procRes.exitCode)): \(procRes.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #endif
    }

    /// Executes a host command off Swift's cooperative thread pool so blocking `Process.waitUntilExit()`
    /// and pipe reads never starve the cooperative executor or freeze the backend actor.
    private static func runSubprocessWithStatus(_ path: String, args: [String]) async -> (exitCode: Int32, output: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: path)
                proc.arguments = args
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    continuation.resume(returning: (proc.terminationStatus, String(data: data, encoding: .utf8) ?? ""))
                } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                }
            }
        }
    }
}
#endif
import AfterTalkClient
