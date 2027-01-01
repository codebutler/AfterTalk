// ServerAddressDraft.swift
// AfterTalkGUI
//
// What the user has typed in the Server Address window, and turning it into a server to connect to.

import Foundation
import SwiftImGui
import AppleTalkCore

/// Fields of the Server Address window. They keep their values between openings.
@MainActor
final class ServerAddressDraft {
    private static let transportDefaultsKey = "AfterTalkGUI.ServerAddressTransport"

    @State var isOpen: Bool = false
    /// Raw `ServerAddressTransport`.
    @State var transport: Int32 = ServerAddressTransport.tcp.rawValue
    @State var host: String = ""
    @State var port: String = "548"
    @State var interface: String = ""
    @State var appleTalk: String = ""
    @State var ltoUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var ltoUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var ltoUDPTarget: String = ""
    @State var aurpPeer: String = ""
    @State var aurpTarget: String = ""
    @State var tashTalkDevice: String = ""
    @State var useCustomTashTalkPath: Bool = false
    @State var tashTalkTarget: String = ""
    @State var error: String = ""
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.transportDefaultsKey) as? Int,
           let saved = ServerAddressTransport(rawValue: Int32(stored)) {
            transport = saved.rawValue
        }
    }

    var selectedTransport: ServerAddressTransport {
        ServerAddressTransport(rawValue: transport) ?? .tcp
    }

    func selectTransport(_ rawValue: Int32) {
        transport = rawValue
        error = ""
        defaults.set(Int(rawValue), forKey: Self.transportDefaultsKey)
    }

    /// Fill in the interface and serial device when they are unset or no longer available.
    func prepare(
        interfaces: [String], defaultInterface: String,
        serialDevices: [String], preferredSerialDevice: String
    ) {
        error = ""
        if interface.isEmpty || !interfaces.contains(interface) {
            interface = defaultInterface
        }
        if tashTalkDevice.isEmpty {
            tashTalkDevice = serialDevices.contains(preferredSerialDevice)
                ? preferredSerialDevice
                : (serialDevices.first ?? "")
        }
        useCustomTashTalkPath = false
    }

    func close() {
        error = ""
        isOpen = false
    }

    /// The server the fields describe, or `nil` while they are incomplete or wrong.
    func validatedSelection() -> ServerSelection? {
        switch selectedTransport {
        case .tcp:
            let trimmedHost = Self.trimmed(host)
            guard !trimmedHost.isEmpty, let portNumber = Self.port(port, default: 548) else { return nil }
            return ServerSelection(name: trimmedHost, transport: .tcp(host: trimmedHost, port: portNumber))

        case .appleTalk:
            guard !interface.isEmpty, interface != "(none)" else { return nil }
            return appleTalkSelection(appleTalk) { .etherTalk(interface: interface, address: $0) }

        case .ltoUDP:
            let group = Self.trimmed(ltoUDPGroup)
            guard !group.isEmpty,
                  let portNumber = Self.port(ltoUDPPort, default: LToUDPConstants.defaultPort) else { return nil }
            return appleTalkSelection(ltoUDPTarget) { .ltoUDP(group: group, port: portNumber, address: $0) }

        case .aurp:
            guard let peer = AURPConstants.parseSpec(aurpPeer) else { return nil }
            return appleTalkSelection(aurpTarget) {
                .aurp(peerHost: peer.peerHost, peerPort: peer.peerPort, localPort: peer.localPort, address: $0)
            }

        case .tashTalk:
            let rawDevice = Self.trimmed(tashTalkDevice)
            guard !rawDevice.isEmpty else { return nil }
            let device = TashTalkConstants.parseSpec(rawDevice) ?? rawDevice
            return appleTalkSelection(tashTalkTarget) { .tashTalk(device: device, address: $0) }
        }
    }

    /// Why `validatedSelection()` returns `nil`, for the user.
    func validationFailureMessage() -> String {
        let badAddress = "Enter a valid AppleTalk address (net.node.socket)."
        switch selectedTransport {
        case .tcp:
            return Self.trimmed(host).isEmpty
                ? "Enter a server name or IP address."
                : "Enter a valid TCP port (1-65535)."
        case .appleTalk:
            return interface.isEmpty || interface == "(none)" ? "No Ethernet interface is available." : badAddress
        case .ltoUDP:
            if Self.trimmed(ltoUDPGroup).isEmpty {
                return "Enter a multicast group address (e.g. 239.192.76.84)."
            }
            return Self.port(ltoUDPPort, default: LToUDPConstants.defaultPort) == nil
                ? "Enter a valid UDP port (1-65535)."
                : badAddress
        case .aurp:
            return AURPConstants.parseSpec(aurpPeer) == nil
                ? "Enter the host name or IP address of the remote router (optional :port)."
                : badAddress
        case .tashTalk:
            return Self.trimmed(tashTalkDevice).isEmpty
                ? "Select a TashTalk USB serial device or enter its device path."
                : badAddress
        }
    }

    private func appleTalkSelection(
        _ text: String, transport: (AppleTalkAddress) -> ServerSelection.Transport
    ) -> ServerSelection? {
        guard let address = try? PlatinumForm.parseAppleTalkAddress(text) else { return nil }
        return ServerSelection(
            name: "\(address.network).\(address.node).\(address.socket)",
            transport: transport(address)
        )
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An empty field means `defaultPort`. Returns `nil` for anything that is not 1 to 65535.
    private static func port(_ text: String, default defaultPort: UInt16) -> UInt16? {
        let text = trimmed(text)
        if text.isEmpty { return defaultPort }
        guard let number = UInt16(text), number > 0 else { return nil }
        return number
    }
}
