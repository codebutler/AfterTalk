// DSIBonjourAdvertiser.swift
// AFPServer
//
// Announces the file server with Bonjour (macOS only).

#if os(macOS)
import Foundation
import Logging
import Utilities

/// Publishes `_afpovertcp._tcp.` and optional Time Machine `_adisk._tcp.` via Bonjour
/// (`NetService`) on macOS when TCP serving is active.
///
/// Per Apple's Time Machine Network Interface Specification and RFC 6763:
/// - `_afpovertcp._tcp.` advertises the actual DSI/TCP port (default `548`).
/// - `_adisk._tcp.` is published on discard port `9` with `sys=waMA=...,adVF=0x100` and
///   `dk<N>=adVN=...,adVF=0x81` TXT records whenever at least one shared volume is marked
///   as a Time Machine target, and unpublished immediately if all Time Machine volumes are
///   removed or toggled off.
///
/// Unchecked because `NetService` is not `Sendable`: both services are used only on the main queue.
final class DSIBonjourAdvertiser: NSObject, NetServiceDelegate, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.dsibonjour")
    private var afpService: NetService?
    private var adiskService: NetService?
    private let advertisedName = Locked("")

    func start(
        name: String,
        port: UInt16,
        timeMachineVolumes: [AFPTimeMachineVolumeTarget] = [],
        macAddress: String = ""
    ) {
        stop()
        advertisedName.withLock { $0 = name }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let svc = NetService(domain: "local.", type: "_afpovertcp._tcp.", name: name, port: Int32(port))
            unsafe svc.delegate = self
            svc.schedule(in: .main, forMode: .common)
            svc.publish()
            self.afpService = svc
            self.logger.info("Advertising Bonjour _afpovertcp._tcp '\(name)' on port \(port)")
            self.applyAdiskOnMain(name: name, volumes: timeMachineVolumes, macAddress: macAddress)
        }
    }

    /// Dynamically publish, update TXT records on, or unpublish `_adisk._tcp.` when the set
    /// of Time Machine target volumes changes while the AFP server is running.
    func updateTimeMachineVolumes(
        _ volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        let name = advertisedName.withLock { $0 }
        guard !name.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyAdiskOnMain(name: name, volumes: volumes, macAddress: macAddress)
        }
    }

    private func applyAdiskOnMain(
        name: String,
        volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        let txtDict = AFPTimeMachineAdvertisement.txtRecordDictionary(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: name
        )
        guard !txtDict.isEmpty else {
            // No Time Machine volumes active: stop any existing `_adisk._tcp.` advertisement.
            if let existing = adiskService {
                adiskService = nil
                existing.stop()
                existing.remove(from: .main, forMode: .common)
                logger.info("Stopped Bonjour _adisk._tcp advertisement (no Time Machine volumes)")
            }
            return
        }

        let txtData = NetService.data(fromTXTRecord: txtDict)
        if let current = adiskService {
            current.setTXTRecord(txtData)
            logger.info("Updated Bonjour _adisk._tcp '\(name)' TXT records (\(volumes.count) Time Machine volume(s))")
        } else {
            let adisk = NetService(
                domain: "local.",
                type: AFPTimeMachineAdvertisement.serviceType,
                name: name,
                port: Int32(AFPTimeMachineAdvertisement.port)
            )
            unsafe adisk.delegate = self
            adisk.setTXTRecord(txtData)
            adisk.schedule(in: .main, forMode: .common)
            adisk.publish()
            adiskService = adisk
            logger.info("Advertising Bonjour _adisk._tcp '\(name)' on port \(AFPTimeMachineAdvertisement.port) (\(volumes.count) Time Machine volume(s))")
        }
    }

    func stop() {
        advertisedName.withLock { $0 = "" }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let afp = self.afpService {
                self.afpService = nil
                afp.stop()
                afp.remove(from: .main, forMode: .common)
            }
            if let adisk = self.adiskService {
                self.adiskService = nil
                adisk.stop()
                adisk.remove(from: .main, forMode: .common)
            }
        }
    }

    func netServiceDidPublish(_ sender: NetService) {
        logger.debug("Bonjour published: \(sender.name).\(sender.type)\(sender.domain)")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        logger.warning("Bonjour publish failed for '\(sender.name)' (\(sender.type)): \(errorDict)")
    }
}

#endif
