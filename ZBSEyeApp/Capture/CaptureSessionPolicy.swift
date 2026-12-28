import Foundation
import AppKit
import os

struct ProtectedCaptureApplicationIdentity: Hashable, Sendable {
    let bundleIdentifier: String?
    let applicationName: String?
    let processIdentifier: Int32

    init(bundleIdentifier: String?, applicationName: String?, processIdentifier: Int32) {
        self.bundleIdentifier = Self.normalized(bundleIdentifier)
        self.applicationName = Self.normalized(applicationName)
        self.processIdentifier = processIdentifier
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value.lowercased()
    }
}

struct ProtectedCaptureWindowIdentity: Hashable, Sendable {
    let processIdentifier: Int32
    let windowIdentifier: UInt32
}

struct ProtectedCaptureApplicationSnapshot: Sendable, Equatable {
    let revision: UInt64
    let applications: Set<ProtectedCaptureApplicationIdentity>
    // nil means enumeration failed: no windowless-process exemption is allowed.
    var windows: Set<ProtectedCaptureWindowIdentity>? = nil
}

/// Exact identity of a running process whose bundle was put in the user's
/// screen privacy list. Bundle-only matching is not sufficient here: a stale
/// ScreenCaptureKit inventory can otherwise omit a newly launched helper while
/// still containing another process from the same app.
struct UserIgnoredCaptureApplicationIdentity: Hashable, Sendable {
    let processIdentifier: Int32
    let bundleIdentifier: String
}

struct UserIgnoredCaptureApplicationSnapshot: Sendable, Equatable {
    let applications: Set<UserIgnoredCaptureApplicationIdentity>
    // nil means enumeration failed: no windowless-process exemption is allowed.
    var windows: Set<ProtectedCaptureWindowIdentity>? = nil

    init(
        applications: Set<UserIgnoredCaptureApplicationIdentity>,
        windows: Set<ProtectedCaptureWindowIdentity>? = nil
    ) {
        self.applications = applications
        self.windows = windows
    }

    static let empty = UserIgnoredCaptureApplicationSnapshot(applications: [], windows: [])
}

/// Exact app identity used by the ScreenCaptureKit privacy filter.
struct ScreenCaptureFilterApplication: Hashable, Sendable {
    let processIdentifier: Int32
    let bundleIdentifier: String
    let applicationName: String
}

struct CaptureContentEpoch: Sendable, Equatable {
    private(set) var value: UInt64 = 0

    mutating func invalidate() { value &+= 1 }
    func contains(_ observedValue: UInt64) -> Bool { value == observedValue }
}

struct CaptureSuspensionReasons: OptionSet, Sendable, Equatable {
    let rawValue: UInt8

    static let session = CaptureSuspensionReasons(rawValue: 1 << 0)
    static let systemSleep = CaptureSuspensionReasons(rawValue: 1 << 1)
    static let displaySleep = CaptureSuspensionReasons(rawValue: 1 << 2)
    static let screenSaver = CaptureSuspensionReasons(rawValue: 1 << 3)
    /// An active Call owns capture resources. Timeline screen capture is
    /// intentionally silent until both Call audio legs have stopped.
    static let callAudioPriority = CaptureSuspensionReasons(rawValue: 1 << 4)
}

struct CaptureSessionGateState: Sendable, Equatable {
    let reasons: CaptureSuspensionReasons

    var screenLocked: Bool { reasons.contains(.session) }
    var suspended: Bool { !reasons.isEmpty }
    var isOpen: Bool { reasons.isEmpty }
}

/// Privacy gate shared by session-transition handling and the final capture boundary.
/// Transition notifications can arrive late or out of order around display sleep, so the
/// capture operation also rejects macOS lock-screen shells directly.
enum CaptureSessionPolicy {
    private static let protectedApplicationEpoch = OSAllocatedUnfairLock(
        initialState: CaptureContentEpoch()
    )
    private static let windowServerProbeQueue = DispatchQueue(
        label: "gg.zbs.eye.capture.windowserver-probe",
        qos: .userInitiated
    )

    static let macOSLockKey = "CGSSessionScreenIsLocked"
    static let macOSOnConsoleKey = "kCGSSessionOnConsoleKey"
    static let macOSLoginDoneKey = "kCGSessionLoginDoneKey"

    /// Runs blocking WindowServer / CGSession queries on a dedicated serial queue so
    /// neither `@MainActor` nor Swift's cooperative pool stalls when WindowServer hangs.
    static func runWindowServerProbe<T: Sendable>(
        _ operation: @Sendable @escaping () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            windowServerProbeQueue.async {
                continuation.resume(returning: operation())
            }
        }
    }

    /// `CGSessionCopyCurrentDictionary` omits the lock key for a normal unlocked
    /// session. A missing dictionary is a failed query and must stay fail-closed;
    /// the observed unlocked shape is accepted only when it also identifies the
    /// current on-console session with login complete.
    static func sessionLockState(from sessionInfo: [String: Any]?) -> Bool? {
        guard let sessionInfo else { return nil }
        guard sessionInfo[macOSOnConsoleKey] as? Bool == true,
              sessionInfo[macOSLoginDoneKey] as? Bool == true else { return nil }
        guard let rawValue = sessionInfo[macOSLockKey] else { return false }
        return rawValue as? Bool
    }

    /// One authoritative local query shared by screen and explicit Call-audio admission. Unknown
    /// is intentionally fail-closed at each caller.
    static func currentSessionLocked() -> Bool? {
        let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any]
        return sessionLockState(from: sessionInfo)
    }

    static func currentSessionLockedAsync() async -> Bool? {
        await runWindowServerProbe {
            currentSessionLocked()
        }
    }

    /// Start fail-closed: a failed initial query must not probe ScreenCaptureKit
    /// until a later valid session observation confirms an unlocked console.
    static func startupGate(sessionLockedNow: Bool?) -> CaptureSessionGateState {
        guard sessionLockedNow == false else {
            return CaptureSessionGateState(reasons: .session)
        }
        return CaptureSessionGateState(reasons: [])
    }

    static func suspendedGate(
        previous: CaptureSessionGateState,
        adding reason: CaptureSuspensionReasons
    ) -> CaptureSessionGateState {
        CaptureSessionGateState(reasons: previous.reasons.union(reason))
    }

    /// Polling owns recovery from missed session lock/unlock notifications. It
    /// changes only the session reason; display and screen-saver reasons require
    /// their matching resume signal and cannot be cross-cleared.
    static func periodicGate(
        previous: CaptureSessionGateState,
        sessionLockedNow: Bool?
    ) -> CaptureSessionGateState? {
        var reasons = previous.reasons
        switch sessionLockedNow {
        case false:
            reasons.remove(.session)
        case true:
            reasons.insert(.session)
        case nil:
            // The caller admits no capture for this tick. Preserve the existing
            // reason so a transient query failure during an active screen saver
            // cannot masquerade as a completed unlock on the next poll.
            return nil
        }
        return CaptureSessionGateState(reasons: reasons)
    }

    /// A wake/unlock/screensaver-stop hint clears only its matching reason, then
    /// refreshes the independent session reason from the authoritative query.
    static func resumeSignalGate(
        previous: CaptureSessionGateState,
        clearing reason: CaptureSuspensionReasons,
        sessionLockedNow: Bool?
    ) -> CaptureSessionGateState {
        var reasons = previous.reasons
        reasons.remove(reason)
        if sessionLockedNow == false {
            reasons.remove(.session)
        } else {
            reasons.insert(.session)
        }
        return CaptureSessionGateState(reasons: reasons)
    }

    /// Reconciles a session gate after an asynchronous `CGSession` probe. Every
    /// closing boundary (`lock`, `sleep`, `displaySleep`, `screenSaver`) must bump
    /// `currentRevision` unconditionally, even when the `OptionSet` value is equal,
    /// so an ABA transition (`locked -> unlock probe -> re-locked`) fails closed
    /// (`nil`) instead of clearing the fresh lock.
    static func reconcileSessionGateAfterProbe(
        current: CaptureSessionGateState,
        expectedRevision: UInt64,
        currentRevision: UInt64,
        clearing reason: CaptureSuspensionReasons?,
        sessionLockedNow: Bool?
    ) -> CaptureSessionGateState? {
        guard currentRevision == expectedRevision else { return nil }
        if let reason {
            return resumeSignalGate(
                previous: current,
                clearing: reason,
                sessionLockedNow: sessionLockedNow
            )
        }
        if let periodic = periodicGate(
            previous: current,
            sessionLockedNow: sessionLockedNow
        ) {
            return periodic
        }
        return suspendedGate(previous: current, adding: .session)
    }

    static func mayCapture(
        screenLocked: Bool,
        sessionLockedNow: Bool? = false,
        bundleId: String? = nil,
        appName: String? = nil
    ) -> Bool {
        guard !screenLocked, sessionLockedNow == false else { return false }
        return !isProtectedCaptureSurface(bundleId: bundleId, appName: appName)
    }

    static func isProtectedCaptureSurface(bundleId: String?, appName: String? = nil) -> Bool {
        SystemAppFilter.isProtectedCaptureSurface(bundleId: bundleId, appName: appName)
    }

    /// NSWorkspace lifecycle notifications are monotonic evidence. Including
    /// their generation closes the launch→capture→exit ABA hole that two equal
    /// running-application Sets cannot detect.
    @discardableResult
    static func recordProtectedApplicationLifecycle(
        bundleId: String?,
        appName: String?
    ) -> Bool {
        guard isProtectedCaptureSurface(bundleId: bundleId, appName: appName) else { return false }
        recordProtectedApplicationInventoryChange()
        return true
    }

    /// KVO of NSWorkspace.runningApplications covers background/LSUIElement
    /// processes that do not emit didLaunch/didTerminate notifications.
    static func recordProtectedApplicationInventoryChange() {
        protectedApplicationEpoch.withLock { $0.invalidate() }
    }

    static func currentProtectedApplicationRevision() -> UInt64 {
        protectedApplicationEpoch.withLock { $0.value }
    }

    static func currentProtectedRunningApplications() -> Set<ProtectedCaptureApplicationIdentity> {
        Set(
            NSWorkspace.shared.runningApplications.compactMap { application -> ProtectedCaptureApplicationIdentity? in
                let bundleIdentifier = application.bundleIdentifier
                let applicationName = application.localizedName
                guard isProtectedCaptureSurface(
                    bundleId: bundleIdentifier,
                    appName: applicationName
                ) else { return nil }
                return ProtectedCaptureApplicationIdentity(
                    bundleIdentifier: bundleIdentifier,
                    applicationName: applicationName,
                    processIdentifier: Int32(application.processIdentifier)
                )
            }
        )
    }

    /// A process identity, rather than only a bundle id, makes a cached
    /// `SCShareableContent` snapshot invalid as soon as an authentication helper
    /// launches or exits. No process name, window title, or other private text
    /// crosses this boundary.
    static func protectedRunningApplicationSnapshot(
        windowRowsProvider: () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        }
    ) -> ProtectedCaptureApplicationSnapshot {
        let revision = currentProtectedApplicationRevision()
        let applications = currentProtectedRunningApplications()
        let protectedPIDs = Set(applications.map(\.processIdentifier))
        let windowRows = windowRowsProvider()
        let windows = protectedWindowInventory(rows: windowRows, protectedPIDs: protectedPIDs)
        return ProtectedCaptureApplicationSnapshot(
            revision: revision,
            applications: applications,
            windows: windows
        )
    }

    static func protectedRunningApplicationSnapshotAsync() async -> ProtectedCaptureApplicationSnapshot {
        await runWindowServerProbe {
            protectedRunningApplicationSnapshot()
        }
    }

    /// Enumerate offscreen windows too. A dormant helper is exempt only when a
    /// complete WindowServer inventory positively proves it owns no windows.
    /// Malformed/failed queries never count as an empty inventory.
    static func protectedWindowInventory(
        rows: [[String: Any]]?, protectedPIDs: Set<Int32>
    ) -> Set<ProtectedCaptureWindowIdentity>? {
        guard let rows, !rows.isEmpty else { return nil }
        var result: Set<ProtectedCaptureWindowIdentity> = []
        for row in rows {
            guard let rawPID = row[kCGWindowOwnerPID as String] as? Int,
                  let rawWindowID = row[kCGWindowNumber as String] as? Int,
                  let pid = Int32(exactly: rawPID),
                  let windowID = UInt32(exactly: rawWindowID) else { return nil }
            if protectedPIDs.contains(pid) {
                result.insert(.init(processIdentifier: pid, windowIdentifier: windowID))
            }
        }
        return result
    }

    /// Snapshot running user-ignored apps together with an independent all-window
    /// WindowServer inventory so dormant windowless helpers do not deadlock
    /// ScreenCaptureKit attestation.
    static func userIgnoredApplicationSnapshot(
        applications: Set<UserIgnoredCaptureApplicationIdentity>,
        windowRowsProvider: () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        }
    ) -> UserIgnoredCaptureApplicationSnapshot {
        guard !applications.isEmpty else { return .empty }
        let ignoredPIDs = Set(applications.map(\.processIdentifier))
        let windowRows = windowRowsProvider()
        let windows = protectedWindowInventory(rows: windowRows, protectedPIDs: ignoredPIDs)
        return UserIgnoredCaptureApplicationSnapshot(
            applications: applications,
            windows: windows
        )
    }

    static func userIgnoredWindowInventoryMatches(
        _ expected: UserIgnoredCaptureApplicationSnapshot,
        windowRowsProvider: () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        }
    ) -> Bool {
        guard !expected.applications.isEmpty else { return true }
        let ignoredPIDs = Set(expected.applications.map(\.processIdentifier))
        let windowRows = windowRowsProvider()
        let currentWindows = protectedWindowInventory(rows: windowRows, protectedPIDs: ignoredPIDs)
        return currentWindows == expected.windows
    }

    /// Coalesces initial protected + user-ignored window snapshots into a single
    /// off-MainActor `CGWindowListCopyWindowInfo` query per cycle. Brackets the
    /// WindowServer RPC with a double-sided epoch check so a protected helper
    /// launching mid-query fails closed (`windows = nil`, disallowing windowless
    /// exemption) instead of pairing an old revision with a newer window list.
    static func capturePrivacySnapshots(
        ignoredApplications: Set<UserIgnoredCaptureApplicationIdentity>,
        preRevisionProvider: () -> UInt64 = currentProtectedApplicationRevision,
        preProtectedAppsProvider: () -> Set<ProtectedCaptureApplicationIdentity> = currentProtectedRunningApplications,
        windowRowsProvider: () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        },
        postRevisionProvider: () -> UInt64 = currentProtectedApplicationRevision,
        postProtectedAppsProvider: () -> Set<ProtectedCaptureApplicationIdentity> = currentProtectedRunningApplications
    ) -> (
        protected: ProtectedCaptureApplicationSnapshot,
        ignored: UserIgnoredCaptureApplicationSnapshot
    ) {
        let preRevision = preRevisionProvider()
        let preProtectedApps = preProtectedAppsProvider()
        let windowRows = windowRowsProvider()
        let postRevision = postRevisionProvider()
        let postProtectedApps = postProtectedAppsProvider()
        let stableAcrossQuery = (preRevision == postRevision) && (preProtectedApps == postProtectedApps)

        let protectedPIDs = Set(postProtectedApps.map(\.processIdentifier))
        let protectedWindows = stableAcrossQuery
            ? protectedWindowInventory(rows: windowRows, protectedPIDs: protectedPIDs)
            : nil
        let protectedSnapshot = ProtectedCaptureApplicationSnapshot(
            revision: postRevision,
            applications: postProtectedApps,
            windows: protectedWindows
        )
        let ignoredSnapshot: UserIgnoredCaptureApplicationSnapshot
        if ignoredApplications.isEmpty {
            ignoredSnapshot = .empty
        } else {
            let ignoredPIDs = Set(ignoredApplications.map(\.processIdentifier))
            let ignoredWindows = stableAcrossQuery
                ? protectedWindowInventory(rows: windowRows, protectedPIDs: ignoredPIDs)
                : nil
            ignoredSnapshot = UserIgnoredCaptureApplicationSnapshot(
                applications: ignoredApplications,
                windows: ignoredWindows
            )
        }
        return (protectedSnapshot, ignoredSnapshot)
    }

    static func capturePrivacySnapshotsAsync(
        ignoredApplications: Set<UserIgnoredCaptureApplicationIdentity>
    ) async -> (
        protected: ProtectedCaptureApplicationSnapshot,
        ignored: UserIgnoredCaptureApplicationSnapshot
    ) {
        await runWindowServerProbe {
            capturePrivacySnapshots(ignoredApplications: ignoredApplications)
        }
    }

    /// Reattests both protected and user-ignored window inventories using at most
    /// one `CGWindowListCopyWindowInfo` RPC, bracketing the RPC with pre- and
    /// post-query revision/process checks so a protected surface launching during
    /// a slow WindowServer response fails closed.
    static func privacySnapshotsStillMatch(
        expectedProtected: ProtectedCaptureApplicationSnapshot,
        expectedIgnored: UserIgnoredCaptureApplicationSnapshot,
        currentRevision: UInt64 = currentProtectedApplicationRevision(),
        currentProtectedApps: Set<ProtectedCaptureApplicationIdentity> = currentProtectedRunningApplications(),
        windowRowsProvider: () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        },
        postRevisionProvider: () -> UInt64 = currentProtectedApplicationRevision,
        postProtectedAppsProvider: () -> Set<ProtectedCaptureApplicationIdentity> = currentProtectedRunningApplications
    ) -> Bool {
        guard currentRevision == expectedProtected.revision,
              currentProtectedApps == expectedProtected.applications else {
            return false
        }
        let windowRows = windowRowsProvider()
        guard postRevisionProvider() == expectedProtected.revision,
              postProtectedAppsProvider() == expectedProtected.applications else {
            return false
        }
        let protectedPIDs = Set(currentProtectedApps.map(\.processIdentifier))
        let currentProtectedWindows = protectedWindowInventory(
            rows: windowRows,
            protectedPIDs: protectedPIDs
        )
        guard currentProtectedWindows == expectedProtected.windows else {
            return false
        }
        guard !expectedIgnored.applications.isEmpty else { return true }
        let ignoredPIDs = Set(expectedIgnored.applications.map(\.processIdentifier))
        let currentIgnoredWindows = protectedWindowInventory(
            rows: windowRows,
            protectedPIDs: ignoredPIDs
        )
        return currentIgnoredWindows == expectedIgnored.windows
    }

    static func privacySnapshotsStillMatchAsync(
        expectedProtected: ProtectedCaptureApplicationSnapshot,
        expectedIgnored: UserIgnoredCaptureApplicationSnapshot
    ) async -> Bool {
        await runWindowServerProbe {
            privacySnapshotsStillMatch(
                expectedProtected: expectedProtected,
                expectedIgnored: expectedIgnored
            )
        }
    }

    /// Unknown/omitted processes never enter the inclusion list. Check both
    /// SCK metadata and the independent NSWorkspace privacy snapshot so a
    /// missing or inconsistent bundle/name cannot admit a protected PID.
    static func mayIncludeApplication(
        _ application: ScreenCaptureFilterApplication,
        excludedBundleIDs: Set<String>,
        protectedSnapshot: ProtectedCaptureApplicationSnapshot,
        ignoredSnapshot: UserIgnoredCaptureApplicationSnapshot
    ) -> Bool {
        guard !excludedBundleIDs.contains(application.bundleIdentifier),
              !isProtectedCaptureSurface(
                bundleId: application.bundleIdentifier,
                appName: application.applicationName
              ),
              !ScreenshotPriorityProcessPolicy.isNativeScreenshotApplication(
                bundleIdentifier: application.bundleIdentifier
              ),
              !protectedSnapshot.applications.contains(where: {
                $0.processIdentifier == application.processIdentifier
              }),
              !ignoredSnapshot.applications.contains(where: {
                $0.processIdentifier == application.processIdentifier
              }) else { return false }
        return true
    }

    /// Require exact process exclusion for every protected surface. A dormant
    /// protected process (e.g. loginwindow or coreautha) may be absent from SCK
    /// only when an independent all-window WindowServer inventory positively
    /// proves that exact PID owns no windows, including offscreen windows.
    /// The complete snapshot (including window IDs) is reattested around every
    /// asynchronous capture stage and before storage.
    static func contentCoversProtectedApplications(
        expected: ProtectedCaptureApplicationSnapshot,
        represented: Set<ProtectedCaptureApplicationIdentity>
    ) -> Bool {
        expected.applications.allSatisfy { expectedApplication in
            if isProtectedCaptureSurface(
                bundleId: expectedApplication.bundleIdentifier,
                appName: expectedApplication.applicationName
            ),
               let windows = expected.windows,
               !windows.contains(where: { $0.processIdentifier == expectedApplication.processIdentifier }) {
                return true
            }
            return represented.contains { representedApplication in
                guard representedApplication.processIdentifier
                        == expectedApplication.processIdentifier else { return false }
                if let expectedBundle = expectedApplication.bundleIdentifier {
                    return representedApplication.bundleIdentifier == expectedBundle
                }
                guard let expectedName = expectedApplication.applicationName else { return false }
                return representedApplication.applicationName == expectedName
            }
        }
    }

    /// Exact PID + bundle matching keeps PID reuse and sibling helpers from
    /// satisfying an exclusion attestation built for a different process.
    /// A dormant user-ignored process may be absent from SCK only when a
    /// verified all-window WindowServer inventory proves that exact PID owns
    /// no windows (including offscreen windows).
    static func contentCoversUserIgnoredApplications(
        expected: UserIgnoredCaptureApplicationSnapshot,
        represented: Set<UserIgnoredCaptureApplicationIdentity>
    ) -> Bool {
        expected.applications.allSatisfy { expectedApplication in
            if let windows = expected.windows,
               !windows.contains(where: { $0.processIdentifier == expectedApplication.processIdentifier }) {
                return true
            }
            return represented.contains(expectedApplication)
        }
    }

    /// Anonymized diagnostic summary for `Log.capture.error` when attestation
    /// fails. Never includes window titles or private content.
    static func missingAttestedApplicationSummary(
        expectedProtected: ProtectedCaptureApplicationSnapshot,
        representedProtected: Set<ProtectedCaptureApplicationIdentity>,
        expectedIgnored: UserIgnoredCaptureApplicationSnapshot,
        representedIgnored: Set<UserIgnoredCaptureApplicationIdentity>
    ) -> String {
        var missing: [String] = []
        for expectedApplication in expectedProtected.applications {
            let covered = contentCoversProtectedApplications(
                expected: ProtectedCaptureApplicationSnapshot(
                    revision: expectedProtected.revision,
                    applications: [expectedApplication],
                    windows: expectedProtected.windows
                ),
                represented: representedProtected
            )
            guard !covered else { continue }
            let label = expectedApplication.bundleIdentifier
                ?? expectedApplication.applicationName
                ?? "unknown"
            let windowStatus = expectedProtected.windows.map { windows in
                let count = windows.filter {
                    $0.processIdentifier == expectedApplication.processIdentifier
                }.count
                return "\(count)"
            } ?? "unknown"
            missing.append("protected:\(label)(windows=\(windowStatus))")
        }
        for expectedApplication in expectedIgnored.applications {
            let covered = contentCoversUserIgnoredApplications(
                expected: UserIgnoredCaptureApplicationSnapshot(
                    applications: [expectedApplication],
                    windows: expectedIgnored.windows
                ),
                represented: representedIgnored
            )
            guard !covered else { continue }
            let windowStatus = expectedIgnored.windows.map { windows in
                let count = windows.filter {
                    $0.processIdentifier == expectedApplication.processIdentifier
                }.count
                return "\(count)"
            } ?? "unknown"
            missing.append("ignored:\(expectedApplication.bundleIdentifier)(windows=\(windowStatus))")
        }
        return missing.sorted().joined(separator: ",")
    }
}
