// ActivityService.swift
// AfterTalkGUI
//
// The windows that show what the services do.

import SwiftImGui

/// A service with a window that shows what it does, such as "Time Activity".
@MainActor
protocol ActivityService: SettingsService {
    var activityWindow: ActivityWindow { get }

    /// Reads again what the window shows, just before it opens.
    func prepareActivityWindow(in app: AppState)

    /// What the window shows.
    func activityScreen(in app: AppState) -> any Screen
}

extension ActivityService {
    func prepareActivityWindow(in app: AppState) {}
}

/// The window of a service.
@MainActor
final class ActivityWindow {
    /// What AI assistants call the window, and the end of its ID.
    let name: String
    let title: String
    /// Other names that AI assistants can use to open and close it.
    let otherNames: [String]
    @State var isOpen = false

    init(name: String, title: String, otherNames: [String] = []) {
        self.name = name
        self.title = title
        self.otherNames = otherNames
    }

    var id: String { "###\(name)" }
    var titleAndID: String { title + id }
}

extension AppState {
    /// Opens the window of a service, or brings it to the front.
    func openActivityWindow(of service: any ActivityService) {
        service.prepareActivityWindow(in: self)
        service.activityWindow.isOpen = true
        SetWindowFocus.now(service.activityWindow.id)
    }

    /// The service whose window has this name.
    func activityService(named name: String) -> (any ActivityService)? {
        activityServices.first { $0.activityWindow.name == name || $0.activityWindow.otherNames.contains(name) }
    }
}
