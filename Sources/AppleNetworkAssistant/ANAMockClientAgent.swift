// ANAMockClientAgent.swift
// AppleNetworkAssistant
//
// In-memory virtual Classic Mac OS 9 / Mac OS X `NetCommander` workstation agent
// speaking the 100% authentic ANA 3.6–4.0 / ARD 1.0–1.2 wire protocol over BOTH:
// 1. Real AppleTalk DDP on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
//    and NBP advertisement `"<ComputerName>:MLS 2.0@<zone>"` (`PROC_600.bin`).
// 2. Real IPv4 UDP (`127.0.0.1`, port `3283` or ephemeral) (`ARD Agent`).
//
// Supports Classic `Hash32` + `"Mike"` (ANA 4.0 / Classic ARD `0x0001`->`100`),
// ANA 3.x `Hash32` (`0x0001`->`1`), ARD 1.2 OS X `"DHEX"` (`0x012D` 512-bit DH + MD5
// + AES-128-ECB + encrypted `0x20` input), unauthenticated `0x15`->`0x06` & `0x14`->`0x01`,
// 32×32 adaptive-palette RGB555 tile streaming (`0x03 sub=0x0D`) with 4,001-slot tile
// cache & 32-packet `0x05` selective-repeat ARQ retransmission, Classic `0x03 sub=2/5`
// rect/CLUT streaming, and all core admin opcodes (`0x12`, `0x16`, `0x1E`, `0x1F`,
// `0x26`, `0x29`, `0x2C`, `0x2D`->`0x2E`, `0x3D`, `0x41`, `0x42`, `0x0C`, `0x7D02`).

import Foundation
public import AppleTalkCore
import Utilities

// MARK: - Recorded Agent Events (for Automated Test Assertions)

/// Snapshot of actions received by an `ANAMockClientAgent` for end-to-end verification.
public struct ANAMockAgentLog: Sendable, Equatable {
    public var messages: [ANAMessageRequest] = []
    public var powerActions: [ANAPowerAction] = []
    public var inputEvents: [ANAInputEvent] = []
    public var openedItems: [ANAOpenItemRequest] = []
    public var emptyTrashCount: Int = 0
    public var logoutUserCount: Int = 0
    public var quitApplicationsCount: Int = 0
    public var copiedTransfers: [ANAMockCopiedTransfer] = []
    public var abortedCopyTransferCount: Int = 0
    public var renamedTo: [String] = []
    public var failedAuthCount: Int = 0
    public var successfulAuthCount: Int = 0
    public var arqRetransmitCount: Int = 0
    public var encryptedInputCount: Int = 0
    public var shareScreenStartCount: Int = 0
    public var shareScreenStopCount: Int = 0
    public var shareScreenPacketsReceived: Int = 0
    public var shareScreenTilesApplied: Int = 0
    public var audioControlPackets: [ANAAudioControlPacket] = []
    public var audioDataPacketsReceived: Int = 0
    public var audioDataBytesReceived: Int = 0
    public var lastAudioDataPayload: [UInt8] = []
    public var chatOpenCount: Int = 0
    public var chatCloseCount: Int = 0
    public var chatKeepaliveCount: Int = 0
    public var chatAdminName: String = ""
    public var chatLines: [String] = []
    public var chatPackets: [ANAChatPacket] = []

    public init() {}
}

// MARK: - Synthetic Classic Mac OS 9 Desktop Renderer

/// Pure-Swift, cross-platform (macOS / Linux / WASI) rasterizer that draws a crisp
/// Classic Mac OS 9 Platinum desktop into an RGBA8888 buffer for virtual ANA agents
/// and GUI Observe/Control preview.
public enum ANASyntheticDesktop {
    /// Current state of a synthetic Classic Mac OS 9 desktop.
    public struct State: Sendable, Equatable {
        public var computerName: String
        public var frontmostApplication: String
        public var documentLines: [String]
        public var cursorX: Int
        public var cursorY: Int
        public var isScreenLocked: Bool
        public var curtainMessage: String
        public var activeAlert: ANAMessageRequest?
        public var desktopTheme: Int
        public var clockText: String

        public init(
            computerName: String,
            frontmostApplication: String = "SimpleText",
            documentLines: [String] = [
                "Mac OS 9.2.2 Lab Workstation",
                "Apple Network Assistant 4.0",
                "Ready for remote observation.",
            ],
            cursorX: Int = 210,
            cursorY: Int = 155,
            isScreenLocked: Bool = false,
            curtainMessage: String = "Screen locked by Administrator.",
            activeAlert: ANAMessageRequest? = nil,
            desktopTheme: Int = 0,
            clockText: String = "2:45 PM"
        ) {
            self.computerName = computerName
            self.frontmostApplication = frontmostApplication
            self.documentLines = documentLines
            self.cursorX = cursorX
            self.cursorY = cursorY
            self.isScreenLocked = isScreenLocked
            self.curtainMessage = curtainMessage
            self.activeAlert = activeAlert
            self.desktopTheme = desktopTheme
            self.clockText = clockText
        }
    }

    /// Render a synthetic Classic Mac OS 9 desktop of `width`×`height` pixels as RGBA8888.
    public static func render(width: Int, height: Int, state: State) -> [UInt8] {
        var canvas = PixelCanvas(width: width, height: height)

        let (bgA, bgB): (Color, Color) = {
            switch state.desktopTheme % 4 {
            case 1: return (Color(0x55, 0x77, 0x88), Color(0x4E, 0x6F, 0x80))
            case 2: return (Color(0x66, 0x66, 0x99), Color(0x5D, 0x5D, 0x90))
            case 3: return (Color(0x5A, 0x77, 0x62), Color(0x52, 0x6E, 0x5A))
            default: return (Color(0x63, 0x73, 0x94), Color(0x5B, 0x6A, 0x8B))
            }
        }()
        for y in 0..<height {
            for x in 0..<width {
                canvas.setPixel(x, y, ((x + y) & 1) == 0 ? bgA : bgB)
            }
        }

        let menuH = 20
        canvas.fillRect(0, 0, width, menuH, Color(0xEE, 0xEE, 0xEE))
        canvas.drawHLine(0, 0, width, Color(0xFF, 0xFF, 0xFF))
        canvas.drawHLine(0, menuH - 2, width, Color(0xCC, 0xCC, 0xCC))
        canvas.drawHLine(0, menuH - 1, width, Color(0x00, 0x00, 0x00))

        let appleColors: [Color] = [
            Color(0x61, 0xBB, 0x46), Color(0xFD, 0xB8, 0x27), Color(0xF5, 0x82, 0x1F),
            Color(0xE0, 0x3A, 0x3E), Color(0x96, 0x3D, 0x97), Color(0x00, 0x9D, 0xDC),
        ]
        for (idx, col) in appleColors.enumerated() {
            canvas.fillRect(10, 4 + idx * 2, 10, 2, col)
        }
        canvas.drawText("File   Edit   View   Special", x: 30, y: 6, color: .black)

        let rightLabel = "\(state.clockText)   \(state.frontmostApplication)"
        let rightW = rightLabel.count * 6
        if width > rightW + 140 {
            canvas.drawText(rightLabel, x: width - rightW - 10, y: 6, color: .black)
        }

        let iconX = max(width - 68, 20)
        drawDriveIcon(&canvas, x: iconX, y: 36)
        canvas.fillRect(iconX - 10, 68, 56, 11, Color(0xFF, 0xFF, 0xFF))
        canvas.drawText("Mac HD", x: iconX - 2, y: 70, color: .black)

        let trashY = max(height - 62, 100)
        drawTrashIcon(&canvas, x: iconX + 4, y: trashY)
        canvas.fillRect(iconX - 2, trashY + 30, 38, 11, Color(0xFF, 0xFF, 0xFF))
        canvas.drawText("Trash", x: iconX + 2, y: trashY + 32, color: .black)

        let winX = 24
        let winY = 40
        let winW = max(180, min(width - 120, 440))
        let winH = max(130, min(height - 76, 300))
        drawPlatinumWindow(&canvas, x: winX, y: winY, w: winW, h: winH, title: "\(state.computerName) - \(state.frontmostApplication)")

        let textStartX = winX + 14
        var textY = winY + 34
        for line in state.documentLines.prefix(12) {
            if textY + 10 < winY + winH - 18 {
                canvas.drawText(line, x: textStartX, y: textY, color: .black)
                textY += 14
            }
        }

        if let alert = state.activeAlert, !state.isScreenLocked {
            let dlgW = min(width - 40, 320)
            let dlgH = 104
            let dlgX = (width - dlgW) / 2
            let dlgY = (height - dlgH) / 2
            drawPlatinumDialog(&canvas, x: dlgX, y: dlgY, w: dlgW, h: dlgH)
            canvas.fillRect(dlgX + 16, dlgY + 18, 24, 24, Color(0xEE, 0xEE, 0xEE))
            canvas.strokeRect(dlgX + 16, dlgY + 18, 24, 24, .black)
            canvas.drawText("i", x: dlgX + 26, y: dlgY + 26, color: .black)
            canvas.drawText(String(alert.title.prefix(34)), x: dlgX + 52, y: dlgY + 18, color: .black)
            canvas.drawText(String(alert.body.prefix(38)), x: dlgX + 52, y: dlgY + 36, color: .black)
            if alert.body.count > 38 {
                canvas.drawText(String(alert.body.dropFirst(38).prefix(38)), x: dlgX + 52, y: dlgY + 50, color: .black)
            }
            let btnX = dlgX + dlgW - 76
            let btnY = dlgY + dlgH - 30
            canvas.strokeRect(btnX - 2, btnY - 2, 62, 22, .black)
            canvas.fillRect(btnX, btnY, 58, 18, Color(0xDD, 0xDD, 0xDD))
            canvas.strokeRect(btnX, btnY, 58, 18, .black)
            canvas.drawText("OK", x: btnX + 22, y: btnY + 5, color: .black)
        }

        if state.isScreenLocked {
            for y in 0..<height {
                for x in 0..<width {
                    canvas.setPixel(x, y, ((x + y) % 6) == 0 ? Color(0x33, 0x33, 0x44) : Color(0x22, 0x22, 0x33))
                }
            }
            let boxW = min(width - 40, 360)
            let boxH = 112
            let boxX = (width - boxW) / 2
            let boxY = (height - boxH) / 2
            drawPlatinumDialog(&canvas, x: boxX, y: boxY, w: boxW, h: boxH)
            let lx = boxX + 20
            let ly = boxY + 24
            canvas.strokeRect(lx + 4, ly, 12, 10, .black)
            canvas.fillRect(lx, ly + 9, 20, 16, Color(0xCC, 0xAA, 0x44))
            canvas.strokeRect(lx, ly + 9, 20, 16, .black)
            canvas.fillRect(lx + 8, ly + 15, 4, 5, .black)
            canvas.drawText("Screen Locked", x: boxX + 52, y: boxY + 24, color: .black)
            canvas.drawText(String(state.curtainMessage.prefix(42)), x: boxX + 52, y: boxY + 46, color: .black)
            if state.curtainMessage.count > 42 {
                canvas.drawText(String(state.curtainMessage.dropFirst(42).prefix(42)), x: boxX + 52, y: boxY + 60, color: .black)
            }
            canvas.drawText("Apple Network Assistant", x: boxX + 52, y: boxY + 84, color: Color(0x55, 0x55, 0x55))
        } else {
            drawMacCursor(&canvas, x: state.cursorX, y: state.cursorY)
        }

        return canvas.rgba
    }

    private struct Color {
        let r: UInt8, g: UInt8, b: UInt8
        init(_ r: UInt8, _ g: UInt8, _ b: UInt8) { self.r = r; self.g = g; self.b = b }
        static let black = Color(0, 0, 0)
        static let white = Color(255, 255, 255)
    }

    private struct PixelCanvas {
        let width: Int, height: Int
        var rgba: [UInt8]
        init(width: Int, height: Int) {
            self.width = width; self.height = height
            self.rgba = [UInt8](repeating: 0xFF, count: width * height * 4)
        }
        mutating func setPixel(_ x: Int, _ y: Int, _ c: Color) {
            guard x >= 0, y >= 0, x < width, y < height else { return }
            let idx = (y * width + x) * 4
            rgba[idx] = c.r; rgba[idx + 1] = c.g; rgba[idx + 2] = c.b; rgba[idx + 3] = 0xFF
        }
        mutating func fillRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: Color) {
            let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
            guard x0 < x1, y0 < y1 else { return }
            for py in y0..<y1 {
                let row = py * width * 4
                for px in x0..<x1 {
                    let i = row + px * 4
                    rgba[i] = c.r; rgba[i + 1] = c.g; rgba[i + 2] = c.b; rgba[i + 3] = 0xFF
                }
            }
        }
        mutating func drawHLine(_ x: Int, _ y: Int, _ w: Int, _ c: Color) { fillRect(x, y, w, 1, c) }
        mutating func strokeRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: Color) {
            fillRect(x, y, w, 1, c); fillRect(x, y + h - 1, w, 1, c)
            fillRect(x, y, 1, h, c); fillRect(x + w - 1, y, 1, h, c)
        }
        mutating func drawText(_ text: String, x: Int, y: Int, color: Color) {
            var cursorX = x
            for ch in text.uppercased() {
                if let glyph = Self.font5x7[ch] {
                    for row in 0..<7 {
                        let bits = glyph[row]
                        for col in 0..<5 where (bits & (0x10 >> col)) != 0 {
                            setPixel(cursorX + col, y + row, color)
                        }
                    }
                }
                cursorX += 6
            }
        }
        private static let font5x7: [Character: [UInt8]] = [
            "A": [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11], "B": [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E],
            "C": [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E], "D": [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C],
            "E": [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F], "F": [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10],
            "G": [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F], "H": [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11],
            "I": [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E], "J": [0x07, 0x02, 0x02, 0x02, 0x12, 0x12, 0x0C],
            "K": [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11], "L": [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F],
            "M": [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11], "N": [0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11],
            "O": [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], "P": [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10],
            "Q": [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D], "R": [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11],
            "S": [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E], "T": [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04],
            "U": [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], "V": [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04],
            "W": [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11], "X": [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11],
            "Y": [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04], "Z": [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F],
            "0": [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E], "1": [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E],
            "2": [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F], "3": [0x1E, 0x01, 0x01, 0x0E, 0x01, 0x01, 0x1E],
            "4": [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02], "5": [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E],
            "6": [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E], "7": [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08],
            "8": [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E], "9": [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C],
            ".": [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C], ",": [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08],
            ":": [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00], "-": [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00],
            "!": [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04], "?": [0x0E, 0x11, 0x02, 0x04, 0x04, 0x00, 0x04],
            "/": [0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10], "(": [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02],
            ")": [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08], " ": [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
        ]
    }

    private static func drawPlatinumWindow(_ c: inout PixelCanvas, x: Int, y: Int, w: Int, h: Int, title: String) {
        c.fillRect(x + 2, y + 2, w, h, Color(0x22, 0x22, 0x22))
        c.fillRect(x, y, w, h, Color(0xDD, 0xDD, 0xDD))
        c.strokeRect(x, y, w, h, .black)
        let tbH = 20
        for row in stride(from: 4, to: tbH - 3, by: 2) {
            c.drawHLine(x + 22, y + row, max(0, w - 44), Color(0x99, 0x99, 0x99))
        }
        c.fillRect(x + 6, y + 4, 11, 11, Color(0xEE, 0xEE, 0xEE))
        c.strokeRect(x + 6, y + 4, 11, 11, .black)
        let clipped = String(title.prefix(max(4, (w - 60) / 6)))
        let titleW = clipped.count * 6 + 12
        let titleX = x + (w - titleW) / 2
        c.fillRect(titleX, y + 3, titleW, 13, Color(0xDD, 0xDD, 0xDD))
        c.drawText(clipped, x: titleX + 6, y: y + 6, color: .black)
        let wellX = x + 6, wellY = y + tbH, wellW = w - 24, wellH = h - tbH - 18
        c.fillRect(wellX, wellY, wellW, wellH, .white)
        c.strokeRect(wellX, wellY, wellW, wellH, .black)
        c.fillRect(wellX + wellW, wellY, 13, wellH, Color(0xCC, 0xCC, 0xCC))
        c.strokeRect(wellX + wellW, wellY, 13, wellH, .black)
        c.fillRect(wellX + wellW + 1, wellY + 14, 11, 36, Color(0xAA, 0xAA, 0xCC))
        c.strokeRect(wellX + wellW + 1, wellY + 14, 11, 36, .black)
        c.fillRect(wellX, wellY + wellH, wellW, 13, Color(0xCC, 0xCC, 0xCC))
        c.strokeRect(wellX, wellY + wellH, wellW, 13, .black)
        c.fillRect(wellX + wellW, wellY + wellH, 13, 13, Color(0xDD, 0xDD, 0xDD))
        c.strokeRect(wellX + wellW, wellY + wellH, 13, 13, .black)
    }

    private static func drawPlatinumDialog(_ c: inout PixelCanvas, x: Int, y: Int, w: Int, h: Int) {
        c.fillRect(x + 3, y + 3, w, h, Color(0x11, 0x11, 0x11))
        c.fillRect(x, y, w, h, Color(0xDD, 0xDD, 0xDD))
        c.strokeRect(x, y, w, h, .black)
        c.strokeRect(x + 2, y + 2, w - 4, h - 4, .white)
        c.strokeRect(x + 3, y + 3, w - 6, h - 6, Color(0x99, 0x99, 0x99))
    }

    private static func drawDriveIcon(_ c: inout PixelCanvas, x: Int, y: Int) {
        c.fillRect(x, y + 6, 36, 20, Color(0xDD, 0xDD, 0xDD))
        c.strokeRect(x, y + 6, 36, 20, .black)
        c.fillRect(x + 3, y + 9, 30, 10, Color(0xEE, 0xEE, 0xEE))
        c.fillRect(x + 4, y + 21, 5, 2, Color(0x33, 0xAA, 0x33))
        c.drawHLine(x + 18, y + 21, 14, Color(0x66, 0x66, 0x66))
    }

    private static func drawTrashIcon(_ c: inout PixelCanvas, x: Int, y: Int) {
        c.fillRect(x + 4, y + 2, 18, 4, Color(0xCC, 0xCC, 0xCC))
        c.strokeRect(x + 4, y + 2, 18, 4, .black)
        c.fillRect(x + 6, y + 6, 14, 20, Color(0xDD, 0xDD, 0xDD))
        c.strokeRect(x + 6, y + 6, 14, 20, .black)
        c.fillRect(x + 9, y + 9, 1, 14, Color(0x77, 0x77, 0x77))
        c.fillRect(x + 13, y + 9, 1, 14, Color(0x77, 0x77, 0x77))
        c.fillRect(x + 17, y + 9, 1, 14, Color(0x77, 0x77, 0x77))
    }

    private static func drawMacCursor(_ c: inout PixelCanvas, x: Int, y: Int) {
        let rows: [String] = [
            "W          ", "WW         ", "WBW        ", "WBBW       ",
            "WBBBW      ", "WBBBBW     ", "WBBBBBW    ", "WBBBBBBW   ",
            "WBBBBBBBW  ", "WBBBBBBBBW ", "WBBBBBWWWWW", "WBBWBBW    ",
            "WBW WBBW   ", "WW  WBBW   ", "     WBBW  ", "     WWWW  ",
        ]
        for (ry, row) in rows.enumerated() {
            for (rx, ch) in row.enumerated() {
                if ch == "B" { c.setPixel(x + rx, y + ry, .black) }
                else if ch == "W" { c.setPixel(x + rx, y + ry, .white) }
            }
        }
    }
}

// MARK: - Authentic NetCommander Mock Workstation Agent (DDP 0x27/0xAF & UDP 3283)

/// Virtual Classic Mac OS 9 / Mac OS X `NetCommander` workstation agent implementing the
/// authentic wire protocol over AppleTalk DDP (`socket 0x27`, `type 0xAF`, NBP `"MLS 2.0"`)
/// and/or IPv4 UDP (`port 3283` or ephemeral loopback port).
public actor ANAMockClientAgent {
    /// Authentication dialect profile emulated by the mock workstation.
    public enum AuthProfile: Sendable, Equatable {
        /// Emulate Classic ANA 4.0 / Classic ARD 1.0–1.2 (`0x0001` -> `100` `Hash32` + `"Mike"` only).
        case classicANA4
        /// Emulate Classic ANA 3.x (`0x0001` -> `1` `Hash32` without `"Mike"` only).
        case classicANA3
        /// Emulate Mac OS X ARD 1.2 (`0x012D` `"DHEX"` 512-bit DH + MD5 + AES-128-ECB only).
        case ard12DHEX
        /// Emulate dual-mode ARD 1.2 agent accepting `"DHEX"` AND Classic `Hash32` fallback.
        case dualAuto
    }

    /// Configuration for a virtual `NetCommander` workstation agent.
    public struct Configuration: Sendable {
        public var computerName: String
        public var nbpType: String
        public var zone: String
        public var ddpSocket: UInt8
        public var username: String
        public var password: String
        public var authProfile: AuthProfile
        public var privileges: ANAPrivileges
        public var screenWidth: Int
        public var screenHeight: Int
        public var desktopTheme: Int
        public var osVersionBCD: UInt32
        public var clientVersionBCD: UInt32
        public var macAddress: [UInt8]
        public var ipv4Address: UInt32
        public var inventory: ANAInventoryReport

        public init(
            computerName: String = "Lab Mac 01",
            nbpType: String = ANAConstants.primaryNBPType,
            zone: String = ANAConstants.defaultNBPZone,
            ddpSocket: UInt8 = ANAConstants.ddpSocket,
            username: String = "admin",
            password: String = ANAConstants.defaultClassicPassword,
            authProfile: AuthProfile = .dualAuto,
            privileges: ANAPrivileges = .allAdmin,
            screenWidth: Int = 320,
            screenHeight: Int = 240,
            desktopTheme: Int = 0,
            osVersionBCD: UInt32 = 0x0000_0922,
            clientVersionBCD: UInt32 = 0x0403_8000,
            macAddress: [UInt8] = [0x00, 0x0A, 0x95, 0x11, 0x22, 0x33],
            ipv4Address: UInt32 = 0x7F00_0001,
            inventory: ANAInventoryReport? = nil
        ) {
            self.computerName = computerName
            self.nbpType = nbpType
            self.zone = zone
            self.ddpSocket = ddpSocket
            self.username = username
            self.password = password
            self.authProfile = authProfile
            self.privileges = privileges
            self.screenWidth = screenWidth
            self.screenHeight = screenHeight
            self.desktopTheme = desktopTheme
            self.osVersionBCD = osVersionBCD
            self.clientVersionBCD = clientVersionBCD
            self.macAddress = macAddress
            self.ipv4Address = ipv4Address
            self.inventory = inventory ?? ANAInventoryReport(
                computerName: computerName,
                machineModel: osVersionBCD >= 0x1000 ? "Power Mac G4 (Quicksilver)" : "Power Macintosh G3 (Blue & White)",
                cpuDescription: "PowerPC 750 @ 400 MHz",
                ramMegabytes: 256,
                osVersion: ANAWorkstationStatus.formatGestaltOSVersion(osVersionBCD),
                networkAssistantVersion: osVersionBCD >= 0x1000 ? "ARD Agent 1.2" : "Network Assistant Client 4.0.3",
                appleTalkAddress: "",
                ipAddress: ANANetAddress.formatIPv4(ipv4Address),
                macAddress: macAddress.map { $0.hex(2) }.joined(separator: ":"),
                screenWidth: UInt16(screenWidth),
                screenHeight: UInt16(screenHeight),
                colorDepthBits: 16,
                frontmostApplication: "SimpleText",
                runningApplications: ["Finder", "SimpleText", "Apple System Profiler"],
                mountedVolumes: ["Macintosh HD", "Lab Server"],
                uptimeSeconds: 7_420,
                isScreenLocked: false,
                curtainMessage: "",
                currentUser: username
            )
        }
    }

    internal enum PeerKey: Hashable, Sendable {
        case appleTalk(AppleTalkAddress)
        case udp(ipv4: UInt32, port: UInt16)
    }

    private struct PeerSession {
        var authenticated: Bool = false
        var authTier: ANAAuthTier = .classicANA4
        var pendingClassicChallenge: UInt32?
        var pendingClassicVersion: UInt16 = 100
        var pendingDHPrivateKey: Data?
        var pendingDHPublicKey: Data?
        var sessionCipher: ANACrypto.AES128ECB?
        var adminName: String = ""
        var observing: Bool = false
        var screenSessionID: UInt16 = 0
        var useTileProtocol: Bool = true
        var nextTileSeq: UInt32 = 1
        /// 32-packet sent-packet ring buffer supporting `0x05` selective NACK retransmission.
        var sentTilePackets: [UInt32: Data] = [:]
        /// Sender-side tile cache mirror (`hash -> slot`) to emit real cache-hit records!
        var tileHashToSlot: [Int: UInt16] = [:]
        var nextCacheSlot: UInt16 = 0
        /// Inbound Share Screen receiver state (`0x23 sub=4` -> `0x03` -> `0x05` ACK/NACK).
        var receivingSharedScreen: Bool = false
        var shareSessionID: UInt16 = 0
        var shareClientIndex: UInt16 = 0
        var shareFramebuffer: ANAFramebuffer?
        var shareARQ: ANAScreenARQReceiver?
        var shareClassicBatchSeq: UInt32 = 0
        var shareClassicBatchMask: UInt32 = 0
        /// Active audio mode (`0x0032` / `0x0033` Announce & Talk).
        var audioCommand: ANAAudioCommand = .idle
        var audioCompression: ANAAudioCompression = .pcm
        var audioSampleRateFixed: UInt32 = ANAAudioConstants.sampleRate22050Fixed
        var audioPeers: [ANANetAddress] = []
    }

    internal var config: Configuration
    private let node: AppleTalkNode?
    private var ddpSocket: AppleTalkSocket?
    private var ddpTask: Task<Void, Never>?

    #if !os(WASI)
    private var udpSocket: ANAUDPSocket?
    private var udpTask: Task<Void, Never>?
    #endif

    private var peers: [PeerKey: PeerSession] = [:]
    private var framePushTasks: [PeerKey: Task<Void, Never>] = [:]
    private var pendingFramePushPeers: Set<PeerKey> = []
    private var activeChatPeer: PeerKey?
    private var activeChatRemoteLine: String = ""
    private var chatAutoResponder: (@Sendable (String) -> String?)?
    internal var desktopState: ANASyntheticDesktop.State
    internal var runningApps: [String]
    internal var log = ANAMockAgentLog()
    internal var copyQuitConfig = ANAMockCopyQuitConfig()
    internal var fileTransferState = ANAMockFileTransferState()

    /// Configure mock Copy Items & Quit Applications behavior (conflict simulation, packet drops, quit error injection).
    public func setCopyQuitConfig(_ newConfig: ANAMockCopyQuitConfig) {
        self.copyQuitConfig = newConfig
    }

    /// Create a mock agent optionally attached to a virtual `AppleTalkNode` (DDP `0x27`/`0xAF`).
    public init(node: AppleTalkNode? = nil, configuration: Configuration = Configuration()) {
        self.node = node
        self.config = configuration
        self.runningApps = configuration.inventory.runningApplications
        self.desktopState = ANASyntheticDesktop.State(
            computerName: configuration.computerName,
            frontmostApplication: configuration.inventory.frontmostApplication,
            isScreenLocked: configuration.inventory.isScreenLocked,
            curtainMessage: configuration.inventory.curtainMessage.isEmpty
                ? "Screen locked by Administrator."
                : configuration.inventory.curtainMessage,
            desktopTheme: configuration.desktopTheme
        )
    }

    /// Start listening on AppleTalk DDP static socket `0x27` (39) with DDP type `0xAF` (175)
    /// and advertise `<computerName>:MLS 2.0@<zone>` via NBP.
    @discardableResult
    public func startDDP() async throws -> AppleTalkAddress {
        guard let node else {
            throw ANAClientError.transportError("No AppleTalkNode configured for ANAMockClientAgent")
        }
        let sock = try await node.openSocket(config.ddpSocket)
        try sock.registerNBPName(object: config.computerName, type: config.nbpType, zone: config.zone)
        self.ddpSocket = sock
        let addr = sock.boundAddress

        // Wait until the receive loop task has actually been scheduled and entered its loop
        // before returning so immediate NBP/DDP probes cannot race ahead of an unstarted Task
        // under strict cooperative-pool contention.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            ddpTask = Task { [weak self] in
                ready.resume()
                while !Task.isCancelled {
                    do {
                        guard let raw = try await sock.readDDP() else { return }
                        guard raw.protocolType == ANAConstants.ddpProtocolType else { continue }
                        guard let dgram = try? ANAWireCodec.decodeDatagram(raw.payload) else { continue }
                        let src = AppleTalkAddress(network: raw.sourceNet, node: raw.sourceNode, socket: raw.sourceSocket)
                        await self?.handleDatagram(dgram, from: .appleTalk(src))
                    } catch {
                        return
                    }
                }
            }
        }
        return addr
    }

    #if !os(WASI)
    /// Start listening on IPv4 UDP (`127.0.0.1`, pass `port: 0` for ephemeral test port or `3283`).
    @discardableResult
    public func startUDP(bindHost: String = "127.0.0.1", port: UInt16 = 0) async throws -> UInt16 {
        let sock = try ANAUDPSocket(bindHost: bindHost, bindPort: port, allowBroadcast: true)
        self.udpSocket = sock
        let bound = sock.boundPort

        // Wait until the UDP receive loop task has actually been scheduled and entered its loop
        // before returning the bound port so immediate discovery probes cannot race ahead of an
        // unstarted Task under strict cooperative-pool contention.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            udpTask = Task { [weak self] in
                ready.resume()
                while !Task.isCancelled && !sock.isClosed {
                    do {
                        let item = try await sock.receiveOnceAsync(maxBytes: 2048)
                        guard let (data, srcIP, srcPort) = item else { continue }
                        guard let dgram = try? ANAWireCodec.decodeDatagram(data) else { continue }
                        await self?.handleDatagram(dgram, from: .udp(ipv4: srcIP, port: srcPort))
                    } catch {
                        return
                    }
                }
            }
        }
        return bound
    }
    #endif

    /// Stop all active DDP & UDP listeners and clear peer sessions.
    public func stop() async {
        ddpTask?.cancel()
        ddpTask = nil
        if let sock = ddpSocket {
            ddpSocket = nil
            await sock.close()
        }
        #if !os(WASI)
        udpTask?.cancel()
        udpTask = nil
        if let sock = udpSocket {
            udpSocket = nil
            sock.closeSync()
        }
        #endif
        for task in framePushTasks.values {
            task.cancel()
        }
        framePushTasks.removeAll()
        pendingFramePushPeers.removeAll()
        peers.removeAll()
    }

    /// Snapshot of all events received by this mock agent for test assertions.
    public func snapshotLog() -> ANAMockAgentLog { log }

    /// Current synthetic desktop state.
    public func currentDesktopState() -> ANASyntheticDesktop.State { desktopState }

    /// Latest framebuffer received via inbound Share Screen (`0x23 sub=4` + `0x03`), if any.
    public func receivedSharedScreenFramebuffer() -> ANAFramebuffer? {
        for (_, session) in peers {
            if let fb = session.shareFramebuffer {
                return fb
            }
        }
        return lastSharedScreenFramebuffer
    }

    /// Whether any peer is currently sharing its screen to this mock workstation.
    public func isReceivingSharedScreen() -> Bool {
        peers.values.contains { $0.receivingSharedScreen }
    }

    private var lastSharedScreenFramebuffer: ANAFramebuffer?

    // MARK: - Authentic NetCommander Opcode Dispatch

    internal func send(_ dgram: ANADatagram, to peer: PeerKey) async {
        switch peer {
        case .appleTalk(let addr):
            guard let sock = ddpSocket else { return }
            if let wire = try? ANAWireCodec.encodeDatagram(dgram, maxPayloadSize: ANAConstants.maxDDPPayloadSize) {
                try? await sock.sendDDP(
                    destination: addr,
                    sourceSocket: sock.number,
                    protocolType: ANAConstants.ddpProtocolType,
                    payload: wire
                )
            }
        case .udp(let ipv4, let port):
            #if !os(WASI)
            guard let sock = udpSocket else { return }
            if let wire = try? ANAWireCodec.encodeDatagram(dgram, maxPayloadSize: ANAConstants.maxUDPPayloadSize) {
                try? sock.send(wire, toIPv4: ipv4, port: port)
            }
            #endif
        }
    }

    internal func sendStatus(_ status: ANAStatusCode, forOpcode opcode: UInt16, to peer: PeerKey) async {
        await send(ANAWireCodec.makeStatusReplyDatagram(echoedOpcode: opcode, status: status), to: peer)
    }

    private func handleDatagram(_ dgram: ANADatagram, from peer: PeerKey) async {
        switch dgram.handlerID {

        // Unauthenticated Discovery Probe (`0x15` → `0x06` or `0x0000` [0x0015][42B]).
        case ANAOpcodes.discoveryProbe:
            let mode = dgram.payload.first ?? 1
            let disc = ANADiscoveryReply(
                ipv4Address: config.ipv4Address,
                subnetMask: 0xFFFF_FF00,
                computerName: config.computerName
            )
            let body = ANAWireCodec.encodeDiscoveryReply(disc)
            if mode == 2 {
                await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.discoveryProbe, body: body), to: peer)
            } else {
                await send(ANADatagram(handlerID: ANAOpcodes.discoveryReply, payload: body), to: peer)
            }

        // Unauthenticated Workstation Status Poll (`0x14` → `0x01`, 226 B).
        case ANAOpcodes.statusPoll:
            let isAuthed = peers[peer]?.authenticated == true
            let activity: ANAMachineActivity = desktopState.isScreenLocked
                ? .screenLocked
                : ((peers[peer]?.receivingSharedScreen == true)
                    ? .receivingSharedScreen
                    : (activeChatPeer != nil
                        ? .textChat
                        : ((peers[peer]?.observing == true) ? .observedOrControlled : .applicationActive)))
            let status = ANAWorkstationStatus(
                activity: activity,
                frontmostApplication: desktopState.frontmostApplication,
                attentionRequested: false,
                isBusy: false,
                lastError: isAuthed ? 0 : 0x0012,
                currentUser: config.username,
                computerName: config.computerName,
                zoneName: config.zone,
                privileges: isAuthed ? config.privileges : [],
                idleTicks: 600,
                clientVersion: config.clientVersionBCD,
                macAddress: config.macAddress,
                osVersionBCD: config.osVersionBCD
            )
            await send(
                ANADatagram(handlerID: ANAOpcodes.statusReply, payload: ANAWireCodec.encodeWorkstationStatus(status)),
                to: peer
            )

        // Unauthenticated Ping (`0x2D` → `0x2E` exact payload echo).
        case ANAOpcodes.pingRequest:
            await send(ANADatagram(handlerID: ANAOpcodes.pingReply, payload: dgram.payload), to: peer)

        // Auth Challenge / Negotiation (`0x7D01`).
        case ANAOpcodes.authChallenge:
            await handleAuthChallenge(dgram.payload, from: peer)

        // Auth Login (`0x7D00`).
        case ANAOpcodes.authLogin:
            await handleAuthLogin(dgram.payload, from: peer)

        // Auth Logout (`0x7D02`, 0 B one-way).
        case ANAOpcodes.authLogout:
            if activeChatPeer == peer {
                activeChatPeer = nil
                activeChatRemoteLine = ""
            }
            framePushTasks.removeValue(forKey: peer)?.cancel()
            pendingFramePushPeers.remove(peer)
            peers.removeValue(forKey: peer)

        // Audio data fast-path (`0x33`, flags = 2; Classic `PROc 1001` `FUN_00004bf2`).
        case ANAOpcodes.audioData:
            await handleAudioData(dgram.payload, from: peer)

        // Screen ARQ (`0x05`: ACK `0x10` / selective NACK `0x12` retransmission!).
        case ANAOpcodes.screenARQ:
            if let arq = try? ANAWireCodec.decodeARQPacket(dgram.payload),
               arq.status == .nack,
               let session = peers[peer] {
                for missingSeq in arq.missingSequences {
                    if let cachedPayload = session.sentTilePackets[missingSeq] {
                        log.arqRetransmitCount += 1
                        await send(ANADatagram(handlerID: ANAOpcodes.screenData, payload: cachedPayload), to: peer)
                    }
                }
            }

        default:
            // All remaining admin/screen opcodes require an authenticated session (`-6409` otherwise!).
            guard peers[peer]?.authenticated == true else {
                await sendStatus(.unauthenticated, forOpcode: dgram.handlerID, to: peer)
                return
            }
            await handleAuthenticatedOpcode(dgram, from: peer)
        }
    }

    // MARK: - Auth Challenge (`0x7D01`) & Login (`0x7D00`)

    private func handleAuthChallenge(_ payload: Data, from peer: PeerKey) async {
        guard let req = try? ANAWireCodec.decodeAuthChallengeRequest(payload) else {
            await sendStatus(.unsupportedVersion, forOpcode: ANAOpcodes.authChallenge, to: peer)
            return
        }

        var session = peers[peer] ?? PeerSession()

        switch req {
        case .dhex:
            guard config.authProfile == .ard12DHEX || config.authProfile == .dualAuto else {
                await sendStatus(.unsupportedVersion, forOpcode: ANAOpcodes.authChallenge, to: peer)
                return
            }
            let pubKey: Data
            if let existingPub = session.pendingDHPublicKey {
                pubKey = existingPub
            } else if let existingPriv = session.pendingDHPrivateKey {
                pubKey = ANACrypto.DiffieHellman.computePublicKey(privateKey: existingPriv)
                session.pendingDHPublicKey = pubKey
            } else {
                let kp = ANACrypto.DiffieHellman.generateKeyPair()
                session.pendingDHPrivateKey = kp.privateKey
                session.pendingDHPublicKey = kp.publicKey
                pubKey = kp.publicKey
            }
            peers[peer] = session
            let body = ANAWireCodec.encodeAuthChallengeReply(
                .dhex(generator: ANACrypto.DiffieHellman.defaultGenerator, serverPublicKey: pubKey)
            )
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.authChallenge, body: body), to: peer)

        case .ard10:
            await sendStatus(.unsupportedVersion, forOpcode: ANAOpcodes.authChallenge, to: peer)

        case .classic:
            guard config.authProfile == .classicANA4 || config.authProfile == .classicANA3 || config.authProfile == .dualAuto else {
                await sendStatus(.unsupportedVersion, forOpcode: ANAOpcodes.authChallenge, to: peer)
                return
            }
            let ver: UInt16 = (config.authProfile == .classicANA3) ? 1 : 100
            // Reuse an already-pending unauthenticated challenge so UDP/DDP retransmissions
            // of `0x7D01` under load remain idempotent (matching `.dhex` above) and cannot
            // overwrite the challenge while the client's `0x7D00` login is in flight.
            let challenge: UInt32
            if !session.authenticated, let existing = session.pendingClassicChallenge {
                challenge = existing
            } else {
                challenge = ANACrypto.hash32(Data([
                    UInt8.random(in: 0...255), UInt8.random(in: 0...255),
                    UInt8.random(in: 0...255), UInt8.random(in: 0...255),
                ]))
                session.pendingClassicChallenge = challenge
            }
            session.pendingClassicVersion = ver
            peers[peer] = session
            let body = ANAWireCodec.encodeAuthChallengeReply(.classic(version: ver, challenge: challenge))
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.authChallenge, body: body), to: peer)
        }
    }

    private func handleAuthLogin(_ payload: Data, from peer: PeerKey) async {
        guard var session = peers[peer],
              let req = try? ANAWireCodec.decodeAuthLoginRequest(payload) else {
            log.failedAuthCount += 1
            await sendStatus(.unauthenticated, forOpcode: ANAOpcodes.authLogin, to: peer)
            return
        }

        var matchedHash: UInt32 = 0
        var succeeded = false

        switch req {
        case .dhex(let clientPub, let encCreds, let adminName):
            if let priv = session.pendingDHPrivateKey {
                let aesKey = ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: clientPub, privateKey: priv)
                if let cipher = ANACrypto.AES128ECB(key: aesKey),
                   let creds = try? ANAWireCodec.decryptDHEXCredentials(encCreds, cipher: cipher),
                   creds.password == config.password,
                   (config.username.isEmpty || creds.username == config.username) {
                    succeeded = true
                    session.authTier = .ard12DHEX
                    session.sessionCipher = cipher
                    session.adminName = adminName
                }
            }

        case .classic(let candidates, let adminName, _, _, let hasMike):
            if let ch = session.pendingClassicChallenge {
                let expected = ANACrypto.classicChallengeResponse(challenge: ch, password: config.password)
                if let match = candidates.first(where: { $0 == expected }) {
                    // Enforce "Mike" trailer requirement if we advertised v100.
                    if session.pendingClassicVersion == 100 && !hasMike && config.authProfile == .classicANA4 {
                        succeeded = false
                    } else {
                        succeeded = true
                        matchedHash = match
                        session.authTier = hasMike ? .classicANA4 : .classicANA3
                        session.sessionCipher = nil
                        session.adminName = adminName
                    }
                }
            }

        case .ard10:
            succeeded = false
        }

        guard succeeded else {
            log.failedAuthCount += 1
            await sendStatus(.unauthenticated, forOpcode: ANAOpcodes.authLogin, to: peer)
            return
        }

        session.authenticated = true
        session.pendingClassicChallenge = nil
        peers[peer] = session
        log.successfulAuthCount += 1

        let localAT = ddpSocket?.boundAddress ?? AppleTalkAddress(network: 0, node: 0, socket: ANAConstants.ddpSocket)
        var capFlags: UInt16 = 0x0003 | (8 << 11) // AT + IP + /24 subnet host bits
        if config.osVersionBCD >= 0x1000 { capFlags |= 0x0010 }

        let reply = ANALoginReply(
            status: .ok,
            matchedAuthHash: matchedHash,
            appleTalkAddress: localAT,
            ipv4Address: config.ipv4Address,
            macAddress: config.macAddress,
            zoneName: config.zone,
            capabilityFlags: capFlags
        )
        let body = ANAWireCodec.encodeLoginReply(reply)
        await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.authLogin, body: body), to: peer)
    }

    // MARK: - Authenticated Admin & Screen-Sharing Handlers

    private func handleAuthenticatedOpcode(_ dgram: ANADatagram, from peer: PeerKey) async {
        switch dgram.handlerID {
        case ANAOpcodes.getPrivileges:
            var body = Data(capacity: 4)
            ANAWireCodec.appendBE32(&body, config.privileges.rawValue)
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.getPrivileges, body: body), to: peer)

        case ANAOpcodes.systemInfoReport:
            guard config.privileges.contains(.generateReports) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            let report = currentInventoryReport()
            let body = ANAWireCodec.encodeInventoryReportBody(report)
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.systemInfoReport, body: body), to: peer)

        case ANAOpcodes.sendMessage:
            guard config.privileges.contains(.sendMessages) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            if desktopState.isScreenLocked {
                await sendStatus(.screenLocked, forOpcode: dgram.handlerID, to: peer); return
            }
            if let msg = try? ANAWireCodec.decodeSendMessage(dgram.payload) {
                log.messages.append(msg)
                desktopState.activeAlert = msg
                await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)
                await pushFrameIfObserving(to: peer)
            } else {
                await sendStatus(.generalError, forOpcode: dgram.handlerID, to: peer)
            }

        case ANAOpcodes.lockScreen:
            guard config.privileges.contains(.observeControlLock) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            if let req = try? ANAWireCodec.decodeLockScreen(dgram.payload) {
                desktopState.isScreenLocked = req.locked
                if !req.curtainMessage.isEmpty { desktopState.curtainMessage = req.curtainMessage }
                await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)
                await pushFrameIfObserving(to: peer)
            } else {
                await sendStatus(.generalError, forOpcode: dgram.handlerID, to: peer)
            }

        case ANAOpcodes.powerControl:
            guard config.privileges.contains(.powerControl) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            if let action = try? ANAWireCodec.decodePowerControl(dgram.payload) {
                log.powerActions.append(action)
                await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)
            } else {
                await sendStatus(.generalError, forOpcode: dgram.handlerID, to: peer)
            }

        case ANAOpcodes.emptyTrash:
            guard config.privileges.contains(.changeSettings) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            log.emptyTrashCount += 1
            await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)

        case ANAOpcodes.logoutUser:
            await handleMockQuitApplications(from: peer)

        case ANAOpcodes.openApplication:
            guard config.privileges.contains(.openQuitLogout) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            if let req = try? ANAWireCodec.decodeOpenItem(dgram.payload) {
                log.openedItems.append(req)
                if !req.itemName.isEmpty {
                    desktopState.frontmostApplication = req.itemName
                    if !runningApps.contains(where: { $0.caseInsensitiveCompare(req.itemName) == .orderedSame }) {
                        runningApps.append(req.itemName)
                    }
                }
                await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)
                await pushFrameIfObserving(to: peer)
            } else {
                await sendStatus(.badPath, forOpcode: dgram.handlerID, to: peer)
            }

        case ANAOpcodes.renameWorkstation:
            guard config.privileges.contains(.changeSettings) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            if let name = try? ANAWireCodec.decodeRename(dgram.payload), !name.isEmpty {
                config.computerName = name
                desktopState.computerName = name
                log.renamedTo.append(name)
                await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)
            } else {
                await sendStatus(.generalError, forOpcode: dgram.handlerID, to: peer)
            }

        case ANAOpcodes.keepalive:
            break

        case ANAOpcodes.fileCopyControl:
            guard config.privileges.contains(.copyInstall) else {
                await sendStatus(.noPrivileges, forOpcode: dgram.handlerID, to: peer); return
            }
            await sendStatus(.ok, forOpcode: dgram.handlerID, to: peer)

        case ANAOpcodes.fileTransferStart:
            await handleMockFileTransferStart(dgram.payload, from: peer)

        case ANAOpcodes.fileTransferData:
            await handleMockFileTransferData(dgram.payload, from: peer)

        case ANAOpcodes.fileTransferStatus:
            await handleMockFileTransferProbe(dgram.payload, from: peer)

        case ANAOpcodes.audioControl:
            await handleAudioControl(dgram.payload, from: peer)
        case ANAOpcodes.screenControl:
            await handleScreenControl(dgram.payload, from: peer)

        case ANAOpcodes.screenData:
            await handleIncomingShareScreenData(dgram.payload, from: peer)

        case ANAOpcodes.inputEvent:
            await handleInputEvent(dgram.payload, from: peer)

        case ANAOpcodes.textChatAdmin:
            await handleTextChat(dgram.payload, from: peer)

        default:
            await sendStatus(.unsupportedVersion, forOpcode: dgram.handlerID, to: peer)
        }
    }

    private func handleAudioControl(_ payload: Data, from peer: PeerKey) async {
        guard payload.count == ANAAudioConstants.controlPacketSize,
              let ctrl = try? ANAAudioControlPacket.decode(payload) else {
            return
        }
        log.audioControlPackets.append(ctrl)

        if ctrl.command == .queryStatus {
            let active = peers[peer]?.audioCommand ?? .idle
            let reply = ANAAudioControlPacket(
                command: active,
                sampleRateFixed: peers[peer]?.audioSampleRateFixed ?? 0,
                sampleSize: ANAAudioConstants.defaultSampleSizeBits,
                compression: peers[peer]?.audioCompression ?? .pcm,
                addresses: peers[peer]?.audioPeers ?? []
            )
            await send(
                ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.audioControl, body: reply.encode()),
                to: peer
            )
            return
        }

        guard config.privileges.contains(.sendMessages) else {
            await sendStatus(.noPrivileges, forOpcode: ANAOpcodes.audioControl, to: peer)
            return
        }

        switch ctrl.command {
        case .startReceive:
            peers[peer]?.audioCommand = .startReceive
            peers[peer]?.audioCompression = ctrl.compression
            peers[peer]?.audioSampleRateFixed = ctrl.sampleRateFixed
            peers[peer]?.audioPeers = ctrl.addresses
            await sendStatus(.ok, forOpcode: ANAOpcodes.audioControl, to: peer)

        case .startTalk:
            peers[peer]?.audioCommand = .startTalk
            peers[peer]?.audioCompression = ctrl.compression
            peers[peer]?.audioSampleRateFixed = ctrl.sampleRateFixed
            peers[peer]?.audioPeers = ctrl.addresses
            await sendStatus(.ok, forOpcode: ANAOpcodes.audioControl, to: peer)

        case .startSend:
            peers[peer]?.audioCommand = .startSend
            peers[peer]?.audioCompression = ctrl.compression
            peers[peer]?.audioSampleRateFixed = ctrl.sampleRateFixed
            peers[peer]?.audioPeers = ctrl.addresses
            await sendStatus(.ok, forOpcode: ANAOpcodes.audioControl, to: peer)

        case .stop, .idle:
            peers[peer]?.audioCommand = .idle
            peers[peer]?.audioPeers = []
            await sendStatus(.ok, forOpcode: ANAOpcodes.audioControl, to: peer)

        case .queryStatus:
            break
        }
    }

    private func handleAudioData(_ payload: Data, from peer: PeerKey) async {
        guard let session = peers[peer],
              session.audioCommand == .startReceive || session.audioCommand == .startTalk else {
            return
        }
        log.audioDataPacketsReceived += 1
        log.audioDataBytesReceived += payload.count
        log.lastAudioDataPayload = Array(payload)
        // In Two-Way Talk mode, echo the received `0x0033` audio payload back to the Admin
        // so automated loopback tests verify bidirectional audio streaming end-to-end.
        if session.audioCommand == .startTalk {
            await send(ANADatagram(handlerID: ANAOpcodes.audioData, payload: payload), to: peer)
        }
    }

    // MARK: - Text Chat Simulation (`0x0035` / `0x0036`)

    /// Configure an optional auto-reply callback for mock Text Chat testing. When returning a
    /// non-empty string, the mock agent sends `0x0036 sub=3` text followed by `Next Line`.
    public func setChatAutoResponder(_ responder: (@Sendable (String) -> String?)?) {
        chatAutoResponder = responder
    }

    /// Simulate the workstation user typing live characters into `Text Chat With Administrator`
    /// (`0x0036 sub=3`, matching `ARD Agent` `FUN_0000ec88`).
    public func simulatePeerChatTyping(_ text: String) async {
        guard let peer = activeChatPeer else { return }
        await send(
            ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.text(text))),
            to: peer
        )
    }

    /// Simulate the workstation user pressing Return / `Next Line` (`0x0036 sub=3`, `[0x03, 0x00, 0x00, 0x00]`).
    public func simulatePeerChatNextLine() async {
        guard let peer = activeChatPeer else { return }
        await send(
            ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.nextLine)),
            to: peer
        )
    }

    /// Simulate the workstation user backspacing their input box to empty (`0x0036 sub=3`, `[0x03, 0x00, 0x00, 0xFF]`).
    public func simulatePeerChatClearLine() async {
        guard let peer = activeChatPeer else { return }
        await send(
            ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.clearLine)),
            to: peer
        )
    }

    /// Simulate the workstation user typing a full message and pressing Return / `Next Line`
    /// (`0x0036 sub=3` text followed immediately by `Next Line` commit).
    public func simulatePeerChatMessage(_ text: String) async {
        await simulatePeerChatTyping(text)
        await simulatePeerChatNextLine()
    }

    /// Simulate a `0x0036 sub=4` keepalive heartbeat from the workstation.
    public func simulatePeerChatKeepalive() async {
        guard let peer = activeChatPeer else { return }
        await send(
            ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.keepalive)),
            to: peer
        )
    }

    /// Simulate the workstation closing the chat session (`0x0036 sub=2`).
    public func simulatePeerChatClose() async {
        guard let peer = activeChatPeer else { return }
        activeChatPeer = nil
        activeChatRemoteLine = ""
        await send(
            ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.close)),
            to: peer
        )
    }

    /// Current live administrator line displayed on the mock workstation.
    public func currentChatAdminLine() -> String {
        activeChatRemoteLine
    }

    private func handleTextChat(_ payload: Data, from peer: PeerKey) async {
        // Mirror authentic `ARD Agent` `Handler_0x35 @ 0x0003b56c` validation order.
        guard config.privileges.contains(.sendMessages) else {
            await sendStatus(.noPrivileges, forOpcode: ANAOpcodes.textChatAdmin, to: peer)
            return
        }
        if desktopState.isScreenLocked {
            await sendStatus(.screenLocked, forOpcode: ANAOpcodes.textChatAdmin, to: peer)
            return
        }
        guard let packet = try? ANAWireCodec.decodeTextChat(payload) else {
            await sendStatus(.generalError, forOpcode: ANAOpcodes.textChatAdmin, to: peer)
            return
        }

        if let existing = activeChatPeer, existing != peer {
            await sendStatus(.inUse, forOpcode: ANAOpcodes.textChatAdmin, to: peer)
            return
        }

        log.chatPackets.append(packet)

        switch packet {
        case .open(_, let adminComputerName):
            activeChatPeer = peer
            activeChatRemoteLine = ""
            log.chatOpenCount += 1
            log.chatAdminName = adminComputerName
            await sendStatus(.ok, forOpcode: ANAOpcodes.textChatAdmin, to: peer)

        case .close:
            if !activeChatRemoteLine.isEmpty {
                log.chatLines.append(activeChatRemoteLine)
                activeChatRemoteLine = ""
            }
            activeChatPeer = nil
            log.chatCloseCount += 1
            await sendStatus(.ok, forOpcode: ANAOpcodes.textChatAdmin, to: peer)

        case .text(let line):
            if activeChatPeer == nil {
                activeChatPeer = peer
                await sendStatus(.ok, forOpcode: ANAOpcodes.textChatAdmin, to: peer)
            }
            activeChatRemoteLine = line
            if let responder = chatAutoResponder, let reply = responder(line), !reply.isEmpty {
                await simulatePeerChatMessage(reply)
            }

        case .nextLine:
            if !activeChatRemoteLine.isEmpty {
                log.chatLines.append(activeChatRemoteLine)
                activeChatRemoteLine = ""
            }

        case .clearLine:
            activeChatRemoteLine = ""

        case .keepalive:
            log.chatKeepaliveCount += 1
            // Echo `0x0036 sub=4` keepalive back to simulate an active workstation dialog.
            await send(
                ANADatagram(handlerID: ANAOpcodes.textChatClient, payload: ANAWireCodec.encodeTextChat(.keepalive)),
                to: peer
            )
        }
    }
    private func handleScreenControl(_ payload: Data, from peer: PeerKey) async {
        guard let ctrl = try? ANAWireCodec.decodeScreenControl(payload) else {
            await sendStatus(.generalError, forOpcode: ANAOpcodes.screenControl, to: peer)
            return
        }

        switch ctrl.subcommandRaw {
        case ANAScreenShareSubcommand.queryDisplay.rawValue:
            let stateSub: UInt16
            let activeSid: UInt16
            if peers[peer]?.receivingSharedScreen == true {
                stateSub = ANAScreenShareSubcommand.startShareScreen.rawValue
                activeSid = peers[peer]?.shareSessionID ?? 0
            } else if peers[peer]?.observing == true {
                stateSub = ANAScreenShareSubcommand.startObserveControl.rawValue
                activeSid = peers[peer]?.screenSessionID ?? 0
            } else {
                stateSub = 0
                activeSid = 0
            }
            let reply = ANAScreenShareControl(
                sessionID: activeSid,
                subcommandRaw: stateSub,
                isBusy: false,
                bounds: ANAQuickDrawRect(x: 0, y: 0, width: config.screenWidth, height: config.screenHeight),
                colorDepth: 16,
                isColor: true
            )
            let body = ANAWireCodec.encodeScreenControl(reply)
            await send(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.screenControl, body: body), to: peer)

        case ANAScreenShareSubcommand.startShareScreen.rawValue:
            guard config.privileges.contains(.observeControlLock) else {
                await sendStatus(.noPrivileges, forOpcode: ANAOpcodes.screenControl, to: peer); return
            }
            let sid = ctrl.sessionID != 0 ? ctrl.sessionID : 0x0032
            let w = max(32, ctrl.bounds.width > 0 ? ctrl.bounds.width : config.screenWidth)
            let h = max(32, ctrl.bounds.height > 0 ? ctrl.bounds.height : config.screenHeight)
            let fb = try? ANAFramebuffer(width: w, height: h)
            peers[peer]?.receivingSharedScreen = true
            peers[peer]?.shareSessionID = sid
            peers[peer]?.shareClientIndex = ctrl.clientIndex
            peers[peer]?.shareFramebuffer = fb
            peers[peer]?.shareARQ = ANAScreenARQReceiver(sessionID: sid)
            peers[peer]?.shareClassicBatchSeq = 0
            peers[peer]?.shareClassicBatchMask = 0
            lastSharedScreenFramebuffer = fb
            log.shareScreenStartCount += 1
            await sendStatus(.ok, forOpcode: ANAOpcodes.screenControl, to: peer)
            // Send authentic 22-byte opcode `0x04` Ready (`status = 0x0010`) matching
            // `ARD Agent` `FUN_00033ec0(0x10)` and Classic `Network Assistant Startup` v4.0.3.
            let readyPkt = ANAARQPacket(
                sessionID: sid,
                clientIndex: ctrl.clientIndex,
                sequence: 0,
                status: .ack
            )
            await send(
                ANADatagram(handlerID: ANAOpcodes.screenError, payload: ANAWireCodec.encodeARQPacket(readyPkt)),
                to: peer
            )

        case ANAScreenShareSubcommand.startObserveControl.rawValue:
            guard config.privileges.contains(.observeControlLock) else {
                await sendStatus(.noPrivileges, forOpcode: ANAOpcodes.screenControl, to: peer); return
            }
            peers[peer]?.observing = true
            peers[peer]?.screenSessionID = ctrl.sessionID != 0 ? ctrl.sessionID : 0x0032
            peers[peer]?.useTileProtocol = ctrl.useTileProtocol
            peers[peer]?.nextTileSeq = 1
            peers[peer]?.sentTilePackets.removeAll()
            peers[peer]?.tileHashToSlot.removeAll()
            peers[peer]?.nextCacheSlot = 0
            await sendStatus(.ok, forOpcode: ANAOpcodes.screenControl, to: peer)
            await pushFrameIfObserving(to: peer)

        case ANAScreenShareSubcommand.stopSession.rawValue,
             ANAScreenShareSubcommand.remoteStop.rawValue,
             ANAScreenShareSubcommand.observerLeave.rawValue:
            if peers[peer]?.receivingSharedScreen == true {
                peers[peer]?.receivingSharedScreen = false
                if let fb = peers[peer]?.shareFramebuffer {
                    lastSharedScreenFramebuffer = fb
                }
                log.shareScreenStopCount += 1
            }
            peers[peer]?.observing = false
            framePushTasks.removeValue(forKey: peer)?.cancel()
            pendingFramePushPeers.remove(peer)
            await sendStatus(.ok, forOpcode: ANAOpcodes.screenControl, to: peer)

        case ANAScreenShareSubcommand.requestDirtyRect.rawValue:
            await pushFrameIfObserving(to: peer)

        default:
            await sendStatus(.ok, forOpcode: ANAOpcodes.screenControl, to: peer)
        }
    }

    /// Receive inbound `0x03` Share Screen data packets (`Handler_0x03 @ 0x00020b20`),
    /// composite them into `shareFramebuffer`, and emit authentic `0x05` ARQ ACK/NACK replies.
    private func handleIncomingShareScreenData(_ payload: Data, from peer: PeerKey) async {
        guard var session = peers[peer],
              session.receivingSharedScreen,
              var fb = session.shareFramebuffer,
              let pkt = try? ANAWireCodec.decodeScreenPacket(payload) else { return }

        log.shareScreenPacketsReceived += 1

        switch pkt {
        case .tileStream(let sub, let sid, let seq, let cursor, let tileData, let splitCont, let splitTail):
            guard sid == session.shareSessionID else { return }
            if var arq = session.shareARQ {
                let (ordered, arqReply) = arq.receiveTilePacket(
                    sequence: seq,
                    tileData: tileData,
                    splitContinueBytes: splitCont,
                    splitTailOffset: splitTail,
                    cursor: cursor
                )
                session.shareARQ = arq
                for item in ordered {
                    let orderedPkt = ANAScreenPacket.tileStream(
                        subType: sub,
                        sessionID: sid,
                        packetSeq: item.sequence,
                        cursor: item.cursor,
                        tileData: item.data,
                        splitContinueBytes: item.splitContinueBytes,
                        splitTailOffset: item.splitTailOffset
                    )
                    if let applied = try? fb.apply(orderedPkt) {
                        log.shareScreenTilesApplied += applied
                    }
                }
                session.shareFramebuffer = fb
                lastSharedScreenFramebuffer = fb
                peers[peer] = session
                if let reply = arqReply {
                    await send(
                        ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(reply)),
                        to: peer
                    )
                }
            }

        case .arqProbe(let sid, _, let latestSeq):
            guard sid == session.shareSessionID, var arq = session.shareARQ else { return }
            let reply = arq.handleProbe(latestSeq: latestSeq)
            session.shareARQ = arq
            peers[peer] = session
            await send(
                ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(reply)),
                to: peer
            )

        case .legacyRect(_, let sid, _, _, let frameSeq, let pktIdx, let lastPktIdx, _, _, let endOfFrame, _, _, _):
            guard sid == session.shareSessionID else { return }
            if frameSeq != session.shareClassicBatchSeq {
                session.shareClassicBatchSeq = frameSeq
                session.shareClassicBatchMask = 0
            }
            if pktIdx < 32 {
                session.shareClassicBatchMask |= (UInt32(1) << UInt32(pktIdx))
            }
            if let applied = try? fb.apply(pkt) {
                log.shareScreenTilesApplied += applied
            }
            session.shareFramebuffer = fb
            lastSharedScreenFramebuffer = fb
            peers[peer] = session
            if pktIdx == lastPktIdx || endOfFrame {
                let count = min(32, Int(lastPktIdx) + 1)
                let expectedMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((UInt32(1) << UInt32(count)) - 1)
                let missing = expectedMask & ~session.shareClassicBatchMask
                let ack = ANAARQPacket(
                    sessionID: sid,
                    clientIndex: session.shareClientIndex,
                    sequence: frameSeq,
                    lastPacketIndex: lastPktIdx,
                    status: missing == 0 ? .ack : .nack,
                    missingBitmask: missing
                )
                await send(
                    ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(ack)),
                    to: peer
                )
            }

        case .clutUpdate(let sid, let frameSeq, let chunkIdx, let lastChunkIdx, _, _, _, _):
            guard sid == session.shareSessionID else { return }
            _ = try? fb.apply(pkt)
            session.shareFramebuffer = fb
            lastSharedScreenFramebuffer = fb
            peers[peer] = session
            if chunkIdx == lastChunkIdx {
                let ack = ANAARQPacket(
                    sessionID: sid,
                    clientIndex: session.shareClientIndex,
                    sequence: frameSeq,
                    lastPacketIndex: lastChunkIdx,
                    status: .ack
                )
                await send(
                    ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(ack)),
                    to: peer
                )
            }

        case .flush(let sid, let frameSeq, let lastPktIdx):
            guard sid == session.shareSessionID else { return }
            let ack = ANAARQPacket(
                sessionID: sid,
                clientIndex: session.shareClientIndex,
                sequence: frameSeq,
                lastPacketIndex: lastPktIdx,
                status: .ack
            )
            await send(
                ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(ack)),
                to: peer
            )

        case .stop:
            if session.receivingSharedScreen {
                session.receivingSharedScreen = false
                if let fb = session.shareFramebuffer {
                    lastSharedScreenFramebuffer = fb
                }
                log.shareScreenStopCount += 1
            }
            peers[peer] = session

        case .keepalive, .monoCursor, .colorCursor:
            _ = try? fb.apply(pkt)
            session.shareFramebuffer = fb
            lastSharedScreenFramebuffer = fb
            peers[peer] = session
        }
    }

    private func handleInputEvent(_ payload: Data, from peer: PeerKey) async {
        guard let session = peers[peer] else { return }
        if session.sessionCipher != nil && payload.count == ANAConstants.encryptedInputEventSize {
            log.encryptedInputCount += 1
        }
        guard let ev = try? ANAWireCodec.decodeInputEvent(payload, cipher: session.sessionCipher) else { return }
        log.inputEvents.append(ev)

        guard !desktopState.isScreenLocked else { return }
        desktopState.cursorX = Int(ev.location.h)
        desktopState.cursorY = Int(ev.location.v)

        switch ev.what {
        case .mouseDown:
            if desktopState.activeAlert != nil {
                desktopState.activeAlert = nil
            }
        case .keyDown, .autoKey:
            let kc = ev.adbKeyCode
            let ch = ev.macRomanChar
            if kc == ANAKeyEvent.ADBKeyCode.returnKey {
                desktopState.documentLines.append("")
            } else if kc == ANAKeyEvent.ADBKeyCode.delete {
                if var last = desktopState.documentLines.popLast() {
                    if !last.isEmpty { last.removeLast(); desktopState.documentLines.append(last) }
                }
            } else if ch >= 0x20, let s = String(bytes: [ch], encoding: .ascii) {
                if desktopState.documentLines.isEmpty { desktopState.documentLines.append(s) }
                else { desktopState.documentLines[desktopState.documentLines.count - 1].append(s) }
            }
        default:
            break
        }
        scheduleCoalescedFramePush(to: peer)
    }

    // MARK: - Authentic 32×32 Adaptive-Palette Tile Stream Emission (`0x03`)

    /// Coalesce input-triggered frame pushes per peer so bursts of `0x20` keystrokes/clicks do
    /// not synchronously stall the DDP/UDP receive loop behind redundant full-screen renders
    /// while `0x2D` ping probes and subsequent input datagrams are waiting to be drained.
    private func scheduleCoalescedFramePush(to peer: PeerKey) {
        guard peers[peer]?.observing == true else { return }
        pendingFramePushPeers.insert(peer)
        guard framePushTasks[peer] == nil else { return }
        framePushTasks[peer] = Task { [weak self] in
            // Yield once so back-to-back burst input/ping packets already queued on the socket
            // are drained before rendering and transmitting the updated desktop frame.
            await Task.yield()
            await self?.drainCoalescedFramePushes(for: peer)
        }
    }

    private func drainCoalescedFramePushes(for peer: PeerKey) async {
        defer { framePushTasks.removeValue(forKey: peer) }
        while !Task.isCancelled && pendingFramePushPeers.remove(peer) != nil {
            guard peers[peer]?.observing == true else { return }
            await pushFrameIfObserving(to: peer)
        }
    }

    private func pushFrameIfObserving(to peer: PeerKey) async {
        guard var session = peers[peer], session.observing else { return }
        let expectedSessionID = session.screenSessionID
        let w = config.screenWidth
        let h = config.screenHeight
        let rgba = ANASyntheticDesktop.render(width: w, height: h, state: desktopState)

        let maxTileBytes: Int
        switch peer {
        case .appleTalk: maxTileBytes = ANAConstants.maxDDPPayloadSize - 28 // 554 B fits full 4-bpp 32x32 tiles in 582 B DDP
        case .udp: maxTileBytes = ANAConstants.udpDefaultChunkSize - 28
        }

        if !session.useTileProtocol {
            // Classic 8-bit CLUT + legacy rect mode (`0x03 sub=5` + `sub=2`).
            let clutBytes = Data(ANAMacSystemPalette.entries.flatMap { [$0.r, $0.g, $0.b] })
            let c0 = ANAScreenPacket.clutUpdate(
                sessionID: session.screenSessionID, frameSeq: session.nextTileSeq,
                chunkIndex: 0, lastChunkIndex: 1, depth: 8, isColor: true, ctSeed: 1,
                rgbBytes: clutBytes.prefix(512)
            )
            let c1 = ANAScreenPacket.clutUpdate(
                sessionID: session.screenSessionID, frameSeq: session.nextTileSeq,
                chunkIndex: 1, lastChunkIndex: 1, depth: 8, isColor: true, ctSeed: 1,
                rgbBytes: clutBytes.dropFirst(512)
            )
            await send(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(c0)), to: peer)
            await send(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(c1)), to: peer)

            // Emit horizontal strips fitting within MTU.
            let rowsPerChunk = max(1, maxTileBytes / max(1, w))
            var y = 0
            var idx: UInt16 = 0
            while y < h {
                let rh = min(rowsPerChunk, h - y)
                var strip = Data(capacity: w * rh)
                for row in y..<(y + rh) {
                    let base = row * w * 4
                    for col in 0..<w {
                        let p = base + col * 4
                        strip.append(ANAMacSystemPalette.nearestIndex(r: rgba[p], g: rgba[p + 1], b: rgba[p + 2]))
                    }
                }
                let rectPkt = ANAScreenPacket.legacyRect(
                    subType: 2,
                    sessionID: session.screenSessionID,
                    chunkIndex: idx,
                    isLargeMTU: maxTileBytes > 512,
                    frameSeq: session.nextTileSeq,
                    packetIndex: idx,
                    lastPacketIndex: UInt16((h + rowsPerChunk - 1) / rowsPerChunk - 1),
                    rect: ANAQuickDrawRect(x: 0, y: y, width: w, height: rh),
                    rowBytes: UInt16(w),
                    endOfFrame: (y + rh) >= h,
                    depthShift: 0, // 8-bit (`pixels >> 0` per `PROC_500.bin @ 0x00001fd4` & `PROC_501.bin @ 0x10002048`)
                    cursor: ANAQuickDrawPoint(x: Int16(desktopState.cursorX), y: Int16(desktopState.cursorY)),
                    pixelData: strip
                )
                await send(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(rectPkt)), to: peer)
                y += rh
                idx &+= 1
            }
            session.nextTileSeq &+= 1
            if var latest = peers[peer], latest.observing, latest.screenSessionID == expectedSessionID {
                latest.nextTileSeq = session.nextTileSeq
                peers[peer] = latest
            }
            return
        }

        // Modern ARD 1.0–1.2 / ANA 4.0 32×32 Adaptive-Palette RGB555 Tile Stream (`0x03 sub=0x0D`).
        let tilesPerRow = (w + 31) / 32
        let tilesPerCol = (h + 31) / 32
        let totalTiles = tilesPerRow * tilesPerCol
        let cursorPt = ANAQuickDrawPoint(x: Int16(desktopState.cursorX), y: Int16(desktopState.cursorY))

        var batch = Data()
        for tileIdx in 0..<totalTiles {
            guard let extracted = try? ANAFramebuffer.extractRGB555Tile(
                fromRGBA: rgba, sourceWidth: w, sourceHeight: h, tileIndex: tileIdx
            ) else { continue }

            // Check sender tile cache mirror for repeated/unchanged 32×32 tiles!
            var hasher = Hasher()
            hasher.combine(extracted.width)
            hasher.combine(extracted.height)
            for px in extracted.rgb555 { hasher.combine(px) }
            let hash = hasher.finalize()

            let encoded: Data
            if let hitSlot = session.tileHashToSlot[hash],
               let hit = try? ANATileCodec.encodeTile(
                   tileIndex: tileIdx,
                   width: extracted.width,
                   height: extracted.height,
                   rgb555: extracted.rgb555,
                   cacheHitSlot: hitSlot
               ) {
                encoded = hit
            } else {
                let slot = session.nextCacheSlot
                guard let fresh = try? ANATileCodec.encodeTile(
                    tileIndex: tileIdx,
                    width: extracted.width,
                    height: extracted.height,
                    rgb555: extracted.rgb555,
                    cacheSlot: slot
                ) else { continue }
                // Non-solid tiles (word0 bit 15 clear and word1 != 1) populate the receiver's cache.
                let isFastSolid = fresh.count >= 2 && (fresh[0] & 0x80) != 0
                let isExplicitSolid = fresh.count >= 4 && !isFastSolid && fresh[2] == 0 && fresh[3] == 1
                if !isFastSolid && !isExplicitSolid {
                    session.tileHashToSlot[hash] = slot
                    session.nextCacheSlot = UInt16((Int(slot) + 1) % ANAConstants.tileCacheSlotCount)
                }
                encoded = fresh
            }

            if !batch.isEmpty && batch.count + encoded.count > maxTileBytes {
                await emitTileBatch(batch, cursor: cursorPt, session: &session, to: peer)
                batch.removeAll(keepingCapacity: true)
            }
            if encoded.count <= maxTileBytes {
                batch.append(encoded)
            }
        }

        if !batch.isEmpty {
            await emitTileBatch(batch, cursor: cursorPt, session: &session, to: peer)
        }
        // Re-read `peers[peer]` after suspension so concurrent logout / stopSession / input
        // updates are never clobbered by the pre-await `session` copy.
        if var latest = peers[peer], latest.observing, latest.screenSessionID == expectedSessionID {
            latest.nextTileSeq = session.nextTileSeq
            latest.sentTilePackets = session.sentTilePackets
            latest.tileHashToSlot = session.tileHashToSlot
            latest.nextCacheSlot = session.nextCacheSlot
            peers[peer] = latest
        }
    }

    private func emitTileBatch(
        _ tileBytes: Data,
        cursor: ANAQuickDrawPoint,
        session: inout PeerSession,
        to peer: PeerKey
    ) async {
        let seq = session.nextTileSeq
        session.nextTileSeq &+= 1
        let pkt = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: session.screenSessionID,
            packetSeq: seq,
            cursor: cursor,
            tileData: tileBytes
        )
        let payload = ANAWireCodec.encodeScreenPacket(pkt)
        session.sentTilePackets[seq] = payload
        // Retain only the 32-packet ARQ sliding window.
        if seq > UInt32(ANAConstants.arqWindowSize) {
            session.sentTilePackets.removeValue(forKey: seq - UInt32(ANAConstants.arqWindowSize))
        }
        await send(ANADatagram(handlerID: ANAOpcodes.screenData, payload: payload), to: peer)
    }

    private func currentInventoryReport() -> ANAInventoryReport {
        let base = config.inventory
        let atStr = ddpSocket.map { "\($0.boundAddress.network).\($0.boundAddress.node).\($0.boundAddress.socket)" } ?? base.appleTalkAddress
        return ANAInventoryReport(
            computerName: config.computerName,
            machineModel: base.machineModel,
            cpuDescription: base.cpuDescription,
            ramMegabytes: base.ramMegabytes,
            osVersion: base.osVersion,
            networkAssistantVersion: base.networkAssistantVersion,
            appleTalkAddress: atStr,
            ipAddress: base.ipAddress,
            macAddress: base.macAddress,
            screenWidth: UInt16(config.screenWidth),
            screenHeight: UInt16(config.screenHeight),
            colorDepthBits: 16,
            frontmostApplication: desktopState.frontmostApplication,
            runningApplications: runningApps,
            mountedVolumes: base.mountedVolumes,
            uptimeSeconds: base.uptimeSeconds,
            isScreenLocked: desktopState.isScreenLocked,
            curtainMessage: desktopState.isScreenLocked ? desktopState.curtainMessage : "",
            currentUser: config.username
        )
    }
}
