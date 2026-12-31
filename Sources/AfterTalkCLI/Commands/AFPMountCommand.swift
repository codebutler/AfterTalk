// AFPMountCommand.swift
// AfterTalkCLI
//
// Mounts a Classic Mac AFP volume onto a local directory using pure-Swift Linux FUSE 3.

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import AFPSession
import AFPFuse
import Shared
import Utilities
import AppleTalkCore

#if os(Linux)
import Glibc
#endif

struct AFPMountCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mount",
        abstract: "Mount an AFP volume via FUSE (Linux)"
    )

    @OptionGroup var parent: AFPCommand

    @Argument(help: "Local directory where the AFP volume will be mounted")
    var mountPoint: String

    @Option(
        name: [.customShort("H"), .long],
        help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
    )
    var host: String

    @OptionGroup var connection: AFPConnectionOptions
    @OptionGroup var login: AFPLoginOptions

    @Option(name: .shortAndLong, help: "Volume name to mount (auto-selected if server has only one)")
    var volume: String?

    @Flag(name: .long, help: "Send the login password unencrypted if the server accepts nothing else. Anyone on the network could read it")
    var allowCleartextPassword: Bool = false

    @Flag(name: .long, help: "Mount volume read-only")
    var readOnly: Bool = false

    @Flag(name: .long, help: "Allow other local users to access the mount (requires user_allow_other in /etc/fuse.conf)")
    var allowOther: Bool = false

    func run() async throws {
        #if !os(Linux)
        print("FUSE mounting (`aft afp mount`) is supported on Linux.")
        print("On macOS, mount natively via FSKit:")
        print("  mount -F -t aft \"aft://\(login.user ?? "guest")@\(host):\(connection.port)/\(volume ?? "")\" \(mountPoint)")
        throw ExitCode(1)
        #else
        parent.root.globalOptions.configureLogging()

        let fuseEnv = FuseMountSession.probeEnvironment()
        guard fuseEnv.fusermountPath != nil else {
            throw FuseMountError.fusermountNotFound
        }
        guard fuseEnv.fuseDeviceExists else {
            throw FuseMountError.fuseDeviceUnavailable("/dev/fuse does not exist (load the fuse kernel module)")
        }
        guard fuseEnv.fuseDeviceAccessible else {
            throw FuseMountError.fuseDeviceUnavailable("/dev/fuse is not readable/writable (check fuse group permissions)")
        }

        let resolvedMountPoint = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedMountPoint, isDirectory: &isDir), isDir.boolValue else {
            throw FuseMountError.mountPointInvalid(resolvedMountPoint)
        }

        let (_, afpTransport) = try connection.makeTransport(host: host, options: parent.root.globalOptions)
        let client = AFPClient(transport: afpTransport)
        if readOnly {
            await client.setReadOnly(true)
        }

        print("Connecting to \(host)...")
        try await client.connect()

        let effectiveGuest = login.guest || login.user == nil
        var authUsername = ""
        var authPassword = ""

        do {
            if effectiveGuest {
                try await client.loginGuest()
            } else if let username = login.user {
                guard let password = try await login.password() else {
                    await client.disconnect()
                    return
                }
                authUsername = username
                authPassword = password
                try await explainingCleartextRefusal(repeatWith: "--allow-cleartext-password") {
                    try await client.login(
                        username: username,
                        password: password,
                        allowCleartext: allowCleartextPassword
                    )
                }
            }

            let volumes = try await client.getVolumes()
            guard !volumes.isEmpty else {
                print("No volumes available on server.")
                await client.disconnect()
                throw ExitCode(1)
            }

            let selectedVolumeName: String
            if let requested = volume {
                guard volumes.contains(where: { $0.name == requested }) else {
                    print("Volume not found: \(requested)")
                    print("Available volumes: \(volumes.map { $0.name.sanitizedForDisplay() }.joined(separator: ", "))")
                    await client.disconnect()
                    throw ExitCode(1)
                }
                selectedVolumeName = requested
            } else if volumes.count == 1 {
                selectedVolumeName = volumes[0].name
            } else {
                print("Multiple volumes available. Specify one with --volume:")
                for v in volumes {
                    print("  \(v.name.sanitizedForDisplay())\(v.hasPassword ? " (password protected)" : "")")
                }
                await client.disconnect()
                throw ExitCode(1)
            }

            let needsVolumePassword = volumes.first { $0.name == selectedVolumeName }?.hasPassword ?? false
            let volumeLoginPassword = try await AFPVolumePassword.resolve(ifNeeded: needsVolumePassword)
            let volID = try await client.openVolume(name: selectedVolumeName, password: volumeLoginPassword)
            let reconnectCreds = AFPFuseReconnectCredentials(
                username: authUsername,
                password: authPassword,
                isGuest: effectiveGuest,
                volumePassword: volumeLoginPassword
            )
            let config = AFPFuseConfiguration(
                volumeID: volID,
                volumeName: selectedVolumeName,
                readOnly: readOnly,
                uid: UInt32(Glibc.getuid()),
                gid: UInt32(Glibc.getgid()),
                credentials: reconnectCreds
            )
            let fs = AFPFuseFileSystem(client: client, config: config)
            let sourceName = "aft://\(host)/\(selectedVolumeName)"
            let session = FuseMountSession(
                mountPoint: resolvedMountPoint,
                filesystem: fs,
                fsName: sourceName,
                allowOther: allowOther
            )

            // Install SIGINT/SIGTERM handlers to cleanly unmount
            let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            sigintSource.setEventHandler { try? session.stop() }  // `mountAndRun` reports a failure.
            sigtermSource.setEventHandler { try? session.stop() }
            sigintSource.resume()
            sigtermSource.resume()
            defer {
                sigintSource.cancel()
                sigtermSource.cancel()
            }

            try await CLIServerTelemetry.withHeartbeat {
                try await session.mountAndRun {
                    print("Mounted \"\(selectedVolumeName.sanitizedForDisplay())\" at \(resolvedMountPoint)\(readOnly ? " (read-only)" : "").")
                    print("Press Ctrl+C or run `fusermount3 -u \(resolvedMountPoint)` to unmount.")
                    fflush(nil)
                }
            }
            let activeVolID = await fs.activeVolumeID
            try? await client.closeVolume(activeVolID)
            await client.disconnect()
            print("Unmounted \(resolvedMountPoint).")
        } catch {
            await client.disconnect()
            throw error
        }
        #endif
    }
}
