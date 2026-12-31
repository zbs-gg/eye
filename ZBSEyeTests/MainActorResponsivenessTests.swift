import CoreGraphics
import Foundation
import GRDB
import os
import XCTest

final class MainActorResponsivenessTests: XCTestCase {
    // MARK: - WindowServer probes off MainActor + coalesced attestation

    @MainActor
    func testWindowServerProbeRunsOffMainThread() async {
        let ranOnMainThread = await CaptureSessionPolicy.runWindowServerProbe {
            Thread.isMainThread
        }
        XCTAssertFalse(ranOnMainThread)
    }

    func testCoalescedPrivacyReattestationQueriesWindowServerOnceAndFailsFastOnEpochMismatch() {
        let protectedApp = ProtectedCaptureApplicationIdentity(
            bundleIdentifier: "com.apple.loginwindow",
            applicationName: "loginwindow",
            processIdentifier: 101
        )
        let ignoredApp = UserIgnoredCaptureApplicationIdentity(
            processIdentifier: 202,
            bundleIdentifier: "com.1password.1password"
        )
        let expectedProtected = ProtectedCaptureApplicationSnapshot(
            revision: 7,
            applications: [protectedApp],
            windows: []
        )
        let expectedIgnored = UserIgnoredCaptureApplicationSnapshot(
            applications: [ignoredApp],
            windows: []
        )

        var queryCount = 0
        let owner = kCGWindowOwnerPID as String
        let number = kCGWindowNumber as String
        let matches = CaptureSessionPolicy.privacySnapshotsStillMatch(
            expectedProtected: expectedProtected,
            expectedIgnored: expectedIgnored,
            currentRevision: 7,
            currentProtectedApps: [protectedApp],
            windowRowsProvider: {
                queryCount += 1
                return [[owner: 999, number: 500]]
            },
            postRevisionProvider: { 7 },
            postProtectedAppsProvider: { [protectedApp] }
        )
        XCTAssertTrue(matches)
        XCTAssertEqual(queryCount, 1, "Both protected and ignored inventories must share one WindowServer query")

        // Revision change fails fast without touching WindowServer.
        var staleQueryCount = 0
        let staleMatch = CaptureSessionPolicy.privacySnapshotsStillMatch(
            expectedProtected: expectedProtected,
            expectedIgnored: expectedIgnored,
            currentRevision: 8,
            currentProtectedApps: [protectedApp],
            windowRowsProvider: {
                staleQueryCount += 1
                return [[owner: 999, number: 500]]
            },
            postRevisionProvider: { 8 },
            postProtectedAppsProvider: { [protectedApp] }
        )
        XCTAssertFalse(staleMatch)
        XCTAssertEqual(staleQueryCount, 0)

        // Failed WindowServer query (nil) invalidates a previously windowless exemption (fail-closed).
        let failedQueryMatch = CaptureSessionPolicy.privacySnapshotsStillMatch(
            expectedProtected: expectedProtected,
            expectedIgnored: expectedIgnored,
            currentRevision: 7,
            currentProtectedApps: [protectedApp],
            windowRowsProvider: { nil },
            postRevisionProvider: { 7 },
            postProtectedAppsProvider: { [protectedApp] }
        )
        XCTAssertFalse(failedQueryMatch)

        // Newly opened window on an ignored PID invalidates the snapshot.
        let newIgnoredWindowMatch = CaptureSessionPolicy.privacySnapshotsStillMatch(
            expectedProtected: expectedProtected,
            expectedIgnored: expectedIgnored,
            currentRevision: 7,
            currentProtectedApps: [protectedApp],
            windowRowsProvider: {
                [[owner: 202, number: 888]]
            },
            postRevisionProvider: { 7 },
            postProtectedAppsProvider: { [protectedApp] }
        )
        XCTAssertFalse(newIgnoredWindowMatch)
    }

    func testDoubleSidedEpochGuardRejectsProtectedLaunchDuringWindowServerQuery() {
        let loginwindow = ProtectedCaptureApplicationIdentity(
            bundleIdentifier: "com.apple.loginwindow",
            applicationName: "loginwindow",
            processIdentifier: 101
        )
        let securityAgent = ProtectedCaptureApplicationIdentity(
            bundleIdentifier: "com.apple.securityagent",
            applicationName: "SecurityAgent",
            processIdentifier: 303
        )
        let ignoredApp = UserIgnoredCaptureApplicationIdentity(
            processIdentifier: 202,
            bundleIdentifier: "com.1password.1password"
        )
        let expectedProtected = ProtectedCaptureApplicationSnapshot(
            revision: 4,
            applications: [loginwindow],
            windows: []
        )
        let owner = kCGWindowOwnerPID as String
        let number = kCGWindowNumber as String

        // Mid-query epoch bump during re-attestation must fail closed (false).
        var revision = UInt64(4)
        let reattest = CaptureSessionPolicy.privacySnapshotsStillMatch(
            expectedProtected: expectedProtected,
            expectedIgnored: .empty,
            currentRevision: revision,
            currentProtectedApps: [loginwindow],
            windowRowsProvider: {
                revision = 5
                return [[owner: 999, number: 500]]
            },
            postRevisionProvider: { revision },
            postProtectedAppsProvider: { [loginwindow, securityAgent] }
        )
        XCTAssertFalse(reattest)

        // Mid-query epoch bump during initial snapshot capture must mark windows = nil
        // (disallowing windowless exemption on the transitional snapshot).
        var captureRevision = UInt64(10)
        var apps: Set<ProtectedCaptureApplicationIdentity> = [loginwindow]
        let captured = CaptureSessionPolicy.capturePrivacySnapshots(
            ignoredApplications: [ignoredApp],
            preRevisionProvider: { captureRevision },
            preProtectedAppsProvider: { apps },
            windowRowsProvider: {
                captureRevision = 11
                apps.insert(securityAgent)
                return [[owner: 999, number: 500]]
            },
            postRevisionProvider: { captureRevision },
            postProtectedAppsProvider: { apps }
        )
        XCTAssertEqual(captured.protected.revision, 11)
        XCTAssertTrue(captured.protected.applications.contains(securityAgent))
        XCTAssertNil(captured.protected.windows)
        XCTAssertNil(captured.ignored.windows)
    }

    func testSessionGateProbeRejectsABARelockOrResleepDuringAsyncQuery() {
        // Locked -> unlock probe reads false -> re-lock bumps revision before resume completes.
        let lockedGate = CaptureSessionGateState(reasons: .session)
        let abaRelocked = CaptureSessionPolicy.reconcileSessionGateAfterProbe(
            current: lockedGate,
            expectedRevision: 5,
            currentRevision: 6,
            clearing: .session,
            sessionLockedNow: false
        )
        XCTAssertNil(abaRelocked, "ABA re-lock must abort stale unlock probe reconciliation")

        // Display sleeping -> wake probe reads false -> re-sleep bumps revision before resume completes.
        let displaySleeping = CaptureSessionGateState(reasons: .displaySleep)
        let abaReslept = CaptureSessionPolicy.reconcileSessionGateAfterProbe(
            current: displaySleeping,
            expectedRevision: 12,
            currentRevision: 13,
            clearing: .displaySleep,
            sessionLockedNow: false
        )
        XCTAssertNil(abaReslept, "ABA display re-sleep must abort stale wake probe reconciliation")

        // Unchanged revision clears only the matching reason when session is unlocked.
        let cleanUnlock = CaptureSessionPolicy.reconcileSessionGateAfterProbe(
            current: lockedGate,
            expectedRevision: 5,
            currentRevision: 5,
            clearing: .session,
            sessionLockedNow: false
        )
        XCTAssertEqual(cleanUnlock, CaptureSessionGateState(reasons: []))
    }

    // MARK: - PermissionsStore off MainActor + single-flight + adaptive cadence

    @MainActor
    func testPermissionsStoreRunsProbesOffMainThreadAndCoalescesInFlightCalls() async {
        let probeStarted = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock(initialState: (count: 0, sawMainThread: false))

        let store = PermissionsStore(
            probe: {
                let onMain = Thread.isMainThread
                let callNumber = state.withLock { s -> Int in
                    s.count += 1
                    if onMain { s.sawMainThread = true }
                    return s.count
                }
                if callNumber == 1 {
                    probeStarted.signal()
                    _ = releaseProbe.wait(timeout: .now() + 2.0)
                }
                return PermissionSnapshot(
                    screenRecording: .granted,
                    accessibility: .granted,
                    microphone: .granted,
                    speech: .denied
                )
            },
            isAppActive: { false }
        )
        defer { store.stopPolling() }

        XCTAssertEqual(
            store.nextPollingInterval(fastInterval: 3, steadyStateInterval: 60),
            3,
            "Missing critical permissions must keep the fast onboarding poll interval"
        )

        let first = Task { @MainActor in await store.refreshAll() }
        // Wait off-MainActor for the background probe queue to enter the slow probe,
        // proving MainActor was not blocked waiting synchronously on TCC.
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: probeStarted.wait(timeout: .now() + 2.0) == .success)
            }
        }
        XCTAssertTrue(entered)

        let second = Task { @MainActor in await store.refreshAll() }
        let third = Task { @MainActor in await store.refreshAll() }
        releaseProbe.signal()

        await first.value
        await second.value
        await third.value

        let recorded = state.withLock { $0 }
        XCTAssertFalse(recorded.sawMainThread, "TCC permission probes must never block MainActor")
        XCTAssertEqual(recorded.count, 1, "Concurrent refreshes must join the single in-flight TCC probe")
        XCTAssertTrue(store.allCriticalGranted)
        XCTAssertEqual(
            store.nextPollingInterval(fastInterval: 3, steadyStateInterval: 60),
            60,
            "Steady-state background capture must back off from 3s TCC polling once critical grants exist"
        )
    }

    // MARK: - Exit backup throttling & verification mode

    func testExitBackupAdmissionSkipsRecentSnapshotsAndRunsWhenStaleOrMissing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertTrue(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: true,
                storageOnline: true,
                iCloudAvailable: true,
                lastBackupAt: nil,
                latestSnapshotModifiedAt: nil,
                now: now
            )
        )

        XCTAssertFalse(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: true,
                storageOnline: true,
                iCloudAvailable: true,
                lastBackupAt: now.addingTimeInterval(-3_600),
                latestSnapshotModifiedAt: nil,
                now: now
            ),
            "Recent backup (< 6h) must not block Cmd+Q with another full 1.6 GB copy"
        )

        XCTAssertFalse(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: true,
                storageOnline: true,
                iCloudAvailable: true,
                lastBackupAt: nil,
                latestSnapshotModifiedAt: now.addingTimeInterval(-2 * 3_600),
                now: now
            ),
            "Fresh snapshot file in iCloud must also suppress redundant exit backup"
        )

        XCTAssertTrue(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: true,
                storageOnline: true,
                iCloudAvailable: true,
                lastBackupAt: now.addingTimeInterval(-6 * 3_600 - 1),
                latestSnapshotModifiedAt: nil,
                now: now
            )
        )

        XCTAssertFalse(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: false,
                storageOnline: true,
                iCloudAvailable: true,
                lastBackupAt: nil,
                now: now
            )
        )
        XCTAssertFalse(
            ExitBackupAdmissionPolicy.shouldRunExitBackup(
                enabled: true,
                storageOnline: false,
                iCloudAvailable: true,
                lastBackupAt: nil,
                now: now
            )
        )
    }

    func testExitBackupUsesQuickCheckOnlyForLargeDatabases() {
        let smallBytes: Int64 = 64 * 1024 * 1024
        let largeBytes: Int64 = 1_600 * 1024 * 1024

        XCTAssertEqual(
            BackupVerificationMode.full.verificationPragmaSQL(sourceBytes: largeBytes),
            "PRAGMA integrity_check"
        )
        XCTAssertEqual(
            BackupVerificationMode.fastExit.verificationPragmaSQL(sourceBytes: smallBytes),
            "PRAGMA integrity_check"
        )
        XCTAssertEqual(
            BackupVerificationMode.fastExit.verificationPragmaSQL(sourceBytes: largeBytes),
            "PRAGMA quick_check"
        )
    }

    // MARK: - BrowserHistoryImporter SQLite snapshot FD lifecycle

    func testBrowserHistoryOpenSnapshotClosesSourceAndAllowsCleanCloseBeforeUnlink() throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("zbseye-bhtest-" + UUID().uuidString)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let srcPath = workDir.appendingPathComponent("History")
        do {
            let srcQueue = try DatabaseQueue(path: srcPath.path)
            try srcQueue.write { db in
                try db.execute(sql: """
                    CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER);
                    CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
                    INSERT INTO urls (id, url, title, visit_count) VALUES (1, 'https://zbs.gg', 'ZBS', 3);
                    INSERT INTO visits (id, url, visit_time) VALUES (1, 1, 13400000000000000);
                    """)
            }
            try srcQueue.close()
        }

        let (snapshotQueue, tmpDir) = try BrowserHistoryImporter.openSnapshot(srcPath.path)
        let count = try snapshotQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM visits") ?? 0
        }
        XCTAssertEqual(count, 1)

        try snapshotQueue.close()
        try fm.removeItem(at: tmpDir)
        XCTAssertFalse(fm.fileExists(atPath: tmpDir.path))
    }

    // MARK: - Idle UI & CaptureHealth heartbeat coalescing

    func testCaptureHealthHeartbeatCoalescingSkipsIntermediateTicksAndPublishesStructuralChangesImmediately() {
        var reducer = CaptureHealthReducer(nowMs: 1_000)
        _ = reducer.reduce(.permissionChanged(.screen, .granted), at: 1_000)
        _ = reducer.reduce(.intentChanged(.recordingScreenOnly), at: 1_000)
        let startup = reducer.snapshot

        _ = reducer.reduce(
            .observation(
                CaptureObservation(
                    leg: .screen,
                    generation: startup.legs[.screen]?.generation ?? 1,
                    kind: .verifiedProgress
                )
            ),
            at: 2_000
        )
        let firstVerified = reducer.snapshot
        XCTAssertFalse(
            startup.isCoalescedHeartbeatEquivalent(to: firstVerified),
            "First verified progress transition must publish immediately"
        )

        _ = reducer.reduce(
            .observation(
                CaptureObservation(
                    leg: .screen,
                    generation: firstVerified.legs[.screen]?.generation ?? 1,
                    kind: .verifiedProgress
                )
            ),
            at: 4_000
        )
        let twoSecondTick = reducer.snapshot
        XCTAssertTrue(
            firstVerified.isCoalescedHeartbeatEquivalent(to: twoSecondTick),
            "Intermediate 2s healthy heartbeat must coalesce to avoid churning @Observable views"
        )
        XCTAssertTrue(
            firstVerified.legs[.screen]?.hasRecentVerifiedProgress(at: 5_999) == true
        )

        _ = reducer.reduce(
            .observation(
                CaptureObservation(
                    leg: .screen,
                    generation: firstVerified.legs[.screen]?.generation ?? 1,
                    kind: .verifiedProgress
                )
            ),
            at: 6_000
        )
        let fourSecondTick = reducer.snapshot
        XCTAssertFalse(
            firstVerified.isCoalescedHeartbeatEquivalent(to: fourSecondTick),
            "4s heartbeat refresh must publish to keep verified progress well inside the 8s freshness budget"
        )

        _ = reducer.reduce(.suspensionChanged(.userPaused), at: 6_100)
        let paused = reducer.snapshot
        XCTAssertFalse(
            fourSecondTick.isCoalescedHeartbeatEquivalent(to: paused),
            "Structural state/suspension transition must never be delayed by heartbeat coalescing"
        )
    }

    func testRecordingStatusAndMenuBarAvoidPerpetualPulseAndUnfilteredHealthReads() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let statusSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                "ZBSEyeApp/Views/Components/RecordingStatusView.swift"
            ),
            encoding: .utf8
        )
        let appSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                "ZBSEyeApp/App/ZBSEyeApp.swift"
            ),
            encoding: .utf8
        )

        XCTAssertFalse(
            statusSource.contains(".symbolEffect(.pulse"),
            "Perpetual repeating symbolEffect pulse keeps SwiftUI/RenderBox/WindowServer spinning at 60-120 Hz in idle"
        )
        XCTAssertTrue(appSource.contains("env.captureAggregateState"))
        XCTAssertFalse(appSource.contains("env.captureHealth.aggregate"))
    }
}
