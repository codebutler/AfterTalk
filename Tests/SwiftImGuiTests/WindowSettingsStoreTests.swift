// WindowSettingsStoreTests.swift
// SwiftImGuiTests

import CImGui
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
@testable import SwiftImGui
import Testing

@MainActor
@Suite("Remembered positions of windows", .serialized)
struct WindowSettingsStoreTests {
    private func section(_ name: String, x: Int) -> String { "[Window][\(name)]\nPos=\(x),20\nSize=300,200\n\n" }

    /// A Dear ImGui context for one native window, with nothing remembered.
    private func makeContext() throws -> OpaquePointer {
        let previous = ImGui.GetCurrentContext()
        defer { ImGui.SetCurrentContext(previous) }
        let context = try #require(ImGui.CreateContext(nil))
        ImGui.SetCurrentContext(context)
        ImGui.GetIO().pointee.IniFilename = nil
        return context
    }

    private func move(_ name: String, to x: Int, in context: OpaquePointer) {
        let previous = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(context)
        let text = section(name, x: x)
        ImGui.LoadIniSettingsFromMemory(text, text.utf8.count)
        ImGui.SetCurrentContext(previous)
    }

    @Test("A window that closes later does not put back what it knew of another one")
    func keepsNewerSettings() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("windows-\(UUID().uuidString).ini")
        defer { try? FileManager.default.removeItem(at: file) }
        try (section("Map", x: 1) + section("Files", x: 1)).write(to: file, atomically: true, encoding: .utf8)

        let store = WindowSettingsStore(path: file.path)
        let early = try makeContext(), late = try makeContext()
        defer { for context in [early, late] { ImGui.DestroyContext(context) } }
        store.load(into: early)
        store.load(into: late)
        move("Files", to: 70, in: late)
        store.saveAndForget(late)
        move("Map", to: 50, in: early)
        store.saveAndForget(early)

        let reopened = WindowSettingsStore(path: file.path)
        #expect(reopened.sections["[Window][Files]"]?.contains("Pos=70,20") == true)
        #expect(reopened.sections["[Window][Map]"]?.contains("Pos=50,20") == true)
    }

    @Test("Two running copies of the app keep each other's settings")
    func twoCopies() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("windows-\(UUID().uuidString).ini")
        defer { try? FileManager.default.removeItem(at: file) }
        let stores = [WindowSettingsStore(path: file.path), WindowSettingsStore(path: file.path)]
        let contexts = [try makeContext(), try makeContext()]
        defer { for context in contexts { ImGui.DestroyContext(context) } }
        for (store, context) in zip(stores, contexts) { store.load(into: context) }
        move("Map", to: 50, in: contexts[0])
        stores[0].saveAndForget(contexts[0])
        move("Files", to: 70, in: contexts[1])
        stores[1].saveAndForget(contexts[1])

        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("Pos=50,20") && text.contains("Pos=70,20"))
    }
}
