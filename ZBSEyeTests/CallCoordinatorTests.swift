import GRDB
import XCTest

final class CallCoordinatorTests: XCTestCase {
    func testVideoCanToggleWithoutRestartingAudio() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: true))
        defer { fixture.cleanup() }

        _ = try await fixture.coordinator.start(
            request: .init(me: true, system: true),
            recordingMode: .audio,
            idempotencyKey: "toggle-video"
        )
        let withVideo = try await fixture.coordinator.setRecordingMode(.audioVideo)
        let audioAgain = try await fixture.coordinator.setRecordingMode(.audio)
        let audioStarts = await fixture.audio.startCount()
        let audioStops = await fixture.audio.stopCount()
        let videoStarts = await fixture.video.startCount()
        let videoStops = await fixture.video.stopCount()
        let displayLocks = await fixture.video.lockDisplayCount()

        XCTAssertEqual(withVideo.video, .recording)
        XCTAssertEqual(audioAgain.video, .disabled)
        XCTAssertEqual(audioStarts, 1)
        XCTAssertEqual(audioStops, 0)
        XCTAssertEqual(videoStarts, 1)
        XCTAssertEqual(videoStops, 1)
        XCTAssertEqual(displayLocks, 1)
    }

    func testCallAudioPrioritySuspendsAndResumesVideoPostprocessAdmission() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: false))
        defer { fixture.cleanup() }

        _ = try await fixture.coordinator.start(
            request: .init(me: true, system: false),
            idempotencyKey: "background-priority-start"
        )
        XCTAssertEqual(fixture.backgroundWork.counts(), .init(suspends: 1, resumes: 0))

        _ = try await fixture.coordinator.end(
            idempotencyKey: "background-priority-end",
            reason: .user
        )
        XCTAssertEqual(fixture.backgroundWork.counts(), .init(suspends: 1, resumes: 1))
    }

    func testMicOnlyCallWorksWithoutScreenCaptureAndPersistsOneFinalJob() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: false))
        defer { fixture.cleanup() }

        let started = try await fixture.coordinator.start(
            request: .init(me: true, system: false),
            idempotencyKey: "start-mic"
        )
        let callID = try XCTUnwrap(started.callID)
        XCTAssertEqual(started.phase, .recording)
        XCTAssertEqual(started.me, .recording)
        XCTAssertEqual(started.system, .disabled)
        let forwardedExactPreparedLease = await fixture.audio.forwardedExactPreparedLease()
        XCTAssertTrue(
            forwardedExactPreparedLease,
            "CallCoordinator must start the sink using the exact lease returned by its installation"
        )

        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 0))
        let ended = try await fixture.coordinator.end(
            idempotencyKey: "end-mic",
            reason: .user
        )

        XCTAssertEqual(ended.phase, .pendingTranscription)
        let persisted = try await fixture.database.pool.read { db in
            (
                call: try CallRow.fetchOne(db, key: callID),
                chunks: try CallAudioChunkRow
                    .filter(Column("callId") == callID)
                    .fetchAll(db),
                finals: try CallTranscriptJobRow
                    .filter(
                        Column("callId") == callID
                            && Column("kind") == CallTranscriptJobKind.final.rawValue
                    )
                    .fetchAll(db)
            )
        }
        XCTAssertEqual(persisted.call?.state, .finalizing)
        XCTAssertEqual(persisted.chunks.map(\.source), [.me])
        XCTAssertEqual(persisted.finals.count, 1)
        XCTAssertTrue(persisted.finals[0].coverageFrozen)
    }

    func testSealedBoundaryDoesNotWaitForPostCloseEngineWatermarksOrCreateFalseGap() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: false))
        defer { fixture.cleanup() }

        let started = try await fixture.coordinator.start(
            request: .init(me: true, system: false),
            idempotencyKey: "start-sealed-boundary"
        )
        let callID = try XCTUnwrap(started.callID)
        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 0))
        await fixture.audio.sealFrameBoundary()
        await fixture.audio.advanceAcceptedTargetsWithoutRouting(
            AudioIngressTargets(me: 1_000, system: nil)
        )

        let ended = try await fixture.coordinator.end(
            idempotencyKey: "end-sealed-boundary",
            reason: .user
        )
        XCTAssertEqual(ended.phase, .pendingTranscription)

        let persisted = try await fixture.database.pool.read { db in
            (
                call: try CallRow.fetchOne(db, key: callID),
                gaps: try CallSourceGapRow
                    .filter(Column("callId") == callID)
                    .fetchAll(db)
            )
        }
        XCTAssertNil(persisted.call?.degradationReason)
        XCTAssertTrue(persisted.gaps.isEmpty)
    }

    func testZeroSourceRefusesWithoutLeavingCallAndDuplicateStartIsIdempotent() async throws {
        let unavailable = try CallCoordinatorFixture(actual: .init(me: false, system: false))
        defer { unavailable.cleanup() }

        do {
            _ = try await unavailable.coordinator.start(
                request: .init(me: true, system: false),
                idempotencyKey: "unavailable"
            )
            XCTFail("zero-source start must fail")
        } catch {
            XCTAssertEqual(error as? CallCoordinatorError, .noAvailableSource)
        }
        XCTAssertEqual(
            unavailable.backgroundWork.counts(),
            .init(suspends: 1, resumes: 1)
        )
        let emptyCount = try await unavailable.database.pool.read {
            try CallRow.fetchCount($0)
        }
        XCTAssertEqual(emptyCount, 0)

        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: true))
        defer { fixture.cleanup() }
        let first = try await fixture.coordinator.start(
            request: .init(me: true, system: true),
            idempotencyKey: "first"
        )
        let duplicate = try await fixture.coordinator.start(
            request: .init(me: true, system: true),
            idempotencyKey: "ignored-duplicate"
        )
        XCTAssertEqual(first.callID, duplicate.callID)
        let startCount = await fixture.audio.startCount()
        let countAfterDuplicate = try await fixture.database.pool.read { try CallRow.fetchCount($0) }
        XCTAssertEqual(startCount, 1)
        XCTAssertEqual(countAfterDuplicate, 1)

        _ = try await fixture.coordinator.end(idempotencyKey: "end", reason: .user)
        let idleEnd = try await fixture.coordinator.end(idempotencyKey: "end-again", reason: .user)
        XCTAssertEqual(idleEnd.phase, .pendingTranscription)
        let countAfterEnd = try await fixture.database.pool.read { try CallRow.fetchCount($0) }
        XCTAssertEqual(countAfterEnd, 1)
    }

    func testIndeterminateAudioOwnerFailurePreservesCallForRecovery() async throws {
        let fixture = try CallCoordinatorFixture(
            actual: .init(me: true, system: true),
            startFails: true
        )
        defer { fixture.cleanup() }

        do {
            _ = try await fixture.coordinator.start(
                request: .init(me: true, system: true),
                idempotencyKey: "indeterminate-helper-start"
            )
            XCTFail("an indeterminate helper start must remain visible as failed")
        } catch is FakeCallAudio.StartFailure {
            // Expected: ownership is unknown, so the Call row is preserved.
        }

        let snapshot = await fixture.coordinator.snapshot()
        XCTAssertEqual(snapshot.phase, .failed)
        XCTAssertNotNil(snapshot.callID)
        XCTAssertEqual(fixture.backgroundWork.counts(), .init(suspends: 1, resumes: 1))
        let calls = try await fixture.database.pool.read { try CallRow.fetchAll($0) }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].state, .recording)
    }

    func testBookmarkThenImmediateEndKeepsCheckpointAndCreatesExactlyOneFinalJob() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: true))
        defer { fixture.cleanup() }
        let started = try await fixture.coordinator.start(
            request: .init(me: true, system: true),
            idempotencyKey: "start"
        )
        let callID = try XCTUnwrap(started.callID)

        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 0))
        await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 0))
        let coordinator = fixture.coordinator
        let bookmarkTask = Task {
            try await coordinator.bookmark(idempotencyKey: "bookmark-1")
        }
        await Task.yield()
        let endTask = Task {
            try await coordinator.end(idempotencyKey: "end", reason: .user)
        }
        let bookmark = try await bookmarkTask.value
        XCTAssertEqual(bookmark.state, .pending)
        let ended = try await endTask.value
        XCTAssertEqual(ended.phase, .pendingTranscription)

        let jobs = try await fixture.database.pool.read { db in
            try CallTranscriptJobRow
                .filter(Column("callId") == callID)
                .order(Column("priority"), Column("id"))
                .fetchAll(db)
        }
        XCTAssertEqual(jobs.filter { $0.kind == .checkpoint }.count, 1)
        XCTAssertEqual(jobs.filter { $0.kind == .final }.count, 1)
        XCTAssertTrue(jobs.allSatisfy(\.coverageFrozen))
        let stopCount = await fixture.audio.stopCount()
        XCTAssertEqual(stopCount, 1)
    }

    func testSourceRestartAndSystemStopsPreserveCallIdentityAndHonestTerminalReason() async throws {
        for reason in [CallStopReason.privacy, .maintenance, .lowDisk] {
            let fixture = try CallCoordinatorFixture(actual: .init(me: false, system: true))
            defer { fixture.cleanup() }
            let started = try await fixture.coordinator.start(
                request: .init(me: false, system: true),
                idempotencyKey: "start-\(reason.rawValue)"
            )
            let callID = try XCTUnwrap(started.callID)

            await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 0))
            await fixture.audio.emit(frame(source: .system, epoch: 1, sequence: 2))
            let duplicate = try await fixture.coordinator.start(
                request: .init(me: false, system: true),
                idempotencyKey: "meeting-edge"
            )
            XCTAssertEqual(duplicate.callID, callID)

            _ = try await fixture.coordinator.end(
                idempotencyKey: "stop-\(reason.rawValue)",
                reason: reason
            )
            let persisted = try await fixture.database.pool.read { db in
                (
                    call: try CallRow.fetchOne(db, key: callID),
                    spans: try CallSourceSpanRow
                        .filter(Column("callId") == callID)
                        .order(Column("epoch"))
                        .fetchAll(db),
                    gaps: try CallSourceGapRow
                        .filter(Column("callId") == callID)
                        .fetchAll(db)
                )
            }
            XCTAssertEqual(persisted.call?.degradationReason, reason.persistenceCode)
            XCTAssertEqual(persisted.spans.map(\.epoch), [0, 1])
            XCTAssertEqual(persisted.gaps.map(\.reason), [AudioIngressGapReason.sourceRestart.rawValue])
            XCTAssertTrue(persisted.gaps.allSatisfy { $0.endMs > $0.startMs })
        }

        let gapOnly = try CallCoordinatorFixture(actual: .init(me: false, system: true))
        defer { gapOnly.cleanup() }
        let started = try await gapOnly.coordinator.start(
            request: .init(me: false, system: true),
            idempotencyKey: "start-gap-only"
        )
        let callID = try XCTUnwrap(started.callID)
        await gapOnly.audio.recordGap(
            AudioIngressGap(
                source: .system,
                epoch: 0,
                firstIngressSequence: 0,
                lastIngressSequence: 0,
                reason: .consumerOverflow
            )
        )
        _ = try await gapOnly.coordinator.end(
            idempotencyKey: "stop-gap-only",
            reason: .user
        )
        let gapCall = try await gapOnly.database.pool.read {
            try CallRow.fetchOne($0, key: callID)
        }
        XCTAssertEqual(gapCall?.degradationReason, "source_gap")

        let restarted = try CallCoordinatorFixture(actual: .init(me: false, system: true))
        defer { restarted.cleanup() }
        let restartStart = try await restarted.coordinator.start(
            request: .init(me: false, system: true),
            idempotencyKey: "start-restart-user"
        )
        let restartCallID = try XCTUnwrap(restartStart.callID)
        await restarted.audio.emit(frame(source: .system, epoch: 0, sequence: 0))
        await restarted.audio.emit(frame(source: .system, epoch: 1, sequence: 2))
        _ = try await restarted.coordinator.end(
            idempotencyKey: "stop-restart-user",
            reason: .user
        )
        let restartEvidence = try await restarted.database.pool.read { db in
            (
                call: try XCTUnwrap(CallRow.fetchOne(db, key: restartCallID)),
                gaps: try CallSourceGapRow.fetchAll(
                    db,
                    sql: "SELECT * FROM call_source_gaps WHERE callId = ?",
                    arguments: [restartCallID]
                )
            )
        }
        XCTAssertEqual(restartEvidence.call.degradationReason, "source_gap")
        XCTAssertEqual(restartEvidence.gaps.map(\.reason), [AudioIngressGapReason.sourceRestart.rawValue])
    }

    func testStartBoundaryRejectsBufferedFrameAndPreCallGap() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: false))
        defer { fixture.cleanup() }
        await fixture.audio.seed(
            targets: AudioIngressTargets(me: 5, system: nil),
            gaps: [
                AudioIngressGap(
                    source: .me,
                    epoch: 0,
                    firstIngressSequence: 4,
                    lastIngressSequence: 5,
                    reason: .consumerOverflow,
                    startMs: 9_000,
                    endMs: 9_500
                ),
            ]
        )
        let started = try await fixture.coordinator.start(
            request: .init(me: true, system: false),
            idempotencyKey: "boundary-start"
        )
        let callID = try XCTUnwrap(started.callID)

        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 5, capturedAt: 9.99))
        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 6, capturedAt: 9.98))
        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 7, capturedAt: 10.01))
        _ = try await fixture.coordinator.end(idempotencyKey: "boundary-end", reason: .user)

        let persisted = try await fixture.database.pool.read { db in
            (
                call: try XCTUnwrap(CallRow.fetchOne(db, key: callID)),
                samples: try Int64.fetchOne(
                    db,
                    sql: "SELECT COALESCE(SUM(endSample - startSample), 0) FROM call_audio_chunks WHERE callId = ?",
                    arguments: [callID]
                ) ?? -1,
                earliestChunk: try Int64.fetchOne(
                    db,
                    sql: "SELECT MIN(startMs) FROM call_audio_chunks WHERE callId = ?",
                    arguments: [callID]
                ),
                gaps: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM call_source_gaps WHERE callId = ?",
                    arguments: [callID]
                ) ?? -1
            )
        }
        XCTAssertEqual(persisted.samples, 160)
        XCTAssertGreaterThanOrEqual(persisted.earliestChunk ?? -1, persisted.call.startTs)
        XCTAssertEqual(persisted.gaps, 0)
        XCTAssertNil(persisted.call.degradationReason)
    }

    func testEndGraceKeepsWritingIntoSameCallUntilDirectAutomaticEnd() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: false, system: true))
        defer { fixture.cleanup() }
        let started = try await fixture.coordinator.start(
            request: .init(me: false, system: true),
            idempotencyKey: "grace-start"
        )
        let callID = try XCTUnwrap(started.callID)
        await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 0))

        // The lifecycle grace is deliberately outside CallCoordinator. Audio keeps flowing into
        // the canonical spool until the timeout (or End & save) performs one direct end.
        let duringGrace = await fixture.coordinator.snapshot()
        XCTAssertEqual(duringGrace.phase, .recording)
        XCTAssertEqual(duringGrace.callID, callID)
        await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 1))
        let ended = try await fixture.coordinator.end(
            idempotencyKey: "grace-end",
            reason: .automatic
        )
        XCTAssertEqual(ended.phase, .pendingTranscription)
        XCTAssertEqual(ended.stopReason, .automatic)

        let persisted = try await fixture.database.pool.read { db in
            (
                calls: try CallRow.fetchCount(db),
                samples: try Int64.fetchOne(
                    db,
                    sql: "SELECT COALESCE(SUM(endSample - startSample), 0) FROM call_audio_chunks WHERE callId = ?",
                    arguments: [callID]
                ) ?? -1
            )
        }
        XCTAssertEqual(persisted.calls, 1)
        XCTAssertEqual(persisted.samples, 320)
        let stopCount = await fixture.audio.stopCount()
        XCTAssertEqual(stopCount, 1)
    }

    func testRepeatedAutomaticEndCreatesOneFinalJobAndStopsAudioOnce() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: false, system: true))
        defer { fixture.cleanup() }
        let started = try await fixture.coordinator.start(
            request: .init(me: false, system: true),
            idempotencyKey: "automatic-once-start"
        )
        let callID = try XCTUnwrap(started.callID)
        await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 0))

        let committed = try await fixture.coordinator.end(
            idempotencyKey: "automatic-once-end",
            reason: .automatic
        )
        let duplicate = try await fixture.coordinator.end(
            idempotencyKey: "automatic-duplicate-end",
            reason: .automatic
        )

        XCTAssertEqual(committed.phase, .pendingTranscription)
        XCTAssertEqual(committed.callID, callID)
        XCTAssertEqual(committed.stopReason, .automatic)
        XCTAssertEqual(duplicate, committed)
        let finalJobs = try await fixture.database.pool.read { db in
            try CallTranscriptJobRow
                .filter(
                    Column("callId") == callID
                        && Column("kind") == CallTranscriptJobKind.final.rawValue
                )
                .fetchCount(db)
        }
        XCTAssertEqual(finalJobs, 1)
        let stopCount = await fixture.audio.stopCount()
        XCTAssertEqual(stopCount, 1)
    }

    func testRejectAutomaticStopsWithoutCreatingTranscriptWorkOrAutomation() async throws {
        let fixture = try CallCoordinatorFixture(actual: .init(me: true, system: true))
        defer { fixture.cleanup() }
        let started = try await fixture.coordinator.start(
            request: .init(me: true, system: true),
            idempotencyKey: "automatic-start"
        )
        let callID = try XCTUnwrap(started.callID)
        await fixture.audio.emit(frame(source: .me, epoch: 0, sequence: 0))
        await fixture.audio.emit(frame(source: .system, epoch: 0, sequence: 0))

        let rejected = try await fixture.coordinator.rejectAutomatic()
        XCTAssertEqual(rejected, .idle)

        let persisted = try await fixture.database.pool.read { db in
            (
                call: try CallRow.fetchOne(db, key: callID),
                jobs: try CallTranscriptJobRow
                    .filter(Column("callId") == callID)
                    .fetchCount(db),
                events: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM call_automation_outbox WHERE callId = ?",
                    arguments: [callID]
                ) ?? -1
            )
        }
        XCTAssertEqual(persisted.call?.state, .interrupted)
        XCTAssertEqual(persisted.call?.degradationReason, "automatic_rejected")
        XCTAssertEqual(persisted.jobs, 0)
        XCTAssertEqual(persisted.events, 0)
        let stopCount = await fixture.audio.stopCount()
        XCTAssertEqual(stopCount, 1)
    }

    func testRunawayWatchdogStopsAutomaticCallAfter15MinutesOfSilenceOr4HoursMax() {
        var auto = CallRunawayWatchdogState(startedAtMs: 1_000, isAutomatic: true)
        XCTAssertNil(auto.evaluate(nowMs: 1_000 + 14 * 60 * 1_000))
        // Audible frame resets silence timer.
        auto.recordFrame(rms: 0.01, observedAtMs: 1_000 + 14 * 60 * 1_000)
        XCTAssertNil(auto.evaluate(nowMs: 1_000 + 28 * 60 * 1_000))
        // Below-threshold frame does not reset silence timer.
        auto.recordFrame(rms: 0.001, observedAtMs: 1_000 + 28 * 60 * 1_000)
        XCTAssertEqual(
            auto.evaluate(nowMs: 1_000 + 29 * 60 * 1_000),
            .silenceTimeout
        )

        // Continuous speech still hits the 4-hour automatic hard cap.
        var activeAuto = CallRunawayWatchdogState(startedAtMs: 1_000, isAutomatic: true)
        let fourHours = CallRunawayWatchdogPolicy.automaticMaxDurationMs
        activeAuto.recordFrame(rms: 0.05, observedAtMs: 1_000 + fourHours - 1_000)
        XCTAssertNil(activeAuto.evaluate(nowMs: 1_000 + fourHours - 1))
        XCTAssertEqual(activeAuto.evaluate(nowMs: 1_000 + fourHours), .durationLimit)

        // Manual calls do not auto-stop on silence, but still obey the 8-hour hard cap.
        let manual = CallRunawayWatchdogState(startedAtMs: 1_000, isAutomatic: false)
        XCTAssertNil(manual.evaluate(nowMs: 1_000 + 4 * 60 * 60 * 1_000))
        XCTAssertEqual(
            manual.evaluate(nowMs: 1_000 + CallRunawayWatchdogPolicy.manualMaxDurationMs),
            .durationLimit
        )
        // Helper crash-backstop must leave a >=5 min buffer above the GUI 8-hour cap so a
        // live GUI always finishes cleanly via CallCoordinator before helper self-finish.
        XCTAssertGreaterThanOrEqual(CallRunawayWatchdogPolicy.helperBackstopBufferMs, 5 * 60 * 1_000)
        XCTAssertEqual(
            CallRunawayWatchdogPolicy.helperBackstopMaxDurationMs,
            CallRunawayWatchdogPolicy.manualMaxDurationMs + CallRunawayWatchdogPolicy.helperBackstopBufferMs
        )
    }

    func testVectorBackfillSuspensionLedgerTracksIndependentOwnersAndSerializesRapidTransitions() async {
        var ledger = VectorBackfillSuspensionLedger()
        XCTAssertFalse(ledger.isSuspended)

        // Repeated suspend by computeCoordinator + concurrent activeCall suspend:
        ledger.suspend(owner: .computeCoordinator)
        ledger.suspend(owner: .computeCoordinator)
        ledger.suspend(owner: .activeCall)
        XCTAssertTrue(ledger.isSuspended)

        // Ending the call must NOT resume backfill while computeCoordinator (Whisper/relocate) still holds a suspension.
        XCTAssertFalse(ledger.resume(owner: .activeCall))
        XCTAssertTrue(ledger.isSuspended)

        // Releasing computeCoordinator once fully resumes despite duplicate earlier suspends.
        XCTAssertTrue(ledger.resume(owner: .computeCoordinator))
        XCTAssertFalse(ledger.isSuspended)

        // SerializedSuspensionQueue must preserve strict FIFO order even when suspend is slow
        // and resume is enqueued synchronously on the very next instruction (defer on start failure).
        actor EventLog {
            var events: [String] = []
            func append(_ event: String) { events.append(event) }
            func snapshot() -> [String] { events }
        }
        let log = EventLog()
        let queue = SerializedSuspensionQueue(
            suspend: {
                await log.append("suspend_start")
                try? await Task.sleep(for: .milliseconds(30))
                await log.append("suspend_end")
            },
            resume: {
                await log.append("resume")
            }
        )
        queue.enqueue(.suspend)
        queue.enqueue(.resume)
        queue.enqueue(.suspend)
        queue.enqueue(.resume)
        await queue.waitUntilIdle()

        let recorded = await log.snapshot()
        XCTAssertEqual(recorded, [
            "suspend_start", "suspend_end", "resume",
            "suspend_start", "suspend_end", "resume",
        ])
    }

    private func frame(
        source: CallAudioSource,
        epoch: Int,
        sequence: Int64,
        capturedAt: Double? = nil
    ) -> AudioFrame {
        AudioFrame(
            samples: Array(repeating: 0.25, count: 480),
            rms: 0.25,
            timing: AudioFrameTiming(
                source: source,
                epoch: epoch,
                ingressSequence: sequence,
                normalizedHostTimeNs: 1_000_000_000 + sequence * 10_000_000,
                sourceSampleTime: sequence * 480,
                captureSampleRate: 48_000,
                frameCount: 480,
                capturedAt: Date(
                    timeIntervalSince1970: capturedAt ?? (10 + Double(sequence) / 100)
                ),
                provenance: source == .me ? .microphone : .screenCaptureKit
            )
        )
    }
}

private final class CallCoordinatorFixture {
    let root: URL
    let database: ZBSEyeDatabase
    let audio: FakeCallAudio
    let video: FakeCallVideo
    let backgroundWork: FakeCallBackgroundWork
    let coordinator: CallCoordinator

    init(actual: CallSourceSelection, startFails: Bool = false) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zbseye-call-coordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        database = try ZBSEyeDatabase(path: root.appendingPathComponent("eye.sqlite").path)
        let repository = CallRepository(database: database)
        audio = FakeCallAudio(
            actual: actual,
            startFails: startFails,
            root: root.appendingPathComponent("media", isDirectory: true),
            repository: repository
        )
        video = FakeCallVideo()
        backgroundWork = FakeCallBackgroundWork()
        coordinator = CallCoordinator(
            repository: repository,
            mediaRoot: root.appendingPathComponent("media", isDirectory: true),
            audio: audio.control(),
            video: video.control(),
            backgroundWork: backgroundWork.control(),
            now: { Date(timeIntervalSince1970: 10) },
            barrierTimeout: .milliseconds(50)
        )
    }

    func cleanup() {
        try? database.pool.close()
        try? FileManager.default.removeItem(at: root)
    }
}

private actor FakeCallVideo {
    private var displayLocks = 0
    private var starts = 0
    private var stops = 0

    nonisolated func control() -> CallVideoControl {
        CallVideoControl(
            lockDisplay: { _ in await self.didLockDisplay() },
            start: { _ in await self.didStart() },
            requestNativeScreenshotYield: {},
            stop: { reason in await self.didStop(reason: reason) },
            postprocess: { _ in }
        )
    }

    func startCount() -> Int { starts }
    func stopCount() -> Int { stops }
    func lockDisplayCount() -> Int { displayLocks }
    private func didLockDisplay() { displayLocks += 1 }
    private func didStart() -> CallVideoState { starts += 1; return .recording }
    private func didStop(reason: String?) -> CallVideoState {
        stops += 1
        return switch reason {
        case "mode_audio_only": .disabled
        case "native_screenshot": .gap
        default: .available
        }
    }
}

private final class FakeCallBackgroundWork: @unchecked Sendable {
    struct Counts: Equatable {
        let suspends: Int
        let resumes: Int
    }

    private let lock = NSLock()
    private var suspends = 0
    private var resumes = 0

    func control() -> CallBackgroundWorkControl {
        CallBackgroundWorkControl(
            suspendForAudio: { [weak self] in self?.recordSuspend() },
            resumeAfterAudio: { [weak self] in self?.recordResume() }
        )
    }

    func counts() -> Counts {
        lock.lock()
        defer { lock.unlock() }
        return Counts(suspends: suspends, resumes: resumes)
    }

    private func recordSuspend() {
        lock.lock()
        suspends += 1
        lock.unlock()
    }

    private func recordResume() {
        lock.lock()
        resumes += 1
        lock.unlock()
    }
}

private actor FakeCallAudio {
    struct StartFailure: Error {}

    private let root: URL
    private let repository: CallRepository
    private let actual: CallSourceSelection
    private let startFails: Bool
    private var sink: CallAudioFrameSink?
    private var frameAdmission = CallAudioFrameAdmissionLatch()
    private var sealedBoundary: CallAudioFrameBoundary?
    private var installedLease: CallAudioFrameAdmissionLease?
    private var startedLease: CallAudioFrameAdmissionLease?
    private var targets = AudioIngressTargets(me: nil, system: nil)
    private var gaps: [AudioIngressGap] = []
    private var starts = 0
    private var stops = 0

    init(
        actual: CallSourceSelection,
        startFails: Bool,
        root: URL,
        repository: CallRepository
    ) {
        self.actual = actual
        self.startFails = startFails
        self.root = root
        self.repository = repository
    }

    nonisolated func control() -> CallAudioControl {
        CallAudioControl(
            startSession: { request in try await self.startSession(request) }
        )
    }

    private func startSession(
        _ request: CallAudioSessionStartRequest
    ) async throws -> CallAudioSessionControl? {
        if startFails { throw StartFailure() }
        let baselines = currentTargets()
        let spool = try CallAudioSpoolSession(
            root: root,
            callID: request.callID,
            requested: request.requested,
            baselines: baselines,
            startedAtMs: request.startedAtMs,
            repository: repository,
            mediaGeneration: request.mediaGeneration
        )
        guard let lease = setSink({ frame in await spool.consume(frame) }) else { return nil }
        let started = didStart(sinkLease: lease)
        guard !started.isEmpty else { return nil }
        await spool.setOwnedSources(request.requested)
        return CallAudioSessionControl(
            baselines: baselines,
            actual: started,
            acceptedTargets: { await self.currentTargets() },
            freezeCoverage: { targets in
                try await spool.record(gaps: await self.takeGaps())
                return try await spool.flush(targets: targets, baselines: baselines)
            },
            finishAndStop: {
                _ = await self.setSink(nil)
                await spool.closeAdmission()
                let coverage = try await spool.finish()
                await self.didStop()
                return coverage
            },
            abort: {
                _ = await self.setSink(nil)
                await spool.closeAdmission()
                await self.didStop()
            }
        )
    }

    func emit(_ frame: AudioFrame) async {
        switch frame.timing.source {
        case .me: targets = AudioIngressTargets(me: frame.timing.ingressSequence, system: targets.system)
        case .system: targets = AudioIngressTargets(me: targets.me, system: frame.timing.ingressSequence)
        }
        switch frameAdmission.route(hasCallSink: sink != nil) {
        case .background:
            return
        case .explicitCall:
            _ = await sink?(frame)
        case .dropAtBoundary:
            guard sealedBoundary?.contains(
                source: frame.timing.source,
                ingressSequence: frame.timing.ingressSequence
            ) == true else { return }
            _ = await sink?(frame)
        }
    }

    func recordGap(_ gap: AudioIngressGap) { gaps.append(gap) }
    func seed(targets: AudioIngressTargets, gaps: [AudioIngressGap]) {
        self.targets = targets
        self.gaps = gaps
    }
    func startCount() -> Int { starts }
    func stopCount() -> Int { stops }
    func sealFrameBoundary() {
        if sealedBoundary == nil {
            sealedBoundary = CallAudioFrameBoundary(targets: targets)
        }
        frameAdmission.close()
    }
    func advanceAcceptedTargetsWithoutRouting(_ advanced: AudioIngressTargets) {
        targets = advanced
    }
    func forwardedExactPreparedLease() -> Bool {
        installedLease != nil && installedLease == startedLease
    }

    private func setSink(_ sink: CallAudioFrameSink?) -> CallAudioFrameAdmissionLease? {
        self.sink = sink
        sealedBoundary = nil
        let lease = frameAdmission.installSink(present: sink != nil)
        if lease != nil { installedLease = lease }
        return lease
    }
    private func didStart(
        sinkLease: CallAudioFrameAdmissionLease
    ) -> CallSourceSelection {
        starts += 1
        startedLease = sinkLease
        guard frameAdmission.admit(sinkLease) else { return .none }
        return actual
    }
    private func currentTargets() -> AudioIngressTargets {
        CallAudioFinalizationTargetPolicy.targets(
            hasCallSink: sink != nil,
            sealedBoundary: sealedBoundary,
            liveTargets: targets
        )
    }
    private func takeGaps() -> [AudioIngressGap] { defer { gaps.removeAll() }; return gaps }
    private func didStop() { stops += 1 }
}
