import Foundation

/// Reentrancy-safe, lease-counted process-wide owner for a heavy immutable `Sendable` model bundle.
///
/// Guarantees under Swift 6 actor reentrancy:
/// 1. **Single cold load:** `inFlightLoad` and `activeLeases += 1` are recorded synchronously before
///    the sole `await task.value` suspension point, so concurrent callers coalesce onto one load.
/// 2. **No lost `requestUnload()` during load:** while any caller awaits `inFlightLoad`, `activeLeases >= 1`,
///    so an intervening `requestUnload()` (e.g. Call start / MLX barrier) arms `unloadWhenDrained = true`
///    and evicts the bundle the instant the last active lease releases.
/// 3. **No post-eviction resurrection:** whichever waiter resumes first finalizes `inFlightLoad` by exact
///    `UUID`; late-resuming sibling waiters see `inFlightLoad == nil` and never overwrite `cachedBundle`.
actor SharedModelBundlePool<Bundle: Sendable> {
    enum StatusEvent: Sendable, Equatable {
        case loading
        case ready
        case failed
    }

    private struct InFlightLoad {
        let id: UUID
        let task: Task<Bundle?, Never>
    }

    private let loader: @Sendable () async -> Bundle?
    private let retryInterval: Duration
    private let idleTTL: Duration
    private let onStatusChange: (@Sendable (StatusEvent) -> Void)?
    private let onEvict: (@Sendable (String) -> Void)?

    private var cachedBundle: Bundle?
    private var inFlightLoad: InFlightLoad?
    private var activeLeases = 0
    private var unloadWhenDrained = false
    private var hasLoadedOnce = false
    private var lastReleaseAt: ContinuousClock.Instant?
    private var lastFailureAt: ContinuousClock.Instant?
    private var idleUnloadTask: Task<Void, Never>?

    init(
        retryInterval: Duration = .seconds(60),
        idleTTL: Duration = .seconds(60),
        onStatusChange: (@Sendable (StatusEvent) -> Void)? = nil,
        onEvict: (@Sendable (String) -> Void)? = nil,
        loader: @escaping @Sendable () async -> Bundle?
    ) {
        self.retryInterval = retryInterval
        self.idleTTL = idleTTL
        self.onStatusChange = onStatusChange
        self.onEvict = onEvict
        self.loader = loader
    }

    var isReadyOrRecoverable: Bool {
        cachedBundle != nil || (hasLoadedOnce && lastFailureAt == nil)
    }

    var isResident: Bool {
        cachedBundle != nil
    }

    var currentActiveLeases: Int {
        activeLeases
    }

    /// Acquires a lease on the shared bundle. Every non-nil return MUST be paired with `release()`.
    func acquire() async -> Bundle? {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        if let cachedBundle {
            activeLeases += 1
            return cachedBundle
        }

        if let existing = inFlightLoad {
            activeLeases += 1
            let loaded = await existing.task.value
            finalizeInFlightLoadIfCurrent(id: existing.id, loaded: loaded)
            guard let loaded else {
                release()
                return nil
            }
            return loaded
        }

        if let lastFailureAt, ContinuousClock.now - lastFailureAt < retryInterval {
            return nil
        }

        if !hasLoadedOnce {
            onStatusChange?(.loading)
        }

        let loadID = UUID()
        let loader = self.loader
        let task = Task<Bundle?, Never> {
            await loader()
        }
        inFlightLoad = InFlightLoad(id: loadID, task: task)
        activeLeases += 1

        let loaded = await task.value
        finalizeInFlightLoadIfCurrent(id: loadID, loaded: loaded)
        guard let loaded else {
            release()
            return nil
        }
        return loaded
    }

    func release() {
        activeLeases = max(0, activeLeases - 1)
        lastReleaseAt = .now
        guard activeLeases == 0 else { return }

        if unloadWhenDrained {
            unloadWhenDrained = false
            evictNow(reason: "drained")
            return
        }
        if cachedBundle != nil {
            scheduleIdleUnload()
        }
    }

    func requestUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if activeLeases == 0 {
            unloadWhenDrained = false
            evictNow(reason: "idle")
        } else {
            unloadWhenDrained = true
        }
    }

    private func finalizeInFlightLoadIfCurrent(id: UUID, loaded: Bundle?) {
        guard inFlightLoad?.id == id else { return }
        inFlightLoad = nil
        guard let loaded else {
            lastFailureAt = .now
            if !hasLoadedOnce {
                onStatusChange?(.failed)
            }
            return
        }
        lastFailureAt = nil
        let firstLoad = !hasLoadedOnce
        hasLoadedOnce = true
        cachedBundle = loaded
        if firstLoad {
            onStatusChange?(.ready)
        } else {
            onStatusChange?(.ready)
        }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let ttl = idleTTL
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: ttl)
            guard !Task.isCancelled else { return }
            await self?.evictIfStillIdle()
        }
    }

    private func evictIfStillIdle() {
        guard activeLeases == 0,
              let lastReleaseAt,
              ContinuousClock.now - lastReleaseAt >= idleTTL else { return }
        idleUnloadTask = nil
        evictNow(reason: "idle-timeout")
    }

    private func evictNow(reason: String) {
        guard cachedBundle != nil else { return }
        cachedBundle = nil
        onEvict?(reason)
    }
}

/// Coalesces trickle background embedding wakeups during extended user idle so a 60-second
/// `idleFallback` capture cannot lock ~570MB of CoreML `IOSurface` weights in a perpetual
/// resonance with the shared model's idle TTL or thrash cold tokenizer reloads every minute.
struct VectorBackfillIdleCoalescingPolicy: Sendable, Equatable {
    var userIdleThresholdSec: TimeInterval = 180
    var coldStartBatchThreshold: Int = 12
    var maxColdDeferral: Duration = .seconds(300)

    enum Decision: Sendable, Equatable {
        case drainNow(unloadImmediatelyAfterDrain: Bool)
        case deferColdLoad(firstDeferredAt: ContinuousClock.Instant)
    }

    func decide(
        pendingCount: Int,
        isModelResident: Bool,
        userIdleSeconds: TimeInterval,
        firstDeferredAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant
    ) -> Decision {
        guard pendingCount > 0 else {
            return .drainNow(unloadImmediatelyAfterDrain: false)
        }
        guard userIdleSeconds >= userIdleThresholdSec else {
            return .drainNow(unloadImmediatelyAfterDrain: false)
        }
        if isModelResident || pendingCount >= coldStartBatchThreshold {
            return .drainNow(
                unloadImmediatelyAfterDrain: pendingCount < coldStartBatchThreshold
            )
        }
        let anchor = firstDeferredAt ?? now
        if now - anchor >= maxColdDeferral {
            return .drainNow(unloadImmediatelyAfterDrain: true)
        }
        return .deferColdLoad(firstDeferredAt: anchor)
    }
}
