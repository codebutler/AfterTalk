// PreviewImageSize.swift
// AfterTalkGUI
//
// How large a picture may be to be decoded, and to be a texture.

/// The largest sizes for pictures in previews.
enum PreviewImageSize {
    /// Larger pictures are not decoded. 64 million pixels are 256 MB in memory.
    static let maxPixels = 64 * 1024 * 1024
    /// The longest side of a texture that every graphics chip takes.
    static let maxTextureSide = 4096

    static func canDecode(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxPixels / height
    }

    /// The picture, made smaller if it is too large for a texture. Each new pixel is the average of those
    /// it replaces.
    static func fitTexture(_ rgba: [UInt8], width: Int, height: Int) -> (rgba: [UInt8], width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > maxTextureSide, rgba.count >= width * height * 4 else { return (rgba, width, height) }
        let newWidth = max(1, width * maxTextureSide / longest)
        let newHeight = max(1, height * maxTextureSide / longest)
        var result = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        rgba.withUnsafeBufferPointer { source in
            result.withUnsafeMutableBufferPointer { target in
                for y in 0..<newHeight {
                    let top = y * height / newHeight, bottom = max(top + 1, (y + 1) * height / newHeight)
                    for x in 0..<newWidth {
                        let left = x * width / newWidth, right = max(left + 1, (x + 1) * width / newWidth)
                        var red = 0, green = 0, blue = 0, alpha = 0
                        for row in top..<bottom {
                            var index = (row * width + left) * 4
                            for _ in left..<right {
                                red += Int(source[index])
                                green += Int(source[index + 1])
                                blue += Int(source[index + 2])
                                alpha += Int(source[index + 3])
                                index += 4
                            }
                        }
                        let count = (bottom - top) * (right - left)
                        let index = (y * newWidth + x) * 4
                        target[index] = UInt8(red / count)
                        target[index + 1] = UInt8(green / count)
                        target[index + 2] = UInt8(blue / count)
                        target[index + 3] = UInt8(alpha / count)
                    }
                }
            }
        }
        return (result, newWidth, newHeight)
    }
}
