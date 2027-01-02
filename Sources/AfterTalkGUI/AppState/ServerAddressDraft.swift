// ServerAddressDraft.swift
// AfterTalkGUI
//
// What the user has typed in the Server Address window.

import Foundation
import SwiftImGui

/// The fields of the Server Address window, for each way to reach a server.
@MainActor
final class ServerAddressDraft {
    private static let transportDefaultsKey = "AfterTalkGUI.ServerAddressTransport"

    let tcp = TCPAddressForm()
    let etherTalk = EtherTalkAddressForm()
    let ltoUDP = LToUDPAddressForm()
    let aurp = AURPAddressForm()
    let tashTalk = TashTalkAddressForm()
    /// In the order of the menu. The choice is saved as the position here.
    private(set) lazy var forms: [any ServerAddressForm] = [tcp, etherTalk, ltoUDP, aurp, tashTalk]

    @State var isOpen: Bool = false
    /// A position in `forms`.
    @State private(set) var choice: Int32 = 0
    @State var error: String = ""
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.transportDefaultsKey) as? Int, forms.indices.contains(stored) {
            choice = Int32(stored)
        }
    }

    var form: any ServerAddressForm { forms[Int(choice)] }

    func choose(_ index: Int32) {
        guard forms.indices.contains(Int(index)) else { return }
        choice = index
        error = ""
        defaults.set(Int(index), forKey: Self.transportDefaultsKey)
    }

    /// Fills in the interface and serial device when they are unset or no longer available.
    func update(from links: NetworkLinks) {
        for form in forms { form.update(from: links) }
    }

    /// Gets the fields ready for the window to open.
    func prepare(from links: NetworkLinks) {
        error = ""
        tashTalk.useCustomPath = false
        update(from: links)
    }

    func close() {
        error = ""
        isOpen = false
    }
}
