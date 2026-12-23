import SwiftUI

/// Honest per-source recording status (screen / microphone / system audio) — shared by the menu bar and sidebar.
/// A recorder product has no right to show a single green dot "all good" when half the sources are dead:
/// a false green dot = holes in the "eternal memory" discovered a week later.
/// Wrapped in SwiftUI.TimelineView (1s) — the frame age and staleness are live, not a frozen Date() in the body.
struct RecordingStatusView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var compact = false

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
            statusBody(now: context.date)
        }
    }

    @ViewBuilder
    private func statusBody(now: Date) -> some View {
        if compact {
            compactStatusBody(now: now)
        } else {
            fullStatusBody(now: now)
        }
    }

    @ViewBuilder
    private func compactStatusBody(now: Date) -> some View {
        HStack(spacing: 10) {
            if env.calls.isActive {
                Label("Recording a Call", systemImage: "record.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                Button(role: .destructive) { env.calls.end() } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(.borderless)
                .help("End call")
                .accessibilityLabel("End call")
            } else if env.recording.isCapturing {
                screenRow(now: now)
                if env.storageResilience.isDegraded {
                    compactStorageRow
                } else if CaptureRepairPresentation(snapshot: env.captureHealth).state == .repairRequired {
                    Button("Repair Capture") {
                        Task { await env.repairCapture() }
                    }
                    .font(.caption)
                }
            } else if env.storageResilience.isDegraded {
                compactStorageRow
            } else if env.recording.lowDiskPaused {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 8, height: 8)
                    Text("Low disk space — capture paused")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else if let until = env.recording.pausedUntil {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 8, height: 8)
                    Text("Paused until \(until.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                HStack(spacing: 6) {
                    Circle().fill(Color.secondary).frame(width: 8, height: 8)
                    Text("Paused").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func fullStatusBody(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if env.calls.isActive {
                callSourceRows
                if env.recording.isCapturing {
                    screenRow(now: now)
                } else {
                    sourceRow(
                        active: false,
                        warn: false,
                        icon: "display",
                        text: String(localized: "Screen: off")
                    )
                }
            } else if env.recording.isCapturing {
                screenRow(now: now)
                if env.recording.lowDiskPaused {
                    sourceRow(active: false, warn: true, icon: "externaldrive.badge.exclamationmark",
                              text: "Low disk space — capture paused")
                }
                if micWanted || micOn {
                    sourceRow(active: micOn, warn: micWanted && !micOn, icon: "mic",
                              text: micOn ? "Microphone" : "Microphone didn't start")
                }
                if systemWanted || systemOn {
                    systemAudioRow
                }
                audioModeRow
                if env.storageResilience.isDegraded {
                    storageStatusRow
                } else if CaptureRepairPresentation(snapshot: env.captureHealth).state == .repairRequired {
                    Button("Repair Capture") {
                        Task { await env.repairCapture() }
                    }
                    .font(.caption)
                }
            } else if env.storageResilience.isDegraded {
                storageStatusRow
            } else if env.recording.lowDiskPaused {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 8, height: 8)
                    Text("Low disk space — capture paused")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else if let until = env.recording.pausedUntil {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 8, height: 8)
                    Text("Paused until \(until.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                HStack(spacing: 6) {
                    Circle().fill(Color.secondary).frame(width: 8, height: 8)
                    Text("Paused").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let reason = env.recording.blockedReason, !env.recording.isCapturing {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange)
                    .lineLimit(3)
            }
            if let savedAt = env.recording.lastScreenCaptureAt {
                Text("Last saved: \(savedAt.formatted(date: Calendar.current.isDateInToday(savedAt) ? .omitted : .abbreviated, time: .standard))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            CallControlView(compact: compact)
            if let error = env.calls.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
        }
    }

    @ViewBuilder
    private var callSourceRows: some View {
        let snapshot = env.calls.snapshot
        let meState = liveCallState(snapshot.me, engineRunning: env.audio?.micRunning == true)
        let systemState = liveCallState(snapshot.system, engineRunning: env.audio?.systemRunning == true)
        sourceRow(
            active: meState == .recording,
            warn: meState == .unavailable || meState == .gap,
            icon: "mic",
            text: callSourceText(.me, state: meState)
        )
        sourceRow(
            active: systemState == .recording,
            warn: systemState == .unavailable || systemState == .gap,
            icon: "speaker.wave.2",
            text: callSourceText(.system, state: systemState)
        )
        if snapshot.bookmarkCount > 0 {
            sourceRow(
                active: true,
                warn: false,
                icon: "bookmark",
                text: "\(snapshot.bookmarkCount) bookmarks saved"
            )
        }
    }

    private func callSourceText(_ source: CallAudioSource, state: CallSourceState) -> String {
        switch (source, state) {
        case (.me, .recording): String(localized: "Microphone")
        case (.me, .disabled): String(localized: "Microphone: off")
        case (.me, .unavailable): String(localized: "Microphone: unavailable")
        case (.me, .gap): String(localized: "Microphone: gap recorded")
        case (.system, .recording): String(localized: "System audio")
        case (.system, .disabled): String(localized: "System audio: off")
        case (.system, .unavailable): String(localized: "System audio: unavailable")
        case (.system, .gap): String(localized: "System audio: gap recorded")
        }
    }

    private func liveCallState(
        _ persisted: CallSourceState,
        engineRunning: Bool
    ) -> CallSourceState {
        if persisted == .disabled || persisted == .gap { return persisted }
        return engineRunning ? .recording : .unavailable
    }

    private func screenRow(now: Date) -> some View {
        let health = env.captureHealth.legs[.screen]
        let state = health?.state ?? .paused
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        let live = health?.hasRecentVerifiedProgress(at: nowMs) == true
        let awaitingUnbounded = state == .healthy && health?.reason == .awaitingVerifiedProgress
        let awaiting = awaitingUnbounded && (health.map { nowMs - $0.stateSinceMs <= 15_000 } ?? true)
        let warning = state == .recovering || state == .repairRequired
            || state == .permissionBlocked || (state == .healthy && !live && !awaiting)
        let label = live ? String(localized: "Screen recording")
            : state == .suspended && health?.reason == .nativeScreenshot
                ? String(localized: "Screen capture paused for screenshot")
            : awaiting ? String(localized: "Starting screen capture…")
            : awaitingUnbounded ? String(localized: "Screen capture did not start")
            : state == .healthy ? String(localized: "Screen capture unverified")
            : captureLabel(.screen, state: state)
        return HStack(spacing: 6) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "circle.fill")
                .font(.system(size: live ? 10 : 9))
                .foregroundStyle(warning ? Color.orange : live ? Color.green : Color.secondary)
                .symbolEffect(.pulse, options: .repeating, isActive: live && !reduceMotion)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(warning ? Color.orange : Color.primary)
        }
    }

    private var micOn: Bool { env.audio?.micRunning ?? false }
    private var systemOn: Bool { env.audio?.systemRunning ?? false }
    private var micWanted: Bool { env.recording.micEnabled() }
    private var systemWanted: Bool { env.recording.systemEnabled() }
    private var systemState: CaptureLegState {
        env.captureHealth.legs[.systemAudio]?.state ?? .paused
    }

    private var systemAudioRow: some View {
        sourceRow(
            active: systemState == .healthy,
            warn: systemState == .recovering
                || systemState == .repairRequired
                || systemState == .permissionBlocked,
            icon: "speaker.wave.2",
            text: captureLabel(.systemAudio, state: systemState)
        )
    }

    private func captureLabel(_ leg: CaptureLeg, state: CaptureLegState) -> String {
        if leg == .screen, state == .repairRequired {
            return String(localized: "Capture needs repair")
        }
        let source = switch leg {
        case .screen: String(localized: "Screen")
        case .systemAudio: String(localized: "System audio")
        }
        guard state != .healthy else { return source }
        let status = switch state {
        case .healthy: ""
        case .recovering: String(localized: "recovering")
        case .repairRequired: String(localized: "repair needed")
        case .permissionBlocked: String(localized: "permission needed")
        case .suspended: String(localized: "suspended")
        case .paused: String(localized: "off")
        }
        return "\(source): \(status)"
    }

    /// Audio-mode line: what the tri-state / manual override is doing right now. In `.always` the
    /// mic/system rows already tell the story, so this row stays quiet there.
    @ViewBuilder
    private var audioModeRow: some View {
        let mode = env.audioSettings.audioMode
        let override = env.audioSettings.manualAudioOverride
        if let override {
            sourceRow(active: override, warn: false,
                      icon: override ? "waveform" : "speaker.slash",
                      text: override ? "Audio: forced on" : "Audio: forced off")
        } else if mode == .off {
            sourceRow(active: false, warn: false, icon: "speaker.slash", text: "Audio: off")
        } else if mode == .meetingsOnly {
            if env.audioSettings.meetingActive {
                sourceRow(
                    active: true,
                    warn: false,
                    icon: "waveform",
                    text: String(localized: "Recording a Call")
                )
            } else {
                sourceRow(
                    active: false,
                    warn: false,
                    icon: "ear",
                    text: String(localized: "No Call active · waiting for microphone use")
                )
            }
        }
    }

    private func sourceRow(active: Bool, warn: Bool, icon: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(warn ? Color.orange : (active ? Color.green : Color.secondary))
                .frame(width: 14)
            Text(text).font(.caption)
                .foregroundStyle(warn ? Color.orange : Color.secondary)
        }
    }

    @ViewBuilder
    private var compactStorageRow: some View {
        let resilience = env.storageResilience
        HStack(spacing: 6) {
            Text(storageStatusLabel(resilience))
                .font(.caption)
                .foregroundStyle(resilience.phase == .storageUnavailable ? Color.red : Color.orange)
            if resilience.phase != .drainingToPrimary {
                Button(env.reconnectStorageActionLabel) {
                    Task { await env.reconnectStorageNow(allowInteractiveMount: true) }
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder
    private var storageStatusRow: some View {
        let resilience = env.storageResilience
        VStack(alignment: .leading, spacing: 4) {
            sourceRow(
                active: false,
                warn: true,
                icon: resilience.phase == .storageUnavailable
                    ? "externaldrive.badge.exclamationmark"
                    : "externaldrive.trianglebadge.exclamationmark",
                text: storageStatusLabel(resilience)
            )
            if resilience.phase != .drainingToPrimary {
                Button(env.reconnectStorageActionLabel) {
                    Task { await env.reconnectStorageNow(allowInteractiveMount: true) }
                }
                .font(.caption)
            }
        }
    }

    private func storageStatusLabel(_ resilience: StorageResilienceSnapshot) -> String {
        switch resilience.phase {
        case .online:
            return String(localized: "Storage online")
        case .reconnecting:
            return String(localized: "Reconnecting storage…")
        case .localSpoolActive:
            return String(localized: "External disk offline — buffering locally (\(resilience.pendingSpoolTotal) items)")
        case .drainingToPrimary:
            return String(localized: "Moving \(resilience.pendingSpoolTotal) buffered items to external disk…")
        case .storageUnavailable:
            return String(localized: "Storage offline — recording paused")
        }
    }
}
