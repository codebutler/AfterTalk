// UprightImage.swift
// Utilities
//
// Loading a picture the way up it is meant to be seen.

#if canImport(ImageIO) && canImport(CoreGraphics)
public import CoreGraphics
import Foundation
public import ImageIO

/// How the first picture of `source` has to be turned or mirrored to be upright, 1 to 8, where 1 is not at all
/// (EXIF 2.3, Section 4.6.4, tag 274).
public func imageOrientation(of source: CGImageSource) -> Int {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
}

/// The first picture of `source`, turned and mirrored as its EXIF orientation says (EXIF 2.3, Section 4.6.4, tag 274).
///
/// Phones store the pixels as the sensor sees them and only note how the phone was held.
/// `CGImageSourceCreateImageAtIndex` returns those pixels as they are, so an upright photo would appear sideways.
public func uprightImage(from source: CGImageSource) -> CGImage? {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    guard imageOrientation(of: source) != 1,
          let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    // Only the function for thumbnails can apply the orientation. With this size it doesn't make the picture smaller.
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(width, height),
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}
#endif
