// NetworkLinks.swift
// AfterTalkGUI
//
// The network interfaces and LocalTalk links AppleTalk runs over, and which of them to browse.

import AfterTalkClient
import AppleTalkCore
import Foundation
import Shared
import SwiftImGui

/// The AppleTalk control panel: found interfaces, enabled links and the user's choices, saved in `UserDefaults`.
@MainActor
final class NetworkLinks {
    private enum Key {
        static let accessMode = "AfterTalkGUI.NetworkAccessMode"
        static let defaultInterface = "AfterTalkGUI.DefaultInterface"
        static let offInterfaces = "AfterTalkGUI.OffInterfaces"
        static let localNode = "AfterTalkGUI.LocalNode"
        static let enableLToUDP = "AfterTalkGUI.EnableLToUDP"
        static let enableTashTalk = "AfterTalkGUI.EnableTashTalk"
        static let tashTalkDevice = "AfterTalkGUI.TashTalkDevice"
    }

    /// Active Ethernet interfaces, by BSD name.
    @State var interfaces: [String] = [] {
        didSet { interfaceItems = NetworkInterfaceDisplay.items(for: interfaces) }
    }
    /// `interfaces` with the names shown to the user.
    private(set) var interfaceItems: [NetworkInterfaceItem] = []
    @State var serialDevices: [SerialPortDevice] = []

    @State var accessMode: NetworkAccessMode = .automatic
    /// Ethernet interfaces that the user turned off, also while they are unplugged. All others are used, so
    /// that a new one needs no setting.
    var offInterfaces: Set<String> = []
    /// Used by everything that runs on a single interface.
    @State var defaultInterface: String = ""
    @State var enableLToUDP: Bool = true
    @State var enableTashTalk: Bool = false
    @State var tashTalkDevice: String = ""
    @State var useCustomTashTalkPath: Bool = false
    /// Node number as typed; see `isLocalNodeValid`.
    @State var localNode: String = "1"

    /// The user changed what is browsed or how.
    var onChange: ((_ scopeChanged: Bool) -> Void)?
    /// An interface came or went since the first look.
    var onInterfacesChanged: (() -> Void)?
    private var hasLookedForInterfaces = false

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let mode = (defaults.object(forKey: Key.accessMode) as? Int)
            .flatMap({ NetworkAccessMode(rawValue: Int32($0)) }) {
            accessMode = mode
        }
        defaultInterface = defaults.string(forKey: Key.defaultInterface) ?? ""
        offInterfaces = Set(defaults.strings(forKey: Key.offInterfaces) ?? [])
        if let node = defaults.string(forKey: Key.localNode), !node.isEmpty { localNode = node }
        if defaults.object(forKey: Key.enableLToUDP) != nil {
            enableLToUDP = defaults.bool(forKey: Key.enableLToUDP)
        }
        enableTashTalk = defaults.bool(forKey: Key.enableTashTalk)
        tashTalkDevice = defaults.string(forKey: Key.tashTalkDevice) ?? ""
    }

    func save() {
        defaults.set(Int(accessMode.rawValue), forKey: Key.accessMode)
        defaults.setStrings(offInterfaces.sorted(), forKey: Key.offInterfaces)
        if !defaultInterface.isEmpty { defaults.set(defaultInterface, forKey: Key.defaultInterface) }
        defaults.set(localNode, forKey: Key.localNode)
        defaults.set(enableLToUDP, forKey: Key.enableLToUDP)
        defaults.set(enableTashTalk, forKey: Key.enableTashTalk)
        defaults.set(tashTalkDevice, forKey: Key.tashTalkDevice)
    }

    // MARK: - Finding Links

    func refreshSerialDevices() {
        serialDevices = PlatformBridge.availableSerialDevices()
        if !useCustomTashTalkPath && tashTalkDevice.isEmpty, let first = serialDevices.first {
            tashTalkDevice = first.path
        }
    }

    func refreshInterfaces() { useInterfaces(PlatformBridge.activeEthernetInterfaces()) }

    /// Takes over a new list of Ethernet interfaces.
    func useInterfaces(_ found: [String]) {
        let hasChanged = hasLookedForInterfaces && interfaces != found
        hasLookedForInterfaces = true
        if interfaces != found { interfaces = found }
        if !interfaces.contains(defaultInterface) { defaultInterface = preferredInterface }
        if hasChanged { onInterfacesChanged?() }
    }

    /// The system's own interface if it is on, or else the first one that is.
    private var preferredInterface: String {
        let usable = browsedEthernetInterfaces
        return PlatformBridge.defaultEthernetInterface().flatMap { usable.contains($0) ? $0 : nil }
            ?? usable.first ?? interfaces.first ?? ""
    }

    /// Interface name of the TashTalk adapter, when it is on and has a device.
    var tashTalkInterface: String? {
        let device = tashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enableTashTalk, !device.isEmpty else { return nil }
        return TashTalkConstants.interfaceString(device: device)
    }

    /// Ethernet interfaces that are on.
    var browsedEthernetInterfaces: [String] {
        interfaces.filter { !$0.isEmpty && isOn($0) }
    }

    /// Whether AfterTalk uses this network, for everything from the Chooser to the services.
    func isOn(_ interface: String) -> Bool {
        guard canTurnOff(interface) else { return true }
        return Self.isLToUDP(interface) ? enableLToUDP : !offInterfaces.contains(interface)
    }

    /// Fails when `transport` needs a network that is off, for example for a server saved earlier.
    func checkIsOn(_ transport: ServerSelection.Transport) throws {
        guard let interface = transport.network.appleTalkInterface, !isOn(interface) else { return }
        throw StartProblem(
            "\(NetworkInterfaceDisplay.label(for: interface)) is off. Turn it on in Settings > Network to use this server."
        )
    }

    /// The network of a saved kind and interface. Without an interface, the one chosen here.
    /// - Throws: What is missing or can't be read, in words for the user.
    func link(typeName: String, interface: String?) throws -> any AppleTalkLink {
        var settings = AppleTalkLinkSettings(interface: interface, transport: typeName)
        if settings.interface == nil {
            switch settings.transport {
            case EtherTalkLink.typeName:
                guard !defaultInterface.isEmpty, defaultInterface != "(none)" else {
                    throw StartProblem("No Ethernet interface is available for this AppleTalk server.")
                }
                settings.interface = defaultInterface
            case TashTalkLink.typeName:
                guard let device = AppleTalkLinkSettings.given(tashTalkDevice) else {
                    throw StartProblem("Configure a TashTalk USB serial device in Settings > Network.")
                }
                settings.serialDevice = device
            default: break
            }
        }
        do { return try AppleTalkLinks.link(options: settings) } catch let error as AppleTalkLinkError {
            throw StartProblem(error.message)
        }
    }

    /// The browser's built-in network is the only way to its emulated Macs, so it is always on.
    func canTurnOff(_ interface: String) -> Bool { interface != "wasm0" }

    private static func isLToUDP(_ interface: String) -> Bool {
        interface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix)
    }

    /// The networks that AppleTalk is on for, which the services run on. AURP tunnels are not among them:
    /// they lead to other people's networks. A tunnel of the router reaches the services all the same.
    var enabledNetworks: [String] {
        browsedEthernetInterfaces + (enableLToUDP ? [LToUDPConstants.interfaceString()] : [])
            + (tashTalkInterface.map { [$0] } ?? [])
    }

    // MARK: - Changing Settings

    /// Turns one network on or off for the whole app.
    func setOn(_ interface: String, _ on: Bool) {
        guard canTurnOff(interface), isOn(interface) != on else { return }
        guard !Self.isLToUDP(interface) else { return setEnableLToUDP(on) }
        if on { offInterfaces.remove(interface) } else { offInterfaces.insert(interface) }
        if on || !browsedEthernetInterfaces.contains(defaultInterface) { defaultInterface = preferredInterface }
        save()
        onChange?(true)
    }

    func setAccessMode(_ mode: NetworkAccessMode) {
        guard accessMode != mode else { return }
        accessMode = mode
        save()
        onChange?(false)
    }

    func setEnableLToUDP(_ enabled: Bool) {
        guard enableLToUDP != enabled else { return }
        enableLToUDP = enabled
        save()
        onChange?(false)
    }

    func setEnableTashTalk(_ enabled: Bool) {
        guard enableTashTalk != enabled else { return }
        enableTashTalk = enabled
        if enabled && tashTalkDevice.isEmpty { refreshSerialDevices() }
        save()
        onChange?(false)
    }

    func setTashTalkDevice(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tashTalkDevice != trimmed else { return }
        tashTalkDevice = trimmed
        save()
        if enableTashTalk { onChange?(false) }
    }

    // MARK: - Local Node

    /// Node numbers 1 to 254 are for hosts; 0 and 255 are reserved (*Inside AppleTalk* 2nd Ed., chapter 4).
    var isLocalNodeValid: Bool { validLocalNode != nil }

    /// The chosen node number, or 1 while the field holds something else.
    var localNodeNumber: UInt8 { validLocalNode ?? 1 }

    private var validLocalNode: UInt8? {
        UInt8(localNode.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { (1...254).contains($0) ? $0 : nil }
    }

    /// Take digits typed in the Local Node field, and save them once they are a valid node number.
    func setLocalNode(_ text: String) {
        localNode = String(text.filter(\.isNumber).prefix(3))
        if isLocalNodeValid { save() }
    }
}
