import Foundation
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif
import AlasModel

/// Project icon images at the size a Remote client draws them. Staged file
/// names carry a hash of their content, so an entry never goes stale.
@MainActor
enum RemoteProjectIconImages {
    /// A phone's header tile at 3x.
    static let maxPixelSize = 66
    private static var cache: [String: Data?] = [:]

    static func thumbnail(imagePath: String) -> Data? {
        if let cached = cache[imagePath] { return cached }
        let data = png(of: ProjectIconImageStaging.url(for: imagePath), maxPixelSize: maxPixelSize)
        cache[imagePath] = .some(data)
        return data
    }

    /// Nil where ImageIO is missing (Linux): the client draws the icon's letters.
    nonisolated static func png(of url: URL, maxPixelSize: Int) -> Data? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary)
        else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
        #else
        return nil
        #endif
    }
}
