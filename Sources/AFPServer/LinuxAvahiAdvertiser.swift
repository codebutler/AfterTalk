// LinuxAvahiAdvertiser.swift
// AFPServer
//
// Announces the file server through Avahi (Linux only).

#if os(Linux)
import Foundation
import Glibc
import Logging
import Utilities

/// Best-effort Linux Avahi (`avahi-publish-service`) advertiser for `_afpovertcp._tcp` and
/// `_adisk._tcp` when `enableTCP && enableBonjour` is enabled on Linux.
///
/// Spawns `avahi-publish-service` on a dedicated non-cooperative serial `DispatchQueue` only if
/// the binary is installed; silently no-ops on hosts without Avahi (e.g. minimal containers/CI).
/// All `Process` instances are created, stored, and terminated exclusively on `queue` to satisfy
/// Swift 6.2 strict region isolation (`#RegionIsolation`).
final class LinuxAvahiAdvertiser: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.avahi")
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.avahi", qos: .utility)
    private let lock = PlatformLock()
    private var afpProcess: Process?
    private var adiskProcess: Process?
    private var serviceName: String = ""

    func start(
        name: String,
        port: UInt16,
        timeMachineVolumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        endOnQueue()
        guard let binary = Self.findAvahiPublishBinary() else {
            logger.debug("avahi-publish-service not found; skipping Linux mDNS advertisement")
            return
        }
        lock.withLock {
            self.serviceName = name
        }
        queue.async { [weak self] in
            guard let self else { return }
            let proc = Self.spawn(
                binary: binary,
                arguments: AFPTimeMachineAdvertisement.avahiPublishArguments(
                    name: name,
                    serviceType: "_afpovertcp._tcp",
                    port: port
                )
            )
            self.afpProcess = proc
            if proc != nil {
                self.logger.info("Advertising Avahi _afpovertcp._tcp '\(name)' on port \(port)")
            }
            self.publishAdiskOnQueue(binary: binary, name: name, volumes: timeMachineVolumes, macAddress: macAddress)
        }
    }

    func updateTimeMachineVolumes(
        _ volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        guard let binary = Self.findAvahiPublishBinary() else { return }
        let name = lock.withLock { serviceName }
        guard !name.isEmpty else { return }
        queue.async { [weak self] in
            self?.publishAdiskOnQueue(binary: binary, name: name, volumes: volumes, macAddress: macAddress)
        }
    }

    /// Ends the advertisement. Returns once both programs were told to end, so that they don't
    /// outlive a server program that exits right after.
    func stop() async {
        await withCheckedContinuation { continuation in
            endOnQueue { continuation.resume() }
        }
    }

    /// The block holds `self`: the server lets go of the advertiser as soon as it has stopped it,
    /// and the programs would stay behind if nobody were left to end them.
    private func endOnQueue(then completion: @escaping @Sendable () -> Void = {}) {
        lock.withLock {
            serviceName = ""
        }
        queue.async {
            if let afp = self.afpProcess {
                self.afpProcess = nil
                Self.end(afp)
            }
            if let adisk = self.adiskProcess {
                self.adiskProcess = nil
                Self.end(adisk)
            }
            completion()
        }
    }

    /// SIGKILL, as the program inherits an ignored SIGTERM from `aft`, which handles that signal itself. The Avahi
    /// daemon withdraws the service when its publisher disconnects.
    private static func end(_ process: Process) {
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
    }

    private func publishAdiskOnQueue(
        binary: String,
        name: String,
        volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        if let old = adiskProcess {
            adiskProcess = nil
            Self.end(old)
        }

        let txtPairs = AFPTimeMachineAdvertisement.txtRecords(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: name
        )
        guard !txtPairs.isEmpty else { return }

        let args = AFPTimeMachineAdvertisement.avahiPublishArguments(
            name: name,
            serviceType: "_adisk._tcp",
            port: AFPTimeMachineAdvertisement.port,
            txtRecords: txtPairs
        )
        let proc = Self.spawn(binary: binary, arguments: args)
        adiskProcess = proc
        if proc != nil {
            logger.info("Advertising Avahi _adisk._tcp '\(name)' (\(volumes.count) Time Machine volume(s))")
        }
    }

    private static func findAvahiPublishBinary() -> String? {
        for path in ["/usr/bin/avahi-publish-service", "/usr/local/bin/avahi-publish-service"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func spawn(binary: String, arguments: [String]) -> Process? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            return proc
        } catch {
            return nil
        }
    }
}

#endif
