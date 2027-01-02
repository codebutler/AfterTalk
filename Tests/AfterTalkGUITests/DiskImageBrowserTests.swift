// DiskImageBrowserTests.swift
// AfterTalkGUITests

import AFPProtocol
import CImGui
import SwiftImGui
import Testing
import TestSupport
@testable import AfterTalkGUI
@testable import ClassicMacArchives

@MainActor
@Suite("Disk image windows")
struct DiskImageBrowserTests {
    /// The folder's items replace the shown ones while the icons are still being drawn.
    @Test("A double-click in the icon view opens a folder with fewer items")
    func opensSmallerFolder() throws {
        var image = HFSImageBuilder(volumeName: "Disk")
        let folder = image.addFolder("Folder", location: (h: 20, v: 20))
        image.addFile("Inside", in: folder, type: "TEXT", creator: "ttxt")
        image.addFile("One", type: "TEXT", creator: "ttxt")
        image.addFile("Two", type: "TEXT", creator: "ttxt")
        let session = DiskImageSession(
            volume: try HFSVolume.parse(image.build()), sourceName: "Disk.img", sourceLocation: "", isFromServer: false
        )
        #expect(session.viewMode == .icon)
        #expect(session.items.map(\.name) == ["Folder", "One", "Two"])

        HeadlessFrames.run {
            let folderIcon = ImVec2(55, 95)
            for isDown in [false, false, true, false, true, false] {
                HeadlessFrames.draw(pointer: folderIcon, isDown: isDown) {
                    DiskImageBrowserScreen(session: session, appState: nil)
                }
            }
        }
        #expect(session.pathComponents == ["Folder"])
        #expect(session.items.map(\.name) == ["Inside"])
    }
}
