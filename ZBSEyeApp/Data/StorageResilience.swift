import Foundation

enum StorageResiliencePhase: String, Sendable, Equatable {
    case online
    case reconnecting
    case localSpoolActive
    case drainingToPrimary
    case storageUnavailable
}

struct StorageResilienceSnapshot: Sendable, Equatable {
    let phase: StorageResiliencePhase
    let configuredRootPath: String?
    let disconnectedSinceMs: Int64?
    let reconnectAttempt: Int
    let nextRetryAtMs: Int64?
    let pendingSpoolFrames: Int
    let pendingSpoolAudio: Int
    let pendingSpoolCalls: Int
    let lastError: String?

    var pendingSpoolTotal: Int {
        pendingSpoolFrames + pendingSpoolAudio + pendingSpoolCalls
    }

    var isOnline: Bool { phase == .online }

    var isDegraded: Bool { phase != .online }

    var primaryAcceptsDirectWrites: Bool {
        phase == .online || phase == .drainingToPrimary
    }

    var shouldSpoolNewWritesLocally: Bool {
        phase == .reconnecting || phase == .localSpoolActive
    }

    var canRecordLocally: Bool {
        phase == .online
            || phase == .reconnecting
            || phase == .localSpoolActive
            || phase == .drainingToPrimary
    }

    static let online = StorageResilienceSnapshot(
        phase: .online,
        configuredRootPath: nil,
        disconnectedSinceMs: nil,
        reconnectAttempt: 0,
        nextRetryAtMs: nil,
        pendingSpoolFrames: 0,
        pendingSpoolAudio: 0,
        pendingSpoolCalls: 0,
        lastError: nil
    )
}

enum StorageReconnectBackoffPolicy {
    /// Fast 2s initial check, then escalating intervals up to a 5-minute steady ceiling.
    static let scheduleMs: [Int64] = [2_000, 5_000, 15_000, 60_000, 300_000]

    static func delayMs(forAttempt attempt: Int) -> Int64 {
        guard attempt > 0 else { return scheduleMs[0] }
        let index = min(attempt - 1, scheduleMs.count - 1)
        return scheduleMs[index]
    }
}

enum StorageResilienceEvent: Sendable, Equatable {
    case volumeWillUnmount
    case volumeDidUnmount
    case recoverableIOError(message: String)
    case reconnectFailed(canSpoolLocally: Bool, error: String)
    case volumeDidMount
    case systemDidWake
    case manualReconnectRequested
    case internalSpoolSpaceRecovered
    case primaryReconnected(pendingFrames: Int, pendingAudio: Int, pendingCalls: Int)
    case spoolCountsUpdated(frames: Int, audio: Int, calls: Int)
    case drainCompleted
}

struct StorageResilienceReducer: Sendable {
    private(set) var snapshot: StorageResilienceSnapshot

    init(configuredRootPath: String? = nil) {
        snapshot = StorageResilienceSnapshot(
            phase: .online,
            configuredRootPath: configuredRootPath,
            disconnectedSinceMs: nil,
            reconnectAttempt: 0,
            nextRetryAtMs: nil,
            pendingSpoolFrames: 0,
            pendingSpoolAudio: 0,
            pendingSpoolCalls: 0,
            lastError: nil
        )
    }

    @discardableResult
    mutating func reduce(
        _ event: StorageResilienceEvent,
        at nowMs: Int64
    ) -> StorageResilienceSnapshot {
        switch event {
        case .volumeWillUnmount, .volumeDidUnmount:
            let delay = StorageReconnectBackoffPolicy.delayMs(forAttempt: 1)
            snapshot = StorageResilienceSnapshot(
                phase: .reconnecting,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: snapshot.disconnectedSinceMs ?? nowMs,
                reconnectAttempt: max(1, snapshot.reconnectAttempt),
                nextRetryAtMs: nowMs + delay,
                pendingSpoolFrames: snapshot.pendingSpoolFrames,
                pendingSpoolAudio: snapshot.pendingSpoolAudio,
                pendingSpoolCalls: snapshot.pendingSpoolCalls,
                lastError: snapshot.lastError ?? "Configured storage volume disconnected"
            )

        case .recoverableIOError(let message):
            let nextPhase: StorageResiliencePhase =
                snapshot.phase == .localSpoolActive ? .localSpoolActive : .reconnecting
            let attempt = max(1, snapshot.reconnectAttempt)
            let delay = StorageReconnectBackoffPolicy.delayMs(forAttempt: attempt)
            snapshot = StorageResilienceSnapshot(
                phase: nextPhase,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: snapshot.disconnectedSinceMs ?? nowMs,
                reconnectAttempt: attempt,
                nextRetryAtMs: snapshot.nextRetryAtMs ?? (nowMs + delay),
                pendingSpoolFrames: snapshot.pendingSpoolFrames,
                pendingSpoolAudio: snapshot.pendingSpoolAudio,
                pendingSpoolCalls: snapshot.pendingSpoolCalls,
                lastError: message
            )

        case .reconnectFailed(let canSpoolLocally, let error):
            let nextAttempt = snapshot.reconnectAttempt + 1
            let delay = StorageReconnectBackoffPolicy.delayMs(forAttempt: nextAttempt)
            snapshot = StorageResilienceSnapshot(
                phase: canSpoolLocally ? .localSpoolActive : .storageUnavailable,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: snapshot.disconnectedSinceMs ?? nowMs,
                reconnectAttempt: nextAttempt,
                nextRetryAtMs: nowMs + delay,
                pendingSpoolFrames: snapshot.pendingSpoolFrames,
                pendingSpoolAudio: snapshot.pendingSpoolAudio,
                pendingSpoolCalls: snapshot.pendingSpoolCalls,
                lastError: error
            )

        case .volumeDidMount, .systemDidWake, .manualReconnectRequested:
            guard snapshot.phase != .online else { break }
            snapshot = StorageResilienceSnapshot(
                phase: snapshot.phase == .drainingToPrimary ? .drainingToPrimary : .reconnecting,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: snapshot.disconnectedSinceMs ?? nowMs,
                reconnectAttempt: 1,
                nextRetryAtMs: nowMs,
                pendingSpoolFrames: snapshot.pendingSpoolFrames,
                pendingSpoolAudio: snapshot.pendingSpoolAudio,
                pendingSpoolCalls: snapshot.pendingSpoolCalls,
                lastError: snapshot.lastError
            )

        case .primaryReconnected(let pendingFrames, let pendingAudio, let pendingCalls):
            let total = pendingFrames + pendingAudio + pendingCalls
            if total > 0 {
                snapshot = StorageResilienceSnapshot(
                    phase: .drainingToPrimary,
                    configuredRootPath: snapshot.configuredRootPath,
                    disconnectedSinceMs: snapshot.disconnectedSinceMs,
                    reconnectAttempt: 0,
                    nextRetryAtMs: nil,
                    pendingSpoolFrames: pendingFrames,
                    pendingSpoolAudio: pendingAudio,
                    pendingSpoolCalls: pendingCalls,
                    lastError: nil
                )
            } else {
                snapshot = StorageResilienceSnapshot(
                    phase: .online,
                    configuredRootPath: snapshot.configuredRootPath,
                    disconnectedSinceMs: nil,
                    reconnectAttempt: 0,
                    nextRetryAtMs: nil,
                    pendingSpoolFrames: 0,
                    pendingSpoolAudio: 0,
                    pendingSpoolCalls: 0,
                    lastError: nil
                )
            }

        case .spoolCountsUpdated(let frames, let audio, let calls):
            snapshot = StorageResilienceSnapshot(
                phase: snapshot.phase,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: snapshot.disconnectedSinceMs,
                reconnectAttempt: snapshot.reconnectAttempt,
                nextRetryAtMs: snapshot.nextRetryAtMs,
                pendingSpoolFrames: frames,
                pendingSpoolAudio: audio,
                pendingSpoolCalls: calls,
                lastError: snapshot.lastError
            )

        case .drainCompleted:
            snapshot = StorageResilienceSnapshot(
                phase: .online,
                configuredRootPath: snapshot.configuredRootPath,
                disconnectedSinceMs: nil,
                reconnectAttempt: 0,
                nextRetryAtMs: nil,
                pendingSpoolFrames: 0,
                pendingSpoolAudio: 0,
                pendingSpoolCalls: 0,
                lastError: nil
            )

        case .internalSpoolSpaceRecovered:
            if snapshot.phase == .storageUnavailable {
                snapshot = StorageResilienceSnapshot(
                    phase: .localSpoolActive,
                    configuredRootPath: snapshot.configuredRootPath,
                    disconnectedSinceMs: snapshot.disconnectedSinceMs,
                    reconnectAttempt: snapshot.reconnectAttempt,
                    nextRetryAtMs: snapshot.nextRetryAtMs,
                    pendingSpoolFrames: snapshot.pendingSpoolFrames,
                    pendingSpoolAudio: snapshot.pendingSpoolAudio,
                    pendingSpoolCalls: snapshot.pendingSpoolCalls,
                    lastError: snapshot.lastError
                )
            }
        }
        return snapshot
    }
}
