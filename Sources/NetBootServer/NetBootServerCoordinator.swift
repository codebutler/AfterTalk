// NetBootServerCoordinator.swift
// NetBootServer
//
// Starts and stops the servers that NetBoot needs, and keeps the accounts of its clients.

public import Foundation
import Logging
#if !os(WASI)
import AFPServer
import AFPSession
public import AppleTalkCore
public import Utilities

private let netbootLogger = Logger(label: "com.codebutler.aftertalk.netboot")

/// The AFP accounts of PowerPC NetBoot clients: one per computer, each opening only that
/// computer's own volume (and the read-only boot images).
///
/// A Mac OS 9 client logs in with the user name and password from DHCP tags `232`/`233` of its
/// own BSDP reply (`.LANDisk` `.afp_login @ 0x10002840`), so no login is shared between clients.
/// Passwords are set by the server: `FPChangePassword` is refused.
final class NetBootClientAccounts: AFPServerUserStore, Sendable {
    private struct Account {
        var user: AFPServerUser
        let volumeID: UInt16
        let directory: URL
    }

    private struct State {
        var accounts: [NetBootMACAddress: Account] = [:]
        var owners: [UInt16: NetBootMACAddress] = [:]
        /// Volume 1 is the shared boot images.
        var nextVolumeID: UInt16 = 2
    }

    private let state = Locked(State())

    func findUser(macRomanName: [UInt8]) async -> AFPServerUser? {
        let wanted = MacRomanCodec.decode(macRomanName) ?? String(decoding: macRomanName, as: UTF8.self)
        return state.withLock { state in
            state.accounts.values.first { MacRomanFastRelString.equal($0.user.username, wanted) }?.user
        }
    }

    func allUsers() async -> [AFPServerUser] {
        state.withLock { state in state.accounts.values.map(\.user) }
    }

    func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws {
        // kFPAccessDenied (-5000), *Inside AppleTalk* p. 13-112.
        throw AFPVolumeError(resultCode: -5000, message: "NetBoot client passwords are set by the server")
    }

    /// Access to a client volume: its owner may write, everyone else does not see it.
    /// `nil` for the other volumes, which keep their own rules.
    func access(volumeID: UInt16, username: String?, isGuest: Bool) -> AFPShareAccessLevel? {
        state.withLock { state in
            guard let owner = state.owners[volumeID] else { return nil }
            guard !isGuest, let username, let account = state.accounts[owner],
                  MacRomanFastRelString.equal(account.user.username, username) else {
                return .hidden
            }
            return .readWrite
        }
    }

    /// Add or update the account of `mac`. Returns its volume ID and whether the volume is new.
    func register(mac: NetBootMACAddress, user: AFPServerUser, directory: URL) -> (volumeID: UInt16, isNew: Bool) {
        state.withLock { state in
            if var existing = state.accounts[mac] {
                existing.user = user
                state.accounts[mac] = existing
                return (existing.volumeID, false)
            }
            var volumeID = state.nextVolumeID
            while volumeID < 2 || state.owners[volumeID] != nil {
                volumeID = volumeID == UInt16.max ? 2 : volumeID + 1
            }
            state.nextVolumeID = volumeID == UInt16.max ? 2 : volumeID + 1
            state.accounts[mac] = Account(user: user, volumeID: volumeID, directory: directory)
            state.owners[volumeID] = mac
            return (volumeID, true)
        }
    }

    /// Forget the clients whose folders are gone, returning their volume IDs.
    func removeDeletedClients() -> [UInt16] {
        state.withLock { state in
            let gone = state.accounts.filter { !FileManager.default.fileExists(atPath: $0.value.directory.path) }
            for (mac, account) in gone {
                state.accounts.removeValue(forKey: mac)
                state.owners.removeValue(forKey: account.volumeID)
            }
            return gone.map(\.value.volumeID)
        }
    }
}

/// Starts and stops everything that NetBoot needs.
///
/// For PowerPC Macs that is ``NetBootImageManager``, ``TFTPServer``, ``BSDPServer`` and a file server over
/// TCP. For an Apple IIgs or IIe it is ``A2BootServer`` with an AppleTalk file server (AFP 1.1/2.0, ProDOS
/// metadata, `HasConfigInfo`).
public actor NetBootServerCoordinator {
    public let configuration: NetBootServerConfiguration
    public let imageManager: NetBootImageManager

    private var tftpServer: TFTPServer?
    private var bsdpServer: BSDPServer?
    private var afpServer: AFPServerCore?
    private var afpTask: Task<Void, Never>?
    private var apple2Server: A2BootServers?
    private var apple2AFPServer: AFPServerCore?
    private var apple2AFPTask: Task<Void, Never>?
    private var discoveredImages: [NetBootImageSet] = []
    private var isRunning = false
    private var boundAFPPort: UInt16?

    private let networks: AppleTalkNetworks?
    private let onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)?
    private let onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)?
    private let onA2BootEvent: (@Sendable (A2BootServerEvent) async -> Void)?

    /// - Parameter networks: The AppleTalk networks for Apple II computers, all of this computer if `nil`.
    public init(
        configuration: NetBootServerConfiguration,
        networks: AppleTalkNetworks? = nil,
        onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)? = nil,
        onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)? = nil,
        onA2BootEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.imageManager = NetBootImageManager(
            imagesDirectory: configuration.imagesDirectory,
            clientsDirectory: configuration.clientsDirectory,
            defaultShadowSizeBytes: configuration.defaultShadowSizeBytes
        )
        self.networks = networks
        self.onTFTPEvent = onTFTPEvent
        self.onBSDPEvent = onBSDPEvent
        self.onA2BootEvent = onA2BootEvent
    }

    /// Detect the best non-loopback local IPv4 address for advertising NetBoot services.
    public static func detectDefaultServerIP() -> NetBootIPv4 {
        for ipStr in DSINetworkAddressHelper.localIPv4Addresses() {
            if let ip = NetBootIPv4(string: ipStr) {
                return ip
            }
        }
        return NetBootIPv4(127, 0, 0, 1)
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start enabled NetBoot subsystems (PowerPC TFTP/BSDP/AFP-TCP and/or Apple II `a2boot`
    /// + AppleTalk AFP 1.1/2.0), rolling back cleanly on any startup error.
    public func start() async throws -> NetBootServerSnapshot {
        if isRunning {
            return await snapshot()
        }
        guard !isStarting else {
            throw CancellationError()
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        // Validate Apple II AFP credential requirements before binding any sockets so misconfigured
        // non-guest or non-MacRoman setups fail fast rather than partially starting subsystems.
        try configuration.validateApple2AFPCredentials()

        let images = configuration.enablePowerPCNetBoot ? await imageManager.discoverImages() : []
        guard lifecycleGeneration == gen else { throw CancellationError() }
        self.discoveredImages = images

        var started = StartedServers()
        do {
            if configuration.enablePowerPCNetBoot {
                try await startPowerPC(images: images, into: &started)
            }
            if configuration.apple2.isEnabled {
                try await startApple2(into: &started)
            }
            guard lifecycleGeneration == gen else {
                throw CancellationError()
            }

            afpServer = started.afp
            afpTask = started.afpTask
            tftpServer = started.tftp
            bsdpServer = started.bsdp
            apple2Server = started.apple2
            apple2AFPServer = started.apple2AFP
            apple2AFPTask = started.apple2AFPTask
            isRunning = true

            return await snapshot()
        } catch {
            await started.stop()
            boundAFPPort = nil
            throw error
        }
    }

    /// What one call of ``start()`` has started so far.
    private struct StartedServers {
        var afp: AFPServerCore?
        var afpTask: Task<Void, Never>?
        var tftp: TFTPServer?
        var bsdp: BSDPServer?
        var apple2: A2BootServers?
        var apple2AFP: AFPServerCore?
        var apple2AFPTask: Task<Void, Never>?

        /// Stops everything again, the last one started first.
        func stop() async {
            await apple2AFP?.stop()
            apple2AFPTask?.cancel()
            await apple2?.stop()
            await bsdp?.stop()
            await tftp?.stop()
            await afp?.stop()
            afpTask?.cancel()
        }
    }

    // MARK: - Starting the PowerPC servers

    /// Starts the file server, TFTP and BSDP for PowerPC Macs, in this order.
    private func startPowerPC(images: [NetBootImageSet], into started: inout StartedServers) async throws {
        let clientsDirectory = imageManager.clientsDirectory
        try FileManager.default.createDirectory(at: clientsDirectory, withIntermediateDirectories: true)

        // Each client logs in with its own account and opens only its own folder, as a
        // volume of its own that is added when the client is first seen.
        let accounts = NetBootClientAccounts()
        var afpPort = configuration.afpPort
        if configuration.startAFPServer {
            let core = try await makeImageFileServer(clientsDirectory: clientsDirectory, accounts: accounts)
            let task = try await Self.run(core)
            afpPort = await core.boundTCPPort ?? configuration.afpPort
            boundAFPPort = afpPort
            started.afp = core
            started.afpTask = task
        }

        let tftp = TFTPServer(
            configuration: TFTPServerConfiguration(
                host: configuration.bindHost,
                port: configuration.tftpPort,
                rootDirectory: configuration.imagesDirectory,
                // Shadow images hold the clients' private data and are only shared over AFP.
                excludedDirectories: [clientsDirectory]
            ),
            onEvent: onTFTPEvent
        )
        _ = try await tftp.start()
        started.tftp = tftp

        let bsdp = makeBSDPServer(images: images, afpPort: afpPort, core: started.afp, accounts: accounts)
        _ = try await bsdp.start()
        started.bsdp = bsdp
    }

    /// The file server with the boot images, read-only, for the clients in `accounts`.
    private func makeImageFileServer(
        clientsDirectory: URL,
        accounts: NetBootClientAccounts
    ) async throws -> AFPServerCore {
        let roVol = LocalFilesystemVolume(
            name: configuration.sharedVolumeName,
            volumeID: 1,
            rootPath: configuration.imagesDirectory,
            readOnly: true,
            synthesizeDiskImageFinderInfo: true,
            // The clients folder sits in the images folder by default: its shadow
            // images hold what each client saved.
            privatePaths: [clientsDirectory.path]
        )

        let uams = ["Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange"]

        var afpConfig = AFPServerConfig(
            serverName: configuration.serverName,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: configuration.bindHost,
            tcpPort: configuration.afpPort,
            advertisedTCPAddresses: [configuration.serverIP.description],
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0"],
            supportedUAMs: uams,
            allowGuest: false,
            users: [],
            userStore: accounts
        )
        afpConfig.dynamicAccessResolver = { volumeID, _, username, isGuest in
            accounts.access(volumeID: volumeID, username: username, isGuest: isGuest)
        }
        // TCP normally leaves out unencrypted passwords, but the Mac OS 9 boot client has no
        // alternative: `Mac OS ROM` (0x1064DB) hardcodes "Cleartxt Passwrd" and `.LANDisk`
        // (`afp_login` @ 0x10002840) sends it to TCP port 548
        // (docs/reverse-engineering/07-netboot-slp.md). This server holds only the boot images.
        afpConfig.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: uams)
        afpConfig.volumeAccess[1] = AFPVolumeAccess(guestAllowed: false, guestReadOnly: true)

        return try await AFPServerCore(config: afpConfig, volumes: [roVol])
    }

    /// Runs `core` and returns its task once it listens.
    private static func run(_ core: AFPServerCore) async throws -> Task<Void, Never> {
        let startupError = Locked<(any Error)?>(nil)
        let task = Task {
            do {
                try await core.start()
            } catch {
                startupError.withLock { $0 = error }
                await core.stop()
            }
        }
        guard await core.waitUntilListening() else {
            await task.value
            throw startupError.withLock { $0 } ?? CancellationError()
        }
        return task
    }

    /// The server that tells a Mac which images there are and where its files are.
    private func makeBSDPServer(
        images: [NetBootImageSet],
        afpPort: UInt16,
        core: AFPServerCore?,
        accounts: NetBootClientAccounts
    ) -> BSDPServer {
        let allowedMACs = configuration.allowedClientMACs
        let provisioner = ShadowProvisioner(
            configuration: configuration,
            imageManager: imageManager,
            core: core,
            accounts: accounts
        )
        return BSDPServer(
            configuration: BSDPServerConfiguration(
                host: configuration.bindHost,
                port: configuration.bsdpPort,
                serverIP: configuration.serverIP,
                afpPort: afpPort,
                serverName: configuration.serverName,
                sharedVolumeName: configuration.sharedVolumeName,
                shadowVolumeName: configuration.shadowVolumeName,
                images: images.filter(\.isEnabled).map(\.advertisedImage),
                netBoot1: configuration.netBoot1
            ),
            shadowProvisioner: { [weak self] mac, advertised in
                guard allowedMACs.isEmpty || allowedMACs.contains(mac) else {
                    netbootLogger.notice("NetBoot client \(mac) is not in the list of computers that may start up")
                    return nil
                }
                // Look the image up now: `reloadImages()` may have added or changed it.
                let image = await self?.discoveredImages.first { $0.id == advertised.id }
                return await provisioner.reply(to: mac, image: image)
            },
            onEvent: onBSDPEvent
        )
    }

    /// Prepares the shadow image of a client, where the Mac writes while it runs from the network.
    private struct ShadowProvisioner: Sendable {
        let configuration: NetBootServerConfiguration
        let imageManager: NetBootImageManager
        /// The file server with the shadow images, `nil` when it is another computer.
        let core: AFPServerCore?
        let accounts: NetBootClientAccounts

        func reply(to mac: NetBootMACAddress, image: NetBootImageSet?) async -> NetBootShadowReplyInfo? {
            do {
                let allocation = try await imageManager.provisionShadowImage(forClientMAC: mac, image: image)
                guard let core else {
                    // The shadow images are on another AFP server, with the configured login.
                    return NetBootShadowReplyInfo(
                        sharedVolumeName: configuration.sharedVolumeName,
                        shadowVolumeName: configuration.shadowVolumeName,
                        shadowFileRelativePath: allocation.relativePath,
                        machineName: allocation.machineName,
                        afpUsername: configuration.effectiveAFPUsername,
                        afpPassword: configuration.effectiveAFPPassword
                    )
                }
                let volumeName = await NetBootServerCoordinator.publishClientVolume(
                    core: core,
                    accounts: accounts,
                    mac: mac,
                    allocation: allocation,
                    volumePrefix: configuration.shadowVolumeName
                )
                return NetBootShadowReplyInfo(
                    sharedVolumeName: configuration.sharedVolumeName,
                    shadowVolumeName: volumeName,
                    shadowFileRelativePath: allocation.fileURL.lastPathComponent,
                    machineName: allocation.machineName,
                    afpUsername: allocation.afpUsername,
                    afpPassword: allocation.afpPassword
                )
            } catch {
                netbootLogger.error("No NetBoot shadow image for \(mac): \(error.localizedDescription)")
                return nil
            }
        }
    }

    // MARK: - Starting the Apple II servers

    /// Starts the boot server for Apple II computers and, if it is on, the file server they start from.
    private func startApple2(into started: inout StartedServers) async throws {
        var a2Cfg = configuration.apple2
        if a2Cfg.bootDirectory == nil {
            a2Cfg.bootDirectory = configuration.imagesDirectory
        }
        let networks = networks ?? .all()
        let bootServers = A2BootServers(on: networks, configuration: a2Cfg, onEvent: onA2BootEvent)
        started.apple2 = bootServers
        try await bootServers.start()

        if a2Cfg.enableAppleTalkAFP {
            let core = try await makeApple2FileServer(a2Cfg, networks: networks)
            let task = try await Self.run(core)
            started.apple2AFP = core
            started.apple2AFPTask = task
        }
    }

    /// The AppleTalk file server with the Apple II startup volume.
    private func makeApple2FileServer(
        _ a2Cfg: A2BootConfiguration,
        networks: AppleTalkNetworks
    ) async throws -> AFPServerCore {
        let (volumeRoot, isReadOnly) = Self.resolveApple2AFPVolumeDirectory(a2Cfg, fallback: configuration.imagesDirectory)
        let a2VolName = String((a2Cfg.afpVolumeName.isEmpty ? A2BootConstants.defaultAFPVolumeName : a2Cfg.afpVolumeName).prefix(27))
        let a2Vol = LocalFilesystemVolume(
            name: a2VolName,
            volumeID: 1,
            rootPath: volumeRoot,
            readOnly: isReadOnly,
            // The disks of NetBoot Macs hold what their users saved.
            privatePaths: [imageManager.clientsDirectory.path]
        )
        let a2Credentials = configuration.resolvedApple2AFPCredentials
        if !a2Cfg.afpAllowGuest && a2Credentials == nil {
            throw NetBootConfigError.apple2AFPCredentialsRequired
        }

        // Unlike PowerPC BSDP NetBoot, Apple II NetBoot never registers the built-in
        // `netboot`/`netboot` fallback account. When `afpAllowGuest` is enabled with no
        // custom credentials, advertise strictly `"No User Authent"` (Inside AppleTalk
        // 2nd Ed. Ch. 13 p. 13-112).
        var users: [AFPServerUser] = []
        var uams: [String] = []
        if a2Cfg.afpAllowGuest {
            uams.append("No User Authent")
        }
        if let creds = a2Credentials {
            users.append(AFPServerUser(username: creds.username, password: creds.password))
            // Apple's File Server Log On V1.5 (in `ProDOS16 Image`) sends a "Cleartxt Passwrd"
            // password with its bytes in reverse order, so it can only log in with Randnum
            // Exchange, which it chooses when offered.
            uams += ["Randnum Exchange", "Cleartxt Passwrd"]
        }

        var a2AFPConfig = AFPServerConfig(
            serverName: a2Cfg.serverName,
            enableAppleTalk: true,
            enableTCP: false,
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
            supportedUAMs: uams,
            allowGuest: a2Cfg.afpAllowGuest,
            users: users
        )
        // Inside AppleTalk Ch. 13 pp. 13-98–13-99: mark volume with `HasConfigInfo` (0x01)
        // so Apple IIgs GS/OS & Workstation Card clients recognize it as the startup config volume.
        a2AFPConfig.volumeAccess[1] = Self.apple2VolumeAccess(a2Cfg)

        return try await AFPServerCore(config: a2AFPConfig, volumes: [a2Vol], networks: networks)
    }

    /// AFP volume of one client: `<prefix>-<mac>`, 27 bytes at most (*Inside AppleTalk* Ch. 13;
    /// `Mac OS ROM` `FUN_0020c788` clamps volume names in DHCP tags `238`/`239` to 27 bytes).
    static func clientVolumeName(prefix: String, mac: NetBootMACAddress) -> String {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? NetBootServerDefaults.shadowVolumeName : trimmed
        // 14 characters, a hyphen and 12 hex digits: 27 Mac Roman bytes.
        return "\(base.prefix(14))-\(mac.compactHex)"
    }

    /// Share the folder of one client as a volume only its own account opens, and register the
    /// account. Volumes of clients whose folders were deleted to make room are removed first.
    /// Returns the volume name.
    static func publishClientVolume(
        core: AFPServerCore,
        accounts: NetBootClientAccounts,
        mac: NetBootMACAddress,
        allocation: NetBootShadowAllocation,
        volumePrefix: String
    ) async -> String {
        for staleVolumeID in accounts.removeDeletedClients() {
            await core.removeVolume(volumeID: staleVolumeID)
        }
        let volumeName = clientVolumeName(prefix: volumePrefix, mac: mac)
        let user = AFPServerUser(
            username: allocation.afpUsername,
            password: allocation.afpPassword,
            canChangePassword: false
        )
        let (volumeID, isNew) = accounts.register(mac: mac, user: user, directory: allocation.clientDirectoryURL)
        if isNew {
            let volume = LocalFilesystemVolume(
                name: volumeName,
                volumeID: volumeID,
                rootPath: allocation.clientDirectoryURL,
                readOnly: false,
                synthesizeDiskImageFinderInfo: true,
                privatePaths: [
                    allocation.clientDirectoryURL
                        .appendingPathComponent(NetBootImageManager.clientLoginFileName).path,
                ]
            )
            await core.addVolume(volume, access: AFPVolumeAccess(guestAllowed: false, guestReadOnly: true))
        }
        return volumeName
    }

    /// Who may do what on the Apple II startup volume. Guests only read: every Apple II runs the programs on it,
    /// so whoever can change them controls those computers. The user with a password can write.
    static func apple2VolumeAccess(_ cfg: A2BootConfiguration) -> AFPVolumeAccess {
        AFPVolumeAccess(guestAllowed: cfg.afpAllowGuest, guestReadOnly: true, hasConfigInfo: true)
    }

    /// Folder of the Apple II startup volume. The boot folder itself is shared read-only,
    /// because it holds the boot images that other computers start up from.
    static func resolveApple2AFPVolumeDirectory(
        _ cfg: A2BootConfiguration,
        fallback: URL
    ) -> (url: URL, isReadOnly: Bool) {
        if let explicit = cfg.afpVolumeDirectory {
            return (explicit, false)
        }
        let base = cfg.bootDirectory ?? fallback
        let a2Files = base.appendingPathComponent("A2FILES", isDirectory: true)
        if (try? a2Files.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return (a2Files, false)
        }
        return (base, true)
    }

    /// Stop all running PowerPC and Apple II NetBoot subsystems gracefully.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        isRunning = false
        if let a2Core = apple2AFPServer {
            apple2AFPServer = nil
            await a2Core.stop()
        }
        apple2AFPTask?.cancel()
        apple2AFPTask = nil
        if let a2 = apple2Server {
            apple2Server = nil
            await a2.stop()
        }
        if let bsdp = bsdpServer {
            bsdpServer = nil
            await bsdp.stop()
        }
        if let tftp = tftpServer {
            tftpServer = nil
            await tftp.stop()
        }
        if let core = afpServer {
            afpServer = nil
            await core.stop()
        }
        afpTask?.cancel()
        afpTask = nil
        boundAFPPort = nil
    }

    /// Re-scan PowerPC `.nbi` images and Apple II `a2boot` files and push updates to live responders.
    public func reloadImages() async -> [NetBootImageSet] {
        let images = await imageManager.discoverImages()
        self.discoveredImages = images
        await bsdpServer?.updateImages(images.filter(\.isEnabled).map(\.advertisedImage))
        _ = await apple2Server?.reloadBootFiles()
        return images
    }

    /// Collect a unified live snapshot across PowerPC (TFTP/BSDP/AFP-TCP) and Apple II (`a2boot`/AFP-AT) subsystems.
    public func snapshot() async -> NetBootServerSnapshot {
        let tftpSnap = await tftpServer?.snapshot()
        let bsdpSnap = await bsdpServer?.snapshot()
        let afpSessions = await afpServer?.sessions() ?? []
        let a2AFPSessions = await apple2AFPServer?.sessions() ?? []
        let a2Snap = await apple2Server?.snapshot(
            afpRunning: apple2AFPServer != nil && isRunning,
            afpConnectedClients: a2AFPSessions.count
        )
        return NetBootServerSnapshot(
            isRunning: isRunning,
            serverIP: configuration.serverIP,
            images: discoveredImages,
            tftp: tftpSnap,
            bsdp: bsdpSnap,
            afpRunning: afpServer != nil && isRunning,
            afpPort: boundAFPPort,
            afpConnectedClients: afpSessions.count,
            apple2: a2Snap
        )
    }
}

#endif
