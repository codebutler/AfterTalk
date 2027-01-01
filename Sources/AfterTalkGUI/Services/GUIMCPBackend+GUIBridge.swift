// GUIMCPBackend+GUIBridge.swift
// AfterTalkGUI
//
// Generic live Platinum GUI inspection (`gui_get_state`), action dispatch
// (`gui_dispatch`), and Metal/SDL Retina window screenshot capture (`gui_screenshot`).

import Foundation
import MCP
import AfterTalkMCP
import SwiftImGui
import Utilities

extension GUIMCPBackend {

    func guiGetState(path: String?) async throws -> Value {
        let root = await MainActor.run { [weak appState] () -> Value in
            guard let appState else { return .object(["gui_attached": .bool(false)]) }
            return GUIStateTree(app: appState).value
        }
        guard let sliced = MCPValueCodec.slice(root, path: path) else {
            throw AfterTalkMCPError.invalidArgument("GUI state path '\(path ?? "")' not found.")
        }
        return sliced
    }

    func guiDispatch(action: String, params: [String: Value]?) async throws -> Value {
        let p = params ?? [:]
        return try await MainActor.run { [weak appState] () -> Value in
            guard let appState else {
                throw AfterTalkMCPError.guiNotAttached
            }
            return try GUIActions(appState, action: action, params: p).run()
        }
    }

    func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data) {
        if let windowID, !windowID.isEmpty {
            try await MainActor.run { [weak appState] in
                guard let appState else { return }
                try GUIActions(appState).focusWindow(windowID)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        let folder = try PrivateTemporaryFolder.make(prefix: "aftertalk-mcp-shot-")
        defer { try? FileManager.default.removeItem(at: folder) }
        let tempURL = folder.appendingPathComponent("screenshot.png", isDirectory: false)

        let focusedOnly = (windowID != nil && !windowID!.isEmpty)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                Application.requestSnapshot(to: tempURL, focusedOnly: focusedOnly) {
                    cont.resume()
                }
            }
        }
        guard let data = try? Data(contentsOf: tempURL), !data.isEmpty else {
            throw AfterTalkMCPError.operationFailed("Could not capture GUI screenshot.")
        }
        return (
            .object([
                "window_id": windowID.map { .string($0) } ?? .string("all"),
                "bytes": .int(data.count),
                "mime_type": .string("image/png"),
            ]),
            data
        )
    }
}
