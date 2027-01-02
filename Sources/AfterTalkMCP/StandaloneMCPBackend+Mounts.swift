// StandaloneMCPBackend+Mounts.swift
// AfterTalkMCP
//
// OS filesystem volume mounting (`mount_list`, `mount_volume`, `unmount_volume`)
// via `AFPFuse` (Linux FUSE 3) or macOS FSKit (`mount -F -t aft`).

#if !os(WASI)
import AFPFuse
import AFPProtocol
import AFPSession
import AppleTalkCore
public import AfterTalkDaemon
import Shared
import Utilities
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
        let procRes = await Self.runMountTool("/sbin/mount", args: [])
        if procRes.succeeded {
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
        let resolvedMP = URL(fileURLWithPath: try resolveLocalPath(mountPoint)).standardizedFileURL.path
        try FileManager.default.createDirectory(atPath: resolvedMP, withIntermediateDirectories: true)

        #if os(Linux)
        guard fuseMounts[resolvedMP] == nil else {
            throw AfterTalkMCPError.invalidArgument("A volume is already mounted at '\(resolvedMP)'.")
        }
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
              let managed = sessions.removeValue(forKey: sid) else {
            throw AfterTalkMCPError.operationFailed("Could not open AFP volume for Linux FUSE mount.")
        }
        guard let volName = await managed.session.volumeName,
              let volID = await managed.session.currentVolumeID else {
            managed.noticeTask?.cancel()
            await managed.session.disconnect()
            throw AfterTalkMCPError.operationFailed("Could not open AFP volume for Linux FUSE mount.")
        }
        let client = await managed.session.afpClient
        let cfg = AFPFuseConfiguration(
            volumeID: volID,
            volumeName: volName,
            readOnly: readOnly,
            uid: UInt32(Glibc.getuid()),
            gid: UInt32(Glibc.getgid()),
            credentials: AFPFuseReconnectCredentials(
                username: managed.login.username,
                password: managed.login.password,
                isGuest: managed.login.isGuest,
                volumePassword: managed.login.volumePassword
            )
        )
        let fs = AFPFuseFileSystem(client: client, config: cfg)
        let fuseSession = FuseMountSession(mountPoint: resolvedMP, filesystem: fs, fsName: FuseMountSession.sourceName(host: managed.hostDescription, volume: volName))
        // One element once the volume is mounted, or the error that prevented it.
        let (mounted, mountedContinuation) = AsyncThrowingStream<Void, any Error>.makeStream()
        let task = Task<Void, Never> {
            do {
                try await fuseSession.mountAndRun { mountedContinuation.yield(()) }
                mountedContinuation.finish()
            } catch {
                mountedContinuation.finish(throwing: error)
            }
            await self.fuseMountEnded(at: resolvedMP, session: fuseSession)
        }
        fuseMounts[resolvedMP] = (fuseSession, client, volID, volName, managed.hostDescription, task)
        do {
            var outcome = mounted.makeAsyncIterator()
            guard try await outcome.next() != nil else {
                try Task.checkCancellation()
                throw AfterTalkMCPError.operationFailed("The volume was unmounted before the mount had finished.")
            }
        } catch {
            managed.noticeTask?.cancel()
            // When the caller gave up, `fusermount3` may still be running. The task then unmounts what it
            // mounted, and ends with `fuseMountEnded`, so nothing stays behind.
            task.cancel()
            await task.value
            throw error
        }
        return .object([
            "mount_point": .string(resolvedMP),
            "volume": .string(volName),
            "backend": .string("fuse3"),
            "mounted": .bool(true),
        ])
        #else
        // The extension logs in by itself and doesn't know the saved name.
        try await checkSavedServer(savedServer)
        let (request, login) = try finderMount(
            savedServer: savedServer, transport: transport, credentials: credentials, volume: volume, readOnly: readOnly
        )
        // The extension reads the passwords from the Keychain.
        let temporaryLogin = try AFPTemporaryMountLogin(
            serverKey: request.keychainKey,
            username: login.username,
            password: login.password,
            volumeName: volume ?? "",
            volumePassword: login.volumePassword,
            approval: request.approval
        )
        defer { temporaryLogin.restore() }
        var args = ["-F", "-t", "aft"]
        if readOnly {
            args.append(contentsOf: ["-o", "rdonly"])
        }
        args.append(contentsOf: [request.url.absoluteString, resolvedMP])
        let procRes = await Self.runMountTool("/sbin/mount", args: args)
        if !procRes.succeeded {
            throw AfterTalkMCPError.operationFailed("FSKit mount failed (exit \(procRes.exitCode)): \(procRes.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .object([
            "mount_point": .string(resolvedMP),
            "url": .string(request.url.absoluteString),
            "backend": .string("fskit"),
            "mounted": .bool(true),
            "output": .string(procRes.output),
        ])
        #endif
    }

    /// What the file system extension on macOS needs to mount a volume.
    func finderMount(
        savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool
    ) throws -> (request: AFPMountRequest, login: (username: String?, password: String?, volumePassword: String?)) {
        let (spec, saved) = try resolveAFPTargetSpec(savedServer: savedServer, transport: transport)
        try Self.requireStoredLogin(credentials, savedServer: saved)
        let login = try Self.afpLogin(credentials, savedServer: saved)
        if !login.isGuest, login.password?.isEmpty ?? true {
            // The extension then looks for a password in the Keychain itself.
            try MCPStoredSecrets.require(for: "the Keychain")
        }
        // Without a name the extension takes the first volume, and looks for a saved password under its name.
        let named = volume?.isEmpty == false ? volume : nil
        var volumePassword = credentials?.resolveVolumePassword(serverKey: saved?.key, volumeName: named)
        if named == nil, volumePassword != nil {
            throw AfterTalkMCPError.invalidArgument("Provide 'volume' together with a volume password.")
        }
        if named != nil, volumePassword == nil, let saved, !saved.volumePassword.isEmpty {
            volumePassword = saved.volumePassword
        }
        let (network, address) = try spec.resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface,
            defaultTransportType: configuration.defaultTransportType
        )
        let username = login.isGuest ? nil : login.username
        do {
            var request = try AFPMountRequest(
                network: network, address: address?.description, volumeName: volume ?? "", username: username,
                readOnly: readOnly
            )
            if credentials?.allowCleartextPassword == true { request.allowCleartextPassword() }
            return (request, (username, login.password, volumePassword))
        } catch let error as AFPMountRequest.Failure {
            throw AfterTalkMCPError.invalidArgument(error.localizedDescription)
        }
    }

    public func unmountVolume(mountPoint: String) async throws -> Value {
        let resolvedMP = URL(fileURLWithPath: try resolveLocalPath(mountPoint)).standardizedFileURL.path
        #if os(Linux)
        if let entry = fuseMounts.removeValue(forKey: resolvedMP) {
            let stopped: Result<Void, any Error>
            do {
                stopped = .success(try await entry.session.stopAsync())
            } catch {
                stopped = .failure(error)
            }
            entry.task.cancel()
            try? await entry.client.closeVolume(entry.volumeID)
            await entry.client.disconnect()
            try stopped.get()
            return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        }
        try await FuseMountSession.unmountAsync(mountPoint: resolvedMP)
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #else
        let procRes = await Self.runMountTool("/sbin/umount", args: [resolvedMP])
        if !procRes.succeeded {
            throw AfterTalkMCPError.operationFailed("Unmount failed (exit \(procRes.exitCode)): \(procRes.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #endif
    }

    #if os(Linux)
    /// Forgets a mount that failed, or that something else unmounted, and closes its AFP session.
    /// Does nothing after `unmount_volume`, which has already done both.
    private func fuseMountEnded(at mountPoint: String, session: FuseMountSession) async {
        guard let entry = fuseMounts[mountPoint], entry.session === session else { return }
        fuseMounts[mountPoint] = nil
        try? await entry.client.closeVolume(entry.volumeID)
        await entry.client.disconnect()
    }
    #endif

    #if !os(Linux)
    /// Runs `mount` or `umount` and returns what it printed, standard output first. No deadline: a
    /// slow server may take minutes to answer.
    private static func runMountTool(_ path: String, args: [String]) async -> (succeeded: Bool, exitCode: Int32, output: String) {
        let result = await SubprocessRunner.runAsync(executablePath: path, arguments: args, limits: .init(timeout: nil))
        return (result.succeeded, result.status, String(decoding: result.stdout + result.stderr, as: UTF8.self))
    }
    #endif
}
#endif
import AfterTalkClient
