import XCTest

@MainActor
final class CaptureHealthControllerTests: XCTestCase {
    func testCancelledIngestKeepsCurrentStreamAndCreatesNoCoverageGap() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.screenStreamDidStart(generation: 1, nowMs: 1)
        controller.recordScreenStreamFrame(
            .init(generation: 1, status: .complete, displayTime: 1), nowMs: 2
        )
        let before = controller.snapshot

        XCTAssertFalse(controller.recordScreenIngestFailure(CancellationError(), nowMs: 3))
        XCTAssertEqual(controller.snapshot, before)
        XCTAssertTrue(effects.isEmpty)
        XCTAssertTrue(controller.permitsScreenCycle())

        controller.recordScreenStreamFrame(
            .init(generation: 1, status: .idle, displayTime: 2), nowMs: 4
        )
        XCTAssertEqual(controller.snapshot.legs[.screen]?.lastVerifiedProgressAtMs, 4)
    }

    func testCancelledIngestDuringScreenshotDoesNotStartRepairOrClearPause() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setNativeScreenshotPriority(true, nowMs: 1)
        let before = controller.snapshot

        XCTAssertFalse(controller.recordScreenIngestFailure(CancellationError(), nowMs: 2))
        XCTAssertEqual(controller.snapshot, before)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.reason, .nativeScreenshot)
        XCTAssertTrue(effects.isEmpty)
    }

    func testRealIngestFailureStillOpensGapAndCancellationPreservesRecovery() throws {
        struct WriteFailure: Error {}
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.screenStreamDidStart(generation: 1, nowMs: 1)

        XCTAssertTrue(controller.recordScreenIngestFailure(WriteFailure(), nowMs: 2))
        let open = try XCTUnwrap(effects.lastOpen)
        XCTAssertEqual(open.reason, .screenRequestFailed)
        XCTAssertFalse(controller.permitsScreenCycle())
        controller.coverageDidOpen(open, nowMs: 3)
        let before = controller.snapshot
        let effectCount = effects.count

        XCTAssertFalse(controller.recordScreenIngestFailure(CancellationError(), nowMs: 4))
        XCTAssertEqual(controller.snapshot, before)
        XCTAssertEqual(effects.count, effectCount)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .recovering)
        controller.recordScreenStreamFrame(
            .init(generation: 1, status: .complete, displayTime: 2), nowMs: 5
        )
        XCTAssertEqual(controller.snapshot, before, "The failed stream cannot clear a real gap")
    }

    func testLongNativeScreenshotPauseStaysExplicitAndResumeRequiresNewStream() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(
            nowMs: 0, intent: .init(screenEnabled: true, systemAudioEnabled: true)
        ) { effects.append($0) }
        controller.screenStreamDidStart(generation: 1, nowMs: 1)
        let oldFrame = ScreenStreamFrameStamp(generation: 1, status: .complete, displayTime: 1)
        controller.recordScreenStreamFrame(oldFrame, nowMs: 2)
        controller.setNativeScreenshotPriority(true, nowMs: 3)
        controller.recordScreenStreamFrame(oldFrame, nowMs: 20_000)
        controller.recordScreenIntentional(.userIdle, nowMs: 20_001)
        controller.recordSystemAudioProgress(nowMs: 20_002)

        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .suspended)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.reason, .nativeScreenshot)
        XCTAssertFalse(controller.snapshot.legs[.screen]!.hasRecentVerifiedProgress(at: 20_003))
        XCTAssertEqual(controller.snapshot.legs[.systemAudio]?.reason, .verifiedProgress)
        XCTAssertTrue(controller.permitsSystemAudioStart())
        XCTAssertTrue(effects.isEmpty, "An intentional screenshot pause is not a capture failure")

        controller.setNativeScreenshotPriority(false, nowMs: 20_004)
        controller.recordScreenStreamFrame(oldFrame, nowMs: 20_005)
        controller.recordScreenIntentional(.selfAppExcluded, nowMs: 20_006)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.reason, .awaitingVerifiedProgress)
        XCTAssertNil(controller.snapshot.legs[.screen]?.lastVerifiedProgressAtMs)
        controller.screenStreamDidStart(generation: 2, nowMs: 20_007)
        controller.recordScreenStreamFrame(
            .init(generation: 2, status: .idle, displayTime: 2), nowMs: 20_008
        )
        XCTAssertTrue(controller.snapshot.legs[.screen]!.hasRecentVerifiedProgress(at: 20_009))
    }

    func testScreenshotPauseCannotHidePhysicalStopFailureOrCallPriority() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setNativeScreenshotPriority(true, nowMs: 1)
        controller.recordScreenPipelineFailure(.screenStreamStopped, nowMs: 2)
        let open = try! XCTUnwrap(effects.lastOpen)
        controller.coverageDidOpen(open, nowMs: 3)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .recovering)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.reason, .screenStreamStopped)
        controller.setNativeScreenshotPriority(false, nowMs: 4)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .recovering)

        let callController = CaptureHealthController(nowMs: 0)
        callController.setCallAudioPriority(true, pausesScreen: true, nowMs: 1)
        callController.setNativeScreenshotPriority(true, nowMs: 2)
        XCTAssertFalse(callController.snapshot.intent.screenEnabled)
        XCTAssertEqual(callController.snapshot.legs[.screen]?.state, .paused)
        XCTAssertTrue(callController.snapshot.intent.systemAudioEnabled)
        callController.setNativeScreenshotPriority(false, nowMs: 3)
        XCTAssertFalse(callController.snapshot.intent.screenEnabled)
        callController.setCallAudioPriority(false, nowMs: 4)
        XCTAssertTrue(callController.snapshot.intent.screenEnabled)

        // Audio-only Calls use CoreAudio, so Timeline screen capture stays active and still
        // yields cleanly for native screenshots.
        let audioOnlyCallController = CaptureHealthController(nowMs: 0)
        audioOnlyCallController.setCallAudioPriority(true, nowMs: 1)
        XCTAssertTrue(audioOnlyCallController.snapshot.intent.screenEnabled)
        XCTAssertTrue(audioOnlyCallController.snapshot.intent.systemAudioEnabled)
        audioOnlyCallController.setNativeScreenshotPriority(true, nowMs: 2)
        XCTAssertEqual(audioOnlyCallController.snapshot.legs[.screen]?.state, .suspended)
        XCTAssertEqual(audioOnlyCallController.snapshot.legs[.screen]?.reason, .nativeScreenshot)
        audioOnlyCallController.setNativeScreenshotPriority(false, nowMs: 3)
        audioOnlyCallController.setCallAudioPriority(false, nowMs: 4)
        XCTAssertTrue(audioOnlyCallController.snapshot.intent.screenEnabled)
    }

    func testOrdinaryScreenCyclesCannotBypassDurableRecoveryOrItsRetryDelay() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        XCTAssertTrue(controller.permitsScreenCycle())
        controller.recordScreenPipelineFailure(.screenRequestFailed, nowMs: 1)
        XCTAssertFalse(controller.permitsScreenCycle(), "Persist the gap before any retry")
        let open = try! XCTUnwrap(effects.lastOpen)
        controller.coverageDidOpen(open, nowMs: 2)
        for _ in 1...3 {
            XCTAssertFalse(controller.permitsScreenCycle(), "Ordinary ticks must respect retry delay")
            let attempt = try! XCTUnwrap(effects.lastAttempt)
            XCTAssertTrue(controller.markScreenRecoveryReady(attempt))
            XCTAssertTrue(controller.permitsScreenCycle())
            controller.recordScreenPipelineFailure(.screenRequestFailed, nowMs: 3)
        }
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .repairRequired)
        XCTAssertFalse(controller.permitsScreenCycle())
        controller.repairRequested(.screen, nowMs: 4)
        XCTAssertFalse(controller.permitsScreenCycle(), "Explicit repair must still drain before admission")
        XCTAssertTrue(controller.markScreenRecoveryReady(try! XCTUnwrap(effects.lastAttempt)))
        XCTAssertTrue(controller.permitsScreenCycle())
        controller.setCallAudioPriority(true, pausesScreen: true, nowMs: 5)
        XCTAssertFalse(controller.permitsScreenCycle())
    }

    func testCallPriorityPausesOnlyScreenAndKeepsSystemAudioObservable() {
        let controller = CaptureHealthController(
            nowMs: 1,
            intent: CaptureIntent(screenEnabled: true, systemAudioEnabled: false)
        )

        controller.setCallAudioPriority(true, pausesScreen: true, nowMs: 2)
        XCTAssertFalse(controller.snapshot.intent.screenEnabled)
        XCTAssertTrue(controller.snapshot.intent.systemAudioEnabled)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .paused)
        XCTAssertNotEqual(controller.snapshot.legs[.systemAudio]?.state, .suspended)
        XCTAssertTrue(controller.permitsSystemAudioStart())

        controller.setCallAudioPriority(false, nowMs: 3)
        XCTAssertTrue(controller.snapshot.intent.screenEnabled)
        XCTAssertFalse(controller.snapshot.intent.systemAudioEnabled)
    }

    func testSystemAudioRecoveryExhaustsOnceAndWaitsForExplicitRepair() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setIntent(
            CaptureIntent(screenEnabled: true, systemAudioEnabled: true),
            nowMs: 1
        )

        controller.recordSystemAudioFailure(nowMs: 2)
        let open = try! XCTUnwrap(effects.lastOpen)
        controller.coverageDidOpen(open, nowMs: 3)

        for attempt in 1...3 {
            let scheduled = try! XCTUnwrap(effects.lastAttempt)
            XCTAssertEqual(scheduled.attempt, attempt)
            controller.recordSystemAudioFailure(nowMs: Int64(3 + attempt))
        }

        XCTAssertEqual(controller.snapshot.legs[.systemAudio]?.state, .repairRequired)
        let automaticAttemptCount = effects.attempts.count
        controller.recordSystemAudioFailure(nowMs: 20)
        XCTAssertEqual(effects.attempts.count, automaticAttemptCount)

        controller.repairRequested(.systemAudio, nowMs: 21)
        XCTAssertEqual(controller.snapshot.legs[.systemAudio]?.state, .recovering)
        XCTAssertEqual(effects.lastAttempt?.attempt, 1)
        XCTAssertEqual(effects.attempts.count, automaticAttemptCount + 1)
    }

    func testSnapshotSinkPublishesTheSameFiniteStateAsEffects() {
        var snapshots: [CaptureHealthSnapshot] = []
        let controller = CaptureHealthController(nowMs: 0)
        controller.setSnapshotSink { snapshots.append($0) }

        controller.setPermission(.denied, for: .screen, nowMs: 1)

        XCTAssertEqual(snapshots.last, controller.snapshot)
        XCTAssertEqual(snapshots.last?.aggregate, .permissionBlocked)
        XCTAssertEqual(snapshots.last?.legs[.screen]?.reason, .permissionMissing)
    }

    func testUnchangedInputsDoNotRepublishOrRewriteStateTimestamps() {
        var snapshots: [CaptureHealthSnapshot] = []
        let controller = CaptureHealthController(nowMs: 10)
        controller.setSnapshotSink { snapshots.append($0) }
        let original = controller.snapshot

        controller.setIntent(original.intent, nowMs: 20)
        controller.setPermission(.granted, for: .screen, nowMs: 30)
        controller.setSuspension(nil, nowMs: 40)

        XCTAssertEqual(snapshots, [original])
        XCTAssertEqual(controller.snapshot, original)
    }

    func testRecoveryIsNotPublishedBeforeCoverageOpenIsDurable() {
        var effects: [CaptureHealthEffect] = []
        var snapshots: [CaptureHealthSnapshot] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setSnapshotSink { snapshots.append($0) }
        controller.setIntent(
            CaptureIntent(screenEnabled: true, systemAudioEnabled: true),
            nowMs: 1
        )
        controller.recordSystemAudioFailure(nowMs: 2)
        let requestedOpen = try! XCTUnwrap(effects.lastOpen)
        XCTAssertNotEqual(controller.snapshot.legs[.systemAudio]?.state, .recovering)

        controller.coverageDidOpen(requestedOpen, nowMs: 3)
        XCTAssertEqual(controller.snapshot.legs[.systemAudio]?.state, .recovering)
        XCTAssertEqual(snapshots.last, controller.snapshot)
    }

    func testStaleRecoveryEffectCannotExecuteAfterAttemptAdvances() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setIntent(
            CaptureIntent(screenEnabled: true, systemAudioEnabled: true),
            nowMs: 1
        )
        controller.recordSystemAudioFailure(nowMs: 2)
        controller.coverageDidOpen(try! XCTUnwrap(effects.lastOpen), nowMs: 3)
        let first = try! XCTUnwrap(effects.lastAttempt)

        controller.recordSystemAudioFailure(nowMs: 4)
        let second = try! XCTUnwrap(effects.lastAttempt)

        XCTAssertFalse(controller.isCurrentRecoveryAttempt(first))
        XCTAssertTrue(controller.isCurrentRecoveryAttempt(second))
    }

    func testSystemAudioFrameClosesTheDurableRecoveryInterval() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setIntent(
            CaptureIntent(screenEnabled: true, systemAudioEnabled: true),
            nowMs: 1
        )
        controller.recordSystemAudioFailure(nowMs: 2)
        controller.coverageDidOpen(try! XCTUnwrap(effects.lastOpen), nowMs: 3)

        controller.recordSystemAudioProgress(nowMs: 4)

        let close = effects.reversed().compactMap {
            if case .closeCoverage(let close) = $0 { close } else { nil }
        }.first
        XCTAssertNotNil(close)
        controller.coverageDidClose(try! XCTUnwrap(close), nowMs: 5)
        XCTAssertEqual(controller.snapshot.legs[.systemAudio]?.state, .healthy)
    }

    func testNativeScreenshotPrioritySuppressesStartupTimeout() {
        var effects: [CaptureHealthEffect] = []
        let controller = CaptureHealthController(nowMs: 0) { effects.append($0) }
        controller.setNativeScreenshotPriority(true, nowMs: 1_000)

        controller.checkScreenStartupTimeout(nowMs: 30_000)

        XCTAssertTrue(effects.isEmpty)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.state, .suspended)
        XCTAssertEqual(controller.snapshot.legs[.screen]?.reason, .nativeScreenshot)
    }
}

private extension Array where Element == CaptureHealthEffect {
    var lastOpen: CaptureCoverageOpen? {
        reversed().compactMap {
            if case .openCoverage(let open) = $0 { open } else { nil }
        }.first
    }

    var attempts: [CaptureRecoveryAttempt] {
        compactMap {
            if case .attemptRecovery(let attempt) = $0 { attempt } else { nil }
        }
    }

    var lastAttempt: CaptureRecoveryAttempt? { attempts.last }
}
