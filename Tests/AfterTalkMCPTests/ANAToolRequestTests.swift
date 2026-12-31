// ANAToolRequestTests.swift
// AfterTalkMCPTests

import MCP
import Testing
@testable import AfterTalkMCP

/// The arguments of the Network Assistant tools: every one arrives, and those left out get the
/// default that the tool's schema promises.
struct ANAToolRequestTests {
    @Test func inputWithEveryArgument() throws {
        let request = try ANAInputRequest([
            "target": "10.0.0.7", "ana_session_id": "s1", "action": "drag",
            "x": 1, "y": 2, "to_x": 3, "to_y": 4, "steps": 5, "key": "return", "text": "Hi",
            "modifiers": ["command", "shift"], "capture_screenshot": true, "settle_ms": 90,
            "keep_session": false, "max_width": 640, "max_height": 480, "timeout_seconds": 7,
        ])
        #expect(request.target == "10.0.0.7")
        #expect(request.anaSessionID == "s1")
        #expect(request.action == "drag")
        #expect([request.x, request.y, request.toX, request.toY, request.steps] == [1, 2, 3, 4, 5])
        #expect(request.key == "return")
        #expect(request.text == "Hi")
        #expect(request.modifiers == ["command", "shift"])
        #expect(request.captureScreenshot)
        #expect(request.settleMilliseconds == 90)
        #expect(!request.keepSession)
        #expect(request.maxWidth == 640)
        #expect(request.maxHeight == 480)
        #expect(request.timeoutSeconds == 7)
    }

    @Test func defaults() throws {
        let input = try ANAInputRequest(["action": "move"])
        #expect(input.keepSession)
        #expect(!input.captureScreenshot)
        #expect(input.timeoutSeconds == 4)

        let screenshot = try ANAScreenshotRequest([:])
        #expect(!screenshot.controlMode && !screenshot.keepSession && !screenshot.refresh)
        #expect(screenshot.useTileProtocol == nil)
        #expect(screenshot.timeoutSeconds == 4)

        let share = try ANAShareScreenRequest([:])
        #expect(share.scaleToFit)
        #expect(!share.listSources && !share.keepSession)
        #expect(share.durationSeconds == 3)
        #expect(share.timeoutSeconds == 5)

        let copy = try ANACopyItemsRequest(["local_paths": ["/a", "/b"]])
        #expect(copy.localPaths == ["/a", "/b"])
        #expect(copy.unwrapArchives)
        #expect(!copy.copyAndOpen)
        #expect(copy.timeoutSeconds == 10)
    }

    @Test func inputNeedsAnAction() {
        #expect(throws: (any Error).self) { try ANAInputRequest(["target": "10.0.0.7"]) }
    }
}
