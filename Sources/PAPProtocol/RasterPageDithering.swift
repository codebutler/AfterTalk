// RasterPageDithering.swift
// PAPProtocol
//
// Prepares pages for dot matrix and inkjet printers: what fits on their paper, and shades made of dots.

extension ClassicPrinterType {
    /// The largest picture that one Letter or A4 page holds, in dots, and the dots per inch.
    ///
    /// - ImageWriter II: `ESC n`, 72 dpi, 8 inches wide.
    /// - ImageWriter LQ: `ESC C`, 216 dpi, 6.67 inches wide.
    /// - DeskWriter: PCL 3 raster at 150 dpi, 8 inches wide.
    /// - Color StyleWriter 4100, 4500 and 6500: PCL 3 raster at 300 dpi, 8 inches wide.
    /// - EPSON Stylus: ESC/P 2 raster at 360 dpi, 8 inches wide.
    public var printableArea: (width: Int, height: Int, dpi: Int) {
        switch self {
        case .imageWriterII: (576, 720, 72)
        case .imageWriterLQ: (1440, 2160, 216)
        case .deskWriter, .laserWriter, .styleWriter, .epsonShared, .canonShared, .laserWriter300: (1200, 1500, 150)
        case .colorStyleWriter4500, .colorStyleWriter6500: (2400, 3000, 300)
        case .epsonStylus: (ESCP2Encoder.printableWidth, 10 * ESCP2Encoder.dpi, ESCP2Encoder.dpi)
        }
    }

    /// The rows at the top and bottom of a sheet that the printer can't reach, together, or `nil` if unknown.
    ///
    /// - EPSON Stylus: 9 points above and 40 below (`model_0.xml`, Stylus Color, Gutenprint 5.3.4).
    /// - Color StyleWriter 6500: 1 mm above and 11.7 mm below, together half an inch, as the DeskJet 850C (`pclcap.c`, `pcl3` 3.3).
    /// - Color StyleWriter 4100 and 4500: 0.04 inches above and 0.46 below, and 0.13 more below in color, as the
    ///   DeskJet 600 series (`hpdj6xx_and_8xx_sizes` and `hpdj680c_sizes`, same source).
    /// - DeskWriter: 0.1 inches above and 0.57 below, as the DeskJet (`hpdj500_sizes`, same source).
    /// - ImageWriters: none, but the form feed after the last band has to start on the same sheet. Else it ejects the
    ///   next one.
    public func sheetEdges(color: Bool) -> Int? {
        switch self {
        case .epsonStylus: ESCP2Encoder.dpi * (9 + 40) / 72
        case .colorStyleWriter4500: 300 * (color ? 63 : 50) / 100
        case .colorStyleWriter6500: 300 / 2
        case .deskWriter: 150 * 67 / 100 + 1
        case .imageWriterII: 8
        case .imageWriterLQ: 24
        case .laserWriter, .styleWriter, .epsonShared, .canonShared, .laserWriter300: nil
        }
    }
}

extension RasterPage {
    /// This page with every color channel either full or empty, for printers whose dots have no shades.
    ///
    /// Spreads the error of each pixel over its neighbours (Floyd, R. W. & Steinberg, L., 1976, "An Adaptive
    /// Algorithm for Spatial Greyscale"). Without `color`, the result is black and white.
    public func dithered(color: Bool) -> RasterPage {
        let w = width
        let h = height
        var out = RasterPage(width: w, height: h, dpiX: dpiX, dpiY: dpiY)

        // Only the row being dithered and the one below it are kept, since errors go no further down.
        let channels = color ? 3 : 1

        /// Row `y` as brightness, or as red, green and blue one after the other.
        func values(ofRow y: Int) -> [Float] {
            guard y < h else { return [] }
            var row = [Float](repeating: 0, count: w * channels)
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if color {
                    for channel in 0..<3 { row[x * 3 + channel] = Float(rgba[idx + channel]) }
                } else {
                    let brightness = Int(rgba[idx]) * 299 + Int(rgba[idx + 1]) * 587 + Int(rgba[idx + 2]) * 114
                    row[x] = Float(brightness) / 1000.0
                }
            }
            return row
        }

        var row = values(ofRow: 0)
        for y in 0..<h {
            var below = values(ofRow: y + 1)
            for x in 0..<w {
                let idx = (y * w + x) * 4
                for channel in 0..<channels {
                    let p = x * channels + channel
                    let oldVal = row[p]
                    let newVal: Float = oldVal < 128.0 ? 0.0 : 255.0
                    let qErr = oldVal - newVal
                    if newVal == 0 {
                        out.hasInk = true
                        for target in color ? channel...channel : 0...2 { out.rgba[idx + target] = 0 }
                    }

                    // Floyd-Steinberg kernel: 7/16 right, 3/16 bottom-left, 5/16 bottom, 1/16 bottom-right.
                    if x + 1 < w { row[p + channels] += qErr * (7.0 / 16.0) }
                    if y + 1 < h {
                        if x > 0 { below[p - channels] += qErr * (3.0 / 16.0) }
                        below[p] += qErr * (5.0 / 16.0)
                        if x + 1 < w { below[p + channels] += qErr * (1.0 / 16.0) }
                    }
                }
            }
            row = below
        }
        return out
    }
}
