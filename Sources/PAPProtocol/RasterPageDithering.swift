// RasterPageDithering.swift
// PAPProtocol
//
// Prepares pages for dot matrix and inkjet printers: shades made of dots.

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
