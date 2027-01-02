import Foundation
import ClassicMacFormats

/// Draws the photos inside a QuickDraw picture, which ``MacPICTDecoder`` can't decode, with the image decoder of the
/// system or the browser.
enum PICTImages {
    /// Returns the picture with its photos in their places.
    ///
    /// Returns `nil` if there are none, if none can be decoded here, or if one photo is the whole picture: then
    /// ``DecodedPICT/embeddedImageData`` is better, because it has the full resolution.
    ///
    /// - Parameter decoded: The result of decoding `data`, if the caller has it already.
    static func draw(in data: Data, decoded: DecodedPICT? = nil) async -> DecodedPICT? {
        // A picture from someone else can be made to take seconds, so not on the main actor.
        await Task.detached(priority: .userInitiated) { () -> DecodedPICT? in
            guard let picture = decoded ?? MacPICTDecoder.decode(data), picture.embeddedImageData == nil,
                  !picture.embeddedImages.isEmpty else { return nil }
            var pixelsLeft = MacPICTDecoder.maxPixels
            var images: [DecodedPICTImage?] = []
            for file in picture.embeddedImages {
                var image: DecodedPICTImage?
                if pixelsLeft > 0, let pixels = await PlatformBridge.decodeImageAsync(file) {
                    pixelsLeft -= pixels.width * pixels.height
                    image = DecodedPICTImage(rgba: pixels.rgba, width: pixels.width, height: pixels.height)
                }
                images.append(image)
            }
            guard images.contains(where: { $0 != nil }) else { return nil }
            return MacPICTDecoder.decode(data, hasFileHeader: picture.hadFileHeader, embeddedImages: images)
        }.value
    }
}
