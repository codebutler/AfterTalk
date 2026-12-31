// ANASyntheticDesktop.swift
// AppleNetworkAssistant
//
// Draws a simple Classic Mac OS 9 desktop for the desktop app's demo machines and screenshots.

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
            canvas.drawText(String(alert.senderDescription.prefix(38)), x: dlgX + 52, y: dlgY + 18, color: .black)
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
