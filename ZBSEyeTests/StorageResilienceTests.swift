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

    func testColdStartIngestBuffersWithoutPrimaryDBAndPromotesWithCoverageReplay() async throws {
        let rootDir = try makeTempDir("cold-start-ingest")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let spoolDir = rootDir.appendingPathComponent("spool", isDirectory: true)
        let spool = try OverflowSpoolStore(
            rootURL: spoolDir,
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )

        actor SpoolCounterBox {
            var latest = OverflowSpoolCounts(frames: 0, audio: 0, calls: 0)
            var isOffline = true
            func update(_ c: OverflowSpoolCounts) { latest = c }
            func setOffline(_ v: Bool) { isOffline = v }
        }
        let stateBox = SpoolCounterBox()

        let ingest = IngestService(
            db: nil,
            storage: nil,
            overflowSpool: spool,
            shouldSpoolLocally: { await stateBox.isOffline },
            onSpoolCountsChanged: { counts in await stateBox.update(counts) }
        )

        let useSpoolWhileCold = await ingest.shouldUseOverflowSpool()
        XCTAssertTrue(useSpoolWhileCold)

        // Open and close a coverage interval before any DB exists.
        let open = CaptureCoverageOpen(
            leg: .screen,
            reason: .screenStreamStalled,
            episodeID: "ep-cold-1",
            generation: 1,
            startMs: 1_797_500_000_000
        )
        let close = CaptureCoverageClose(
            leg: .screen,
            episodeID: "ep-cold-1",
            generation: 1,
            endMs: 1_797_500_005_000,
            cause: .verifiedProgress
        )
        let openedCold = try await ingest.openCaptureCoverage(open)
        let closedCold = try await ingest.closeCaptureCoverage(close)
        XCTAssertTrue(openedCold)
        XCTAssertTrue(closedCold)

        // Buffer a screen frame and an audio segment while primary storage is unmounted.
        let ts = Date(timeIntervalSince1970: 1_797_500_010)
        let frameResult = try await ingest.ingest(
            ScreenCaptureRecord(
                timestamp: ts,
                bundleId: "com.apple.Terminal",
                appName: "Terminal",
                windowTitle: "cold-spool",
                browserURL: nil,
                monitorId: "display-1",
                image: .heicData(Data([0x11, 0x22, 0x33])),
                pixelWidth: 800,
                pixelHeight: 600,
                textBlocks: [CapturedTextBlock(source: .ocr, text: "cold boot frame", confidence: 1.0)],
                axQuality: .ocr
            )
        )
        XCTAssertEqual(frameResult, 0)

        let rawStaging = await ingest.stagingAudioFileURL(relativePath: "audio_mic_1.m4a")
        let stagingAudio = try XCTUnwrap(rawStaging)
        try Data([0x44, 0x55]).write(to: stagingAudio)
        defer { try? FileManager.default.removeItem(at: stagingAudio) }
        let audioResult = try await ingest.ingest(
            AudioCaptureRecord(
                timestamp: ts,
                relativePath: "audio_mic_1.m4a",
                durationSec: 2.0,
                channel: "mic",
                bytes: 2
            ),
            sourceFileURL: stagingAudio
        )
        XCTAssertEqual(audioResult, 0)

        let coldCounts = await spool.counts()
        XCTAssertEqual(coldCounts, OverflowSpoolCounts(frames: 1, audio: 1, calls: 0))

        // Simulate volume mount: attach primary DB + StorageManager and drain.
        let primaryDir = rootDir.appendingPathComponent("primary", isDirectory: true)
        let mediaDir = primaryDir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let db = try ZBSEyeDatabase(path: primaryDir.appendingPathComponent("zbseye.sqlite").path)
        let storage = try StorageManager(mediaDirectory: mediaDir)

        await stateBox.setOffline(false)
        await ingest.attachPrimary(db: db, storage: storage)
        let useSpoolAfterAttach = await ingest.shouldUseOverflowSpool()
        XCTAssertFalse(useSpoolAfterAttach)

        let drainer = OverflowSpoolDrainer()
        let drainReport = try await drainer.drain(spool: spool, db: db, storage: storage)
        XCTAssertEqual(drainReport.framesCommitted, 1)
        XCTAssertEqual(drainReport.audioCommitted, 1)
        let emptyCounts = await spool.counts()
        XCTAssertEqual(emptyCounts.total, 0)

        // Direct live writes now land directly in primary DB, and replayed coverage interval is closed.
        let directId = try await ingest.ingest(
            ScreenCaptureRecord(
                timestamp: ts.addingTimeInterval(5),
                bundleId: "com.apple.Terminal",
                appName: "Terminal",
                windowTitle: "online-direct",
                browserURL: nil,
                monitorId: "display-1",
                image: .none,
                pixelWidth: 800,
                pixelHeight: 600,
                textBlocks: [CapturedTextBlock(source: .ocr, text: "online frame", confidence: 1.0)],
                axQuality: .ocr
            )
        )
        XCTAssertGreaterThan(directId, 0)

        let verification = try await db.pool.read { database -> (Int, Int, Int) in
            let frames = try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM screen_captures") ?? 0
            let audio = try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM audio_captures") ?? 0
            let closedIntervals = try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM capture_coverage_intervals WHERE episode_id = 'ep-cold-1' AND end_ms = 1797500005000"
            ) ?? 0
            return (frames, audio, closedIntervals)
        }
        XCTAssertEqual(verification.0, 2)
        XCTAssertEqual(verification.1, 1)
        XCTAssertEqual(verification.2, 1)
    }

    @MainActor
    func testColdStartCallRecordingStoreOperatesOverflowCallsWithoutCoordinator() async throws {
        let store = CallRecordingStore()
        var startedKeys: [String] = []
        var endedDispositions: [SealedCallEndDisposition] = []

        store.isStorageSpoolingLocally = { true }
        store.requestedMode = { .audio }
        store.requestedSourcesForMode = { _ in CallSourceSelection(me: true, system: true) }
        store.admissionAllowed = { true }
        store.automaticStartAdmissionAllowed = { true }
        store.startOverflowCall = { requested, mode, key, _ in
            startedKeys.append(key)
            return CallCoordinatorSnapshot(
                phase: .recording,
                callID: -1,
                me: requested.me ? .recording : .disabled,
                system: requested.system ? .recording : .disabled,
                bookmarkCount: 0,
                stopReason: nil,
                recordingMode: mode,
                video: .disabled
            )
        }
        store.endOverflowCall = { disposition in
            endedDispositions.append(disposition)
            if case .rejectAutomatic = disposition {
                return .idle
            }
            return CallCoordinatorSnapshot(
                phase: .pendingTranscription,
                callID: -1,
                me: .recording,
                system: .recording,
                bookmarkCount: 0,
                stopReason: disposition.stopReason,
                recordingMode: .audio,
                video: .disabled
            )
        }

        let startResult = await store.startAutomatic(idempotencyKey: "cold-auto-1", ownerBundleID: "us.zoom.xos")
        XCTAssertEqual(startResult.snapshot?.callID, -1)
        XCTAssertTrue(store.isActive)
        XCTAssertEqual(startedKeys, ["cold-auto-1"])

        let finished = await store.finishAutomaticAndWait(reason: .automatic)
        XCTAssertEqual(finished?.phase, .pendingTranscription)
        XCTAssertFalse(store.isActive)
        XCTAssertEqual(endedDispositions, [.finish(.automatic)])

        // Verify false-call rejection also works while coordinator is nil.
        let secondStart = await store.startAutomatic(idempotencyKey: "cold-auto-2", ownerBundleID: "us.zoom.xos")
        XCTAssertEqual(secondStart.snapshot?.callID, -1)
        XCTAssertEqual(store.automaticRejectionCandidateCallID(), -1)
        let rejectionReq = try XCTUnwrap(store.requestAutomaticRejection(preflight: { true }))
        let rejectedID = await store.rejectAutomaticAndWait(request: rejectionReq)
        XCTAssertEqual(rejectedID, -1)
        XCTAssertEqual(store.snapshot, .idle)
    }

    func testDiskImageMountRecoveryParsesAttachedUnmountedSparsebundleAndVolumeNames() throws {
        XCTAssertEqual(
            DiskImageMountRecovery.extractVolumeName(fromConfiguredRootPath: "/Volumes/ZBS Private Storage/ZBS Eye"),
            "ZBS Private Storage"
        )
        XCTAssertNil(DiskImageMountRecovery.extractVolumeName(fromConfiguredRootPath: "/Users/test/ZBS Eye"))

        let hdiPlist: [String: Any] = [
            "images": [
                [
                    "image-path": "/Volumes/Celeste/ZBS Private Storage.sparsebundle",
                    "system-entities": [
                        ["dev-entry": "/dev/disk6", "content-hint": "GUID_partition_scheme"],
                        ["dev-entry": "/dev/disk6s1", "content-hint": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"],
                        ["dev-entry": "/dev/disk6s2", "content-hint": "7C3457EF-0000-11AA-AA11-00306543ECAC"],
                        ["dev-entry": "/dev/disk7", "content-hint": "EF57347C-0000-11AA-AA11-00306543ECAC"],
                        ["dev-entry": "/dev/disk7s1", "content-hint": "41504653-0000-11AA-AA11-00306543ECAC"],
                    ],
                ],
            ],
        ]
        let hdiData = try PropertyListSerialization.data(fromPropertyList: hdiPlist, format: .xml, options: 0)
        let parsedImages = DiskImageMountRecovery.parseHdiutilInfoPlist(hdiData)
        XCTAssertEqual(parsedImages.count, 1)
        XCTAssertEqual(parsedImages[0].imagePath, "/Volumes/Celeste/ZBS Private Storage.sparsebundle")
        XCTAssertEqual(parsedImages[0].rootDeviceIdentifier, "disk6")
        XCTAssertEqual(parsedImages[0].unmountedDeviceIdentifiers, ["disk7s1"])
        XCTAssertTrue(parsedImages[0].mountedPaths.isEmpty)

        let imageURL = URL(fileURLWithPath: "/Volumes/Celeste/ZBS Private Storage.sparsebundle")
        XCTAssertEqual(
            DiskImageMountRecovery.rootDevicesToDetachBeforeInteractiveOpen(
                candidates: parsedImages,
                imageURL: imageURL
            ),
            ["disk6"]
        )

        let mountedCandidate = AttachedDiskImageCandidate(
            imagePath: "/Volumes/Celeste/ZBS Private Storage.sparsebundle",
            rootDeviceIdentifier: "disk6",
            unmountedDeviceIdentifiers: [],
            mountedPaths: ["/Volumes/ZBS Private Storage"]
        )
        XCTAssertTrue(
            DiskImageMountRecovery.rootDevicesToDetachBeforeInteractiveOpen(
                candidates: [mountedCandidate],
                imageURL: imageURL
            ).isEmpty
        )

        let diskutilPlist: [String: Any] = [
            "DeviceIdentifier": "disk7s1",
            "VolumeName": "ZBS Private Storage",
            "Locked": false,
        ]
        let diskutilData = try PropertyListSerialization.data(fromPropertyList: diskutilPlist, format: .xml, options: 0)
        let inspection = try XCTUnwrap(DiskImageMountRecovery.parseDiskutilInfoPlist(diskutilData))
        XCTAssertEqual(inspection.deviceIdentifier, "disk7s1")
        XCTAssertEqual(inspection.volumeName, "ZBS Private Storage")
        XCTAssertFalse(inspection.isMounted)
        XCTAssertFalse(inspection.isLocked)
    }

    func testOverflowCallRejectionErasesSpoolCallDirectoryCompletely() async throws {
        let rootDir = try makeTempDir("overflow-call-reject")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let spool = try OverflowSpoolStore(
            rootURL: rootDir.appendingPathComponent("spool", isDirectory: true),
            maxSpoolBytesOverride: 512 * 1024 * 1024,
            internalReserveBytes: 0,
            criticalFloorBytes: 0,
            availableBytesProvider: { 10 * 1024 * 1024 * 1024 }
        )
        let session = try await OverflowCallSession(
            spool: spool,
            idempotencyKey: "false-call-1",
            startedAtMs: 1_797_600_000_000,
            ownerBundleID: "us.zoom.xos",
            ownerAppName: "zoom.us",
            recordingMode: .audio,
            meRequested: true,
            systemRequested: true
        )
        let uuid = session.spoolCallUUID
        _ = try await session.finish(
            endedAtMs: 1_797_600_003_000,
            stopReason: "automatic_rejected",
            interrupted: true
        )
        let dir = try await spool.callDirectory(for: uuid)
        await spool.removeCallDirectory(dir)

        let counts = await spool.counts()
        XCTAssertEqual(counts.calls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
