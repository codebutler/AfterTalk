// StandaloneMCPBackend+ANAScreen.swift
// AfterTalkMCP
//
// Live remote PNG screen capture (`ana_screenshot`) and opcode `0x20` remote
// mouse & keyboard input injection (`ana_input`) for Apple Network Assistant / ARD.

#if !os(WASI)
public import Foundation
public import MCP
import AppleNetworkAssistant

extension StandaloneMCPBackend {

    // MARK: - ANA Live Remote Screen Capture (`ana_screenshot`)

    public func anaScreenshot(_ request: ANAScreenshotRequest) async throws -> (payload: Value, pngData: Data) {
        let shouldPersist = request.keepSession || request.controlMode || (request.anaSessionID != nil && !request.anaSessionID!.isEmpty)
        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: shouldPersist
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let timeoutDur = MCPArgument.duration(seconds: request.timeoutSeconds, minimumMilliseconds: 500)
            let capture = try await coordinator.withExclusiveAccess(for: machineKey) {
                try await managed.session.captureScreenshot(
                    controlMode: request.controlMode ? .controlShared : .observe,
                    useTileProtocol: request.useTileProtocol,
                    timeout: timeoutDur,
                    maxWidth: request.maxWidth,
                    maxHeight: request.maxHeight,
                    keepObserving: shouldPersist,
                    requestRefresh: request.refresh
                )
            }
            if createdTemporary {
                await managed.session.disconnect()
            }

            let cursorX: Value = capture.cursorPosition.h == ANAConstants.hiddenCursorSentinel
                ? .null : .int(Int(capture.cursorPosition.h))
            let cursorY: Value = capture.cursorPosition.h == ANAConstants.hiddenCursorSentinel
                ? .null : .int(Int(capture.cursorPosition.v))

            let payload: Value = .object([
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                "control_mode": .bool(request.controlMode),
                "width": .int(capture.width),
                "height": .int(capture.height),
                "output_width": .int(capture.outputWidth),
                "output_height": .int(capture.outputHeight),
                "bit_depth": .int(Int(capture.bitDepth)),
                "complete": .bool(capture.isComplete),
                "frames_applied": .int(capture.framesApplied),
                "tiles_updated": .int(capture.tilesUpdated),
                "cursor_x": cursorX,
                "cursor_y": cursorY,
                "cursor_visible": .bool(capture.cursorVisible),
                "is_screen_locked": .bool(capture.isScreenLocked),
                "png_bytes": .int(capture.pngData.count),
            ])
            return (payload, capture.pngData)
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }

    // MARK: - ANA Remote Mouse & Keyboard Control (`ana_input`)

    public func anaInput(_ request: ANAInputRequest) async throws -> (payload: Value, pngData: Data?) {
        let lowerAction = request.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mods = try ANAAdbKeyMapper.parseModifiers(request.modifiers ?? [])
        let shouldPersist = request.keepSession || (request.anaSessionID != nil && !request.anaSessionID!.isEmpty)

        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: shouldPersist
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let (summaryFields, pngData): ([String: Value], Data?) = try await coordinator.withExclusiveAccess(for: machineKey) {
                let isObs = await managed.session.isObserving
                let curMode = await managed.session.screenControlMode
                if !isObs || curMode == .observe {
                    if isObs {
                        try? await managed.session.stopObserving()
                    }
                    _ = try await managed.session.startObserving(controlMode: .controlShared, useTileProtocol: nil)
                    try await managed.session.waitUntilControllable()
                }

                var details: [String: Value] = [
                    "action": .string(lowerAction),
                    "target": .string(managed.target),
                    "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                    "input_encrypted": .bool(managed.session.isInputEncrypted),
                ]

                switch lowerAction {
                case "move":
                    let px = try self.requireCoord(request.x, name: "x")
                    let py = try self.requireCoord(request.y, name: "y")
                    try await managed.session.sendMove(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "click":
                    let px = try self.requireCoord(request.x, name: "x")
                    let py = try self.requireCoord(request.y, name: "y")
                    try await managed.session.sendClick(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "double_click":
                    let px = try self.requireCoord(request.x, name: "x")
                    let py = try self.requireCoord(request.y, name: "y")
                    try await managed.session.sendDoubleClick(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "mouse_down":
                    let px = try self.requireCoord(request.x, name: "x")
                    let py = try self.requireCoord(request.y, name: "y")
                    try await managed.session.sendMouseEvent(
                        ANAMouseEvent(x: px, y: py, action: .buttonDown, buttonMask: 1, modifiers: mods)
                    )
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "mouse_up":
                    let px = try self.requireCoord(request.x, name: "x")
                    let py = try self.requireCoord(request.y, name: "y")
                    try await managed.session.sendMouseEvent(
                        ANAMouseEvent(x: px, y: py, action: .buttonUp, buttonMask: 0, modifiers: mods)
                    )
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "drag":
                    let sx = try self.requireCoord(request.x, name: "x")
                    let sy = try self.requireCoord(request.y, name: "y")
                    let dx = try self.requireCoord(request.toX, name: "to_x")
                    let dy = try self.requireCoord(request.toY, name: "to_y")
                    try await managed.session.sendDrag(
                        fromX: sx, fromY: sy, toX: dx, toY: dy,
                        steps: request.steps ?? 8, modifiers: mods
                    )
                    details["x"] = .int(Int(sx))
                    details["y"] = .int(Int(sy))
                    details["to_x"] = .int(Int(dx))
                    details["to_y"] = .int(Int(dy))

                case "key":
                    guard let key = request.key, !key.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'key' requires 'key' (e.g. 'return', 'tab', 'escape', 'o').")
                    }
                    let loc = ANAQuickDrawPoint(
                        x: Int16(clamping: request.x ?? 0),
                        y: Int16(clamping: request.y ?? 0)
                    )
                    let resolved = try await managed.session.sendKeyCombo(key: key, modifiers: mods, location: loc)
                    details["key"] = .string(key)
                    details["adb_key_code"] = .int(Int(resolved.virtualKeyCode))
                    details["mac_roman_char"] = .int(Int(resolved.macRomanChar))

                case "type":
                    guard let text = request.text, !text.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'type' requires non-empty 'text'.")
                    }
                    let loc = ANAQuickDrawPoint(
                        x: Int16(clamping: request.x ?? 0),
                        y: Int16(clamping: request.y ?? 0)
                    )
                    let count = try await managed.session.typeText(text, location: loc)
                    details["characters_typed"] = .int(count)

                default:
                    throw AfterTalkMCPError.invalidArgument(
                        "Unknown ANA input action '\(request.action)'. Expected move, click, double_click, mouse_down, mouse_up, drag, key, or type."
                    )
                }

                var capturedPNG: Data? = nil
                if request.captureScreenshot {
                    let settleMs = max(50, min(5000, request.settleMilliseconds ?? 250))
                    try? await Task.sleep(for: .milliseconds(settleMs))
                    let shot = try await managed.session.captureScreenshot(
                        controlMode: .controlShared,
                        timeout: MCPArgument.duration(seconds: request.timeoutSeconds, minimumMilliseconds: 500),
                        maxWidth: request.maxWidth,
                        maxHeight: request.maxHeight,
                        keepObserving: shouldPersist,
                        requestRefresh: true
                    )
                    capturedPNG = shot.pngData
                    details["screenshot_complete"] = .bool(shot.isComplete)
                    details["screenshot_width"] = .int(shot.width)
                    details["screenshot_height"] = .int(shot.height)
                    details["screenshot_output_width"] = .int(shot.outputWidth)
                    details["screenshot_output_height"] = .int(shot.outputHeight)
                    details["screenshot_png_bytes"] = .int(shot.pngData.count)
                }

                details["ok"] = .bool(true)
                return (details, capturedPNG)
            }

            if createdTemporary {
                await managed.session.disconnect()
            }
            return (.object(summaryFields), pngData)
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }

    private nonisolated func requireCoord(_ value: Int?, name: String) throws -> UInt16 {
        guard let value, value >= 0, value <= Int(UInt16.max) else {
            throw AfterTalkMCPError.invalidArgument("Coordinate '\(name)' must be an integer between 0 and 65535.")
        }
        return UInt16(value)
    }
}
#endif
