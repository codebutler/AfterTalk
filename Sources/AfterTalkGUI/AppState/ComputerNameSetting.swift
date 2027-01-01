// ComputerNameSetting.swift
// AfterTalkGUI

import AppleTalkCore
import Foundation
import SwiftImGui

/// The Computer Name in Settings > Network: the one name of all services. Saved only once the user has
/// chosen one, so that it otherwise follows the name that the system has for this computer.
@MainActor
final class ComputerNameSetting {
    private static let key = "AfterTalkGUI.ComputerName"

    /// Used while the user has not chosen a name.
    var systemName: String
    /// What the user typed, empty for `systemName`.
    @State private(set) var chosen: String

    /// Called when the name is another one.
    var onChange: () -> Void = {}

    private let defaults: UserDefaults

    init(systemName: String = ComputerName.system, defaults: UserDefaults = .standard) {
        self.systemName = systemName
        self.defaults = defaults
        chosen = defaults.string(forKey: Self.key) ?? ""
    }

    /// The name that services start with.
    var name: String {
        isBlank ? systemName : ComputerName.fitted(chosen)
    }

    private var isBlank: Bool { chosen.allSatisfy(\.isWhitespace) }

    /// - Parameter save: `false` for demo data.
    func choose(_ text: String, save: Bool = true) {
        let old = name
        chosen = text
        guard save else { return }
        if name != old { onChange() }
        if isBlank || name == systemName {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(text, forKey: Self.key)
        }
    }
}
