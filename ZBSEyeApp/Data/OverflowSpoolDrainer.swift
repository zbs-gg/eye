import Darwin
import Foundation
import GRDB

struct OverflowSpoolDrainReport: Sendable, Equatable {
    var framesCommitted = 0
    var framesDeduplicated = 0
    var audioCommitted = 0
    var audioDeduplicated = 0
    var callsCommitted = 0
    var callsDeduplicated = 0

    var totalProcessed: Int {
        framesCommitted + framesDeduplicated
            + audioCommitted + audioDeduplicated
            + callsCommitted + callsDeduplicated
    }

    var totalCommitted: Int {
        framesCommitted + audioCommitted + callsCommitted
    }
}

actor OverflowSpoolDrainer {
    private let batchSize: Int
    private let interBatchPauseMs: UInt64
    private var isDraining = false

    init(batchSize: Int = 25, interBatchPauseMs: UInt64 = 50) {
        self.batchSize = max(1, batchSize)
        self.interBatchPauseMs = interBatchPauseMs
    }

    func drain(
        spool: OverflowSpoolStore,
        db: ZBSEyeDatabase,
        storage: StorageManager,
        onProgress: (@Sendable (OverflowSpoolCounts) async -> Void)? = nil
    ) async throws -> OverflowSpoolDrainReport {
        guard !isDraining else { return OverflowSpoolDrainReport() }
        isDraining = true
        defer { isDraining = false }

        var report = OverflowSpoolDrainReport()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        await spool.finalizeCrashedCalls(nowMs: nowMs)
        await spool.cleanupOrphanHeicFiles()

        let screenFiles = await spool.listPendingScreenFiles()
        var batchCount = 0
        for jsonURL in screenFiles {
            try Task.checkCancellation()
            let committed = try await drainScreenFile(
                jsonURL,
                spool: spool,
                db: db,
                storage: storage
            )
            if committed {
                report.framesCommitted += 1
            } else {
                report.framesDeduplicated += 1
            }
            batchCount += 1
            if batchCount >= batchSize {
                batchCount = 0
                if let onProgress {
                    await onProgress(await spool.counts())
                }
                try await Task.sleep(for: .milliseconds(interBatchPauseMs))
            }
        }

        let audioFiles = await spool.listPendingAudioFiles()
        for jsonURL in audioFiles {
            try Task.checkCancellation()
            let committed = try await drainAudioFile(
                jsonURL,
                spool: spool,
                db: db,
                storage: storage
            )
            if committed {
                report.audioCommitted += 1
            } else {
                report.audioDeduplicated += 1
            }
            batchCount += 1
            if batchCount >= batchSize {
                batchCount = 0
                if let onProgress {
                    await onProgress(await spool.counts())
                }
                try await Task.sleep(for: .milliseconds(interBatchPauseMs))
            }
        }

        let callDirs = await spool.listFinalizedCallDirectories()
        for callDir in callDirs {
            try Task.checkCancellation()
            let committed = try await drainCallDirectory(
                callDir,
                spool: spool,
                db: db,
                storage: storage
            )
            if committed {
                report.callsCommitted += 1
            } else {
                report.callsDeduplicated += 1
            }
            if let onProgress {
                await onProgress(await spool.counts())
            }
        }

        if let onProgress {
            await onProgress(await spool.counts())
        }
        return report
    }

    private func drainScreenFile(
        _ jsonURL: URL,
        spool: OverflowSpoolStore,
        db: ZBSEyeDatabase,
        storage: StorageManager
    ) async throws -> Bool {
        let data = try Data(contentsOf: jsonURL)
        let record = try JSONDecoder().decode(SpooledScreenCapture.self, from: data)

        let alreadyCommitted = try await db.pool.read { database in
            try Bool.fetchOne(
                database,
                sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                arguments: [record.idempotencyKey]
            ) ?? false
        }
        if alreadyCommitted {
            await spool.removeScreenFiles(jsonURL: jsonURL, heicFileName: record.heicFileName)
            return false
        }

        var stagedRelativePath: String?
        if let heicFileName = record.heicFileName {
            guard !heicFileName.contains("/") else {
                throw OverflowSpoolError.unsafePath
            }
            let framesDir = await spool.framesDirectory
            let srcURL = try OverflowSpoolStore.safeChildURL(base: framesDir, relative: heicFileName)
            if FileManager.default.fileExists(atPath: srcURL.path) {
                let targetName = Self.uniqueMediaFileName(
                    preferred: "screen_\(record.tsMs)_0.heic",
                    in: storage.mediaDirectory,
                    fallbackSuffix: String(record.idempotencyKey.prefix(8))
                )
                let dstURL = try OverflowSpoolStore.safeChildURL(base: storage.mediaDirectory, relative: targetName)
                let heicData = try Data(contentsOf: srcURL)
                try Self.writeAndFsync(heicData, to: dstURL, permissions: 0o600)
                stagedRelativePath = targetName
            }
        }

        let committedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
        do {
            let relativePath = stagedRelativePath
            let didInsert = try await db.pool.write { database -> Bool in
                let exists = try Bool.fetchOne(
                    database,
                    sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                    arguments: [record.idempotencyKey]
                ) ?? false
                if exists { return false }

                try database.execute(
                    sql: """
                        INSERT INTO spool_ingest_receipts(idempotencyKey, kind, committedAtMs)
                        VALUES (?, 'screen', ?)
                        """,
                    arguments: [record.idempotencyKey, committedAtMs]
                )

                let appId: Int64
                if let existingApp = try AppRow.filter(Column("bundleId") == record.bundleId).fetchOne(database) {
                    appId = existingApp.id!
                } else {
                    var newApp = AppRow(id: nil, bundleId: record.bundleId, name: record.appName)
                    try newApp.insert(database)
                    appId = newApp.id!
                }

                var cap = ScreenCaptureRow(
                    id: nil,
                    ts: record.tsMs,
                    appId: appId,
                    windowTitle: record.windowTitle,
                    browserUrl: record.browserURL,
                    monitorId: record.monitorId,
                    relativePath: relativePath,
                    width: record.pixelWidth,
                    height: record.pixelHeight,
                    bytes: record.heicBytes,
                    axQuality: record.axQuality,
                    usefulTextChars: record.telemetry.usefulTextChars,
                    nodeCount: record.telemetry.nodeCount,
                    treeWasEmpty: record.telemetry.treeWasEmpty,
                    hitBudgetLimit: record.telemetry.hitBudgetLimit,
                    ocrFallbackReason: record.telemetry.ocrFallbackReason,
                    manualAccessibilityResult: record.telemetry.manualAccessibilityResult,
                    enhancedUiResult: record.telemetry.enhancedUiResult
                )
                try cap.insert(database)
                let captureId = cap.id!

                for block in record.textBlocks {
                    var row = TextBlockRow(
                        id: nil,
                        captureId: captureId,
                        source: block.source,
                        text: block.text,
                        confidence: block.confidence,
                        bboxX: block.bboxX,
                        bboxY: block.bboxY,
                        bboxW: block.bboxW,
                        bboxH: block.bboxH
                    )
                    try row.insert(database)
                }

                if !record.textBlocks.isEmpty {
                    try database.execute(
                        sql: "INSERT OR IGNORE INTO embed_queue(row_id, kind, ts) VALUES (?, 0, ?)",
                        arguments: [captureId, record.tsMs]
                    )
                }
                return true
            }
            if !didInsert, let stagedRelativePath {
                try? storage.deleteFile(relativePath: stagedRelativePath)
            }
            await spool.removeScreenFiles(jsonURL: jsonURL, heicFileName: record.heicFileName)
            return didInsert
        } catch {
            if let stagedRelativePath {
                try? storage.deleteFile(relativePath: stagedRelativePath)
            }
            throw error
        }
    }

    private func drainAudioFile(
        _ jsonURL: URL,
        spool: OverflowSpoolStore,
        db: ZBSEyeDatabase,
        storage: StorageManager
    ) async throws -> Bool {
        let data = try Data(contentsOf: jsonURL)
        let record = try JSONDecoder().decode(SpooledAudioCapture.self, from: data)

        let alreadyCommitted = try await db.pool.read { database in
            try Bool.fetchOne(
                database,
                sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                arguments: [record.idempotencyKey]
            ) ?? false
        }
        if alreadyCommitted {
            await spool.removeAudioFiles(jsonURL: jsonURL, audioFileName: record.audioFileName)
            return false
        }

        guard !record.audioFileName.contains("/") else {
            throw OverflowSpoolError.unsafePath
        }
        let audioDir = await spool.audioDirectory
        let srcURL = try OverflowSpoolStore.safeChildURL(base: audioDir, relative: record.audioFileName)
        _ = try OverflowSpoolStore.safeChildURL(base: storage.mediaDirectory, relative: record.relativePath)
        let targetRel = Self.uniqueMediaFileName(
            preferred: record.relativePath,
            in: storage.mediaDirectory,
            fallbackSuffix: String(record.idempotencyKey.prefix(8))
        )
        let dstURL = try OverflowSpoolStore.safeChildURL(base: storage.mediaDirectory, relative: targetRel)
        var byteCount = record.bytes
        if FileManager.default.fileExists(atPath: srcURL.path) {
            let audioData = try Data(contentsOf: srcURL)
            try Self.writeAndFsync(audioData, to: dstURL, permissions: 0o600)
            byteCount = audioData.count
        }

        let committedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let resolvedBytes = byteCount
        do {
            let didInsert = try await db.pool.write { database -> Bool in
                let exists = try Bool.fetchOne(
                    database,
                    sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                    arguments: [record.idempotencyKey]
                ) ?? false
                if exists { return false }

                try database.execute(
                    sql: """
                        INSERT INTO spool_ingest_receipts(idempotencyKey, kind, committedAtMs)
                        VALUES (?, 'audio', ?)
                        """,
                    arguments: [record.idempotencyKey, committedAtMs]
                )
                var row = AudioCaptureRow(
                    id: nil,
                    ts: record.tsMs,
                    relativePath: targetRel,
                    durationSec: record.durationSec,
                    channel: record.channel,
                    bytes: resolvedBytes
                )
                try row.insert(database)
                return true
            }
            if !didInsert {
                try? storage.deleteFile(relativePath: targetRel)
            }
            await spool.removeAudioFiles(jsonURL: jsonURL, audioFileName: record.audioFileName)
            return didInsert
        } catch {
            try? storage.deleteFile(relativePath: targetRel)
            throw error
        }
    }

    private func drainCallDirectory(
        _ callDir: URL,
        spool: OverflowSpoolStore,
        db: ZBSEyeDatabase,
        storage: StorageManager
    ) async throws -> Bool {
        let manifest = try await spool.readCallManifest(in: callDir)

        let alreadyCommitted = try await db.pool.read { database in
            let hasReceipt = try Bool.fetchOne(
                database,
                sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                arguments: [manifest.idempotencyKey]
            ) ?? false
            if hasReceipt { return true }
            return try CallRow
                .filter(Column("startIdempotencyKey") == manifest.idempotencyKey)
                .fetchOne(database) != nil
        }
        if alreadyCommitted {
            await spool.removeCallDirectory(callDir)
            return false
        }

        if manifest.chunks.isEmpty {
            let committedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
            try await db.pool.write { database in
                try database.execute(
                    sql: """
                        INSERT OR IGNORE INTO spool_ingest_receipts(idempotencyKey, kind, committedAtMs)
                        VALUES (?, 'call', ?)
                        """,
                    arguments: [manifest.idempotencyKey, committedAtMs]
                )
            }
            await spool.removeCallDirectory(callDir)
            return false
        }

        guard OverflowSpoolStore.isSafeSingleComponent(manifest.spoolCallUUID) else {
            throw OverflowSpoolError.unsafePath
        }
        let spoolPrefix = "calls/spool-\(manifest.spoolCallUUID)"
        let spoolRootURL = try OverflowSpoolStore.safeChildURL(
            base: storage.mediaDirectory,
            relative: spoolPrefix
        )
        var stagedFiles: [(chunk: SpooledCallChunk, relativePath: String)] = []
        stagedFiles.reserveCapacity(manifest.chunks.count)
        do {
            for chunk in manifest.chunks {
                let srcURL = try OverflowSpoolStore.safeChildURL(base: callDir, relative: chunk.relativePath)
                let dstRelative = "\(spoolPrefix)/\(chunk.relativePath)"
                let dstURL = try OverflowSpoolStore.safeChildURL(
                    base: storage.mediaDirectory,
                    relative: dstRelative
                )
                let pcmData = try Data(contentsOf: srcURL)
                try Self.writeAndFsync(pcmData, to: dstURL, permissions: 0o600)
                stagedFiles.append((chunk: chunk, relativePath: dstRelative))
            }

            let committedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
            let endedAtMs = max(manifest.startedAtMs, manifest.endedAtMs ?? committedAtMs)
            let committedFiles = stagedFiles
            let didInsert = try await db.pool.write { database -> Bool in
                let exists = try Bool.fetchOne(
                    database,
                    sql: "SELECT EXISTS(SELECT 1 FROM spool_ingest_receipts WHERE idempotencyKey = ?)",
                    arguments: [manifest.idempotencyKey]
                ) ?? false
                if exists { return false }
                if try CallRow
                    .filter(Column("startIdempotencyKey") == manifest.idempotencyKey)
                    .fetchOne(database) != nil {
                    try database.execute(
                        sql: """
                            INSERT OR IGNORE INTO spool_ingest_receipts(idempotencyKey, kind, committedAtMs)
                            VALUES (?, 'call', ?)
                            """,
                        arguments: [manifest.idempotencyKey, committedAtMs]
                    )
                    return false
                }

                try database.execute(
                    sql: """
                        INSERT INTO spool_ingest_receipts(idempotencyKey, kind, committedAtMs)
                        VALUES (?, 'call', ?)
                        """,
                    arguments: [manifest.idempotencyKey, committedAtMs]
                )

                var call = CallRow(
                    id: nil,
                    startIdempotencyKey: manifest.idempotencyKey,
                    endIdempotencyKey: "spool-drain:\(manifest.spoolCallUUID)",
                    startTs: manifest.startedAtMs,
                    endTs: endedAtMs,
                    state: .finalizing,
                    interrupted: manifest.interrupted,
                    degradationReason: manifest.stopReason,
                    initialRecordingMode: manifest.recordingMode,
                    recordingMode: manifest.recordingMode,
                    mediaGeneration: 0,
                    preferredRevisionId: nil,
                    createdAtMs: manifest.startedAtMs,
                    updatedAtMs: committedAtMs
                )
                try call.insert(database)
                let callID = call.id!

                if manifest.ownerBundleID != nil || manifest.ownerAppName != nil {
                    let owner: CallCaptureOwner =
                        manifest.idempotencyKey.hasPrefix("automatic:") ? .automatic : .manual
                    let context = CallContextRow(
                        callId: callID,
                        captureOwner: owner,
                        disposition: .confirmed,
                        detectorFingerprintHash: nil,
                        sourceAppBundleID: manifest.ownerBundleID,
                        sourceAppName: manifest.ownerAppName,
                        trustedOriginHost: nil,
                        title: nil,
                        participantsJSON: "[]",
                        createdAtMs: manifest.startedAtMs,
                        updatedAtMs: committedAtMs
                    )
                    try context.insert(database)
                }

                struct SpanKey: Hashable {
                    let source: CallAudioSource
                    let epoch: Int
                }
                var spanIDs: [SpanKey: Int64] = [:]
                let grouped = Dictionary(grouping: committedFiles) {
                    SpanKey(source: $0.chunk.source, epoch: $0.chunk.epoch)
                }
                for (key, items) in grouped {
                    let chunks = items.map(\.chunk)
                    let startMs = chunks.map(\.startMs).min() ?? manifest.startedAtMs
                    let endMs = max(startMs, chunks.map(\.endMs).max() ?? endedAtMs)
                    let startSample = chunks.map(\.startSample).min() ?? 0
                    let endSample = max(startSample, chunks.map(\.endSample).max() ?? startSample)
                    let sampleRate = chunks.first?.sampleRate ?? 16_000
                    var span = CallSourceSpanRow(
                        id: nil,
                        callId: callID,
                        source: key.source,
                        epoch: key.epoch,
                        sampleRate: sampleRate,
                        startedAtMs: startMs,
                        endedAtMs: endMs,
                        startSample: startSample,
                        endSample: endSample,
                        startHostTimeNs: 0,
                        endHostTimeNs: max(0, (endMs - startMs) * 1_000_000),
                        availability: .available,
                        gapReason: nil
                    )
                    try span.insert(database)
                    spanIDs[key] = span.id!
                }

                for item in committedFiles {
                    let key = SpanKey(source: item.chunk.source, epoch: item.chunk.epoch)
                    guard let spanID = spanIDs[key] else { continue }
                    var chunkRow = CallAudioChunkRow(
                        id: nil,
                        callId: callID,
                        sourceSpanId: spanID,
                        source: item.chunk.source,
                        epoch: item.chunk.epoch,
                        sequence: item.chunk.sequence,
                        mediaGeneration: 0,
                        startSample: item.chunk.startSample,
                        endSample: item.chunk.endSample,
                        startMs: item.chunk.startMs,
                        endMs: max(item.chunk.startMs, item.chunk.endMs),
                        relativePath: item.relativePath,
                        bytes: item.chunk.bytes,
                        sha256: item.chunk.sha256,
                        finalized: true
                    )
                    try chunkRow.insert(database)
                }

                for gap in manifest.gaps where gap.endMs > gap.startMs {
                    try database.execute(
                        sql: """
                            INSERT OR IGNORE INTO call_source_gaps (
                                callId, mediaGeneration, source, startMs, endMs, reason, createdAtMs
                            ) VALUES (?, 0, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            callID, gap.source.rawValue,
                            gap.startMs, gap.endMs, gap.reason, committedAtMs,
                        ]
                    )
                }

                var finalJob = CallTranscriptJobRow(
                    id: nil,
                    identity: "final:\(callID):0",
                    callId: callID,
                    bookmarkId: nil,
                    kind: .final,
                    mediaGeneration: 0,
                    state: .pending,
                    priority: 0,
                    logicalStartMs: manifest.startedAtMs,
                    logicalEndMs: endedAtMs,
                    contextStartMs: manifest.startedAtMs,
                    meEndSample: manifest.meEndSample,
                    systemEndSample: manifest.systemEndSample,
                    coverageFrozen: true,
                    attempts: 0,
                    errorCode: nil,
                    createdAtMs: committedAtMs,
                    updatedAtMs: committedAtMs
                )
                try finalJob.insert(database)
                try CallRepository.enqueueCallEndedAutomation(
                    call: call,
                    callID: callID,
                    occurredAtMs: endedAtMs,
                    db: database
                )
                return true
            }
            if !didInsert {
                try? FileManager.default.removeItem(at: spoolRootURL)
            }
            await spool.removeCallDirectory(callDir)
            return didInsert
        } catch {
            try? FileManager.default.removeItem(at: spoolRootURL)
            throw error
        }
    }

    private static func uniqueMediaFileName(
        preferred: String,
        in directory: URL,
        fallbackSuffix: String
    ) -> String {
        let candidate = directory.appendingPathComponent(preferred)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return preferred
        }
        let ns = preferred as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let suffixed = ext.isEmpty ? "\(stem)_\(fallbackSuffix)" : "\(stem)_\(fallbackSuffix).\(ext)"
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(suffixed).path) {
            return suffixed
        }
        let unique = ext.isEmpty ? "\(stem)_\(UUID().uuidString)" : "\(stem)_\(UUID().uuidString).\(ext)"
        return unique
    }

    private static func writeAndFsync(_ data: Data, to url: URL, permissions: Int) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: tempURL.path,
            contents: nil,
            attributes: [.posixPermissions: permissions]
        )
        let handle = try FileHandle(forWritingTo: tempURL)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        if Darwin.rename(tempURL.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: tempURL)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
