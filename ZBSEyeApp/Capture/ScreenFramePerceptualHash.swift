import CoreVideo
import Foundation

/// Zero-GPU, stack-allocated 8x8 perceptual luminance hash (aHash) computed directly over a
/// locked 32-bit `CVPixelBuffer` (`BGRA` / `RGBA` / `ARGB`).
///
/// Why CPU over `CIContext.createCGImage`:
/// - Duplicate frames (the vast majority of 3-second fallback ticks) no longer wake Metal,
///   allocate `CIImage`/`CGImage`/`CFData` wrappers, or retain `IOSurface` textures on
///   Swift Concurrency worker threads.
/// - All four quadrant tiles sample their true sub-rectangles in-place (`< 20 µs` for a
///   2560x1600 frame, 5 x 64 x 16 pixel reads, zero heap allocations for luma buffers).
enum ScreenFramePerceptualHash {
    private struct ChannelOffsets {
        let r: Int
        let g: Int
        let b: Int
    }

    private static func channelOffsets(for pixelFormat: OSType) -> ChannelOffsets? {
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA:
            // Little-endian BGRA in memory: [B, G, R, A]
            return ChannelOffsets(r: 2, g: 1, b: 0)
        case kCVPixelFormatType_32RGBA:
            // [R, G, B, A]
            return ChannelOffsets(r: 0, g: 1, b: 2)
        case kCVPixelFormatType_32ARGB:
            // [A, R, G, B]
            return ChannelOffsets(r: 1, g: 2, b: 3)
        default:
            return nil
        }
    }

    /// Returns `[whole, topLeft, topRight, bottomLeft, bottomRight]` when dimensions are `>= 64x64`,
    /// or `[whole]` for tiny frames. Returns `nil` if the buffer is planar or uses a non-32-bit RGB format.
    static func tileHashes(pixelBuffer: CVPixelBuffer) -> [UInt64]? {
        guard !CVPixelBufferIsPlanar(pixelBuffer),
              let channels = channelOffsets(for: CVPixelBufferGetPixelFormatType(pixelBuffer)) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return [0] }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= width * 4,
              let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)

        let whole = rectHash(
            ptr: ptr,
            bytesPerRow: bytesPerRow,
            channels: channels,
            rx: 0,
            ry: 0,
            rw: width,
            rh: height
        )
        guard width >= 64, height >= 64 else {
            return [whole]
        }

        let halfW = width / 2
        let halfH = height / 2
        var hashes: [UInt64] = []
        hashes.reserveCapacity(5)
        hashes.append(whole)
        hashes.append(
            rectHash(
                ptr: ptr, bytesPerRow: bytesPerRow, channels: channels,
                rx: 0, ry: 0, rw: halfW, rh: halfH
            )
        )
        hashes.append(
            rectHash(
                ptr: ptr, bytesPerRow: bytesPerRow, channels: channels,
                rx: halfW, ry: 0, rw: width - halfW, rh: halfH
            )
        )
        hashes.append(
            rectHash(
                ptr: ptr, bytesPerRow: bytesPerRow, channels: channels,
                rx: 0, ry: halfH, rw: halfW, rh: height - halfH
            )
        )
        hashes.append(
            rectHash(
                ptr: ptr, bytesPerRow: bytesPerRow, channels: channels,
                rx: halfW, ry: halfH, rw: width - halfW, rh: height - halfH
            )
        )
        return hashes
    }

    private static func rectHash(
        ptr: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        channels: ChannelOffsets,
        rx: Int,
        ry: Int,
        rw: Int,
        rh: Int
    ) -> UInt64 {
        guard rw > 0, rh > 0 else { return 0 }
        let subGrid = 4
        let invSamples = 1.0 / Double(subGrid * subGrid)

        return withUnsafeTemporaryAllocation(of: Double.self, capacity: 64) { lumas in
            var totalLuma = 0.0
            for cy in 0..<8 {
                let y0 = ry + (cy * rh) / 8
                let y1 = max(y0 + 1, min(ry + rh, ry + ((cy + 1) * rh) / 8))
                let spanY = y1 - y0

                for cx in 0..<8 {
                    let x0 = rx + (cx * rw) / 8
                    let x1 = max(x0 + 1, min(rx + rw, rx + ((cx + 1) * rw) / 8))
                    let spanX = x1 - x0

                    var cellSum = 0.0
                    for sy in 0..<subGrid {
                        let py = min(ry + rh - 1, y0 + ((2 * sy + 1) * spanY) / (2 * subGrid))
                        let rowOffset = py * bytesPerRow
                        for sx in 0..<subGrid {
                            let px = min(rx + rw - 1, x0 + ((2 * sx + 1) * spanX) / (2 * subGrid))
                            let off = rowOffset + px * 4
                            let r = Double(ptr[off + channels.r])
                            let g = Double(ptr[off + channels.g])
                            let b = Double(ptr[off + channels.b])
                            cellSum += 0.299 * r + 0.587 * g + 0.114 * b
                        }
                    }

                    let cellMean = cellSum * invSamples
                    let idx = cy * 8 + cx
                    lumas[idx] = cellMean
                    totalLuma += cellMean
                }
            }

            let mean = totalLuma / 64.0
            var hash: UInt64 = 0
            for i in 0..<64 where lumas[i] >= mean {
                hash |= (UInt64(1) << UInt64(i))
            }
            return hash
        }
    }
}
