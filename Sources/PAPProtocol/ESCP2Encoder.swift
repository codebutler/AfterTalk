// ESCP2Encoder.swift
// PAPProtocol
//
// Makes print jobs in ESC/P 2, the language of EPSON Stylus inkjet printers.
//
// Specification references:
// - EPSON ESC/P Reference Manual (December 1997), Command Summary: `ESC ( U` (p. C-50), `ESC ( v` (p. C-39),
//   `ESC ( G` (p. C-169), `ESC .` (p. C-172), `ESC r` (p. C-193); Recommended Operations,
//   "Sending Graphics Data" (p. R-65).
// - Gutenprint developer's manual, chapter "ESC/P2": a run of equal bytes is coded as in TIFF PackBits, and a
//   page ends with a form feed and `ESC @`.

public import Foundation

/// Makes ESC/P 2 jobs for EPSON Stylus printers, in four inks or in black only.
///
/// Uses only commands that every ESC/P 2 printer has: one size of dot, four inks, 360 dpi. Later printers
/// can do better with commands that older ones don't know.
public enum ESCP2Encoder {
    /// Dots per inch, in both directions.
    public static let dpi = 360
    /// Dots from the left to the right end of a line: 8 inches, which fit on Letter and A4 paper.
    public static let printableWidth = 8 * dpi

    private static let esc: UInt8 = 0x1B
    /// `ESC @` puts all settings back (p. R-4 wants it first and last).
    private static let reset: [UInt8] = [esc, 0x40]
    /// Lines that one `ESC .` holds. The command takes 1, 8 or 24 (p. C-172).
    private static let bandHeight = 24

    /// Inks as `ESC r` numbers them (p. C-193).
    private enum Ink: UInt8 {
        case black = 0, magenta = 1, cyan = 2, yellow = 4
    }

    /// Prints text with the printer's own font. Characters outside ASCII become question marks, because it isn't
    /// known which character table the printer uses.
    public static func encodeText(_ text: String) -> Data {
        var job = Data(reset)
        for character in text.replacing("\r\n", with: "\n") {
            switch character {
            case "\n", "\r": job.append(contentsOf: [0x0D, 0x0A])
            case "\t", "\u{0C}": job.append(character.asciiValue!)
            case " "..."~": job.append(character.asciiValue ?? 0x3F)
            default: job.append(0x3F)
            }
        }
        job.append(0x0C)
        job.append(contentsOf: reset)
        return job
    }

    /// Prints a picture at ``dpi``, from the left edge and the first line that the printer can reach.
    ///
    /// Each pixel is printed or not, so dither the picture first if it has shades.
    public static func encodeImage(_ page: RasterPage, color: Bool) -> Data {
        var job = Data(reset)
        job.append(contentsOf: [esc, 0x28, 0x47, 1, 0, 1]) // ESC ( G: graphics mode
        // ESC ( U: one unit is 10/3600 inch, a dot. ESC ( v counts in units.
        job.append(contentsOf: [esc, 0x28, 0x55, 1, 0, UInt8(3600 / dpi)])

        let inks: [Ink] = color ? [.black, .cyan, .magenta, .yellow] : [.black]
        let width = min(page.width, printableWidth)
        let rowBytes = (width + 7) / 8
        // How far the paper must move before the next band. Blank bands only add to it, so that the blank end of
        // a page can't push it onto a second sheet.
        var feed = 0

        for top in stride(from: 0, to: page.height, by: bandHeight) {
            var planes = [[UInt8]](repeating: [UInt8](repeating: 0, count: rowBytes * bandHeight), count: inks.count)
            var used = [Bool](repeating: false, count: inks.count)
            for y in top..<min(top + bandHeight, page.height) {
                let row = (y - top) * rowBytes
                for x in 0..<width {
                    guard let ink = ink(for: page.pixel(x: x, y: y), color: color) else { continue }
                    for index in inks.indices where ink.contains(inks[index]) {
                        planes[index][row + x / 8] |= 0x80 >> (x % 8) // The leftmost dot is the highest bit.
                        used[index] = true
                    }
                }
            }

            if used.contains(true) {
                if feed > 0 {
                    job.append(contentsOf: [esc, 0x28, 0x76, 2, 0]) // ESC ( v: move down
                    appendLittleEndian(feed, to: &job)
                    feed = 0
                }
                for index in inks.indices where used[index] {
                    if color { job.append(contentsOf: [esc, 0x72, inks[index].rawValue]) } // ESC r
                    // ESC . 1: run lengths, both densities in 1/3600 inch, lines, dots per line.
                    let density = UInt8(3600 / dpi)
                    job.append(contentsOf: [esc, 0x2E, 1, density, density, UInt8(bandHeight)])
                    appendLittleEndian(width, to: &job)
                    for row in 0..<bandHeight {
                        let bytes = Array(planes[index][row * rowBytes..<(row + 1) * rowBytes])
                        job.append(contentsOf: VintagePrinterEncoder.compressPCL3TIFFPackBits(bytes))
                    }
                    job.append(0x0D) // Back to the left edge for the next ink.
                }
            }
            feed += bandHeight
        }
        job.append(0x0C)
        job.append(contentsOf: reset)
        return job
    }

    /// Which inks a pixel takes, or `nil` for none.
    private static func ink(for pixel: RasterColor, color: Bool) -> [Ink]? {
        let inks = VintagePrinterEncoder.inks(for: pixel, color: color)
        var result: [Ink] = []
        if inks.k { result.append(.black) }
        if inks.c { result.append(.cyan) }
        if inks.m { result.append(.magenta) }
        if inks.y { result.append(.yellow) }
        return result.isEmpty ? nil : result
    }

    private static func appendLittleEndian(_ value: Int, to job: inout Data) {
        job.append(UInt8(value & 0xFF))
        job.append(UInt8(value >> 8 & 0xFF))
    }
}
