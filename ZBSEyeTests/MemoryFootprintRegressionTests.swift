import CoreGraphics
import CoreImage
import CoreVideo
import Darwin.Mach
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest

final class MemoryFootprintRegressionTests: XCTestCase {
    func testPerceptualHashMatchesAcross32BitChannelOrdersAndDetectsQuadrantEdits() throws {
        let width = 256
        let height = 160
        let bgra = try makePixelBuffer(width: width, height: height, format: kCVPixelFormatType_32BGRA)
        let argb = try makePixelBuffer(width: width, height: height, format: kCVPixelFormatType_32ARGB)
        let planar = try makePixelBuffer(
            width: width,
            height: height,
            format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )

        fillGradientPattern(bgra, format: kCVPixelFormatType_32BGRA)
        fillGradientPattern(argb, format: kCVPixelFormatType_32ARGB)

        let bgraHashes = try XCTUnwrap(ScreenFramePerceptualHash.tileHashes(pixelBuffer: bgra))
        let argbHashes = try XCTUnwrap(ScreenFramePerceptualHash.tileHashes(pixelBuffer: argb))
        XCTAssertNil(
            ScreenFramePerceptualHash.tileHashes(pixelBuffer: planar),
            "planar YUV buffers must cleanly return nil so FramePipeline uses its CIImage fallback"
        )

        XCTAssertEqual(bgraHashes.count, 5)
        XCTAssertEqual(bgraHashes, argbHashes)

        // Mutating ONLY the bottom-right quadrant must preserve the top-left, top-right, and
        // bottom-left quadrant hashes while flipping bits in the bottom-right quadrant hash.
        paintCheckerboardInBottomRightQuadrant(bgra)
        let editedHashes = try XCTUnwrap(ScreenFramePerceptualHash.tileHashes(pixelBuffer: bgra))
        XCTAssertEqual(editedHashes[1], bgraHashes[1], "top-left quadrant must stay unchanged")
        XCTAssertEqual(editedHashes[2], bgraHashes[2], "top-right quadrant must stay unchanged")
        XCTAssertEqual(editedHashes[3], bgraHashes[3], "bottom-left quadrant must stay unchanged")
        let bottomRightHamming = (editedHashes[4] ^ bgraHashes[4]).nonzeroBitCount
        XCTAssertGreaterThanOrEqual(
            bottomRightHamming,
            8,
            "bottom-right quadrant edit must move its own tile hash (old CIImage crop bug left quadrants dead)"
        )
    }

    func testPerceptualHashReturnsSingleHashForTinyFrame() throws {
        let small = try makePixelBuffer(width: 32, height: 32, format: kCVPixelFormatType_32BGRA)
        fillGradientPattern(small, format: kCVPixelFormatType_32BGRA)
        let hashes = try XCTUnwrap(ScreenFramePerceptualHash.tileHashes(pixelBuffer: small))
        XCTAssertEqual(hashes.count, 1)
    }

    func testEmbeddingTokenBucketingUsesFixedFiveBucketsAndExactMaskedMean() throws {
        XCTAssertNil(EmbeddingTokenBucketing.prepare(tokens: []))

        let cases: [(count: Int, expectedBucket: Int)] = [
            (1, 32),
            (17, 32),
            (32, 32),
            (33, 64),
            (64, 64),
            (65, 128),
            (128, 128),
            (129, 256),
            (256, 256),
            (257, 512),
            (512, 512),
            (700, 512),
        ]
        for entry in cases {
            let raw = (0..<entry.count).map { Int32(10 + ($0 % 100)) }
            let prepared = try XCTUnwrap(
                EmbeddingTokenBucketing.prepare(tokens: raw, padTokenID: 1)
            )
            let expectedReal = min(entry.count, EmbeddingTokenBucketing.maxTokens)
            XCTAssertEqual(prepared.bucketLength, entry.expectedBucket)
            XCTAssertEqual(prepared.realTokenCount, expectedReal)
            XCTAssertEqual(prepared.paddedTokens.count, entry.expectedBucket)
            XCTAssertEqual(prepared.attentionMask.count, entry.expectedBucket)
            XCTAssertEqual(Array(prepared.paddedTokens.prefix(expectedReal)), Array(raw.prefix(expectedReal)))
            XCTAssertTrue(prepared.paddedTokens.dropFirst(expectedReal).allSatisfy { $0 == 1 })
            XCTAssertTrue(prepared.attentionMask.prefix(expectedReal).allSatisfy { $0 == 1.0 })
            XCTAssertTrue(prepared.attentionMask.dropFirst(expectedReal).allSatisfy { $0 == 0.0 })
        }

        // Verify masked sum -> mean -> L2 normalization matches direct unpadded mean -> L2 norm.
        let token0: [Float] = [3.0, 0.0, 0.0, 4.0]
        let token1: [Float] = [3.0, 0.0, 0.0, 4.0]
        let maskedSum = zip(token0, token1).map(+)
        let normalized = try XCTUnwrap(
            EmbeddingTokenBucketing.normalizeMeanFromMaskedSum(
                maskedSum,
                realTokenCount: 2,
                expectedDim: 4
            )
        )
        XCTAssertEqual(normalized[0], 0.6, accuracy: 1e-5)
        XCTAssertEqual(normalized[1], 0.0, accuracy: 1e-5)
        XCTAssertEqual(normalized[2], 0.0, accuracy: 1e-5)
        XCTAssertEqual(normalized[3], 0.8, accuracy: 1e-5)
        XCTAssertNil(
            EmbeddingTokenBucketing.normalizeMeanFromMaskedSum(
                [Float.nan, 1, 2, 3],
                realTokenCount: 1,
                expectedDim: 4
            )
        )
    }

    func testFrameImageTranscoderDownscalesWithoutUpscalingAndWithoutCIContext() throws {
        let largeHEIC = try makeHEICData(width: 1600, height: 1000)
        let downscaledJPEG = try XCTUnwrap(FrameImageTranscoder.heicToJPEG(largeHEIC, maxDim: 640))
        let largeDims = try imageDimensions(of: downscaledJPEG)
        XCTAssertEqual(max(largeDims.width, largeDims.height), 640)

        let smallHEIC = try makeHEICData(width: 320, height: 200)
        let preservedJPEG = try XCTUnwrap(FrameImageTranscoder.heicToJPEG(smallHEIC, maxDim: 1280))
        let smallDims = try imageDimensions(of: preservedJPEG)
        XCTAssertEqual(smallDims.width, 320)
        XCTAssertEqual(smallDims.height, 200)
    }

    func testRepeatedCIContextRendersWithoutClearCachesStayBoundedInFootprint() throws {
        let opts: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .allowLowPower: true,
            .name: "ZBSEyeMemoryRegressionTest",
        ]
        let ciContext: CIContext = if let dev = MTLCreateSystemDefaultDevice() {
            CIContext(mtlDevice: dev, options: opts)
        } else {
            CIContext(options: opts)
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let heicOpts: [CIImageRepresentationOption: Any] = [
            .init(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.45,
        ]
        let pb = try makePixelBuffer(width: 1280, height: 800, format: kCVPixelFormatType_32BGRA)
        fillGradientPattern(pb, format: kCVPixelFormatType_32BGRA)

        // Warm up initial shader compilation once.
        for _ in 0..<3 {
            autoreleasepool {
                let ci = CIImage(cvPixelBuffer: pb)
                _ = ciContext.heifRepresentation(of: ci, format: .RGBA8, colorSpace: colorSpace, options: heicOpts)
                _ = ciContext.createCGImage(ci.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)),
                                            from: CGRect(x: 0, y: 0, width: 640, height: 400))
            }
        }
        let baselineBytes = currentPhysicalFootprintBytes()

        for i in 0..<60 {
            autoreleasepool {
                _ = ScreenFramePerceptualHash.tileHashes(pixelBuffer: pb)
                let ci = CIImage(cvPixelBuffer: pb)
                if let heic = ciContext.heifRepresentation(of: ci, format: .RGBA8, colorSpace: colorSpace, options: heicOpts),
                   i % 10 == 0 {
                    _ = FrameImageTranscoder.heicToJPEG(heic, maxDim: 640)
                }
                _ = ciContext.createCGImage(ci.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)),
                                            from: CGRect(x: 0, y: 0, width: 640, height: 400))
            }
        }

        let afterBytes = currentPhysicalFootprintBytes()
        let growthBytes = Int64(afterBytes) - Int64(baselineBytes)
        XCTAssertLessThan(
            growthBytes,
            48 * 1024 * 1024,
            "60 frames of HEIC + OCR downscale + JPEG transcode without clearCaches() must stay bounded (grew \(growthBytes) B)"
        )
    }

    func testSharedModelBundlePoolCoalescesColdLoadsAndHonorsMidLoadAndIdleUnload() async throws {
        let gate = ControlledBundleLoaderGate()
        let evictions = EvictionReasonLog()
        let pool = SharedModelBundlePool<Int>(
            retryInterval: .milliseconds(50),
            idleTTL: .milliseconds(40),
            onEvict: { reason in
                Task { await evictions.record(reason) }
            },
            loader: {
                await gate.load()
            }
        )

        // 1) Cold-start stampede: two concurrent callers must trigger exactly ONE underlying load,
        //    and an intervening `requestUnload()` while that load is still in flight must keep the
        //    bundle alive for both callers and evict immediately once the second lease releases.
        async let caller1 = pool.acquire()
        async let caller2 = pool.acquire()
        try await waitUntil { await gate.waiterCount() == 1 }
        // Give caller2 a turn to join `inFlightLoad` before opening the gate.
        try await Task.sleep(for: .milliseconds(10))
        let activeDuringLoad = await pool.currentActiveLeases
        XCTAssertEqual(activeDuringLoad, 2)

        // Simulate Call start / MLX barrier requesting unload mid-load!
        await pool.requestUnload()

        await gate.complete(with: 42)
        let b1 = await caller1
        let b2 = await caller2
        XCTAssertEqual(b1, 42)
        XCTAssertEqual(b2, 42)
        let loadsAfterStampede = await gate.totalLoadCalls()
        XCTAssertEqual(loadsAfterStampede, 1, "concurrent cold acquires must coalesce onto one load")

        // Still resident while caller2 holds its lease after caller1 releases.
        await pool.release()
        let residentWithOneLease = await pool.isResident
        XCTAssertTrue(residentWithOneLease)

        // Releasing the final lease must honour the mid-load `requestUnload()` immediately without
        // waiting for the idle TTL.
        await pool.release()
        let residentAfterFinalRelease = await pool.isResident
        XCTAssertFalse(residentAfterFinalRelease)

        // 2) Reload and verify automatic idle-TTL eviction when no explicit `requestUnload()` occurs.
        async let caller3 = pool.acquire()
        try await waitUntil { await gate.waiterCount() == 1 }
        await gate.complete(with: 99)
        let b3 = await caller3
        XCTAssertEqual(b3, 99)
        let residentBeforeIdle = await pool.isResident
        XCTAssertTrue(residentBeforeIdle)
        await pool.release()
        try await waitUntil(timeout: .seconds(1)) { await !pool.isResident }
        let totalLoads = await gate.totalLoadCalls()
        XCTAssertEqual(totalLoads, 2)
    }

    func testVectorBackfillIdleCoalescingBreaks60SecondResonanceWithoutDelayingActiveWork() {
        let policy = VectorBackfillIdleCoalescingPolicy(
            userIdleThresholdSec: 180,
            coldStartBatchThreshold: 12,
            maxColdDeferral: .seconds(300)
        )
        let t0 = ContinuousClock.now

        // Active user: single row drains immediately and keeps model warm for subsequent frames.
        XCTAssertEqual(
            policy.decide(
                pendingCount: 1,
                isModelResident: false,
                userIdleSeconds: 15,
                firstDeferredAt: nil,
                now: t0
            ),
            .drainNow(unloadImmediatelyAfterDrain: false)
        )

        // Extended user idle + warm model + trickle row: drain final row and immediately unload
        // to break the 60s capture vs 60s TTL lock-in.
        XCTAssertEqual(
            policy.decide(
                pendingCount: 1,
                isModelResident: true,
                userIdleSeconds: 240,
                firstDeferredAt: nil,
                now: t0
            ),
            .drainNow(unloadImmediatelyAfterDrain: true)
        )

        // Extended user idle + cold model + trickle row: defer cold load until batch threshold or max deferral.
        XCTAssertEqual(
            policy.decide(
                pendingCount: 2,
                isModelResident: false,
                userIdleSeconds: 240,
                firstDeferredAt: nil,
                now: t0
            ),
            .deferColdLoad(firstDeferredAt: t0)
        )
        XCTAssertEqual(
            policy.decide(
                pendingCount: 4,
                isModelResident: false,
                userIdleSeconds: 360,
                firstDeferredAt: t0,
                now: t0.advanced(by: .seconds(120))
            ),
            .deferColdLoad(firstDeferredAt: t0)
        )

        // Once 5-minute max deferral elapses, flush the accumulated trickle rows and unload immediately.
        XCTAssertEqual(
            policy.decide(
                pendingCount: 5,
                isModelResident: false,
                userIdleSeconds: 500,
                firstDeferredAt: t0,
                now: t0.advanced(by: .seconds(300))
            ),
            .drainNow(unloadImmediatelyAfterDrain: true)
        )

        // Full batch threshold during idle drains immediately without waiting 5 minutes.
        XCTAssertEqual(
            policy.decide(
                pendingCount: 12,
                isModelResident: false,
                userIdleSeconds: 500,
                firstDeferredAt: t0,
                now: t0.advanced(by: .seconds(60))
            ),
            .drainNow(unloadImmediatelyAfterDrain: false)
        )
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @escaping @Sendable () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition timed out")
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            format,
            nil,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    private func fillGradientPattern(_ pixelBuffer: CVPixelBuffer, format: OSType) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)

        for y in 0..<height {
            let row = y * bpr
            for x in 0..<width {
                let r = UInt8((x * 255) / max(1, width - 1))
                let g = UInt8((y * 255) / max(1, height - 1))
                let b = UInt8(((x ^ y) * 3) & 0xFF)
                let off = row + x * 4
                switch format {
                case kCVPixelFormatType_32BGRA:
                    ptr[off + 0] = b
                    ptr[off + 1] = g
                    ptr[off + 2] = r
                    ptr[off + 3] = 255
                case kCVPixelFormatType_32RGBA:
                    ptr[off + 0] = r
                    ptr[off + 1] = g
                    ptr[off + 2] = b
                    ptr[off + 3] = 255
                case kCVPixelFormatType_32ARGB:
                    ptr[off + 0] = 255
                    ptr[off + 1] = r
                    ptr[off + 2] = g
                    ptr[off + 3] = b
                default:
                    break
                }
            }
        }
    }

    private func paintCheckerboardInBottomRightQuadrant(_ pixelBuffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)

        for y in (height / 2)..<height {
            let row = y * bpr
            for x in (width / 2)..<width {
                let bright: UInt8 = (((x / 16) + (y / 16)) % 2 == 0) ? 255 : 0
                let off = row + x * 4
                ptr[off + 0] = bright
                ptr[off + 1] = bright
                ptr[off + 2] = bright
                ptr[off + 3] = 255
            }
        }
    }

    private func makeHEICData(width: Int, height: Int) throws -> Data {
        let pb = try makePixelBuffer(width: width, height: height, format: kCVPixelFormatType_32BGRA)
        fillGradientPattern(pb, format: kCVPixelFormatType_32BGRA)
        let ci = CIImage(cvPixelBuffer: pb)
        let ctx = CIContext(options: [.cacheIntermediates: false])
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return try XCTUnwrap(ctx.heifRepresentation(of: ci, format: .RGBA8, colorSpace: cs, options: [:]))
    }

    private func imageDimensions(of data: Data) throws -> (width: Int, height: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let w = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let h = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        return (w, h)
    }

    private func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

private actor ControlledBundleLoaderGate {
    private var calls = 0
    private var continuations: [CheckedContinuation<Int?, Never>] = []

    func load() async -> Int? {
        calls += 1
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func waiterCount() -> Int { continuations.count }
    func totalLoadCalls() -> Int { calls }

    func complete(with value: Int?) {
        let waiters = continuations
        continuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }
}

private actor EvictionReasonLog {
    private var reasons: [String] = []
    func record(_ reason: String) { reasons.append(reason) }
    func all() -> [String] { reasons }
}
