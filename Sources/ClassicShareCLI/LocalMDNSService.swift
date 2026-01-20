// LocalMDNSService.swift
// ClassicShareCLI
//
// Registers mDNS services locally (visible only to this machine, not advertised on network)

#if os(macOS)
import dnssd
import Foundation
import Logging

/// Registers a service via mDNS that is only visible to the local machine.
/// Uses kDNSServiceInterfaceIndexLocalOnly to prevent network advertisement.
public final class LocalMDNSService: @unchecked Sendable {
    private let logger = Logger(label: "com.classicshare.mdns")
    private var serviceRef: DNSServiceRef?
    private var dispatchSource: DispatchSourceRead?

    private let name: String
    private let type: String
    private let port: UInt16
    private let txtRecord: [String: String]

    /// Initialize a local-only mDNS service
    /// - Parameters:
    ///   - name: Service name (e.g., "Mac7")
    ///   - type: Service type (e.g., "_webdav._tcp")
    ///   - port: Port number
    ///   - txtRecord: Optional TXT record key-value pairs
    public init(name: String, type: String, port: UInt16, txtRecord: [String: String] = [:]) {
        self.name = name
        self.type = type
        self.port = port
        self.txtRecord = txtRecord
    }

    deinit {
        stop()
    }

    /// Start advertising the service (local-only)
    public func start() throws {
        guard serviceRef == nil else {
            logger.warning("Service already started")
            return
        }

        // Build TXT record data
        let txtData = buildTXTRecord(txtRecord)

        var ref: DNSServiceRef?
        let error: DNSServiceErrorType

        if txtData.isEmpty {
            error = DNSServiceRegister(
                &ref,
                0,  // flags
                UInt32(bitPattern: -1),  // kDNSServiceInterfaceIndexLocalOnly
                name,
                type,
                nil,  // domain (default)
                nil,  // host (default)
                port.bigEndian,
                0,    // txtLen
                nil,  // txtRecord
                nil,  // callback
                nil   // context
            )
        } else {
            error = txtData.withUnsafeBytes { buffer in
                DNSServiceRegister(
                    &ref,
                    0,  // flags
                    UInt32(bitPattern: -1),  // kDNSServiceInterfaceIndexLocalOnly
                    name,
                    type,
                    nil,  // domain (default)
                    nil,  // host (default)
                    port.bigEndian,
                    UInt16(buffer.count),
                    buffer.baseAddress,
                    nil,  // callback
                    nil   // context
                )
            }
        }

        guard error == kDNSServiceErr_NoError, let serviceRef = ref else {
            throw LocalMDNSError.registrationFailed(error)
        }

        self.serviceRef = serviceRef

        // Set up dispatch source to process DNS-SD events
        let fd = DNSServiceRefSockFD(serviceRef)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [weak self] in
            guard let self = self, let ref = self.serviceRef else { return }
            DNSServiceProcessResult(ref)
        }
        source.resume()
        self.dispatchSource = source

        logger.info("Registered local mDNS service: \(name) (\(type)) on port \(port)")
    }

    /// Stop advertising the service
    public func stop() {
        dispatchSource?.cancel()
        dispatchSource = nil

        if let ref = serviceRef {
            DNSServiceRefDeallocate(ref)
            serviceRef = nil
            logger.info("Stopped mDNS service: \(name)")
        }
    }

    /// Build DNS-SD TXT record data from dictionary
    private func buildTXTRecord(_ dict: [String: String]) -> Data {
        var data = Data()
        for (key, value) in dict {
            let entry = "\(key)=\(value)"
            if let entryData = entry.data(using: .utf8), entryData.count <= 255 {
                data.append(UInt8(entryData.count))
                data.append(entryData)
            }
        }
        return data
    }
}

public enum LocalMDNSError: Error, CustomStringConvertible {
    case registrationFailed(DNSServiceErrorType)

    public var description: String {
        switch self {
        case .registrationFailed(let code):
            return "mDNS registration failed with error code: \(code)"
        }
    }
}

#else
// Stub for Linux and other non-macOS platforms
public final class LocalMDNSService: @unchecked Sendable {
    public init(name: String, type: String, port: UInt16, txtRecord: [String: String] = [:]) {}
    public func start() throws {
        print("Warning: Local mDNS not available on this platform")
    }
    public func stop() {}
}

public enum LocalMDNSError: Error {
    case notSupported
}
#endif
