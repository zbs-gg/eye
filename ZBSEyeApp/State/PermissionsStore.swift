import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class PermissionsStore {
    private static let probeQueue = DispatchQueue(
        label: "gg.zbs.eye.permissions-probe",
        qos: .utility
    )

    private(set) var snapshot = PermissionSnapshot()

    @ObservationIgnored private let probe: @Sendable () -> PermissionSnapshot
    @ObservationIgnored private let isAppActive: @MainActor () -> Bool
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightRefresh: Task<PermissionSnapshot, Never>?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored var onSnapshotChanged: (@MainActor (PermissionSnapshot) -> Void)?

    init(
        probe: @escaping @Sendable () -> PermissionSnapshot = PermissionChecker.snapshot,
        isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive == true }
    ) {
        self.probe = probe
        self.isAppActive = isAppActive
    }

    func refreshAll() async {
        let task: Task<PermissionSnapshot, Never>
        if let existing = inFlightRefresh {
            task = existing
        } else {
            let probe = self.probe
            let created = Task<PermissionSnapshot, Never> {
                await withCheckedContinuation { continuation in
                    Self.probeQueue.async {
                        continuation.resume(returning: probe())
                    }
                }
            }
            inFlightRefresh = created
            task = created
        }
        let snap = await task.value
        if inFlightRefresh == task {
            inFlightRefresh = nil
        }
        guard snap != snapshot else { return }
        snapshot = snap
        onSnapshotChanged?(snap)
    }

    /// Background permission polling: runs TCC probes on a dedicated serial background queue (never on
    /// `@MainActor`, because `CGPreflightScreenCaptureAccess` and `AXIsProcessTrusted` perform synchronous
    /// XPC to `tccd` / `WindowServer`). Polls faster while critical permissions are missing or the app is
    /// active, and backs off to a calm steady-state interval once granted in the background.
    func startPolling(
        interval: TimeInterval = 3,
        steadyStateInterval: TimeInterval = 60
    ) {
        guard pollTask == nil else { return }
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.refreshAll()
                }
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let delay = self.nextPollingInterval(
                    fastInterval: interval,
                    steadyStateInterval: steadyStateInterval
                )
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { break }
                await self.refreshAll()
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
            activationObserver = nil
        }
    }

    func nextPollingInterval(
        fastInterval: TimeInterval = 3,
        steadyStateInterval: TimeInterval = 60
    ) -> TimeInterval {
        if !allCriticalGranted || isAppActive() {
            return fastInterval
        }
        return max(fastInterval, steadyStateInterval)
    }

    /// Permissions critical for recording: screen + accessibility (microphone/speech — for audio, optional).
    var allCriticalGranted: Bool {
        snapshot.screenRecording == .granted && snapshot.accessibility == .granted
    }

    func requestMicrophone() async {
        await PermissionChecker.requestMicrophone()
        await refreshAll()
    }

    func requestSpeech() async {
        await PermissionChecker.requestSpeech()
        await refreshAll()
    }
}
