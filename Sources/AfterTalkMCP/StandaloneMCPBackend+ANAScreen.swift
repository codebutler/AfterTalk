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
        return try await withANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: shouldPersist
        ) { managed in
            let timeoutDur = MCPArgument.duration(seconds: request.timeoutSeconds, minimumMilliseconds: 500)
            let capture = try await managed.session.captureScreenshot(
                controlMode: request.controlMode ? .controlShared : .observe,
                useTileProtocol: request.useTileProtocol,
                timeout: timeoutDur,
                maxWidth: request.maxWidth,
                maxHeight: request.maxHeight,
                keepObserving: shouldPersist,
                requestRefresh: request.refresh
            )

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
        }
    }

    // MARK: - ANA Remote Mouse & Keyboard Control (`ana_input`)

    public func anaInput(_ request: ANAInputRequest) async throws -> (payload: Value, pngData: Data?) {
        let lowerAction = request.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mods = try ANAAdbKeyMapper.parseModifiers(request.modifiers ?? [])
        let shouldPersist = request.keepSession || (request.anaSessionID != nil && !request.anaSessionID!.isEmpty)

        return try await withANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: shouldPersist
        ) { managed in
            try await Self.takeControl(of: managed.session)
            var details: [String: Value] = [
                "action": .string(lowerAction),
                "target": .string(managed.target),
                "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                "input_encrypted": .bool(managed.session.isInputEncrypted),
            ]
            let sent = switch lowerAction {
            case "move", "click", "double_click", "mouse_down", "mouse_up", "drag":
                try await Self.sendMouse(lowerAction, request, modifiers: mods, to: managed.session)
            case "key", "type":
                try await Self.sendKeys(lowerAction, request, modifiers: mods, to: managed.session)
            default:
                throw AfterTalkMCPError.invalidArgument(
                    "Unknown ANA input action '\(request.action)'. Expected move, click, double_click, mouse_down, mouse_up, drag, key, or type."
                )
            }
            details.merge(sent) { _, new in new }

            var png: Data?
            if request.captureScreenshot {
                let (fields, data) = try await Self.captureAfterInput(request, on: managed.session, keepObserving: shouldPersist)
                details.merge(fields) { _, new in new }
                png = data
            }
            details["ok"] = .bool(true)
            return (.object(details), png)
        }
    }

    /// Starts to control the Mac's screen, unless this session does already.
    private static func takeControl(of session: ANASession) async throws {
        let isObs = await session.isObserving
        let curMode = await session.screenControlMode
        guard !isObs || curMode == .observe else { return }
        if isObs {
            try? await session.stopObserving()
        }
        _ = try await session.startObserving(controlMode: .controlShared, useTileProtocol: nil)
        try await session.waitUntilControllable()
    }

    /// Sends one mouse action and returns where it took place.
    private static func sendMouse(
        _ action: String,
        _ request: ANAInputRequest,
        modifiers mods: ANAModifierFlags,
        to session: ANASession
    ) async throws -> [String: Value] {
        let px = try requireCoord(request.x, name: "x")
        let py = try requireCoord(request.y, name: "y")
        var details: [String: Value] = ["x": .int(Int(px)), "y": .int(Int(py))]
        switch action {
        case "move":
            try await session.sendMove(x: px, y: py, modifiers: mods)
        case "click":
            try await session.sendClick(x: px, y: py, modifiers: mods)
        case "double_click":
            try await session.sendDoubleClick(x: px, y: py, modifiers: mods)
        case "mouse_down":
            try await session.sendMouseEvent(
                ANAMouseEvent(x: px, y: py, action: .buttonDown, buttonMask: 1, modifiers: mods)
            )
        case "mouse_up":
            try await session.sendMouseEvent(
                ANAMouseEvent(x: px, y: py, action: .buttonUp, buttonMask: 0, modifiers: mods)
            )
        default: // "drag"
            let dx = try requireCoord(request.toX, name: "to_x")
            let dy = try requireCoord(request.toY, name: "to_y")
            try await session.sendDrag(
                fromX: px, fromY: py, toX: dx, toY: dy,
                steps: request.steps ?? 8, modifiers: mods
            )
            details["to_x"] = .int(Int(dx))
            details["to_y"] = .int(Int(dy))
        }
        return details
    }

    /// Presses one key or types a text, and returns what was sent.
    private static func sendKeys(
        _ action: String,
        _ request: ANAInputRequest,
        modifiers mods: ANAModifierFlags,
        to session: ANASession
    ) async throws -> [String: Value] {
        let loc = ANAQuickDrawPoint(
            x: Int16(clamping: request.x ?? 0),
            y: Int16(clamping: request.y ?? 0)
        )
        guard action == "key" else {
            guard let text = request.text, !text.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("Action 'type' requires non-empty 'text'.")
            }
            return ["characters_typed": .int(try await session.typeText(text, location: loc))]
        }
        guard let key = request.key, !key.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Action 'key' requires 'key' (e.g. 'return', 'tab', 'escape', 'o').")
        }
        let resolved = try await session.sendKeyCombo(key: key, modifiers: mods, location: loc)
        return [
            "key": .string(key),
            "adb_key_code": .int(Int(resolved.virtualKeyCode)),
            "mac_roman_char": .int(Int(resolved.macRomanChar)),
        ]
    }

    /// Takes a picture of the screen once the Mac had time to react.
    private static func captureAfterInput(
        _ request: ANAInputRequest,
        on session: ANASession,
        keepObserving: Bool
    ) async throws -> (fields: [String: Value], png: Data) {
        let settleMs = MCPArgument.settleMilliseconds(request.settleMilliseconds, default: 250)
        try? await Task.sleep(for: .milliseconds(settleMs))
        let shot = try await session.captureScreenshot(
            controlMode: .controlShared,
            timeout: MCPArgument.duration(seconds: request.timeoutSeconds, minimumMilliseconds: 500),
            maxWidth: request.maxWidth,
            maxHeight: request.maxHeight,
            keepObserving: keepObserving,
            requestRefresh: true
        )
        return ([
            "screenshot_complete": .bool(shot.isComplete),
            "screenshot_width": .int(shot.width),
            "screenshot_height": .int(shot.height),
            "screenshot_output_width": .int(shot.outputWidth),
            "screenshot_output_height": .int(shot.outputHeight),
            "screenshot_png_bytes": .int(shot.pngData.count),
        ], shot.pngData)
    }

    private static func requireCoord(_ value: Int?, name: String) throws -> UInt16 {
        guard let value, value >= 0, value <= Int(UInt16.max) else {
            throw AfterTalkMCPError.invalidArgument("Coordinate '\(name)' must be an integer between 0 and 65535.")
        }
        return UInt16(value)
    }
}
#endif
