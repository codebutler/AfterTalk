// NetworkLinks.swift
// AfterTalkGUI
//
// The network interfaces and LocalTalk links AppleTalk runs over, and which of them to browse.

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
        static let browseScope = "AfterTalkGUI.BrowseScope"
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
    var browseScope: AppleTalkBrowseScope = .automatic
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

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let mode = (defaults.object(forKey: Key.accessMode) as? Int)
            .flatMap({ NetworkAccessMode(rawValue: Int32($0)) }) {
            accessMode = mode
        }
        defaultInterface = defaults.string(forKey: Key.defaultInterface) ?? ""
        browseScope = AppleTalkBrowseScope(persistedValue: defaults.string(forKey: Key.browseScope))
        if let node = defaults.string(forKey: Key.localNode), !node.isEmpty { localNode = node }
        if defaults.object(forKey: Key.enableLToUDP) != nil {
            enableLToUDP = defaults.bool(forKey: Key.enableLToUDP)
        }
        enableTashTalk = defaults.bool(forKey: Key.enableTashTalk)
        tashTalkDevice = defaults.string(forKey: Key.tashTalkDevice) ?? ""
    }

    func save() {
        defaults.set(Int(accessMode.rawValue), forKey: Key.accessMode)
        defaults.set(browseScope.persistedValue, forKey: Key.browseScope)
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
        if interfaces != found { interfaces = found }
        if !interfaces.contains(defaultInterface) {
            let systemDefault = PlatformBridge.defaultEthernetInterface().flatMap {
                interfaces.contains($0) ? $0 : nil
            }
            defaultInterface = systemDefault ?? interfaces.first ?? ""
        }
    }

    /// Interface name of the TashTalk adapter, when it is on and has a device.
    var tashTalkInterface: String? {
        let device = tashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enableTashTalk, !device.isEmpty else { return nil }
        return TashTalkConstants.interfaceString(device: device)
    }

    /// Ethernet interfaces in the browse scope.
    var browsedEthernetInterfaces: [String] {
        interfaces.filter { !$0.isEmpty && isBrowsed($0) }
    }

    func isBrowsed(_ interface: String) -> Bool {
        switch browseScope {
        case .automatic: true
        case .interfaces(let chosen): chosen.contains(interface)
        }
    }

    /// The networks that AppleTalk is on for, which the services run on. AURP tunnels are not among them:
    /// they lead to other people's networks. A tunnel of the router reaches the services all the same.
    var enabledNetworks: [String] {
        browsedEthernetInterfaces + (enableLToUDP ? [LToUDPConstants.interfaceString()] : [])
            + (tashTalkInterface.map { [$0] } ?? [])
    }

    // MARK: - Changing Settings

    func setBrowseScope(_ scope: AppleTalkBrowseScope, persist: Bool = true) {
        guard browseScope != scope else { return }
        browseScope = scope
        if case .interfaces(let chosen) = scope,
           let first = interfaces.first(where: chosen.contains) ?? chosen.min() {
            defaultInterface = first
        }
        if persist { save() }
        onChange?(true)
    }

    func setBrowsesAutomatically(_ automatic: Bool) {
        setBrowseScope(automatic ? .automatic : .interfaces(Set(interfaces.filter { !$0.isEmpty })))
    }

    func setBrowsed(_ interface: String, _ browsed: Bool) {
        var chosen = Set(browsedEthernetInterfaces)
        // Keep chosen interfaces that are unplugged right now.
        if case .interfaces(let saved) = browseScope { chosen = saved }
        if browsed {
            chosen.insert(interface)
        } else {
            chosen.remove(interface)
        }
        setBrowseScope(.interfaces(chosen))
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
