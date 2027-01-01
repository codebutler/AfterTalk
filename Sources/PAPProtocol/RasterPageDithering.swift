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
    /// - Color StyleWriter 6500: PCL 3 raster at 300 dpi, 8 inches wide.
    /// - EPSON Stylus: ESC/P 2 raster at 360 dpi, 8 inches wide.
    public var printableArea: (width: Int, height: Int, dpi: Int) {
        switch self {
        case .imageWriterII: (576, 720, 72)
        case .imageWriterLQ: (1440, 2160, 216)
        case .deskWriter, .laserWriter, .styleWriter, .laserWriter300: (1200, 1500, 150)
        case .colorStyleWriter6500: (2400, 3000, 300)
        case .epsonStylus: (ESCP2Encoder.printableWidth, 10 * ESCP2Encoder.dpi, ESCP2Encoder.dpi)
        }
    }

    /// The rows at the top and bottom of a sheet that the printer can't reach, together, or `nil` if unknown.
    ///
    /// - EPSON Stylus: 9 points above and 40 below (`model_0.xml`, Stylus Color, Gutenprint 5.3.4).
    /// - Color StyleWriter 6500: 1 mm above and 11.7 mm below, together half an inch, as the DeskJet 850C (`pclcap.c`, `pcl3` 3.3).
    public var sheetEdges: Int? {
        switch self {
        case .epsonStylus: ESCP2Encoder.dpi * (9 + 40) / 72
        case .colorStyleWriter6500: 300 / 2
        case .laserWriter, .imageWriterII, .imageWriterLQ, .deskWriter, .styleWriter, .laserWriter300: nil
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

        if !color {
            var err = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let idx = (y * w + x) * 4
                    let r = Int(rgba[idx]) * 299
                    let g = Int(rgba[idx + 1]) * 587
                    let b = Int(rgba[idx + 2]) * 114
                    err[y * w + x] = Float(r + g + b) / 1000.0
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    let p = y * w + x
                    let oldVal = err[p]
                    let newVal: Float = oldVal < 128.0 ? 0.0 : 255.0
                    let qErr = oldVal - newVal
                    let c = UInt8(newVal)
                    out.setPixel(x: x, y: y, color: RasterColor(r: c, g: c, b: c), markInk: c == 0)

                    // Floyd-Steinberg kernel: 7/16 right, 3/16 bottom-left, 5/16 bottom, 1/16 bottom-right.
                    if x + 1 < w { err[p + 1] += qErr * (7.0 / 16.0) }
                    if y + 1 < h {
                        if x > 0 { err[p + w - 1] += qErr * (3.0 / 16.0) }
                        err[p + w] += qErr * (5.0 / 16.0)
                        if x + 1 < w { err[p + w + 1] += qErr * (1.0 / 16.0) }
                    }
                }
            }
            return out
        }

        // Color Floyd-Steinberg per RGB channel (quantized to 0 or 255 for 4-color ribbon/CMYK separation).
        var rBuf = [Float](repeating: 255, count: w * h)
        var gBuf = [Float](repeating: 255, count: w * h)
        var bBuf = [Float](repeating: 255, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let p = y * w + x
                let idx = p * 4
                rBuf[p] = Float(rgba[idx])
                gBuf[p] = Float(rgba[idx + 1])
                bBuf[p] = Float(rgba[idx + 2])
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                let p = y * w + x
                let oldR = rBuf[p], oldG = gBuf[p], oldB = bBuf[p]
                let newR: Float = oldR < 128.0 ? 0.0 : 255.0
                let newG: Float = oldG < 128.0 ? 0.0 : 255.0
                let newB: Float = oldB < 128.0 ? 0.0 : 255.0
                let eR = oldR - newR, eG = oldG - newG, eB = oldB - newB
                out.setPixel(
                    x: x,
                    y: y,
                    color: RasterColor(r: UInt8(newR), g: UInt8(newG), b: UInt8(newB)),
                    markInk: newR == 0 || newG == 0 || newB == 0
                )
                func spread(_ idx: Int, _ weight: Float) {
                    rBuf[idx] += eR * weight
                    gBuf[idx] += eG * weight
                    bBuf[idx] += eB * weight
                }
                if x + 1 < w { spread(p + 1, 7.0 / 16.0) }
                if y + 1 < h {
                    if x > 0 { spread(p + w - 1, 3.0 / 16.0) }
                    spread(p + w, 5.0 / 16.0)
                    if x + 1 < w { spread(p + w + 1, 1.0 / 16.0) }
                }
            }
        }
        return out
    }
}
