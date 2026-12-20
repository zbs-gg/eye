import Foundation
import GRDB

/// Writer for capture data (actor). Capture/Transcription hand Sendable records here; here — a file +
/// one transaction (upsert app, insert screen_capture, insert text_blocks → triggers fill FTS).
/// Removes the Task.detached races of the old version.
/// NB: writes to the DB are serialized by the GRDB DatabasePool across RetentionManager AND IngestService (not one writer
/// object, but one serialized writer channel of the pool). Automatic retention
/// never sweeps physical orphans; exact admission reconciliation detects them.
actor IngestService {
    private enum PendingCoverageMutation: Sendable {
        case open(CaptureCoverageOpen)
        case close(CaptureCoverageClose)
    }

    private var db: ZBSEyeDatabase?
    private var storage: StorageManager?
    private let overflowSpool: OverflowSpoolStore?
    private let shouldSpoolLocally: (@Sendable () async -> Bool)?
    private let onSpoolCountsChanged: (@Sendable (OverflowSpoolCounts) async -> Void)?
    private let onStorageIOError: (@Sendable (any Error) async -> Void)?
    private let writeBarrier = IngestWriteBarrier()
    private var pendingCoverageMutations: [PendingCoverageMutation] = []

    // NB: ingest deliberately does NOT embed. Frames/transcripts are written without a vector; the continuous
    // VectorBackfill indexer fills vectors in the background (off the hot path, model unloaded on idle). FTS is
    // instant regardless; semantic search catches up within ~20s. This is what keeps the e5 model out of the
    // per-frame path (it used to be loaded 24/7 and embed every capture).
    init(
        db: ZBSEyeDatabase? = nil,
        storage: StorageManager? = nil,
        overflowSpool: OverflowSpoolStore? = nil,
        shouldSpoolLocally: (@Sendable () async -> Bool)? = nil,
        onSpoolCountsChanged: (@Sendable (OverflowSpoolCounts) async -> Void)? = nil,
        onStorageIOError: (@Sendable (any Error) async -> Void)? = nil
    ) {
        self.db = db
        self.storage = storage
        self.overflowSpool = overflowSpool
        self.shouldSpoolLocally = shouldSpoolLocally
        self.onSpoolCountsChanged = onSpoolCountsChanged
        self.onStorageIOError = onStorageIOError
    }

    func attachPrimary(db: ZBSEyeDatabase, storage: StorageManager) async {
        self.db = db
        self.storage = storage
        guard !pendingCoverageMutations.isEmpty else { return }
        let queued = pendingCoverageMutations
        pendingCoverageMutations.removeAll()
        for mutation in queued {
            switch mutation {
            case .open(let open):
                _ = try? await persistOpenCoverage(open, in: db)
            case .close(let close):
                _ = try? await persistCloseCoverage(close, in: db)
            }
        }
    }

    private func notifySpoolCountsChanged() async {
        guard let overflowSpool, let onSpoolCountsChanged else { return }
        let counts = await overflowSpool.counts()
        Task { await onSpoolCountsChanged(counts) }
    }

    /// Reentrancy-safe barrier. Capture/audio producers are stopped before this
    /// call; the explicit counter still waits for writes already suspended in
    /// GRDB rather than assuming actor FIFO implies completion.
    func drain() async -> IngestDrainAcknowledgement {
        await writeBarrier.drain()
    }

    func suspendAndDrainForRelocation() async -> IngestDrainAcknowledgement {
        await writeBarrier.suspendAndDrain()
    }

    func resumeAfterRelocation() {
        writeBarrier.resume()
    }

    func saveReviewSummary(_ summary: ReviewSummary) async throws {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        defer { writeBarrier.finishWrite() }
        guard let db else {
            throw StorageLocationError.configuredRootUnavailable("primary database offline")
        }
        try await db.pool.write { database in
            try database.execute(
                sql: """
                    INSERT INTO review_summaries(
                        id, period_kind, period_start_ms, period_end_ms, generated_at_ms,
                        markdown, sessions, total_captures, provider_id, model_id,
                        executed_locally, broker_upstream, prompt_version, input_tokens,
                        cached_input_tokens, output_tokens, reasoning_output_tokens,
                        billing_amount, billing_unit, rate_card_date, source_truncated,
                        context_truncated, output_truncated, coverage_incomplete, trigger_kind
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(period_kind, period_start_ms, period_end_ms) DO UPDATE SET
                        id = excluded.id,
                        generated_at_ms = excluded.generated_at_ms,
                        markdown = excluded.markdown,
                        sessions = excluded.sessions,
                        total_captures = excluded.total_captures,
                        provider_id = excluded.provider_id,
                        model_id = excluded.model_id,
                        executed_locally = excluded.executed_locally,
                        broker_upstream = excluded.broker_upstream,
                        prompt_version = excluded.prompt_version,
                        input_tokens = excluded.input_tokens,
                        cached_input_tokens = excluded.cached_input_tokens,
                        output_tokens = excluded.output_tokens,
                        reasoning_output_tokens = excluded.reasoning_output_tokens,
                        billing_amount = excluded.billing_amount,
                        billing_unit = excluded.billing_unit,
                        rate_card_date = excluded.rate_card_date,
                        source_truncated = excluded.source_truncated,
                        context_truncated = excluded.context_truncated,
                        output_truncated = excluded.output_truncated,
                        coverage_incomplete = excluded.coverage_incomplete,
                        trigger_kind = excluded.trigger_kind
                    """,
                arguments: [
                    summary.id, summary.period.kind.rawValue, summary.period.startMs,
                    summary.period.endMs, msFromDate(summary.generatedAt), summary.markdown,
                    summary.sessions, summary.totalCaptures, summary.provenance.providerID,
                    summary.provenance.modelID, summary.provenance.executedLocally,
                    summary.provenance.brokerUpstream, summary.promptVersion,
                    summary.usage?.inputTokens, summary.usage?.cachedInputTokens,
                    summary.usage?.outputTokens, summary.usage?.reasoningOutputTokens,
                    summary.billing?.amount, summary.billing?.unit.rawValue,
                    summary.billing?.rateCardDate, summary.sourceTruncated,
                    summary.contextTruncated,
                    summary.outputTruncated, summary.coverageIncomplete,
                    summary.trigger.rawValue,
                ]
            )
        }
    }

    /// Privacy-first deletion of derived Review text. Overlap is half-open.
    func deleteReviewSummaries(overlappingFromMs fromMs: Int64, toMs: Int64) async throws {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        defer { writeBarrier.finishWrite() }
        guard let db else { return }
        try await db.pool.write { database in
            try database.execute(
                sql: """
                    DELETE FROM review_summaries
                    WHERE period_start_ms < ? AND period_end_ms > ?
                    """,
                arguments: [toMs, fromMs]
            )
        }
    }

    /// Durably opens an uncertainty interval before recovery is published.
    /// Returns false for an exact replay or when the leg already has an open
    /// episode; callers must stay conservative instead of replacing ownership.
    @discardableResult
    func openCaptureCoverage(_ open: CaptureCoverageOpen) async throws -> Bool {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        defer { writeBarrier.finishWrite() }
        guard let db else {
            pendingCoverageMutations.append(.open(open))
            return true
        }
        return try await persistOpenCoverage(open, in: db)
    }

    private func persistOpenCoverage(_ open: CaptureCoverageOpen, in db: ZBSEyeDatabase) async throws -> Bool {
        try await db.pool.write { dbc in
            if let existing = try Row.fetchOne(
                dbc,
                sql: """
                    SELECT leg, reason, start_ms
                    FROM capture_coverage_intervals
                    WHERE episode_id = ? AND generation = ?
                    """,
                arguments: [open.episodeID, open.generation]
            ) {
                let same = (existing["leg"] as String) == open.leg.rawValue
                    && (existing["reason"] as String) == open.reason.rawValue
                    && (existing["start_ms"] as Int64) == open.startMs
                if same { return false }
                throw CaptureCoverageWriteError.identityConflict
            }
            let alreadyOpen = try Bool.fetchOne(
                dbc,
                sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM capture_coverage_intervals
                        WHERE leg = ? AND end_ms IS NULL
                    )
                    """,
                arguments: [open.leg.rawValue]
            ) ?? false
            guard !alreadyOpen else { return false }
            try dbc.execute(
                sql: """
                    INSERT INTO capture_coverage_intervals(
                        leg, reason, episode_id, generation, start_ms
                    ) VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [
                    open.leg.rawValue,
                    open.reason.rawValue,
                    open.episodeID,
                    open.generation,
                    open.startMs,
                ]
            )
            return true
        }
    }

    /// Compare-and-set close. A lost race returns false and deliberately leaves
    /// health conservative; only the exact episode/generation owner can close.
    @discardableResult
    func closeCaptureCoverage(_ close: CaptureCoverageClose) async throws -> Bool {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        defer { writeBarrier.finishWrite() }
        guard let db else {
            pendingCoverageMutations.append(.close(close))
            return true
        }
        return try await persistCloseCoverage(close, in: db)
    }

    private func persistCloseCoverage(_ close: CaptureCoverageClose, in db: ZBSEyeDatabase) async throws -> Bool {
        try await db.pool.write { dbc in
            try dbc.execute(
                sql: """
                    UPDATE capture_coverage_intervals
                    SET end_ms = ?, close_cause = ?
                    WHERE leg = ?
                      AND episode_id = ?
                      AND generation = ?
                      AND end_ms IS NULL
                      AND ? >= start_ms
                    """,
                arguments: [
                    close.endMs,
                    close.cause.rawValue,
                    close.leg.rawValue,
                    close.episodeID,
                    close.generation,
                    close.endMs,
                ]
            )
            return dbc.changesCount == 1
        }
    }

    @discardableResult
    func ingest(_ rec: ScreenCaptureRecord) async throws -> Int64 {
        try Task.checkCancellation()
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        var barrierActive = true
        defer { if barrierActive { writeBarrier.finishWrite() } }
        if await shouldUseOverflowSpool(), let overflowSpool {
            _ = try await overflowSpool.spoolScreenCapture(
                rec,
                primaryMediaDirectory: storage?.mediaDirectory
            )
            await notifySpoolCountsChanged()
            return 0
        }
        guard let db, let storage else {
            throw StorageLocationError.configuredRootUnavailable("primary storage offline")
        }
        // 1) We write the frame file BEFORE the transaction (if capture handed over bytes), the path — into the record.
        //    let (not var) — otherwise Swift 6 won't allow capturing it in the concurrent write closure.
        var relativePath: String?
        let bytes: Int?
        switch rec.image {
        case .heicData(let data):
            bytes = data.count
        case .fileWritten(let path):
            relativePath = path
            bytes = nil
        case .none:
            relativePath = nil
            bytes = nil
        }

        let tsMs = Int64(rec.timestamp.timeIntervalSince1970 * 1000)
        let blocks = rec.textBlocks

        do {
            if case .heicData(let data) = rec.image {
                relativePath = try storage.writeFrame(data, timestamp: rec.timestamp, displayIndex: 0)
            }
            let committedRelativePath = relativePath
            // Capture admission can close while the synchronous file write is
            // finishing. Do not enter the database transaction with a frame
            // whose owning capture cycle was revoked; the catch below removes
            // this layer's staged HEIC.
            try Task.checkCancellation()
            return try await db.pool.write { dbc -> Int64 in
                // DatabasePool.write is cancellation-aware and rolls this
                // transaction back. Explicit checks bound both sides of our
                // insert sequence and make that privacy contract local.
                try Task.checkCancellation()
                // upsert app
                let appId = try Self.upsertApp(dbc, bundleId: rec.bundleId, name: rec.appName)
                let tel = rec.telemetry
                var cap = ScreenCaptureRow(
                    id: nil, ts: tsMs, appId: appId,
                    windowTitle: rec.windowTitle, browserUrl: rec.browserURL,
                    monitorId: rec.monitorId, relativePath: committedRelativePath,
                    width: rec.pixelWidth, height: rec.pixelHeight,
                    bytes: bytes, axQuality: rec.axQuality.rawValue,
                    usefulTextChars: tel.usefulTextChars, nodeCount: tel.nodeCount,
                    treeWasEmpty: tel.treeWasEmpty, hitBudgetLimit: tel.hitBudgetLimit,
                    ocrFallbackReason: tel.ocrFallbackReason,
                    manualAccessibilityResult: tel.manualAccessibilityResult,
                    enhancedUiResult: tel.enhancedUiResult)
                try cap.insert(dbc)
                let captureId = cap.id!
                for b in blocks {
                    var tb = TextBlockRow(
                        id: nil, captureId: captureId, source: b.source.rawValue,
                        text: b.text, confidence: b.confidence,
                        bboxX: b.bbox.map { Double($0.origin.x) }, bboxY: b.bbox.map { Double($0.origin.y) },
                        bboxW: b.bbox.map { Double($0.size.width) }, bboxH: b.bbox.map { Double($0.size.height) })
                    try tb.insert(dbc)   // the text_blocks_ai trigger fills text_fts
                }
                // No vector here — enqueue for the background indexer (off the hot path). Only if there's text
                // to embed; enqueued atomically with the text so the indexer can never miss a frame.
                if !blocks.isEmpty {
                    try dbc.execute(sql: "INSERT OR IGNORE INTO embed_queue(row_id, kind, ts) VALUES (?, 0, ?)",
                                    arguments: [captureId, tsMs])
                }
                try Task.checkCancellation()
                return captureId
            }
        } catch {
            // The transaction failed — clean up the file written by THIS layer (.heicData). Files of .fileWritten
            // belong to the capture layer. Cleanup here is best-effort; exact
            // admission reconciliation detects leftovers before deletion reopens.
            if case .heicData = rec.image, let p = relativePath {
                try? storage.deleteFile(relativePath: p)
            }
            if ZBSEyeDatabase.isRecoverableIOError(error) {
                if barrierActive {
                    writeBarrier.finishWrite()
                    barrierActive = false
                }
                if let onStorageIOError {
                    Task { await onStorageIOError(error) }
                }
                if let overflowSpool {
                    _ = try await overflowSpool.spoolScreenCapture(
                        rec,
                        primaryMediaDirectory: storage.mediaDirectory
                    )
                    await notifySpoolCountsChanged()
                    return 0
                }
            }
            throw error
        }
    }

    func shouldUseOverflowSpool() async -> Bool {
        guard overflowSpool != nil else { return false }
        if db == nil || storage == nil { return true }
        guard let shouldSpoolLocally else { return false }
        return await shouldSpoolLocally()
    }

    func stagingAudioFileURL(relativePath: String) async -> URL? {
        guard let overflowSpool else { return nil }
        return await overflowSpool.audioDirectory.appendingPathComponent(".\(relativePath).tmp-\(UUID().uuidString)")
    }

    @discardableResult
    func ingest(_ rec: AudioCaptureRecord, sourceFileURL: URL? = nil) async throws -> Int64 {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        var barrierActive = true
        defer { if barrierActive { writeBarrier.finishWrite() } }
        if await shouldUseOverflowSpool(), let overflowSpool {
            guard let src = sourceFileURL ?? storage?.url(forRelative: rec.relativePath) else {
                throw StorageLocationError.configuredRootUnavailable("missing audio staging source")
            }
            _ = try await overflowSpool.spoolAudioCapture(
                rec,
                sourceFileURL: src
            )
            await notifySpoolCountsChanged()
            return 0
        }
        guard let db, let storage else {
            throw StorageLocationError.configuredRootUnavailable("primary storage offline")
        }
        let tsMs = Int64(rec.timestamp.timeIntervalSince1970 * 1000)
        let bytes = rec.bytes ?? storage.fileSize(relativePath: rec.relativePath)
        do {
            return try await db.pool.write { dbc -> Int64 in
                var row = AudioCaptureRow(id: nil, ts: tsMs, relativePath: rec.relativePath,
                                          durationSec: rec.durationSec, channel: rec.channel, bytes: bytes)
                try row.insert(dbc)
                return row.id!
            }
        } catch {
            if ZBSEyeDatabase.isRecoverableIOError(error) {
                if barrierActive {
                    writeBarrier.finishWrite()
                    barrierActive = false
                }
                if let onStorageIOError {
                    Task { await onStorageIOError(error) }
                }
                if let overflowSpool {
                    _ = try await overflowSpool.spoolAudioCapture(
                        rec,
                        sourceFileURL: sourceFileURL ?? storage.url(forRelative: rec.relativePath)
                    )
                    await notifySpoolCountsChanged()
                    return 0
                }
            }
            throw error
        }
    }

    /// Segment transcript → transcriptions (the transcriptions_ai trigger fills transcription_fts)
    /// + a semantic vector into vec_transcripts (cross-lingual "a ru query finds an en call").
    @discardableResult
    func ingest(_ rec: TranscriptionRecord) async throws -> Int64 {
        guard writeBarrier.beginWrite() else {
            throw DatabaseWriterMaintenanceError.suspendedForRelocation
        }
        var barrierActive = true
        defer { if barrierActive { writeBarrier.finishWrite() } }
        guard rec.audioId > 0 else { return 0 }
        if await shouldUseOverflowSpool() {
            return 0
        }
        guard let db else { return 0 }
        // No vector here — enqueue for the background indexer (off the hot path). FTS stays instant; the
        // cross-lingual vector ('a ru query finds an en call') is filled by the indexer shortly after.
        let tsMs = Int64(rec.ts.timeIntervalSince1970 * 1000)
        do {
            return try await db.pool.write { dbc -> Int64 in
                var row = TranscriptionRow(
                    id: nil, audioId: rec.audioId, text: rec.text, language: rec.language,
                    speaker: rec.speaker, startOffset: rec.startOffset, endOffset: rec.endOffset, engine: rec.engine)
                try row.insert(dbc)
                let id = row.id!
                try dbc.execute(sql: "INSERT OR IGNORE INTO embed_queue(row_id, kind, ts) VALUES (?, 1, ?)",
                                arguments: [id, tsMs])
                return id
            }
        } catch {
            if ZBSEyeDatabase.isRecoverableIOError(error) {
                if barrierActive {
                    writeBarrier.finishWrite()
                    barrierActive = false
                }
                if let onStorageIOError {
                    Task { await onStorageIOError(error) }
                }
                return 0
            }
            throw error
        }
    }

    /// upsert by the unique bundleId, returns the id.
    private static func upsertApp(_ db: Database, bundleId: String, name: String) throws -> Int64 {
        if let existing = try AppRow.filter(Column("bundleId") == bundleId).fetchOne(db) {
            return existing.id!
        }
        var row = AppRow(id: nil, bundleId: bundleId, name: name)
        try row.insert(db)
        return row.id!
    }
}

enum CaptureCoverageWriteError: Error, Sendable, Equatable {
    case identityConflict
}
