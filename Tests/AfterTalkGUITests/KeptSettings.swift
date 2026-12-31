// KeptSettings.swift
// AfterTalkGUITests

import Foundation

/// Runs `body` and puts the app's saved settings back afterwards. Only one test at a time does this,
/// because all of them share the settings.
@MainActor
func keepingSettings(_ body: () async throws -> Void) async throws {
    while settingsAreTaken { try await Task.sleep(for: .milliseconds(5)) }
    settingsAreTaken = true
    let defaults = UserDefaults.standard
    let saved = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("AfterTalkGUI.") }
    defer {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("AfterTalkGUI.") && saved[key] == nil {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        settingsAreTaken = false
    }
    try await body()
}

@MainActor private var settingsAreTaken = false
