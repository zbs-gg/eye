import Foundation
import CoreAudio
import AudioToolbox
import CEyeAudio

struct SystemAudioCaptureStartCancelled: Error, Sendable, Equatable {
    let teardownOutcome: SystemAudioCaptureTeardownOutcome
}

/// Captures the outgoing system mix through a Core Audio process tap. Unlike
/// ScreenCaptureKit audio capture, this path owns no display or video stream,
/// so a Call cannot make native screenshots wait for Eye's hidden screen leg.
///
/// Hardware IO executes only the C ring producer. Delivery owns Swift work;
/// lifecycle fields remain isolated to MainActor.
final class SystemAudioCaptureEngine: @unchecked Sendable {
    private let config: AudioConfig
    private let ownerBundleID: String?
    private let forceOwnerTap: Bool
    private let lifecycle: SystemAudioCaptureLifecycle<SystemAudioTapSession>
    private let frameAdmission = SystemAudioFrameAdmission<
        SystemAudioTapSession,
        SystemAudioIngressSink
    >()
    private var session: SystemAudioTapSession?
    private var running = false
    private var epoch = -1
    private var nextIngressSequence: Int64 = 0
    private var lastAcceptedIngressSequence: Int64?
    private var completedGaps: [AudioIngressGap] = []
    @MainActor
    private(set) var activeTapTarget: SystemAudioTapTarget = .global

    /// The aggregate device or tap became unavailable mid-run. The feed is
    /// closed and AudioCoordinator may rebuild the complete tap session.
    @MainActor
    var onStreamStopped: (@Sendable () -> Void)?
    /// The owner application spawned an additional CoreAudio process object mid-call;
    /// callers should rebuild the owner tap immediately without a retry sleep.
    @MainActor
    var onOwnerTapRefreshNeeded: (@Sendable () -> Void)?

    @MainActor
    init(config: AudioConfig, ownerBundleID: String? = nil, forceOwnerTap: Bool = false) {
        self.config = config
        self.ownerBundleID = ownerBundleID
        self.forceOwnerTap = forceOwnerTap
        self.lifecycle = SystemAudioCaptureLifecycle()
    }

    @MainActor
    var latestAcceptedIngressSequence: Int64? {
        frameAdmission.currentSink()?.publisher.latestAcceptedIngressSequence
            ?? lastAcceptedIngressSequence
    }

    @MainActor
    func drainIngressGaps() -> [AudioIngressGap] {
        let result = completedGaps
            + (frameAdmission.currentSink()?.publisher.drainGaps() ?? [])
        completedGaps.removeAll(keepingCapacity: true)
        return result
    }

    @MainActor
    func start() async throws -> AsyncStream<AudioFrame> {
        guard !running else {
            throw AudioEngineError.engineStartFailed("already running")
        }
        guard let startToken = await lifecycle.beginStart() else {
            throw AudioEngineError.engineStartFailed("already starting")
        }

        epoch += 1
        let sink = SystemAudioIngressSink(
            epoch: epoch,
            initialSequence: nextIngressSequence,
            capacity: config.ingressFrameCapacity
        )

        do {
            try Task.checkCancellation()
            guard lifecycle.isStartCurrent(startToken) else {
                throw SystemAudioCaptureStartInvalidated()
            }

            let runningApplications = MeetingDetector.runningApplicationsSnapshot()
            let ownerTapAllowed = forceOwnerTap
                || UserDefaults.standard.bool(forKey: SystemAudioOwnerTapPolicy.featureFlagKey)
            let session = try await SystemAudioTapSession.create(
                publisher: sink.publisher,
                ownerBundleID: ownerTapAllowed ? ownerBundleID : nil,
                ownerTapEnabled: ownerTapAllowed,
                runningApplications: runningApplications,
                becameUnavailable: { [weak self] session, reason in
                    DispatchQueue.main.async {
                        self?.sessionBecameUnavailable(session, reason: reason)
                    }
                }
            )

            guard lifecycle.isStartCurrent(startToken), !Task.isCancelled else {
                sink.publisher.finish()
                return try await rejectCreatedSession(
                    session,
                    token: startToken
                )
            }

            do {
                try await session.start()
            } catch {
                sink.publisher.finish()
                let teardown = await retainAndStopRejectedStart(
                    session,
                    token: startToken
                )
                if !teardown.isConfirmedStopped {
                    Log.audio.error("system_audio_failed_start_teardown_unconfirmed")
                }
                throw error
            }

            guard lifecycle.publishStarted(session, token: startToken) else {
                sink.publisher.finish()
                let teardown = await lifecycle.drain()
                throw SystemAudioCaptureStartCancelled(teardownOutcome: teardown)
            }

            self.session = session
            self.activeTapTarget = session.tapTarget
            frameAdmission.open(session: session, sink: sink)
            running = true
            session.activateOwnerProcessListener(
                runningApplications: MeetingDetector.runningApplicationsSnapshot()
            )
            return sink.publisher.stream
        } catch let cancellation as SystemAudioCaptureStartCancelled {
            lifecycle.failStart(token: startToken)
            throw cancellation
        } catch is CancellationError {
            lifecycle.failStart(token: startToken)
            sink.publisher.finish()
            throw CancellationError()
        } catch {
            lifecycle.failStart(token: startToken)
            sink.publisher.finish()
            throw AudioEngineError.engineStartFailed(error.localizedDescription)
        }
    }

    /// Starts teardown synchronously and returns the task that owns the exact
    /// tap + aggregate device until Core Audio has accepted their destruction.
    @MainActor
    @discardableResult
    func stop() -> Task<SystemAudioCaptureTeardownOutcome, Never>? {
        running = false
        session?.closeDelivery()
        if let sink = frameAdmission.close() {
            archive(sink)
            sink.publisher.finish()
        }
        session = nil
        return lifecycle.beginStop { session in
            await session.stopAndDestroy()
        }
    }

    @MainActor
    func stopAndDrain(
        timeout: Duration? = nil
    ) async -> SystemAudioCaptureTeardownOutcome {
        let teardown = stop()
        if let teardown, let timeout {
            return await SystemAudioTeardownDeadline.wait(
                for: teardown,
                timeout: timeout
            )
        }
        return await lifecycle.drain()
    }

    @MainActor
    private func sessionBecameUnavailable(
        _ unavailable: SystemAudioTapSession,
        reason: SystemAudioTapStopReason
    ) {
        guard running, session === unavailable else { return }
        let teardown = stop()
        Task { @MainActor [weak self] in
            _ = await teardown?.value
            switch reason {
            case .ownerProcessesChanged:
                (self?.onOwnerTapRefreshNeeded ?? self?.onStreamStopped)?()
            case .unavailable:
                self?.onStreamStopped?()
            }
        }
    }

    @MainActor
    private func rejectCreatedSession(
        _ session: SystemAudioTapSession,
        token: SystemAudioCaptureLifecycle<SystemAudioTapSession>.StartToken
    ) async throws -> AsyncStream<AudioFrame> {
        let teardown = await retainAndStopRejectedStart(session, token: token)
        throw SystemAudioCaptureStartCancelled(teardownOutcome: teardown)
    }

    @MainActor
    private func retainAndStopRejectedStart(
        _ session: SystemAudioTapSession,
        token: SystemAudioCaptureLifecycle<SystemAudioTapSession>.StartToken
    ) async -> SystemAudioCaptureTeardownOutcome {
        if lifecycle.publishStarted(session, token: token) {
            _ = lifecycle.beginStop { ownedSession in
                await ownedSession.stopAndDestroy()
            }
        }
        return await lifecycle.drain()
    }

    @MainActor
    private func archive(_ sink: SystemAudioIngressSink) {
        lastAcceptedIngressSequence = sink.publisher.latestAcceptedIngressSequence
            ?? lastAcceptedIngressSequence
        nextIngressSequence = sink.publisher.nextAttemptedIngressSequence
        completedGaps.append(contentsOf: sink.publisher.drainGaps())
    }
}

private struct SystemAudioCaptureStartInvalidated: Error, Sendable {}

private enum SystemAudioTapError: LocalizedError {
    case operation(String, OSStatus)
    case unsupportedFormat(AudioStreamBasicDescription)

    var errorDescription: String? {
        switch self {
        case let .operation(name, status):
            return "\(name) failed (Core Audio \(status))"
        case let .unsupportedFormat(format):
            return "Unsupported system-audio tap format: \(format.mFormatID)/\(format.mBitsPerChannel)-bit"
        }
    }
}

/// Owns every Core Audio object created for one system-audio generation.
/// Object IDs are app-owned and never discovered or swept globally.
private final class SystemAudioTapSession: @unchecked Sendable {
    typealias BecameUnavailable = @Sendable (SystemAudioTapSession, SystemAudioTapStopReason) -> Void

    let format: AudioStreamBasicDescription
    let tapTarget: SystemAudioTapTarget
    private let tapID: AudioObjectID
    private let aggregateDeviceID: AudioObjectID
    private let ioProcID: AudioDeviceIOProcID
    private let becameUnavailable: BecameUnavailable
    private let delivery: RealtimeAudioIngress
    private var callbackLease: Unmanaged<RealtimeAudioIngress>?
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var stopped = false
    private var teardown = AudioResourceTeardown()


    private init(
        tapID: AudioObjectID,
        aggregateDeviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID,
        format: AudioStreamBasicDescription,
        tapTarget: SystemAudioTapTarget,
        delivery: RealtimeAudioIngress,
        becameUnavailable: @escaping BecameUnavailable
    ) {
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.format = format
        self.tapTarget = tapTarget
        self.delivery = delivery
        callbackLease = .passRetained(delivery)
        self.becameUnavailable = becameUnavailable
    }

    private static let controlQueue = DispatchQueue(label: "gg.zbs.eye.system-audio-control", qos: .userInitiated)

    static func create(
        publisher: AudioIngressPublisher,
        ownerBundleID: String?,
        ownerTapEnabled: Bool,
        runningApplications: [CallAudioVisibleRootResolution.RunningApplicationEntry],
        becameUnavailable: @escaping BecameUnavailable
    ) async throws -> SystemAudioTapSession {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do {
                    continuation.resume(
                        returning: try createSynchronously(
                            publisher: publisher,
                            ownerBundleID: ownerBundleID,
                            ownerTapEnabled: ownerTapEnabled,
                            runningApplications: runningApplications,
                            becameUnavailable: becameUnavailable
                        )
                    )
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func createSynchronously(
        publisher: AudioIngressPublisher,
        ownerBundleID: String?,
        ownerTapEnabled: Bool,
        runningApplications: [CallAudioVisibleRootResolution.RunningApplicationEntry],
        becameUnavailable: @escaping BecameUnavailable
    ) throws -> SystemAudioTapSession {
        // Do not exclude Eye's process here. On macOS 26.1 a global tap that
        // excludes the same process currently holding microphone input keeps
        // calling IO but replaces every other process with zeroes. Signed
        // physical probes reproduced this only while microphone input was
        // active. Eye does not play media while a Call owns audio, so an empty
        // exclusion list preserves the authoritative system track without a
        // normal Call feedback path.
        let rawOutputUID = UserDefaults.standard.string(forKey: AudioInputDevices.preferredOutputDeviceUIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pinnedUsable: Bool
        if let rawOutputUID, !rawOutputUID.isEmpty {
            pinnedUsable = AudioInputDevices.shouldUsePinnedOutputDevice(uid: rawOutputUID)
            if !pinnedUsable {
                Log.audio.warning("system_audio_pinned_output_inactive_fallback_global")
            }
        } else {
            pinnedUsable = false
        }
        let ownerObjectIDs: [AudioObjectID]
        if ownerTapEnabled, let ownerBundleID {
            ownerObjectIDs = MeetingDetector.ownerAudioProcessObjects(
                forOwnerBundleID: ownerBundleID,
                runningApplications: runningApplications
            )
        } else {
            ownerObjectIDs = []
        }
        let plannedTarget = SystemAudioOwnerTapPolicy.resolveTarget(
            ownerBundleID: ownerBundleID,
            featureEnabled: ownerTapEnabled,
            ownerProcessObjectIDs: ownerObjectIDs,
            pinnedOutputUID: rawOutputUID,
            pinnedOutputUsable: pinnedUsable
        )

        var actualTarget = plannedTarget
        var tapID = AudioObjectID(kAudioObjectUnknown)

        func createTap(for target: SystemAudioTapTarget) -> OSStatus {
            let description: CATapDescription
            switch target {
            case let .ownerProcesses(_, objectIDs):
                description = CATapDescription(stereoMixdownOfProcesses: objectIDs)
            case let .pinnedDevice(uid):
                // Capture the calling app's virtual speaker before its relay plays
                // the mix on physical headphones. Never count both relay legs.
                description = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
            case .global:
                description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            }
            description.name = "ZBS Eye System Audio"
            description.isPrivate = true
            return AudioHardwareCreateProcessTap(description, &tapID)
        }

        let initialStatus = createTap(for: plannedTarget)
        if initialStatus != noErr {
            if case .ownerProcesses = plannedTarget {
                Log.audio.warning("system_audio_owner_tap_failed_fallback_global status=\(initialStatus)")
                actualTarget = .global
                try check(createTap(for: .global), "Create system-audio tap")
            } else {
                try check(initialStatus, "Create system-audio tap")
            }
        }
        Log.audio.info("system_audio_tap_created mode=\(actualTarget.descriptionTag, privacy: .private)")

        var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        do {
            let tapUID = try stringProperty(
                objectID: tapID,
                selector: kAudioTapPropertyUID
            )
            let aggregateUID = "gg.zbs.eye.system-audio.\(UUID().uuidString)"
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "ZBS Eye System Audio",
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]]
            ]
            try check(
                AudioHardwareCreateAggregateDevice(
                    aggregateDescription as CFDictionary,
                    &aggregateDeviceID
                ),
                "Create system-audio aggregate device"
            )
            try attachTap(uid: tapUID, to: aggregateDeviceID)

            let format = try streamFormat(for: tapID)
            guard SystemAudioTapPCM.supports(format) else {
                throw SystemAudioTapError.unsupportedFormat(format)
            }

            let delivery = try RealtimeAudioIngress(publisher: publisher,
                sampleRate: format.mSampleRate, provenance: .coreAudioTap)
            try check(
                EyeAudioSystemRegisterIO(aggregateDeviceID, delivery.ring, &ioProcID),
                "Create system-audio IO callback"
            )
            guard let ioProcID else {
                throw SystemAudioTapError.operation(
                    "Create system-audio IO callback",
                    kAudioHardwareUnspecifiedError
                )
            }

            let session = SystemAudioTapSession(
                tapID: tapID,
                aggregateDeviceID: aggregateDeviceID,
                ioProcID: ioProcID,
                format: format,
                tapTarget: actualTarget,
                delivery: delivery,
                becameUnavailable: becameUnavailable
            )
            session.installDeviceAliveListener()
            return session
        } catch {
            if let ioProcID {
                _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            if aggregateDeviceID != kAudioObjectUnknown {
                _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            }
            if tapID != kAudioObjectUnknown {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
            throw error
        }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.controlQueue.async {
                do { try self.startSynchronously(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func startSynchronously() throws {
        try Self.check(
            AudioDeviceStart(aggregateDeviceID, ioProcID),
            "Start system-audio tap"
        )
        delivery.start { [weak self] in
            guard let self else { return }
            becameUnavailable(self, .unavailable)
        }
    }

    func closeDelivery() { delivery.finish() }

    func stopAndDestroy() async -> SystemAudioCaptureTeardownOutcome {
        await withCheckedContinuation { continuation in
            Self.controlQueue.async { continuation.resume(returning: self.stopAndDestroySynchronously()) }
        }
    }

    private func stopAndDestroySynchronously() -> SystemAudioCaptureTeardownOutcome {
        stopped = true
        closeDelivery()
        removeDeviceAliveListener()
        removeProcessListListener()
        let result = teardown.run(
            stop: { AudioDeviceStop(aggregateDeviceID, ioProcID) },
            destroyIO: { AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID) },
            destroyAggregate: { AudioHardwareDestroyAggregateDevice(aggregateDeviceID) },
            destroyTap: { AudioHardwareDestroyProcessTap(tapID) }
        )
        if teardown.ioReleased {
            callbackLease?.release(); callbackLease = nil
        }
        return result
    }

    private func installDeviceAliveListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectAddPropertyListener(
            aggregateDeviceID,
            &address,
            systemAudioDeviceAliveListener,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    private func removeDeviceAliveListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListener(
            aggregateDeviceID,
            &address,
            systemAudioDeviceAliveListener,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    func activateOwnerProcessListener(
        runningApplications: [CallAudioVisibleRootResolution.RunningApplicationEntry]
    ) {
        guard case let .ownerProcesses(bundleID, objectIDs) = tapTarget else { return }
        let initialSet = Set(objectIDs)
        Self.controlQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.installProcessListListener(
                ownerBundleID: bundleID,
                initialObjectIDs: initialSet
            )
            self.reconcileOwnerProcesses(
                ownerBundleID: bundleID,
                expectedObjectIDs: initialSet,
                runningApplications: runningApplications
            )
        }
    }

    private func installProcessListListener(
        ownerBundleID: String,
        initialObjectIDs: Set<AudioObjectID>
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.stopped else { return }
            Task { @MainActor [weak self] in
                let runningApplications = MeetingDetector.runningApplicationsSnapshot()
                Self.controlQueue.async { [weak self] in
                    self?.reconcileOwnerProcesses(
                        ownerBundleID: ownerBundleID,
                        expectedObjectIDs: initialObjectIDs,
                        runningApplications: runningApplications
                    )
                }
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            Self.controlQueue,
            block
        ) == noErr {
            processListListenerBlock = block
        }
    }

    private func removeProcessListListener() {
        guard let block = processListListenerBlock else { return }
        processListListenerBlock = nil
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            Self.controlQueue,
            block
        )
    }

    private func reconcileOwnerProcesses(
        ownerBundleID: String,
        expectedObjectIDs: Set<AudioObjectID>,
        runningApplications: [CallAudioVisibleRootResolution.RunningApplicationEntry]
    ) {
        guard !stopped else { return }
        let current = Set(
            MeetingDetector.ownerAudioProcessObjects(
                forOwnerBundleID: ownerBundleID,
                runningApplications: runningApplications
            )
        )
        guard SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
            tappedObjectIDs: expectedObjectIDs,
            currentObjectIDs: current
        ) else { return }
        Log.audio.info(
            "system_audio_owner_process_list_changed bundle=\(ownerBundleID, privacy: .private) before=\(expectedObjectIDs.count) after=\(current.count)"
        )
        stopped = true
        becameUnavailable(self, .ownerProcessesChanged)
    }

    fileprivate func deviceAlivePropertyChanged() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            aggregateDeviceID,
            &address,
            0,
            nil,
            &size,
            &alive
        )
        if status != noErr || alive == 0 {
            becameUnavailable(self, .unavailable)
        }
    }

    private static func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        try check(
            withUnsafeMutablePointer(to: &value) { pointer in
                AudioObjectGetPropertyData(
                    objectID,
                    &address,
                    0,
                    nil,
                    &size,
                    pointer
                )
            },
            "Read system-audio tap UID"
        )
        return value as String
    }

    private static func streamFormat(
        for tapID: AudioObjectID
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioObjectGetPropertyData(
                tapID,
                &address,
                0,
                nil,
                &size,
                &format
            ),
            "Read system-audio tap format"
        )
        return format
    }

    /// Reassert and confirm the tap list after aggregate creation. Physical
    /// probes on macOS 26.1 showed that the creation dictionary or this update
    /// alone can produce callbacks containing only zeroes; both are required.
    private static func attachTap(
        uid: String,
        to aggregateDeviceID: AudioObjectID
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyTapList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var tapList: CFArray = [uid as CFString] as CFArray
        try check(
            withUnsafePointer(to: &tapList) { pointer in
                AudioObjectSetPropertyData(
                    aggregateDeviceID,
                    &address,
                    0,
                    nil,
                    UInt32(MemoryLayout<CFArray>.size),
                    pointer
                )
            },
            "Attach system-audio tap"
        )

        var confirmedList: CFArray = [] as CFArray
        var size = UInt32(MemoryLayout<CFArray>.size)
        try check(
            withUnsafeMutablePointer(to: &confirmedList) { pointer in
                AudioObjectGetPropertyData(
                    aggregateDeviceID,
                    &address,
                    0,
                    nil,
                    &size,
                    pointer
                )
            },
            "Confirm system-audio tap"
        )
        guard (confirmedList as? [String])?.contains(uid) == true else {
            throw SystemAudioTapError.operation(
                "Confirm system-audio tap",
                kAudioHardwareUnspecifiedError
            )
        }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw SystemAudioTapError.operation(operation, status)
        }
    }
}

private let systemAudioDeviceAliveListener: AudioObjectPropertyListenerProc = {
    _, _, _, clientData in
    guard let clientData else { return noErr }
    let session = Unmanaged<SystemAudioTapSession>
        .fromOpaque(clientData)
        .takeUnretainedValue()
    session.deviceAlivePropertyChanged()
    return noErr
}

private final class SystemAudioIngressSink: @unchecked Sendable {
    let publisher: AudioIngressPublisher
    private let lock = NSLock()
    private var lastNormalizedNanoseconds: Int64?

    init(epoch: Int, initialSequence: Int64, capacity: Int) {
        publisher = AudioIngressPublisher(
            source: .system,
            epoch: epoch,
            capacity: capacity,
            initialSequence: initialSequence
        )
    }

    func normalizedHostTimeNs(_ candidate: Int64) -> Int64 {
        lock.withLock {
            let value = max(
                candidate,
                (lastNormalizedNanoseconds ?? (candidate - 1)) + 1
            )
            lastNormalizedNanoseconds = value
            return value
        }
    }
}
