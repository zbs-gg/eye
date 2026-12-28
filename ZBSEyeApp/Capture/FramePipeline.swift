import Foundation
import ScreenCaptureKit
import CoreImage
import CoreVideo
import CoreGraphics
import ImageIO
import Vision
import Metal

struct OCRLine: Sendable {
    var text: String
    var confidence: Double
    var bbox: CGRect?     // normalized bbox from Vision (0..1, origin bottom-left) — for "click on what was found" / future redaction
}

/// CGImage is immutable and thread-safe — safe to run off the actor for OCR.
struct SendableCGImage: @unchecked Sendable { let image: CGImage }

/// GCD work does not inherit Swift task cancellation. The token lets queued
/// Vision work decline to start, and lets already-running synchronous Vision
/// discard its result once the screenshot-priority boundary closes.
private final class OCRCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

struct ProcessedFrame: Sendable {
    var heicData: Data
    var hashes: [UInt64]
    var contentEpoch: UInt64
    var streamGeneration: Int64
    var phash: UInt64
    var fingerprint: String
    var isDuplicate: Bool
    var width: Int
    var height: Int
    var ocr: [OCRLine]
    var displayID: UInt32   // which display we actually captured (monitorId in the DB)
}

/// FramePipelineActor (per Pro): capture + encode + hash + OCR in ONE isolation domain. CGImage/
/// CVPixelBuffer live and die here; only a Sendable ProcessedFrame goes out. A reused
/// Metal CIContext. Perceptual-hash dedup (stores a UInt64, not the buffer).
actor FramePipeline {
    private struct ActiveStream {
        let stream: SCStream
        let generation: Int64
        var displayID: CGDirectDisplayID
        var width: Int
        var height: Int
        let excludedBundleIDs: Set<String>
        let excludedApplications: Set<ScreenCaptureFilterApplication>
        let protectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot
        let userIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot
    }

    private struct StartingStream {
        let stream: SCStream
        let generation: Int64
        let controlRevision: UInt64
        let startHandshake: ScreenStreamStartHandshake
    }

    private struct StreamIdentity: Equatable {
        let stream: SCStream
        let generation: Int64
        let startHandshake: ScreenStreamStartHandshake?

        static func == (lhs: Self, rhs: Self) -> Bool {
            ObjectIdentifier(lhs.stream) == ObjectIdentifier(rhs.stream)
        }
    }

    private let config: CaptureConfig
    private let resourceCoordinator: SCKResourceCoordinator
    private let eventFence: ScreenStreamEventFence
    private let ciContext: CIContext
    private let streamOutput: ScreenCaptureStreamOutput
    private let immediateStopController: ScreenStreamImmediateStopController
    private let sampleQueue = DispatchQueue(
        label: "com.zbseye.screen.samples",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private var cachedContentAt: ContinuousClock.Instant?
    private var cachedContent: SCShareableContent?
    private var cachedProtectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot?
    private var cachedUserIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot?
    private var contentEpoch = CaptureContentEpoch()
    private var deduplication = ScreenFrameDeduplicationPolicy()
    private var activeStream: ActiveStream?
    private var startingStream: StartingStream?
    private var stopOwnership = ScreenStreamStopOwnership<StreamIdentity>()
    private var stopWaiters: [CheckedContinuation<Bool, Never>] = []
    private var ensureOwnershipHeld = false
    private var ensureOwnershipWaiters: [CheckedContinuation<Void, Never>] = []
    private var nextStreamGeneration: Int64 = 0
    private var controlRevision: UInt64 = 0
    private var lastPrivacyInventoryIncompleteSummary: String?

    init(
        config: CaptureConfig,
        resourceCoordinator: SCKResourceCoordinator,
        eventFence: ScreenStreamEventFence,
        eventSink: @escaping @MainActor @Sendable (ScreenStreamEventEnvelope) -> Void
    ) {
        self.config = config
        self.resourceCoordinator = resourceCoordinator
        self.eventFence = eventFence
        self.streamOutput = ScreenCaptureStreamOutput(
            livenessTimeoutSeconds: config.streamLivenessTimeoutSec,
            eventSink: eventSink
        )
        self.immediateStopController = ScreenStreamImmediateStopController(
            resourceCoordinator: resourceCoordinator
        )
        // cacheIntermediates:false prevents CIContext from accumulating per-frame intermediate
        // IOSurface textures across renders. IMPORTANT: do NOT call ciContext.clearCaches() per frame —
        // clearCaches() purges CoreImage's compiled Metal UberShader cache, forcing AGXG16XFamilyDevice
        // to compile and leak 4 new AGX::HAL200::ComputeProgramVariant objects on every single frame
        // (~5.4 GB Malloc + 1.1 GB IOAccelerator + ~40% CPU after 5 days).
        let opts: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .allowLowPower: true,
            .name: "ZBSEyeFramePipeline",
        ]
        if let dev = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: dev, options: opts)
        } else {
            self.ciContext = CIContext(options: opts)
        }
    }

    @discardableResult
    func invalidateContent() async -> Bool {
        contentEpoch.invalidate()
        cachedContent = nil
        cachedProtectedApplicationSnapshot = nil
        cachedUserIgnoredApplicationSnapshot = nil
        return await stopPersistentStream(clearHashes: false)
    }

    /// A verified login-session boundary must produce a fresh ordinary frame.
    /// Reset only here: clearing hashes on every app activation would defeat dedup.
    @discardableResult
    func invalidateSessionBoundary() async -> Bool {
        contentEpoch.invalidate()
        cachedContent = nil
        cachedProtectedApplicationSnapshot = nil
        cachedUserIgnoredApplicationSnapshot = nil
        deduplication.reset()
        return await stopPersistentStream(clearHashes: false)
    }

    /// Rebuild only Eye-owned disposable ScreenCaptureKit/dedup state. User
    /// intent, privacy configuration, and learned AX capability live elsewhere.
    @discardableResult
    func resetDisposableState() async -> Bool {
        contentEpoch.invalidate()
        cachedContent = nil
        cachedProtectedApplicationSnapshot = nil
        cachedUserIgnoredApplicationSnapshot = nil
        deduplication.reset()
        return await stopPersistentStream(clearHashes: false)
    }

    /// The output bridge is independently locked and Sendable, so a native
    /// screenshot signal can cancel a waiting frame immediately even while the
    /// pipeline actor is inside synchronous HEIC work.
    nonisolated func discardPendingIntent() {
        streamOutput.cancelPendingFrame()
    }

    /// Starts the physical SCK stop before returning to the native screenshot
    /// callback. Actor-owned state is reconciled by
    /// `yieldPersistentStreamToNativeScreenshot()` afterwards.
    @discardableResult
    nonisolated func requestNativeScreenshotYield() -> Bool {
        guard let stream = streamOutput.closeAdmissionForNativeScreenshot() else {
            return false
        }
        return immediateStopController.requestStop(stream: stream)
    }

    /// Native screenshots outrank Eye's visual continuity. Stop only Eye's
    /// persistent screen stream; system audio and microphone capture continue.
    /// The next ordinary capture intent recreates one stream after the quiet
    /// window instead of competing with macOS for the current screenshot.
    @discardableResult
    func yieldPersistentStreamToNativeScreenshot() async -> Bool {
        let hadPhysicalStream = activeStream != nil || startingStream != nil
        let stopped = await stopPersistentStream(clearHashes: false)
        if hadPhysicalStream, stopped {
            Log.capture.info("eye_screen_stream_yielded_for_native_screenshot")
        }
        return stopped
    }

    private func currentContent(
        expectedEpoch: UInt64,
        protectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot,
        userIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot
    ) async throws -> SCShareableContent {
        if cachedProtectedApplicationSnapshot != protectedApplicationSnapshot
            || cachedUserIgnoredApplicationSnapshot != userIgnoredApplicationSnapshot {
            cachedContent = nil
            cachedProtectedApplicationSnapshot = nil
            cachedUserIgnoredApplicationSnapshot = nil
        }
        // KVO runningApplications and display-parameter observers already invalidate this cache
        // immediately on privacy or display topology changes; a 30s background TTL avoids hammering
        // WindowServer with SCShareableContent IPC every 3 seconds (which can trigger CoreAudio
        // ClientTimeout glitches in GPU-accelerated apps like Chrome).
        if let c = cachedContent, let cachedContentAt,
           ContinuousClock.now - cachedContentAt < .seconds(30) { return c }
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard contentEpoch.contains(expectedEpoch) else { throw CaptureError.staleGeneration }
        cachedContentAt = .now
        cachedContent = c
        cachedProtectedApplicationSnapshot = protectedApplicationSnapshot
        cachedUserIgnoredApplicationSnapshot = userIgnoredApplicationSnapshot
        return c
    }

    private static func filterIdentity(_ app: SCRunningApplication) -> ScreenCaptureFilterApplication {
        ScreenCaptureFilterApplication(
            processIdentifier: Int32(app.processID),
            bundleIdentifier: app.bundleIdentifier,
            applicationName: app.applicationName
        )
    }

    private func invalidateAfterPrivacyApplicationChange() {
        contentEpoch.invalidate()
        cachedContent = nil
        cachedProtectedApplicationSnapshot = nil
        cachedUserIgnoredApplicationSnapshot = nil
    }

    private func display(
        matching displayID: CGDirectDisplayID?,
        in content: SCShareableContent
    ) throws -> SCDisplay {
        guard let display = content.displays.first(where: {
            displayID == nil || $0.displayID == displayID
        }) ?? content.displays.first else { throw CaptureError.noDisplay }
        return display
    }

    private func captureFilter(
        display: SCDisplay,
        excludedApplications: [SCRunningApplication]
    ) -> SCContentFilter {
        // Display capture keeps macOS sharing controls out of each app's title
        // bar. The caller must attest all privacy exclusions before constructing
        // this filter; never silently fall back to application/window sharing.
        SCContentFilter(display: display, excludingApplications: excludedApplications, exceptingWindows: [])
    }

    private func streamConfiguration(for display: SCDisplay) -> SCStreamConfiguration {
        let (width, height) = Self.cappedSize(
            display.width,
            display.height,
            maxDim: config.maxCaptureDim
        )
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.minimumFrameInterval = CMTime(
            seconds: max(2.0, config.streamFrameIntervalSec),
            preferredTimescale: 600
        )
        configuration.queueDepth = max(1, config.streamQueueDepth)
        return configuration
    }

    /// SCK may finish an update while callbacks produced by the old filter are
    /// still queued. This fence lets every older callback finish before the
    /// output bridge is rebound to a new logical generation.
    private func drainSampleQueue() async {
        await withCheckedContinuation { continuation in
            sampleQueue.async {
                continuation.resume()
            }
        }
    }

    private func acquireEnsureOwnership() async {
        guard ensureOwnershipHeld else {
            ensureOwnershipHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            ensureOwnershipWaiters.append(continuation)
        }
    }

    private func releaseEnsureOwnership() {
        guard !ensureOwnershipWaiters.isEmpty else {
            ensureOwnershipHeld = false
            return
        }
        let next = ensureOwnershipWaiters.removeFirst()
        // Ownership transfers directly; the flag deliberately stays true.
        next.resume()
    }

    private func waitForInFlightStop() async -> Bool {
        guard stopOwnership.stopping != nil else { return true }
        return await withCheckedContinuation { continuation in
            stopWaiters.append(continuation)
        }
    }

    /// Keeps one physical stream alive. Focus moving to another display updates
    /// the existing stream in place; only display/privacy/protected topology or
    /// a lifecycle boundary drains it and creates a new generation.
    private func ensurePersistentStream(
        displayID: CGDirectDisplayID?,
        excludedBundleIDs: Set<String>,
        protectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot,
        userIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot
    ) async throws -> ActiveStream {
        await acquireEnsureOwnership()
        defer { releaseEnsureOwnership() }

        while true {
            try Task.checkCancellation()
            let eventRevision = eventFence.snapshot()
            try Task.checkCancellation()
            if stopOwnership.stopping != nil {
                guard await waitForInFlightStop() else {
                    throw CaptureError.streamStopUnconfirmed
                }
                // Every fact observed before a suspended stop is stale. Restart
                // from the ownership/topology gates instead of continuing toward
                // a replacement with pre-stop state.
                continue
            }
            guard startingStream == nil else { throw CaptureError.staleGeneration }
            if let failedStop = stopOwnership.failed {
                if streamOutput.didStopExternally(stream: failedStop.stream) {
                    try? failedStop.stream.removeStreamOutput(streamOutput, type: .screen)
                    guard stopOwnership.acknowledgeExternalStop(failedStop) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                } else {
                    throw CaptureError.streamStopUnconfirmed
                }
            }
            guard stopOwnership.permitsReplacement else {
                throw CaptureError.streamStopUnconfirmed
            }

            if let activeStream,
               activeStream.excludedBundleIDs != excludedBundleIDs
                || activeStream.protectedApplicationSnapshot != protectedApplicationSnapshot
                || activeStream.userIgnoredApplicationSnapshot != userIgnoredApplicationSnapshot {
                guard await stopPersistentStream(clearHashes: false) else {
                    throw CaptureError.streamStopUnconfirmed
                }
                continue
            }

            // Fast-path: keep the healthy live stream without calling SCShareableContent when the
            // display, privacy snapshots, and cached inventory are unchanged and fresh.
            if let activeStream,
               (displayID == nil || activeStream.displayID == displayID),
               cachedProtectedApplicationSnapshot == protectedApplicationSnapshot,
               cachedUserIgnoredApplicationSnapshot == userIgnoredApplicationSnapshot,
               let cachedContentAt,
               ContinuousClock.now - cachedContentAt < .seconds(30),
               streamOutput.isCurrentAndPublished(
                   stream: activeStream.stream,
                   generation: activeStream.generation,
                   eventRevision: eventRevision
               ) {
                return activeStream
            }

            let expectedEpoch = contentEpoch.value
            let content = try await currentContent(
                expectedEpoch: expectedEpoch,
                protectedApplicationSnapshot: protectedApplicationSnapshot,
                userIgnoredApplicationSnapshot: userIgnoredApplicationSnapshot
            )
            guard contentEpoch.contains(expectedEpoch),
                  await CaptureSessionPolicy.protectedRunningApplicationSnapshot()
                    == protectedApplicationSnapshot,
                  await CaptureSessionPolicy.userIgnoredWindowInventoryMatches(
                    userIgnoredApplicationSnapshot
                  ) else {
                invalidateAfterPrivacyApplicationChange()
                _ = await stopPersistentStream(clearHashes: false)
                throw CaptureError.staleGeneration
            }
            let selectedDisplay = try display(matching: displayID, in: content)
            let excludedApplications = content.applications.filter {
                !CaptureSessionPolicy.mayIncludeApplication(
                    Self.filterIdentity($0),
                    excludedBundleIDs: excludedBundleIDs,
                    protectedSnapshot: protectedApplicationSnapshot,
                    ignoredSnapshot: userIgnoredApplicationSnapshot
                )
            }
            let representedProtected = Set(excludedApplications.map {
                ProtectedCaptureApplicationIdentity(
                    bundleIdentifier: $0.bundleIdentifier, applicationName: $0.applicationName,
                    processIdentifier: Int32($0.processID)
                )
            })
            let representedIgnored = Set(excludedApplications.map {
                UserIgnoredCaptureApplicationIdentity(
                    processIdentifier: Int32($0.processID), bundleIdentifier: $0.bundleIdentifier
                )
            })
            guard CaptureSessionPolicy.contentCoversProtectedApplications(
                expected: protectedApplicationSnapshot, represented: representedProtected
            ), CaptureSessionPolicy.contentCoversUserIgnoredApplications(
                expected: userIgnoredApplicationSnapshot, represented: representedIgnored
            ) else {
                let summary = CaptureSessionPolicy.missingAttestedApplicationSummary(
                    expectedProtected: protectedApplicationSnapshot,
                    representedProtected: representedProtected,
                    expectedIgnored: userIgnoredApplicationSnapshot,
                    representedIgnored: representedIgnored
                )
                if summary != lastPrivacyInventoryIncompleteSummary {
                    lastPrivacyInventoryIncompleteSummary = summary
                    Log.capture.error("privacy_inventory_incomplete missing=\(summary, privacy: .public)")
                }
                invalidateAfterPrivacyApplicationChange()
                guard await stopPersistentStream(clearHashes: false) else {
                    throw CaptureError.streamStopUnconfirmed
                }
                throw CaptureError.privacyInventoryIncomplete
            }
            lastPrivacyInventoryIncompleteSummary = nil
            let excludedIdentities = Set(excludedApplications.map(Self.filterIdentity))


            if let activeStream {
                guard streamOutput.isCurrentAndPublished(
                    stream: activeStream.stream,
                    generation: activeStream.generation,
                    eventRevision: eventRevision
                ) else {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                    throw CaptureError.streamStartFailed
                }
                guard activeStream.displayID != selectedDisplay.displayID
                    || activeStream.excludedApplications != excludedIdentities else { return activeStream }
                let filter = captureFilter(
                    display: selectedDisplay,
                    excludedApplications: excludedApplications
                )
                let configuration = streamConfiguration(for: selectedDisplay)
                let revision = controlRevision
                try Task.checkCancellation()
                var updateWasInvoked = false
                do {
                    try await resourceCoordinator.withExclusiveAccess(
                        owner: .screen,
                        operation: .update
                    ) {
                        try Task.checkCancellation()
                        updateWasInvoked = true
                        try await activeStream.stream.updateContentFilter(filter)
                        try Task.checkCancellation()
                        try await activeStream.stream.updateConfiguration(configuration)
                    }
                } catch is CancellationError {
                    if updateWasInvoked {
                        guard await stopPersistentStream(clearHashes: false) else {
                            throw CaptureError.streamStopUnconfirmed
                        }
                    }
                    throw CancellationError()
                } catch {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                    throw CaptureError.streamUpdateFailed
                }
                await drainSampleQueue()
                let wasCancelled = Task.isCancelled
                guard !wasCancelled,
                      revision == controlRevision,
                      self.activeStream?.generation == activeStream.generation,
                      contentEpoch.contains(expectedEpoch) else {
                    _ = await stopPersistentStream(clearHashes: false)
                    if wasCancelled { throw CancellationError() }
                    throw CaptureError.staleGeneration
                }
                nextStreamGeneration &+= 1
                let updated = ActiveStream(
                    stream: activeStream.stream,
                    generation: nextStreamGeneration,
                    displayID: selectedDisplay.displayID,
                    width: configuration.width,
                    height: configuration.height,
                    excludedBundleIDs: activeStream.excludedBundleIDs,
                    excludedApplications: excludedIdentities,
                    protectedApplicationSnapshot: activeStream.protectedApplicationSnapshot,
                    userIgnoredApplicationSnapshot: activeStream.userIgnoredApplicationSnapshot
                )
                // Same physical SCStream, new logical frame generation. Clearing
                // the retained surface prevents a post-update idle event from
                // being mislabeled with pixels from the old display.
                guard streamOutput.rebindIfCurrent(
                    stream: activeStream.stream,
                    from: activeStream.generation,
                    to: updated.generation,
                    eventRevision: eventRevision
                ) else {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                    throw CaptureError.streamUpdateFailed
                }
                self.activeStream = updated
                guard streamOutput.publishIfCurrent(
                    stream: updated.stream,
                    generation: updated.generation
                ) else {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                    throw CaptureError.streamUpdateFailed
                }
                return updated
            }

            let filter = captureFilter(
                display: selectedDisplay,
                excludedApplications: excludedApplications
            )
            let configuration = streamConfiguration(for: selectedDisplay)
            nextStreamGeneration &+= 1
            let generation = nextStreamGeneration
            let revision = controlRevision
            let stream = SCStream(
                filter: filter,
                configuration: configuration,
                delegate: streamOutput
            )
            do {
                try stream.addStreamOutput(
                    streamOutput,
                    type: .screen,
                    sampleHandlerQueue: sampleQueue
                )
            } catch {
                try? stream.removeStreamOutput(streamOutput, type: .screen)
                throw CaptureError.streamStartFailed
            }
            let startHandshake = ScreenStreamStartHandshake()
            streamOutput.bind(
                stream: stream,
                generation: generation,
                eventRevision: eventRevision
            )
            startingStream = StartingStream(
                stream: stream,
                generation: generation,
                controlRevision: revision,
                startHandshake: startHandshake
            )
            do {
                try Task.checkCancellation()
                try await resourceCoordinator.withExclusiveAccess(
                    owner: .screen,
                    operation: .start
                ) {
                    do {
                        try Task.checkCancellation()
                    } catch {
                        startHandshake.cancelBeforePhysicalStart()
                        throw error
                    }
                    guard startHandshake.beginPhysicalStart() else {
                        throw CancellationError()
                    }
                    try await stream.startCapture()
                }
            } catch is CancellationError {
                if startHandshake.physicalStartBegan {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                } else {
                    startHandshake.cancelBeforePhysicalStart()
                    streamOutput.unbind(stream: stream)
                    try? stream.removeStreamOutput(streamOutput, type: .screen)
                    if startingStream?.generation == generation { startingStream = nil }
                }
                throw CancellationError()
            } catch {
                if startHandshake.physicalStartBegan {
                    guard await stopPersistentStream(clearHashes: false) else {
                        throw CaptureError.streamStopUnconfirmed
                    }
                } else {
                    startHandshake.cancelBeforePhysicalStart()
                    streamOutput.unbind(stream: stream)
                    try? stream.removeStreamOutput(streamOutput, type: .screen)
                    if startingStream?.generation == generation { startingStream = nil }
                }
                throw CaptureError.streamStartFailed
            }
            let wasCancelled = Task.isCancelled
            guard !wasCancelled,
                  startingStream?.generation == generation,
                  startingStream?.controlRevision == revision,
                  controlRevision == revision,
                  contentEpoch.contains(expectedEpoch) else {
                _ = await stopPersistentStream(clearHashes: false)
                if wasCancelled { throw CancellationError() }
                throw CaptureError.staleGeneration
            }
            startingStream = nil
            let active = ActiveStream(
                stream: stream,
                generation: generation,
                displayID: selectedDisplay.displayID,
                width: configuration.width,
                height: configuration.height,
                excludedBundleIDs: excludedBundleIDs,
                excludedApplications: excludedIdentities,
                protectedApplicationSnapshot: protectedApplicationSnapshot,
                userIgnoredApplicationSnapshot: userIgnoredApplicationSnapshot
            )
            activeStream = active
            guard streamOutput.publishIfCurrent(
                stream: stream,
                generation: generation
            ) else {
                guard await stopPersistentStream(clearHashes: false) else {
                    throw CaptureError.streamStopUnconfirmed
                }
                throw CaptureError.streamStartFailed
            }
            Log.capture.info("eye_screen_stream_started")
            return active
        }
    }

    func reconcilePersistentStream(
        displayID: CGDirectDisplayID?,
        excludedBundleIds: Set<String>,
        protectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot,
        userIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot
    ) async throws {
        _ = try await ensurePersistentStream(
            displayID: displayID,
            excludedBundleIDs: excludedBundleIds,
            protectedApplicationSnapshot: protectedApplicationSnapshot,
            userIgnoredApplicationSnapshot: userIgnoredApplicationSnapshot
        )
    }

    /// Admission closes before stopCapture begins. A failed stop retains the
    /// exact SCStream and blocks replacement until an external-stop callback or
    /// a later retry proves the physical session is gone.
    @discardableResult
    private func stopPersistentStream(clearHashes: Bool) async -> Bool {
        controlRevision &+= 1
        streamOutput.cancelPendingFrame()
        if clearHashes { deduplication.reset() }

        let candidate = activeStream.map {
            StreamIdentity(
                stream: $0.stream,
                generation: $0.generation,
                startHandshake: nil
            )
        } ?? startingStream.map {
            StreamIdentity(
                stream: $0.stream,
                generation: $0.generation,
                startHandshake: $0.startHandshake
            )
        }
        let admission = stopOwnership.begin(target: candidate)
        switch admission {
        case .join:
            // A second lifecycle edge joins the exact in-flight stop. Every
            // waiter receives the same confirmed/unconfirmed result.
            return await waitForInFlightStop()
        case .noResource:
            return true
        case .own(let target):
            activeStream = nil
            startingStream = nil

            // This happens before any await. A queued start either loses here
            // and can never invoke SCK, or has already crossed the physical
            // start boundary and therefore requires confirmed teardown.
            let stopDisposition = target.startHandshake?.stopDisposition()
                ?? .requiresPhysicalStop
            streamOutput.closeAdmission(stream: target.stream)
            if stopDisposition == .confirmedNotStarted {
                immediateStopController.clear(stream: target.stream)
                streamOutput.unbind(stream: target.stream)
                try? target.stream.removeStreamOutput(streamOutput, type: .screen)
                return finishStop(target, confirmed: true)
            }
            if let immediateStop = immediateStopController.task(for: target.stream) {
                let confirmed = await immediateStop.value
                    || streamOutput.didStopExternally(stream: target.stream)
                if confirmed {
                    streamOutput.unbind(stream: target.stream)
                    try? target.stream.removeStreamOutput(streamOutput, type: .screen)
                } else {
                    Log.capture.error("eye_screen_stream_stop_unconfirmed")
                }
                immediateStopController.clear(stream: target.stream)
                return finishStop(target, confirmed: confirmed)
            }
            // The caller is often the capture task that Stop just cancelled.
            // An unstructured teardown task retains ownership but does not
            // inherit that cancellation, so SCK stop still runs to completion.
            let teardown = Task { await stopPhysicalStream(target) }
            return await teardown.value
        }
    }

    private func stopPhysicalStream(_ target: StreamIdentity) async -> Bool {
        if streamOutput.didStopExternally(stream: target.stream) {
            streamOutput.unbind(stream: target.stream)
            try? target.stream.removeStreamOutput(streamOutput, type: .screen)
            immediateStopController.clear(stream: target.stream)
            return finishStop(target, confirmed: true)
        }
        do {
            _ = try await resourceCoordinator.withExclusiveAccess(
                owner: .screen,
                operation: .stop
            ) {
                if streamOutput.didStopExternally(stream: target.stream) {
                    return true
                }
                try await target.stream.stopCapture()
                return false
            }
            streamOutput.unbind(stream: target.stream)
            try? target.stream.removeStreamOutput(streamOutput, type: .screen)
            immediateStopController.clear(stream: target.stream)
            return finishStop(target, confirmed: true)
        } catch {
            if streamOutput.didStopExternally(stream: target.stream) {
                streamOutput.unbind(stream: target.stream)
                try? target.stream.removeStreamOutput(streamOutput, type: .screen)
                immediateStopController.clear(stream: target.stream)
                return finishStop(target, confirmed: true)
            }
            Log.capture.error("eye_screen_stream_stop_unconfirmed")
            return finishStop(target, confirmed: false)
        }
    }

    private func finishStop(_ target: StreamIdentity, confirmed: Bool) -> Bool {
        let ownershipMatched = stopOwnership.complete(target, confirmed: confirmed)
        if !ownershipMatched {
            assertionFailure("screen stop ownership changed before completion")
        }
        let result = ownershipMatched && confirmed
        let waiters = stopWaiters
        stopWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0.resume(returning: result) }
        return result
    }

    /// Capture + dedup + HEIC + (opt) OCR. displayID — the display of the focused window (NSScreen.main);
    /// nil/not found → the first one. Returns nil if there is no display. On a duplicate — heicData is empty,
    /// isDuplicate=true (the Coordinator decides whether to write a context-only record).
    func process(displayID: CGDirectDisplayID?, needsOCR: Bool,
                 excludedBundleIds: Set<String> = [],
                 protectedApplicationSnapshot: ProtectedCaptureApplicationSnapshot,
                 userIgnoredApplicationSnapshot: UserIgnoredCaptureApplicationSnapshot) async throws -> ProcessedFrame? {
        try Task.checkCancellation()
        let expectedEpoch = contentEpoch.value
        let active = try await ensurePersistentStream(
            displayID: displayID,
            excludedBundleIDs: excludedBundleIds,
            protectedApplicationSnapshot: protectedApplicationSnapshot,
            userIgnoredApplicationSnapshot: userIgnoredApplicationSnapshot
        )
        let rawFrame = try await streamOutput.nextFrame(generation: active.generation)
        try Task.checkCancellation()
        guard rawFrame.stamp.generation == active.generation,
              contentEpoch.contains(expectedEpoch),
              activeStream?.generation == active.generation else { return nil }

        guard await CaptureSessionPolicy.protectedRunningApplicationSnapshot()
                == protectedApplicationSnapshot,
              await CaptureSessionPolicy.userIgnoredWindowInventoryMatches(
                userIgnoredApplicationSnapshot
              ) else {
            _ = await invalidateContent()
            return nil
        }
        let capW = CVPixelBufferGetWidth(rawFrame.pixelBuffer)
        let capH = CVPixelBufferGetHeight(rawFrame.pixelBuffer)
        try Task.checkCancellation()

        // Per-tile dedup: aHash of the whole screen is blind to small changes (a new message in the corner of a 4K
        // screen flips ≤3 bits out of 64 → "duplicate"). We hash the whole frame + 4 quadrants directly on CPU from
        // the locked BGRA CVPixelBuffer so duplicate frames never touch CoreImage or Metal.
        let hashes: [UInt64] = ScreenFramePerceptualHash.tileHashes(pixelBuffer: rawFrame.pixelBuffer)
            ?? autoreleasepool { tileHashes(CIImage(cvPixelBuffer: rawFrame.pixelBuffer)) }
        let phash = hashes[0]
        let fingerprint = hashes.map { String($0, radix: 16) }.joined(separator: ":")
        let isDup = deduplication.isDuplicate(
            hashes, displayID: active.displayID, threshold: config.dedupHammingThreshold
        )
        if isDup {
            guard contentEpoch.contains(expectedEpoch) else { return nil }
            guard await CaptureSessionPolicy.protectedRunningApplicationSnapshot()
                    == protectedApplicationSnapshot,
                  await CaptureSessionPolicy.userIgnoredWindowInventoryMatches(
                    userIgnoredApplicationSnapshot
                  ) else {
                _ = await invalidateContent()
                return nil
            }
            guard contentEpoch.contains(expectedEpoch) else { return nil }
            return ProcessedFrame(heicData: Data(), hashes: hashes, contentEpoch: expectedEpoch, streamGeneration: active.generation, phash: phash, fingerprint: fingerprint, isDuplicate: true,
                                  width: capW, height: capH, ocr: [],
                                  displayID: active.displayID)
        }

        try Task.checkCancellation()
        // Drain bridged CoreImage/ImageIO/AppleAVE autoreleased objects synchronously before suspending
        // on Swift Concurrency's cooperative thread pool, so IOSurface buffers return immediately.
        let encodedAndDownscaled: (heic: Data?, ocrImage: CGImage?) = autoreleasepool {
            let ciImage = CIImage(cvPixelBuffer: rawFrame.pixelBuffer)
            let heic = encodeHEIC(ciImage)
            guard heic != nil else { return (nil, nil) }
            let small = needsOCR ? downscaledForOCR(ciImage) : nil
            return (heic, small)
        }
        guard let heic = encodedAndDownscaled.heic else { throw CaptureError.encodeFailed }
        guard await CaptureSessionPolicy.protectedRunningApplicationSnapshot()
                == protectedApplicationSnapshot,
              await CaptureSessionPolicy.userIgnoredWindowInventoryMatches(
                userIgnoredApplicationSnapshot
              ) else {
            _ = await invalidateContent()
            return nil
        }
        guard contentEpoch.contains(expectedEpoch) else { return nil }

        var ocr: [OCRLine] = []
        if let small = encodedAndDownscaled.ocrImage {
            try Task.checkCancellation()
            // OCR leaves the actor executor (dedicated queue) — the actor is free for the next capture
            ocr = try await Self.runOCR(
                SendableCGImage(image: small),
                languages: config.ocrLanguages
            )
        }
        try Task.checkCancellation()
        guard contentEpoch.contains(expectedEpoch) else { return nil }
        guard await CaptureSessionPolicy.protectedRunningApplicationSnapshot()
                == protectedApplicationSnapshot,
              await CaptureSessionPolicy.userIgnoredWindowInventoryMatches(
                userIgnoredApplicationSnapshot
              ) else {
            _ = await invalidateContent()
            return nil
        }
        guard contentEpoch.contains(expectedEpoch) else { return nil }
        return ProcessedFrame(heicData: heic, hashes: hashes, contentEpoch: expectedEpoch, streamGeneration: active.generation, phash: phash, fingerprint: fingerprint, isDuplicate: false,
                              width: capW, height: capH, ocr: ocr,
                              displayID: active.displayID)
    }

    func didSave(_ frame: ProcessedFrame) {
        guard !frame.isDuplicate,
              contentEpoch.contains(frame.contentEpoch),
              activeStream?.generation == frame.streamGeneration else { return }
        deduplication.didSave(frame.hashes, displayID: frame.displayID)
    }

    /// Longest-side cap preserving aspect ratio (integer pixels). No upscaling — returns the input if already within.
    static func cappedSize(_ w: Int, _ h: Int, maxDim: CGFloat) -> (Int, Int) {
        let longest = CGFloat(max(w, h))
        guard longest > maxDim, longest > 0 else { return (w, h) }
        let scale = maxDim / longest
        return (max(1, Int((CGFloat(w) * scale).rounded())), max(1, Int((CGFloat(h) * scale).rounded())))
    }

    /// Downscale to ocrDownscaleMaxDim (Pro: don't OCR a full Retina frame). Rendered via Metal.
    private func downscaledForOCR(_ image: CIImage) -> CGImage? {
        let w = image.extent.width, h = image.extent.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, config.ocrDownscaleMaxDim / max(w, h))
        let scaled = scale < 1 ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : image
        return ciContext.createCGImage(scaled, from: scaled.extent)
    }

    // ── HEIC via the hardware codec ──
    private func encodeHEIC(_ image: CIImage) -> Data? {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // Lossy quality (was untuned = near-lossless/fat). Frames are only viewed on the timeline; OCR already ran
        // on the live frame, so a lower quality shrinks storage with no recognition cost.
        let opts: [CIImageRepresentationOption: Any] =
            [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): config.heicQuality]
        return ciContext.heifRepresentation(of: image, format: .RGBA8, colorSpace: cs, options: opts)
    }

    /// Hashes: [whole frame, top-left, top-right, bottom-left, bottom-right].
    private func tileHashes(_ image: CIImage) -> [UInt64] {
        var out = [perceptualHash(image)]
        let e = image.extent
        guard e.width >= 64, e.height >= 64 else { return out }   // a small frame — quadrants are meaningless
        let w = e.width / 2, h = e.height / 2
        for (ox, oy) in [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0)] {
            let rect = CGRect(x: e.minX + ox * w, y: e.minY + oy * h, width: w, height: h)
            out.append(perceptualHash(image.cropped(to: rect)))
        }
        return out
    }

    // ── perceptual hash fallback (aHash 8×8) for non-32-bit pixel formats ──
    private func perceptualHash(_ image: CIImage) -> UInt64 {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return 0 }
        let sx = 8.0 / extent.width
        let sy = 8.0 / extent.height
        // Translate cropped quadrant origin to (0, 0) before scaling so createCGImage renders the tile itself.
        let normalized = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let rect = CGRect(x: 0, y: 0, width: 8, height: 8)
        guard let cg = ciContext.createCGImage(normalized, from: rect),
              let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return 0 }
        let bpr = cg.bytesPerRow
        let bpp = max(1, cg.bitsPerPixel / 8)
        var lumas = [Double](); lumas.reserveCapacity(64)
        for y in 0..<8 {
            for x in 0..<8 {
                let off = y * bpr + x * bpp
                let a = Double(ptr[off]); let b = Double(ptr[off + 1]); let c = Double(ptr[off + 2])
                lumas.append(0.299 * a + 0.587 * b + 0.114 * c)
            }
        }
        let mean = lumas.reduce(0, +) / 64
        var hash: UInt64 = 0
        for (i, l) in lumas.enumerated() where l >= mean { hash |= (UInt64(1) << UInt64(i)) }
        return hash
    }

    static func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    // ── Vision OCR on a dedicated queue (does NOT block the actor executor; autoreleasepool; ANE) ──
    nonisolated static func runOCR(_ img: SendableCGImage, languages: [String]) async throws -> [OCRLine] {
        let cancellation = OCRCancellationToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var lines: [OCRLine] = []
                    autoreleasepool {
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.usesLanguageCorrection = true
                        request.recognitionLanguages = languages
                        request.automaticallyDetectsLanguage = true
                        let handler = VNImageRequestHandler(cgImage: img.image, options: [:])
                        try? handler.perform([request])
                        lines = (request.results ?? []).compactMap { obs in
                            obs.topCandidates(1).first.map {
                                OCRLine(
                                    text: $0.string,
                                    confidence: Double($0.confidence),
                                    bbox: obs.boundingBox
                                )
                            }
                        }
                    }
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(returning: lines)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
