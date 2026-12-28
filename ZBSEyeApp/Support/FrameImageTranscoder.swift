import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Zero-Metal HEIC/image -> downscaled JPEG transcoder for REST and MCP endpoints.
///
/// Using a throwaway `CIContext()` per HTTP/MCP request initializes a fresh Metal context with
/// `cacheIntermediates: true` and leaks ~50-100 MB of GPU textures under bursty agent inspection.
/// `ImageIO` decodes and downscales directly without creating a `CIContext`, and `autoreleasepool`
/// drains all intermediate `CGImageSource`/`CGImage`/`CFData` buffers before returning.
enum FrameImageTranscoder {
    static func heicToJPEG(
        _ data: Data,
        maxDim: CGFloat = 1280,
        quality: CGFloat = 0.82
    ) -> Data? {
        guard !data.isEmpty, maxDim >= 1 else { return nil }
        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
            ]
            guard let source = CGImageSourceCreateWithData(
                data as CFData,
                sourceOptions as CFDictionary
            ) else {
                return nil
            }

            let targetMax = max(1, Int(maxDim.rounded()))
            var effectiveMaxPixel = targetMax
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = props[kCGImagePropertyPixelWidth] as? Int,
               let height = props[kCGImagePropertyPixelHeight] as? Int,
               width > 0, height > 0 {
                effectiveMaxPixel = min(targetMax, max(width, height))
            }

            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, effectiveMaxPixel),
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                thumbOptions as CFDictionary
            ) else {
                return nil
            }

            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                out as CFMutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            let destOptions: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.1), 1.0),
            ]
            CGImageDestinationAddImage(destination, cgImage, destOptions as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return out as Data
        }
    }
}
