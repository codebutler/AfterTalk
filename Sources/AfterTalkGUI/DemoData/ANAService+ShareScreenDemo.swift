// ANAService+ShareScreenDemo.swift
// AfterTalkGUI
//
// Made-up displays and windows for screenshots, so that none of the real ones are shown.

import AppleNetworkAssistant

extension ANAService {
    /// Populate clean deterministic demo displays & windows for screenshot QA (no personal host windows leaked).
    func seedDemoShareScreenSources() {
        shareScreen.availableDisplays = [
            ANAHostDisplay(index: 1, name: "Main Display (2560×1440)", width: 2560, height: 1440, nativeID: "1", isPrimary: true),
            ANAHostDisplay(index: 2, name: "Studio Display (5120×2880)", width: 5120, height: 2880, nativeID: "2", x: 2560, y: 0, isPrimary: false),
        ]
        shareScreen.availableWindows = [
            ANAHostWindow(id: "401", windowID: 401, title: "Classic Mac Lab Slides", appName: "Keynote", x: 120, y: 80, width: 1280, height: 800, displayIndex: 1),
            ANAHostWindow(id: "402", windowID: 402, title: "Macintosh HD", appName: "Finder", x: 200, y: 120, width: 900, height: 640, displayIndex: 1),
            ANAHostWindow(id: "403", windowID: 403, title: "Inside AppleTalk Notes", appName: "TextEdit", x: 340, y: 160, width: 820, height: 600, displayIndex: 1),
        ]
        shareScreen.selectedDisplayIndex = 0
        shareScreen.selectedWindowIndex = 0
        shareScreen.capturePermissionGranted = true
        shareScreen.captureBackendName = "ScreenCaptureKit"
        shareScreen.isRefreshingSources = false
    }
}
