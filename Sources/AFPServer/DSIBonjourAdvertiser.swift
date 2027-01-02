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
final class DSIBonjourAdvertiser: NSObject, NetServiceDelegate, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.dsibonjour")
    private var afpService: NetService?
    private var adiskService: NetService?
    private var advertisedName: String = ""
    private let lock = NSLock()

    func start(
        name: String,
        port: UInt16,
        timeMachineVolumes: [AFPTimeMachineVolumeTarget] = [],
        macAddress: String = ""
    ) {
        stop()
        lock.withLock {
            self.advertisedName = name
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let svc = NetService(domain: "local.", type: "_afpovertcp._tcp.", name: name, port: Int32(port))
            unsafe svc.delegate = self
            svc.schedule(in: .main, forMode: .common)
            svc.publish()
            self.lock.withLock {
                self.afpService = svc
            }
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
        let name = lock.withLock { advertisedName }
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
            let existing = lock.withLock { () -> NetService? in
                let s = adiskService
                adiskService = nil
                return s
            }
            if let existing {
                existing.stop()
                existing.remove(from: .main, forMode: .common)
                logger.info("Stopped Bonjour _adisk._tcp advertisement (no Time Machine volumes)")
            }
            return
        }

        let txtData = NetService.data(fromTXTRecord: txtDict)
        let current = lock.withLock { adiskService }
        if let current {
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
            lock.withLock {
                self.adiskService = adisk
            }
            logger.info("Advertising Bonjour _adisk._tcp '\(name)' on port \(AFPTimeMachineAdvertisement.port) (\(volumes.count) Time Machine volume(s))")
        }
    }

    func stop() {
        lock.withLock {
            advertisedName = ""
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let (afp, adisk) = self.lock.withLock { () -> (NetService?, NetService?) in
                let pair = (self.afpService, self.adiskService)
                self.afpService = nil
                self.adiskService = nil
                return pair
            }
            if let afp {
                afp.stop()
                afp.remove(from: .main, forMode: .common)
            }
            if let adisk {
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
