// LANPort.swift
// AppleTalkCore

#if !os(WASI)
public import Foundation
import Utilities

/// Ethernet frames of the local network, for IPv4 addresses that are not this computer's own.
///
/// MacIP uses one to give Macs addresses of the local network. Nothing here changes the network settings of the
/// computer, and frames are only sent from its own hardware address, which is what Wi-Fi access points let through.
public protocol LANPort: Sendable {
    /// Receive IPv4 packets for these addresses (host byte order) from now on. ARP packets and DHCP answers
    /// always arrive.
    func setAddresses(_ addresses: [UInt32]) async throws
    /// Send one whole Ethernet II frame without its check sequence.
    func send(_ frame: Data) async throws
    /// The frames that have arrived. Waits until there is at least one.
    /// - Throws: Once the port is closed or no longer works.
    func receive() async throws -> [Data]
    func close() async
}

/// Opens a ``LANPort`` on an interface.
public typealias LANPortOpener = @Sendable (_ interface: String) async throws -> any LANPort

public enum LANPortError: Error, LocalizedError, Equatable {
    case notPermitted
    case frameRefused

    public var errorDescription: String? {
        switch self {
        case .notPermitted:
            #if os(macOS)
            "MacIP can only connect directly to the network through the AfterTalk helper, or as an administrator (sudo)."
            #else
            "MacIP can only connect directly to the network as root (sudo)."
            #endif
        case .frameRefused:
            "Only ARP and IPv4 frames from this computer's own hardware address can be sent."
        }
    }
}

/// A ``LANPort`` that opens the interface itself, which takes the rights of an administrator.
public final class LocalLANPort: LANPort {
    /// EtherType numbers (RFC 826, RFC 894).
    public static let typeARP: UInt16 = 0x0806, typeIPv4: UInt16 = 0x0800
    /// An Ethernet frame without its check sequence: 14 bytes of header and up to 1500 of data (RFC 894).
    public static let frameLengths = 14...1514

    private let device: any IPv4FilteringDevice
    private let hardwareAddress: [UInt8]

    public convenience init(interface: String) throws {
        let hardwareAddress = try PlatformFactory.macAddress(for: interface)
        do {
            self.init(device: try PlatformFactory.openIPv4Device(interface: interface), hardwareAddress: hardwareAddress)
        } catch {
            guard !Self.isPermission(error) else { throw LANPortError.notPermitted }
            throw error
        }
    }

    public init(device: any IPv4FilteringDevice, hardwareAddress: [UInt8]) {
        self.device = device
        self.hardwareAddress = hardwareAddress
    }

    deinit { device.close() }

    private static func isPermission(_ error: any Error) -> Bool {
        #if os(Linux)
        if case AFPacketDevice.AFPacketError.socketCreationFailed(let code) = error { return [EPERM, EACCES].contains(code) }
        #elseif os(macOS)
        if case BPFDevice.BPFError.openFailed(let code) = error { return [EPERM, EACCES].contains(code) }
        #endif
        return false
    }

    /// See ``LANPort/setAddresses(_:)``.
    public func receive(for addresses: [UInt32]) throws {
        try device.setFilter(IPv4FrameFilter(addresses: addresses))
    }

    /// See ``LANPort/send(_:)``. Refuses what MacIP never sends, because on macOS the helper does this for
    /// other processes.
    public func write(_ frame: Data) throws {
        let header = [UInt8](frame.prefix(14))
        guard Self.frameLengths.contains(frame.count), Array(header[6..<12]) == hardwareAddress,
              [Self.typeARP, Self.typeIPv4].contains(UInt16(header[12]) << 8 | UInt16(header[13]))
        else { throw LANPortError.frameRefused }
        try device.writeFrame(frame)
    }

    public func closeNow() { device.close() }

    public func setAddresses(_ addresses: [UInt32]) async throws { try receive(for: addresses) }
    public func send(_ frame: Data) async throws { try write(frame) }
    public func close() async { closeNow() }

    public func receive() async throws -> [Data] {
        while true {
            let frames = try device.readFrames()
            if !frames.isEmpty { return frames }
            guard try await device.waitForFrames(until: nil) else {
                try await Task.sleep(for: .milliseconds(20))
                continue
            }
        }
    }
}
#endif
