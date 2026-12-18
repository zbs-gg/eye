import CryptoKit
import Foundation
import GRDB
import XCTest

final class StorageResilienceTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZBSEyeStorageResilienceTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testDatabaseReopenSwapsPoolAndIncrementsGeneration() async throws {
        let dir = try makeTempDir("reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("zbseye.sqlite")
        let db = try ZBSEyeDatabase(path: dbURL.path)
        XCTAssertEqual(db.poolGeneration, 0)
        XCTAssertFalse(db.isPoolClosed)

        try await db.pool.write { database in
            var app = AppRow(id: nil, bundleId: "gg.test.app", name: "TestApp")
            try app.insert(database)
        }

        db.closeCurrentPool()
        XCTAssertTrue(db.isPoolClosed)

        let nextGen = try db.reopen()
        XCTAssertEqual(nextGen, 1)
        XCTAssertEqual(db.poolGeneration, 1)
        XCTAssertFalse(db.isPoolClosed)

        let count = try await db.pool.read { database in
            try AppRow.filter(Column("bundleId") == "gg.test.app").fetchCount(database)
        }
        XCTAssertEqual(count, 1)
    }

    func testIsRecoverableIOErrorClassifiesIOAndLogicErrorsCorrectly() {
        let ioErr = DatabaseError(resultCode: .SQLITE_IOERR, message: "disk I/O error")
        let cantOpen = DatabaseError(resultCode: .SQLITE_CANTOPEN, message: "cantopen")
        let constraint = DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "unique constraint")
        let posixEIO = POSIXError(.EIO)
        let posixEBADF = POSIXError(.EBADF)
        let posixENOENT = POSIXError(.ENOENT)
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: POSIXError(.EIO)]
        )

        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(ioErr))
        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(cantOpen))
        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(posixEIO))
        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(posixEBADF))
        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(posixENOENT))
        XCTAssertTrue(ZBSEyeDatabase.isRecoverableIOError(wrapped))

        XCTAssertFalse(ZBSEyeDatabase.isRecoverableIOError(constraint))
        XCTAssertFalse(ZBSEyeDatabase.isRecoverableIOError(CancellationError()))
    }

    func testReconnectBackoffScheduleAndReducerTransitions() {
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 1), 2_000)
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 2), 5_000)
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 3), 15_000)
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 4), 60_000)
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 5), 300_000)
        XCTAssertEqual(StorageReconnectBackoffPolicy.delayMs(forAttempt: 9), 300_000)

        var reducer = StorageResilienceReducer(configuredRootPath: "/Volumes/External/ZBS Eye")
        XCTAssertEqual(reducer.snapshot.phase, .online)

        let s1 = reducer.reduce(.volumeWillUnmount, at: 1_000)
        XCTAssertEqual(s1.phase, .reconnecting)
        XCTAssertEqual(s1.disconnectedSinceMs, 1_000)
        XCTAssertEqual(s1.nextRetryAtMs, 3_000)

        let s2 = reducer.reduce(.reconnectFailed(canSpoolLocally: true, error: "unmounted"), at: 3_000)
        XCTAssertEqual(s2.phase, .localSpoolActive)
        XCTAssertEqual(s2.reconnectAttempt, 2)
        XCTAssertEqual(s2.nextRetryAtMs, 8_000)

        let s3 = reducer.reduce(.volumeDidMount, at: 9_000)
        XCTAssertEqual(s3.phase, .reconnecting)
        XCTAssertEqual(s3.reconnectAttempt, 1)
        XCTAssertEqual(s3.nextRetryAtMs, 9_000)

        let s4 = reducer.reduce(.primaryReconnected(pendingFrames: 3, pendingAudio: 0, pendingCalls: 1), at: 9_100)
        XCTAssertEqual(s4.phase, .drainingToPrimary)
        XCTAssertEqual(s4.pendingSpoolTotal, 4)

        let s5 = reducer.reduce(.drainCompleted, at: 9_500)
        XCTAssertEqual(s5.phase, .online)
        XCTAssertNil(s5.disconnectedSinceMs)
        XCTAssertEqual(s5.pendingSpoolTotal, 0)

        _ = reducer.reduce(.recoverableIOError(message: "ioerr"), at: 10_000)
        let s6 = reducer.reduce(.reconnectFailed(canSpoolLocally: false, error: "disk full"), at: 12_000)
        XCTAssertEqual(s6.phase, .storageUnavailable)
        XCTAssertFalse(s6.canRecordLocally)
    }

    func testOverflowSpoolAndDrainerMoveFramesAndCallsIdempotently() async throws {
        let rootDir = try makeTempDir("drain")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let primaryDir = rootDir.appendingPathComponent("primary", isDirectory: true)
        let mediaDir = primaryDir.appendingPathComponent("media", isDirectory: true)
        let spoolDir = rootDir.appendingPathComponent("spool", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let db = try ZBSEyeDatabase(path: primaryDir.appendingPathComponent("zbseye.sqlite").path)
        let storage = try StorageManager(mediaDirectory: mediaDir)
        let spool = try OverflowSpoolStore(
            rootURL: spoolDir,
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        let frameTime = Date(timeIntervalSince1970: 1_797_400_000)
        let screenRec = ScreenCaptureRecord(
            timestamp: frameTime,
            bundleId: "com.apple.Terminal",
            appName: "Terminal",
            windowTitle: "Deploy",
            browserURL: nil,
            monitorId: "display-1",
            image: .heicData(Data([0x01, 0x02, 0x03, 0x04])),
            pixelWidth: 1920,
            pixelHeight: 1080,
            textBlocks: [CapturedTextBlock(source: .ocr, text: "critical outage check", confidence: 0.99)],
            axQuality: .ocr
        )
        let frameKey = "frame-key-1"
        _ = try await spool.spoolScreenCapture(screenRec, idempotencyKey: frameKey)

        let callUUID = "spool-call-1"
        _ = try await spool.beginSpooledCall(
            spoolCallUUID: callUUID,
            idempotencyKey: "automatic:fp-1",
            startedAtMs: 1_797_400_010_000,
            ownerBundleID: "us.zoom.xos",
            ownerAppName: "zoom.us",
            recordingMode: .audio,
            meRequested: true,
            systemRequested: true
        )
        let pcm = Data(repeating: 0x11, count: 3_200)
        _ = try await spool.appendSpooledCallChunk(
            spoolCallUUID: callUUID,
            source: .me,
            epoch: 0,
            sequence: 0,
            sampleRate: 16_000,
            startSample: 0,
            endSample: 1_600,
            startMs: 1_797_400_010_000,
            endMs: 1_797_400_010_100,
            pcm16LEData: pcm
        )
        _ = try await spool.finalizeSpooledCall(
            spoolCallUUID: callUUID,
            endedAtMs: 1_797_400_020_000,
            stopReason: nil,
            interrupted: false
        )

        let countsBefore = await spool.counts()
        XCTAssertEqual(countsBefore, OverflowSpoolCounts(frames: 1, audio: 0, calls: 1))

        let drainer = OverflowSpoolDrainer()
        let report = try await drainer.drain(spool: spool, db: db, storage: storage)
        XCTAssertEqual(report.framesCommitted, 1)
        XCTAssertEqual(report.callsCommitted, 1)

        let countsAfter = await spool.counts()
        XCTAssertEqual(countsAfter, OverflowSpoolCounts(frames: 0, audio: 0, calls: 0))

        let (capCount, ftsCount, queueCount, receiptCount, callCount, chunkCount, jobCount) =
            try await db.pool.read { database in
                (
                    try ScreenCaptureRow.fetchCount(database),
                    try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM text_fts WHERE text_fts MATCH 'outage'") ?? 0,
                    try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM embed_queue") ?? 0,
                    try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM spool_ingest_receipts") ?? 0,
                    try CallRow.fetchCount(database),
                    try CallAudioChunkRow.fetchCount(database),
                    try CallTranscriptJobRow.fetchCount(database)
                )
            }
        XCTAssertEqual(capCount, 1)
        XCTAssertEqual(ftsCount, 1)
        XCTAssertEqual(queueCount, 1)
        XCTAssertEqual(receiptCount, 2)
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(chunkCount, 1)
        XCTAssertEqual(jobCount, 1)

        // Crash-replay test: re-spool same idempotencyKey and confirm drainer deduplicates cleanly.
        _ = try await spool.spoolScreenCapture(screenRec, idempotencyKey: frameKey)
        let replayReport = try await drainer.drain(spool: spool, db: db, storage: storage)
        XCTAssertEqual(replayReport.framesCommitted, 0)
        XCTAssertEqual(replayReport.framesDeduplicated, 1)

        let capCountAfterReplay = try await db.pool.read { database in
            try ScreenCaptureRow.fetchCount(database)
        }
        XCTAssertEqual(capCountAfterReplay, 1)
    }

    func testOverflowSpoolDropsImageBytesBeforeTextWhenRemainingBudgetIsTight() async throws {
        let dir = try makeTempDir("quota")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spool = try OverflowSpoolStore(
            rootURL: dir,
            maxSpoolBytesOverride: 64 * 1024 * 1024, // < 256 MB threshold -> drop HEIC, keep text
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        let rec = ScreenCaptureRecord(
            timestamp: Date(timeIntervalSince1970: 1_797_400_500),
            bundleId: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "Important",
            browserURL: nil,
            monitorId: "display-1",
            image: .heicData(Data(repeating: 0xAA, count: 4_096)),
            pixelWidth: 1440,
            pixelHeight: 900,
            textBlocks: [CapturedTextBlock(source: .ax, text: "keep text alive", confidence: 1.0)],
            axQuality: .fullUseful
        )
        let jsonURL = try await spool.spoolScreenCapture(rec, idempotencyKey: "quota-frame-1")
        let decoded = try JSONDecoder().decode(
            SpooledScreenCapture.self,
            from: Data(contentsOf: jsonURL)
        )
        XCTAssertNil(decoded.heicFileName)
        XCTAssertEqual(decoded.textBlocks.first?.text, "keep text alive")
    }

    @MainActor
    func testCaptureHealthControllerIgnoresRecoverableStorageIOError() {
        let controller = CaptureHealthController(nowMs: 1_000)
        controller.screenStreamDidStart(generation: 1, nowMs: 1_000)
        let ioError = DatabaseError(resultCode: .SQLITE_IOERR, message: "disk I/O error")
        let shouldLog = controller.recordScreenIngestFailure(ioError, nowMs: 2_000)
        XCTAssertFalse(shouldLog)
        XCTAssertNotEqual(controller.snapshot.aggregate, .repairRequired)
        XCTAssertNotEqual(controller.snapshot.legs[.screen]?.state, .repairRequired)
    }

    func testIngestServiceIOErrorTriggersDisconnectAndSpoolsWithoutDeadlock() async throws {
        let rootDir = try makeTempDir("ingest-ioerr")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let primaryDir = rootDir.appendingPathComponent("primary", isDirectory: true)
        let mediaDir = primaryDir.appendingPathComponent("media", isDirectory: true)
        let spoolDir = rootDir.appendingPathComponent("spool", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let db = try ZBSEyeDatabase(path: primaryDir.appendingPathComponent("zbseye.sqlite").path)
        let storage = try StorageManager(mediaDirectory: mediaDir)
        let spool = try OverflowSpoolStore(
            rootURL: spoolDir,
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        actor HookRecorder {
            var calls = 0
            var ingest: IngestService?
            func setIngest(_ service: IngestService) { ingest = service }
            func runDisconnect(db: ZBSEyeDatabase) async {
                calls += 1
                _ = await ingest?.suspendAndDrainForRelocation()
                db.closeCurrentPool()
                await ingest?.resumeAfterRelocation()
            }
        }

        let hook = HookRecorder()
        let ingest = IngestService(
            db: db,
            storage: storage,
            overflowSpool: spool,
            shouldSpoolLocally: { false },
            onStorageIOError: { _ in
                await hook.runDisconnect(db: db)
            }
        )
        await hook.setIngest(ingest)

        // Remove media directory to induce a recoverable POSIX ENOENT/Cocoa fileNoSuchFile error on ingest.
        try FileManager.default.removeItem(at: mediaDir)

        let rec = ScreenCaptureRecord(
            timestamp: Date(timeIntervalSince1970: 1_797_401_000),
            bundleId: "com.apple.Terminal",
            appName: "Terminal",
            windowTitle: "Outage",
            browserURL: nil,
            monitorId: "display-1",
            image: .heicData(Data([0x01, 0x02, 0x03])),
            pixelWidth: 800,
            pixelHeight: 600,
            textBlocks: [CapturedTextBlock(source: .ocr, text: "buffered on disconnect", confidence: 0.9)],
            axQuality: .ocr
        )

        let resultId = try await ingest.ingest(rec)
        XCTAssertEqual(resultId, 0)

        for _ in 0..<50 {
            if await hook.calls > 0 && db.isPoolClosed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let hookCalls = await hook.calls
        XCTAssertGreaterThanOrEqual(hookCalls, 1)
        XCTAssertTrue(db.isPoolClosed)
        let counts = await spool.counts()
        XCTAssertEqual(counts.frames, 1)
    }

    func testDrainingToPrimaryRoutesNewWritesDirectlyAndReachesOnline() async throws {
        var reducer = StorageResilienceReducer(configuredRootPath: "/Volumes/External/ZBS Eye")
        _ = reducer.reduce(.volumeWillUnmount, at: 1_000)
        _ = reducer.reduce(.reconnectFailed(canSpoolLocally: true, error: "offline"), at: 3_000)
        let draining = reducer.reduce(.primaryReconnected(pendingFrames: 2, pendingAudio: 0, pendingCalls: 0), at: 5_000)

        XCTAssertEqual(draining.phase, .drainingToPrimary)
        XCTAssertTrue(draining.primaryAcceptsDirectWrites)
        XCTAssertFalse(draining.shouldSpoolNewWritesLocally)

        let rootDir = try makeTempDir("multi-pass-drain")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let primaryDir = rootDir.appendingPathComponent("primary", isDirectory: true)
        let mediaDir = primaryDir.appendingPathComponent("media", isDirectory: true)
        let spoolDir = rootDir.appendingPathComponent("spool", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let db = try ZBSEyeDatabase(path: primaryDir.appendingPathComponent("zbseye.sqlite").path)
        let storage = try StorageManager(mediaDirectory: mediaDir)
        let spool = try OverflowSpoolStore(
            rootURL: spoolDir,
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        for i in 0..<2 {
            let rec = ScreenCaptureRecord(
                timestamp: Date(timeIntervalSince1970: 1_797_402_000 + Double(i)),
                bundleId: "com.apple.Safari",
                appName: "Safari",
                windowTitle: "Doc \(i)",
                browserURL: nil,
                monitorId: "display-1",
                image: .heicData(Data([0x10, 0x20])),
                pixelWidth: 1000,
                pixelHeight: 700,
                textBlocks: [CapturedTextBlock(source: .ocr, text: "frame \(i)", confidence: 0.9)],
                axQuality: .ocr
            )
            _ = try await spool.spoolScreenCapture(rec, idempotencyKey: "k-\(i)")
        }

        actor MidDrainInjector {
            var didInject = false
            func injectIfNeeded(into spool: OverflowSpoolStore) async {
                guard !didInject else { return }
                didInject = true
                let lateRec = ScreenCaptureRecord(
                    timestamp: Date(timeIntervalSince1970: 1_797_402_099),
                    bundleId: "com.apple.Safari",
                    appName: "Safari",
                    windowTitle: "Late",
                    browserURL: nil,
                    monitorId: "display-1",
                    image: .heicData(Data([0x30, 0x40])),
                    pixelWidth: 1000,
                    pixelHeight: 700,
                    textBlocks: [CapturedTextBlock(source: .ocr, text: "late frame", confidence: 0.9)],
                    axQuality: .ocr
                )
                _ = try? await spool.spoolScreenCapture(lateRec, idempotencyKey: "k-late")
            }
        }

        let drainer = OverflowSpoolDrainer(batchSize: 1, interBatchPauseMs: 5)
        let injector = MidDrainInjector()
        while true {
            let report = try await drainer.drain(
                spool: spool,
                db: db,
                storage: storage,
                onProgress: { _ in
                    await injector.injectIfNeeded(into: spool)
                }
            )
            let remaining = await spool.counts()
            if remaining.total == 0 {
                let done = reducer.reduce(.drainCompleted, at: 6_000)
                XCTAssertEqual(done.phase, .online)
                break
            }
            if report.totalProcessed == 0 {
                XCTFail("Drain stopped before remaining reached zero")
                break
            }
        }
        let finalRows = try await db.pool.read { try ScreenCaptureRow.fetchCount($0) }
        XCTAssertEqual(finalRows, 3)
    }

    func testDatabaseReopenOnEmptyDirectoryThrowsWithoutCreatingSplitBrainDB() async throws {
        let dir = try makeTempDir("empty-reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("zbseye.sqlite")
        let db = try ZBSEyeDatabase(path: dbURL.path)

        try await db.pool.write { database in
            var app = AppRow(id: nil, bundleId: "gg.test.split", name: "SplitCheck")
            try app.insert(database)
        }
        db.closeCurrentPool()

        // Remove primary database files while keeping the empty parent mount directory.
        let fm = FileManager.default
        for item in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            try fm.removeItem(at: item)
        }
        XCTAssertFalse(fm.fileExists(atPath: dbURL.path))

        do {
            _ = try db.reopen()
            XCTFail("Expected reopen() to fail when database file is missing")
        } catch let error as ZBSEyeDatabase.OpenError {
            XCTAssertEqual(error, .databaseFileMissingOnReopen(dbURL.path))
        }
        XCTAssertFalse(fm.fileExists(atPath: dbURL.path))
    }

    func testDatabaseReopenCoalescesConcurrentGenerationWaiters() async throws {
        let dir = try makeTempDir("coalesce-reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("zbseye.sqlite")
        let db = try ZBSEyeDatabase(path: dbURL.path)
        let gen0 = db.poolGeneration
        db.closeCurrentPool()

        let genA = try db.reopen(ifGenerationIs: gen0)
        let genB = try db.reopen(ifGenerationIs: gen0)
        XCTAssertEqual(genA, 1)
        XCTAssertEqual(genB, 1)
        XCTAssertEqual(db.poolGeneration, 1)
        XCTAssertFalse(db.isPoolClosed)
    }

    func testOverflowSpoolDrainerRejectsPathTraversalAndUses0600Permissions() async throws {
        let rootDir = try makeTempDir("security-drain")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let primaryDir = rootDir.appendingPathComponent("primary", isDirectory: true)
        let mediaDir = primaryDir.appendingPathComponent("media", isDirectory: true)
        let spoolDir = rootDir.appendingPathComponent("spool", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let db = try ZBSEyeDatabase(path: primaryDir.appendingPathComponent("zbseye.sqlite").path)
        let storage = try StorageManager(mediaDirectory: mediaDir)
        let spool = try OverflowSpoolStore(
            rootURL: spoolDir,
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        // 1. Valid screen & audio records drain with strict 0o600 permissions.
        let ts = Date(timeIntervalSince1970: 1_797_403_000)
        _ = try await spool.spoolScreenCapture(
            ScreenCaptureRecord(
                timestamp: ts,
                bundleId: "com.apple.Finder",
                appName: "Finder",
                windowTitle: "Private",
                browserURL: nil,
                monitorId: "display-1",
                image: .heicData(Data([0xAA, 0xBB])),
                pixelWidth: 640,
                pixelHeight: 480,
                textBlocks: [CapturedTextBlock(source: .ocr, text: "private frame", confidence: 1.0)],
                axQuality: .ocr
            ),
            idempotencyKey: "perm-frame-1"
        )

        let dummyAudioSrc = rootDir.appendingPathComponent("source.m4a")
        try Data([0xCC, 0xDD]).write(to: dummyAudioSrc)
        _ = try await spool.spoolAudioCapture(
            AudioCaptureRecord(
                timestamp: ts,
                relativePath: "audio_perm_1.m4a",
                durationSec: 1.5,
                channel: "me",
                bytes: 2
            ),
            sourceFileURL: dummyAudioSrc,
            idempotencyKey: "perm-audio-1"
        )

        let drainer = OverflowSpoolDrainer()
        let okReport = try await drainer.drain(spool: spool, db: db, storage: storage)
        XCTAssertEqual(okReport.framesCommitted, 1)
        XCTAssertEqual(okReport.audioCommitted, 1)

        let mediaItems = try FileManager.default.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(mediaItems.count, 2)
        for item in mediaItems {
            let attrs = try FileManager.default.attributesOfItem(atPath: item.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(perms, 0o600, "Expected 0o600 permissions for \(item.lastPathComponent)")
        }

        // 2. Path traversal in JSON manifest must throw OverflowSpoolError.unsafePath.
        let evilPayload = SpooledScreenCapture(
            idempotencyKey: "evil-key-1",
            tsMs: 1_797_403_100_000,
            bundleId: "com.apple.Finder",
            appName: "Finder",
            windowTitle: nil,
            browserURL: nil,
            monitorId: "display-1",
            pixelWidth: 100,
            pixelHeight: 100,
            heicFileName: "../escape.heic",
            heicBytes: 4,
            axQuality: "ocr",
            telemetry: SpooledTelemetry(
                usefulTextChars: 0,
                nodeCount: 0,
                treeWasEmpty: false,
                hitBudgetLimit: false,
                ocrFallbackReason: nil,
                manualAccessibilityResult: nil,
                enhancedUiResult: nil
            ),
            textBlocks: []
        )
        let evilURL = await spool.framesDirectory.appendingPathComponent("999999_evil.json")
        try JSONEncoder().encode(evilPayload).write(to: evilURL)

        do {
            _ = try await drainer.drain(spool: spool, db: db, storage: storage)
            XCTFail("Expected path traversal to be rejected")
        } catch let error as OverflowSpoolError {
            XCTAssertEqual(error, .unsafePath)
        }
    }
}
