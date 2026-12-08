import Foundation
import ServiceManagement

@objc protocol CallAudioHelperXPCProtocol {
    func request(_ request: Data, reply: @escaping (Data) -> Void)
}

enum CallAudioHelperSecurity {
    static let machServiceName = "gg.zbs.eye.call-audio"
    static let plistName = "gg.zbs.eye.call-audio.plist"
    static let helperFlag = "--call-audio-helper"
    static let signingRequirement = "anchor apple generic and identifier \"gg.zbs.eye\" and certificate leaf[subject.OU] = \"44N4NZ86S5\""
}

private enum CallAudioHelperAction: String, Codable, Sendable {
    case status
    case start
    case freeze
    case finish
    case abort
}

private struct CallAudioHelperRequest: Codable, Sendable {
    let action: CallAudioHelperAction
    var callID: Int64?
    var requestedMe: Bool?
    var requestedSystem: Bool?
    var startedAtMs: Int64?
    var mediaGeneration: Int?
    var targetMe: Int64?
    var targetSystem: Int64?
    var barrierMilliseconds: Int?
    var inputDeviceUID: String?
    var ownerBundleID: String?
}

struct CallAudioHelperSessionDTO: Codable, Sendable {
    let callID: Int64
    let requestedMe: Bool
    let requestedSystem: Bool
    let actualMe: Bool
    let actualSystem: Bool
    let startedAtMs: Int64
    let mediaGeneration: Int
    let baselineMe: Int64?
    let baselineSystem: Int64?
    let acceptedMe: Int64?
    let acceptedSystem: Int64?
    let lastAudibleAtMs: Int64?

    init(
        callID: Int64,
        requestedMe: Bool,
        requestedSystem: Bool,
        actualMe: Bool,
        actualSystem: Bool,
        startedAtMs: Int64,
        mediaGeneration: Int,
        baselineMe: Int64?,
        baselineSystem: Int64?,
        acceptedMe: Int64?,
        acceptedSystem: Int64?,
        lastAudibleAtMs: Int64? = nil
    ) {
        self.callID = callID
        self.requestedMe = requestedMe
        self.requestedSystem = requestedSystem
        self.actualMe = actualMe
        self.actualSystem = actualSystem
        self.startedAtMs = startedAtMs
        self.mediaGeneration = mediaGeneration
        self.baselineMe = baselineMe
        self.baselineSystem = baselineSystem
        self.acceptedMe = acceptedMe
        self.acceptedSystem = acceptedSystem
        self.lastAudibleAtMs = lastAudibleAtMs
    }
}

fileprivate struct CallAudioHelperPersistentSession: Codable, Sendable {
    let callID: Int64
    let requestedMe: Bool
    let requestedSystem: Bool
    let startedAtMs: Int64
    let mediaGeneration: Int
    var inputDeviceUID: String?
    var ownerBundleID: String?
    var stopping: Bool?
}

struct CallAudioHelperStateStore: Sendable {
    let dataRoot: URL

    private var url: URL {
        StorageLocation.callHelperRoot(under: dataRoot)
            .appendingPathComponent("active-audio-session.json")
    }

    var hasActiveDescriptor: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    var activeCallID: Int64? {
        try? load()?.callID
    }

    fileprivate func load() throws -> CallAudioHelperPersistentSession? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(
            CallAudioHelperPersistentSession.self,
            from: Data(contentsOf: url)
        )
    }

    fileprivate func save(_ state: CallAudioHelperPersistentSession) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(state)
        // This descriptor contains only opaque IDs and booleans. It must stay
        // readable if launchd revives the audio owner while the Mac is locked.
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    fileprivate func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

private struct CallAudioHelperCoverageDTO: Codable, Sendable {
    let meEndSample: Int64?
    let systemEndSample: Int64?
    let meGap: Bool
    let systemGap: Bool
}

private struct CallAudioHelperResponse: Codable, Sendable {
    let ok: Bool
    let errorCode: String?
    let session: CallAudioHelperSessionDTO?
    let coverage: CallAudioHelperCoverageDTO?

    static func failure(_ code: String) -> Self {
        Self(ok: false, errorCode: code, session: nil, coverage: nil)
    }
}

enum CallAudioHelperInstaller {
    static func ensureRegistered(activeSession: Bool) throws -> Bool {
        let service = SMAppService.agent(plistName: CallAudioHelperSecurity.plistName)
        let currentBuild = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        let registeredBuildKey = "zbseye.calls.audioHelperRegisteredBuild"
        let registeredBuild = UserDefaults.standard.string(forKey: registeredBuildKey)

        if service.status == .enabled, registeredBuild == currentBuild { return true }
        if service.status == .requiresApproval { return false }

        // Never unregister the exact process protecting a live Call. The next
        // idle launch updates the launchd registration to the new app build.
        if service.status == .enabled, activeSession { return true }
        if service.status == .enabled {
            try service.unregister()
        }
        do {
            try service.register()
        } catch {
            if service.status != .enabled { throw error }
        }
        guard service.status == .enabled else { return false }
        UserDefaults.standard.set(currentBuild, forKey: registeredBuildKey)
        return true
    }
}

final class CallAudioHelperClient: @unchecked Sendable {
    private final class PendingResponse: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<CallAudioHelperResponse, Error>?

        init(_ continuation: CheckedContinuation<CallAudioHelperResponse, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<CallAudioHelperResponse, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            guard let pending else { return }
            pending.resume(with: result)
        }
    }

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    deinit { invalidate() }

    func status() async -> CallAudioHelperSessionDTO? {
        let response = try? await send(
            CallAudioHelperRequest(action: .status)
        )
        return response?.ok == true ? response?.session : nil
    }

    func startSession(
        _ request: CallAudioSessionStartRequest
    ) async throws -> CallAudioSessionControl? {
        let response: CallAudioHelperResponse
        do {
            response = try await send(
                CallAudioHelperRequest(
                    action: .start,
                    callID: request.callID,
                    requestedMe: request.requested.me,
                    requestedSystem: request.requested.system,
                    startedAtMs: request.startedAtMs,
                    mediaGeneration: request.mediaGeneration,
                    barrierMilliseconds: Self.milliseconds(request.barrierTimeout),
                    ownerBundleID: request.ownerBundleID
                )
            )
        } catch {
            // A helper may have made audio physical just before its XPC reply
            // was interrupted. Reattach instead of starting a second owner or
            // deleting the Call that now contains authoritative PCM.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(200))
                if let recovered = await status(), recovered.callID == request.callID {
                    return attachToActiveSession(
                        recovered,
                        barrierTimeout: request.barrierTimeout
                    )
                }
            }
            throw error
        }
        guard response.ok, let session = response.session else { return nil }
        let baselines = AudioIngressTargets(
            me: session.baselineMe,
            system: session.baselineSystem
        )
        let actual = CallSourceSelection(
            me: session.actualMe,
            system: session.actualSystem
        )
        guard !actual.isEmpty else { return nil }
        return CallAudioSessionControl(
            baselines: baselines,
            actual: actual,
            acceptedTargets: { [weak self] in
                guard let state = await self?.status(), state.callID == session.callID else {
                    return AudioIngressTargets(me: nil, system: nil)
                }
                return AudioIngressTargets(me: state.acceptedMe, system: state.acceptedSystem)
            },
            freezeCoverage: { [weak self] targets in
                guard let self else { throw CallAudioHelperClientError.unavailable }
                return try await self.coverage(
                    action: .freeze,
                    callID: session.callID,
                    targets: targets,
                    barrierMilliseconds: Self.milliseconds(request.barrierTimeout)
                )
            },
            finishAndStop: { [weak self] in
                guard let self else { throw CallAudioHelperClientError.unavailable }
                return try await self.coverage(
                    action: .finish,
                    callID: session.callID,
                    targets: nil,
                    barrierMilliseconds: Self.milliseconds(request.barrierTimeout)
                )
            },
            abort: { [weak self] in
                _ = try? await self?.send(
                    CallAudioHelperRequest(action: .abort, callID: session.callID)
                )
            },
            lastAudibleAtMs: { [weak self] in
                guard let state = await self?.status(), state.callID == session.callID else {
                    return nil
                }
                return state.lastAudibleAtMs
            }
        )
    }

    func attachToActiveSession(
        _ state: CallAudioHelperSessionDTO,
        barrierTimeout: Duration = .seconds(2)
    ) -> CallAudioSessionControl {
        let request = CallAudioSessionStartRequest(
            callID: state.callID,
            requested: CallSourceSelection(
                me: state.requestedMe,
                system: state.requestedSystem
            ),
            startedAtMs: state.startedAtMs,
            mediaGeneration: state.mediaGeneration,
            startAdmissionLease: .unscoped,
            barrierTimeout: barrierTimeout
        )
        let baselines = AudioIngressTargets(me: state.baselineMe, system: state.baselineSystem)
        return CallAudioSessionControl(
            baselines: baselines,
            actual: CallSourceSelection(me: state.actualMe, system: state.actualSystem),
            acceptedTargets: { [weak self] in
                guard let fresh = await self?.status(), fresh.callID == state.callID else {
                    return AudioIngressTargets(me: nil, system: nil)
                }
                return AudioIngressTargets(me: fresh.acceptedMe, system: fresh.acceptedSystem)
            },
            freezeCoverage: { [weak self] targets in
                guard let self else { throw CallAudioHelperClientError.unavailable }
                return try await self.coverage(
                    action: .freeze,
                    callID: state.callID,
                    targets: targets,
                    barrierMilliseconds: Self.milliseconds(barrierTimeout)
                )
            },
            finishAndStop: { [weak self] in
                guard let self else { throw CallAudioHelperClientError.unavailable }
                return try await self.coverage(
                    action: .finish,
                    callID: state.callID,
                    targets: nil,
                    barrierMilliseconds: Self.milliseconds(barrierTimeout)
                )
            },
            abort: { [weak self] in
                _ = try? await self?.send(
                    CallAudioHelperRequest(action: .abort, callID: request.callID)
                )
            },
            lastAudibleAtMs: { [weak self] in
                guard let fresh = await self?.status(), fresh.callID == state.callID else {
                    return nil
                }
                return fresh.lastAudibleAtMs
            }
        )
    }

    func invalidate() {
        lock.lock()
        let old = connection
        connection = nil
        lock.unlock()
        old?.invalidate()
    }

    private func coverage(
        action: CallAudioHelperAction,
        callID: Int64,
        targets: AudioIngressTargets?,
        barrierMilliseconds: Int
    ) async throws -> CallSpoolCoverage {
        let response = try await send(
            CallAudioHelperRequest(
                action: action,
                callID: callID,
                targetMe: targets?.me,
                targetSystem: targets?.system,
                barrierMilliseconds: barrierMilliseconds
            )
        )
        guard response.ok, let value = response.coverage else {
            throw CallAudioHelperClientError.remote(response.errorCode ?? "helper_failed")
        }
        return CallSpoolCoverage(
            meEndSample: value.meEndSample,
            systemEndSample: value.systemEndSample,
            meGap: value.meGap,
            systemGap: value.systemGap
        )
    }

    private func send(_ request: CallAudioHelperRequest) async throws -> CallAudioHelperResponse {
        let payload = try JSONEncoder().encode(request)
        let connection = currentConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let pending = PendingResponse(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                pending.resume(.failure(error))
            }
            guard let remote = proxy as? CallAudioHelperXPCProtocol else {
                pending.resume(.failure(CallAudioHelperClientError.unavailable))
                return
            }
            remote.request(payload) { data in
                do {
                    pending.resume(.success(try JSONDecoder().decode(
                            CallAudioHelperResponse.self,
                            from: data
                        )))
                } catch {
                    pending.resume(.failure(error))
                }
            }
        }
    }

    private func currentConnection() -> NSXPCConnection {
        lock.lock()
        if let connection {
            lock.unlock()
            return connection
        }
        let next = NSXPCConnection(
            machServiceName: CallAudioHelperSecurity.machServiceName,
            options: []
        )
        next.remoteObjectInterface = NSXPCInterface(
            with: CallAudioHelperXPCProtocol.self
        )
        next.setCodeSigningRequirement(CallAudioHelperSecurity.signingRequirement)
        next.invalidationHandler = { [weak self, weak next] in
            guard let self, let next else { return }
            self.lock.lock()
            if self.connection === next { self.connection = nil }
            self.lock.unlock()
        }
        connection = next
        lock.unlock()
        next.activate()
        return next
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return max(1, Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000))
    }
}

enum CallAudioHelperClientError: Error {
    case unavailable
    case remote(String)
}

final class CallAudioHelperCommand: NSObject, NSXPCListenerDelegate, CallAudioHelperXPCProtocol {
    private final class Reply: @unchecked Sendable {
        let body: (Data) -> Void
        init(_ body: @escaping (Data) -> Void) { self.body = body }
        func send(_ data: Data) { body(data) }
    }

    private let runtime: CallAudioHelperRuntime
    private let listener: NSXPCListener

    @MainActor
    override init() {
        runtime = CallAudioHelperRuntime()
        listener = NSXPCListener(
            machServiceName: CallAudioHelperSecurity.machServiceName
        )
        super.init()
        listener.delegate = self
        listener.setConnectionCodeSigningRequirement(
            CallAudioHelperSecurity.signingRequirement
        )
    }

    @MainActor
    func run() async {
        guard await runtime.restoreIfNeeded() else {
            // KeepAlive/SuccessfulExit=false asks launchd to retry after a
            // transient unavailable disk, database lock, or audio device.
            exit(1)
        }
        listener.activate()
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(
            with: CallAudioHelperXPCProtocol.self
        )
        newConnection.exportedObject = self
        newConnection.activate()
        return true
    }

    func request(_ request: Data, reply: @escaping (Data) -> Void) {
        let reply = Reply(reply)
        Task { @MainActor [runtime] in
            let response: CallAudioHelperResponse
            do {
                let decoded = try JSONDecoder().decode(
                    CallAudioHelperRequest.self,
                    from: request
                )
                response = try await runtime.handle(decoded)
            } catch {
                response = .failure("invalid_request")
            }
            let payload = (try? JSONEncoder().encode(response))
                ?? Data("{\"ok\":false,\"errorCode\":\"encode_failed\"}".utf8)
            reply.send(payload)
            if let idleToken = runtime.idleExitToken() {
                Task { @MainActor [runtime] in
                    try? await Task.sleep(for: .seconds(5))
                    if runtime.shouldExitIdle(token: idleToken) { exit(0) }
                }
            }
        }
    }
}

@MainActor
private final class CallAudioHelperRuntime {
    private struct ActiveSession {
        let callID: Int64
        let requested: CallSourceSelection
        var actual: CallSourceSelection
        let startedAtMs: Int64
        let mediaGeneration: Int
        let baselines: AudioIngressTargets
        let spool: CallAudioSpoolSession
        var microphone: AudioCaptureEngine?
        var system: SystemAudioCaptureEngine?
        var microphoneTask: Task<Void, Never>?
        var systemTask: Task<Void, Never>?
        var watchdogTask: Task<Void, Never>?
        var ownerBundleID: String?
    }

    private var active: ActiveSession?
    private var starting = false
    private var stopping = false
    private var finishInProgress = false
    private var restartingMicrophone = false
    private var restartingSystem = false
    private var lifecycleGeneration: UInt64 = 0

    func idleExitToken() -> UInt64? {
        active == nil && !starting ? lifecycleGeneration : nil
    }

    func shouldExitIdle(token: UInt64) -> Bool {
        active == nil && !starting && lifecycleGeneration == token
    }

    func restoreIfNeeded() async -> Bool {
        do {
            let dataRoot = try StorageLocation.requireAvailableDataRoot()
            let store = CallAudioHelperStateStore(dataRoot: dataRoot)
            let saved: CallAudioHelperPersistentSession?
            do {
                saved = try store.load()
            } catch is DecodingError {
                store.remove()
                return true
            }
            guard let saved else { return true }
            // Process death released the old hardware. A persisted stop intent
            // must never resurrect microphone capture on launchd recovery.
            if saved.stopping == true { store.remove(); return true }
            let database = try ZBSEyeDatabase(
                path: ZBSEyeDatabase.defaultURL().path,
                runMigrations: false
            )
            let repository = CallRepository(database: database)
            guard try await repository.activeCallResumeState(id: saved.callID) != nil else {
                store.remove()
                return true
            }
            let mediaRoot = dataRoot.appendingPathComponent("media", isDirectory: true)
            try await CallRecoveryService(
                repository: repository,
                mediaRoot: mediaRoot
            ).recoverAudioChunks(callID: saved.callID)
            let resumePoint = try await repository.audioResumePoint(callID: saved.callID)
            let response = try await start(
                CallAudioHelperRequest(
                    action: .start,
                    callID: saved.callID,
                    requestedMe: saved.requestedMe,
                    requestedSystem: saved.requestedSystem,
                    startedAtMs: saved.startedAtMs,
                    mediaGeneration: saved.mediaGeneration,
                    inputDeviceUID: saved.inputDeviceUID,
                    ownerBundleID: saved.ownerBundleID
                ),
                resumePoint: resumePoint,
                persistState: false
            )
            guard response.ok else { return false }
            let resumedAtMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
            for (source, enabled, endMs) in [
                (CallAudioSource.me, saved.requestedMe, resumePoint.meEndMs),
                (.system, saved.requestedSystem, resumePoint.systemEndMs),
            ] where enabled {
                let startMs = min(endMs ?? resumedAtMs - 1, resumedAtMs - 1)
                try await repository.recordSourceGap(
                    callID: saved.callID,
                    mediaGeneration: saved.mediaGeneration,
                    source: source,
                    startMs: startMs,
                    endMs: resumedAtMs,
                    reason: "audio_helper_restart",
                    nowMs: resumedAtMs
                )
            }
            return true
        } catch {
            // Preserve the descriptor. launchd may retry after a transient
            // device or external-volume failure; the GUI still reports a gap.
            return false
        }
    }

    func handle(_ request: CallAudioHelperRequest) async throws -> CallAudioHelperResponse {
        switch request.action {
        case .status:
            let dto: CallAudioHelperSessionDTO?
            if let active {
                dto = await sessionDTO(active)
            } else {
                dto = nil
            }
            return CallAudioHelperResponse(
                ok: true,
                errorCode: nil,
                session: dto,
                coverage: nil
            )
        case .start:
            return try await start(request)
        case .freeze:
            return try await freeze(request)
        case .finish:
            return try await finish(request, abort: false)
        case .abort:
            return try await finish(request, abort: true)
        }
    }

    private func start(
        _ request: CallAudioHelperRequest,
        resumePoint: CallRepository.AudioResumePoint? = nil,
        persistState: Bool = true
    ) async throws -> CallAudioHelperResponse {
        guard active == nil, !starting,
              let callID = request.callID,
              let startedAtMs = request.startedAtMs,
              let mediaGeneration = request.mediaGeneration else {
            return .failure("session_busy_or_invalid")
        }
        let requested = CallSourceSelection(
            me: request.requestedMe == true,
            system: request.requestedSystem == true
        )
        guard !requested.isEmpty else { return .failure("no_requested_source") }
        starting = true
        defer { starting = false }
        stopping = false
        let inputUID = request.inputDeviceUID ?? (requested.me ? (try? AudioInputDevices.resolve(allowBluetoothDefault: true).uid) : nil)
        let dataRoot = try StorageLocation.requireAvailableDataRoot()
        let database = try ZBSEyeDatabase(
            path: ZBSEyeDatabase.defaultURL().path,
            runMigrations: false
        )
        let repository = CallRepository(database: database)
        let stateStore = CallAudioHelperStateStore(dataRoot: dataRoot)
        if persistState {
            try stateStore.save(
                CallAudioHelperPersistentSession(
                    callID: callID,
                    requestedMe: requested.me,
                    requestedSystem: requested.system,
                    startedAtMs: startedAtMs,
                    mediaGeneration: mediaGeneration,
                    inputDeviceUID: inputUID,
                    ownerBundleID: request.ownerBundleID
                )
            )
        }
        let baselines = AudioIngressTargets(me: nil, system: nil)
        let spool = try CallAudioSpoolSession(
            root: dataRoot.appendingPathComponent("media", isDirectory: true),
            callID: callID,
            requested: requested,
            baselines: baselines,
            startedAtMs: startedAtMs,
            repository: repository,
            mediaGeneration: mediaGeneration,
            resumePoint: resumePoint
        )
        let config = AudioConfig()
        let microphone = requested.me
            ? AudioCaptureEngine(
                config: config,
                inputDeviceUID: request.inputDeviceUID,
                allowBluetoothDefault: true
            )
            : nil
        let system = requested.system
            ? SystemAudioCaptureEngine(config: config, ownerBundleID: request.ownerBundleID)
            : nil
        // Publish ownership BEFORE the first asynchronous OS start. A Stop
        // arriving during that start must reach its pending lifecycle token.
        active = ActiveSession(callID: callID, requested: requested, actual: .none,
            startedAtMs: startedAtMs, mediaGeneration: mediaGeneration,
            baselines: baselines, spool: spool, microphone: microphone, system: system,
            microphoneTask: nil, systemTask: nil, watchdogTask: nil,
            ownerBundleID: request.ownerBundleID)
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        var actual = CallSourceSelection.none
        if let engine = microphone {
            engine.onConfigurationChange = { [weak self] in
                Task { @MainActor in await self?.restartSource(.me, callID: callID) }
            }
            do {
                let stream = try engine.start()
                actual = CallSourceSelection(me: true, system: false)
                active?.actual = actual
                active?.microphoneTask = Task {
                    for await frame in stream {
                        _ = await spool.consume(frame)
                    }
                }
            } catch { Log.audio.error("call_microphone_start_failed: \(error.localizedDescription, privacy: .public)") }
        }
        if let engine = system {
            engine.onStreamStopped = { [weak self] in
                Task { @MainActor in await self?.restartSource(.system, callID: callID) }
            }
            do {
                let stream = try await engine.start()
                guard !stopping, lifecycleGeneration == generation else {
                    _ = await engine.stopAndDrain()
                    return .failure("session_start_cancelled")
                }
                actual = CallSourceSelection(me: active?.actual.me == true, system: true)
                active?.actual = actual
                if let system {
                    active?.systemTask = startSystemConsumptionTask(
                        stream: stream,
                        engine: system,
                        spool: spool,
                        callID: callID
                    )
                }
            } catch { Log.audio.error("call_system_audio_start_failed: \(error.localizedDescription, privacy: .public)") }
        }
        guard !stopping, lifecycleGeneration == generation,
              let session = active, session.callID == callID else {
            return .failure("session_start_cancelled")
        }
        actual = session.actual
        if actual.isEmpty {
            _ = try await finish(CallAudioHelperRequest(action: .abort, callID: callID), abort: true)
            return .failure("no_available_source")
        }
        // Single session-scoped crash-backstop watchdog that survives mid-call `restartSource`
        // and carries a +5 min buffer above the GUI 8h cap so a live GUI always finishes cleanly.
        active?.watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled,
                      let self,
                      let live = self.active,
                      live.callID == callID,
                      !self.stopping else { return }
                let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
                if nowMs - live.startedAtMs >= CallRunawayWatchdogPolicy.helperBackstopMaxDurationMs {
                    Log.audio.warning("call_audio_helper_backstop_duration_limit callID=\(callID)")
                    Task { @MainActor [weak self] in
                        _ = try? await self?.finish(
                            CallAudioHelperRequest(action: .finish, callID: callID),
                            abort: false
                        )
                    }
                    return
                }
            }
        }
        if requested.me, !actual.me {
            Task { @MainActor [weak self] in
                await self?.restartSource(.me, callID: callID)
            }
        }
        if requested.system, !actual.system {
            Task { @MainActor [weak self] in
                await self?.restartSource(.system, callID: callID)
            }
        }
        return CallAudioHelperResponse(
            ok: true,
            errorCode: nil,
            session: await sessionDTO(session),
            coverage: nil
        )
    }

    private func freeze(
        _ request: CallAudioHelperRequest
    ) async throws -> CallAudioHelperResponse {
        guard let active, request.callID == active.callID else {
            return .failure("session_not_found")
        }
        let targets = AudioIngressTargets(
            me: request.targetMe,
            system: request.targetSystem
        )
        try await recordEngineGaps(active)
        let timeout = Duration.milliseconds(request.barrierMilliseconds ?? 2_000)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline,
              !(await active.spool.hasCoverage(
                targets: targets,
                baselines: active.baselines
              )) {
            try? await Task.sleep(for: .milliseconds(10))
            try await recordEngineGaps(active)
        }
        let coverage = try await active.spool.flush(
            targets: targets,
            baselines: active.baselines
        )
        return response(coverage)
    }

    private func finish(
        _ request: CallAudioHelperRequest,
        abort: Bool
    ) async throws -> CallAudioHelperResponse {
        guard let active, request.callID == active.callID else {
            return .failure("session_not_found")
        }
        guard !finishInProgress else { return .failure("session_stopping") }
        finishInProgress = true
        defer { finishInProgress = false }
        stopping = true
        lifecycleGeneration &+= 1
        active.watchdogTask?.cancel()
        let stateStore = (try? StorageLocation.requireAvailableDataRoot()).map {
            CallAudioHelperStateStore(dataRoot: $0)
        }
        var stopIntentError: (any Error)?
        do {
            guard let stateStore else { throw CallAudioHelperClientError.unavailable }
            try stateStore.save(CallAudioHelperPersistentSession(
                callID: active.callID, requestedMe: active.requested.me,
                requestedSystem: active.requested.system, startedAtMs: active.startedAtMs,
                mediaGeneration: active.mediaGeneration,
                inputDeviceUID: active.microphone?.inputDeviceUID,
                ownerBundleID: active.ownerBundleID,
                stopping: true))
        } catch { stopIntentError = error }
        // Storage loss must never prevent releasing the microphone.
        let microphoneOutcome = active.microphone?.stop() ?? .notNeeded
        let systemOutcome = await active.system?.stopAndDrain(timeout: .seconds(5)) ?? .notNeeded
        guard microphoneOutcome.isConfirmedStopped, systemOutcome.isConfirmedStopped else {
            // Retain both engines and the persisted stop intent for a retry.
            return .failure("audio_teardown_unconfirmed")
        }
        await active.microphoneTask?.value
        await active.systemTask?.value
        await active.spool.closeAdmission()
        if let stopIntentError { throw stopIntentError }
        try await recordEngineGaps(active)
        let result = abort
            ? CallAudioHelperResponse(ok: true, errorCode: nil, session: nil, coverage: nil)
            : response(try await active.spool.finish())
        stateStore?.remove()
        guard stateStore?.hasActiveDescriptor != true else {
            return .failure("audio_stop_descriptor_not_cleared")
        }
        self.active = nil
        return result
    }

    private func recordEngineGaps(_ session: ActiveSession) async throws {
        var gaps: [AudioIngressGap] = []
        gaps.append(contentsOf: session.microphone?.drainIngressGaps() ?? [])
        gaps.append(contentsOf: session.system?.drainIngressGaps() ?? [])
        try await session.spool.record(gaps: gaps)
    }

    private func startSystemConsumptionTask(
        stream: AsyncStream<AudioFrame>,
        engine: SystemAudioCaptureEngine,
        spool: CallAudioSpoolSession,
        callID: Int64
    ) -> Task<Void, Never> {
        let activeOwnerBundleID: String? =
            if case .ownerProcesses(let bundleID, _) = engine.activeTapTarget {
                bundleID
            } else {
                nil
            }
        return Task { [weak self] in
            var watchdog = SystemAudioOwnerTapPolicy.SilenceWatchdog()
            var lastOutputCheckAt = ContinuousClock.now - .seconds(1)
            var cachedOutputActive = false
            for await frame in stream {
                _ = await spool.consume(frame)
                guard let activeOwnerBundleID, !Task.isCancelled else { continue }
                let peak = Self.framePeak(frame)
                let ownerOutputActive: Bool
                if peak >= SystemAudioOwnerTapPolicy.audiblePeakThreshold {
                    ownerOutputActive = cachedOutputActive
                } else {
                    let now = ContinuousClock.now
                    if now - lastOutputCheckAt >= .milliseconds(500) {
                        lastOutputCheckAt = now
                        let apps = await MainActor.run {
                            MeetingDetector.runningApplicationsSnapshot()
                        }
                        cachedOutputActive = MeetingDetector.ownerAudioProcessObjects(
                            forOwnerBundleID: activeOwnerBundleID,
                            runningApplications: apps
                        ).outputActive
                    }
                    ownerOutputActive = cachedOutputActive
                }
                let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
                if watchdog.record(
                    peak: peak,
                    ownerOutputActive: ownerOutputActive,
                    nowMs: nowMs
                ) {
                    await self?.fallbackSystemTapToGlobal(
                        callID: callID,
                        bundleID: activeOwnerBundleID,
                        failedEngine: engine
                    )
                    return
                }
            }
        }
    }

    nonisolated private static func framePeak(_ frame: AudioFrame) -> Float {
        if frame.rms >= SystemAudioOwnerTapPolicy.audiblePeakThreshold {
            return frame.rms
        }
        var maxAbs = frame.rms
        for sample in frame.samples {
            let amplitude = abs(sample)
            if amplitude > maxAbs {
                maxAbs = amplitude
            }
        }
        return maxAbs
    }

    private func fallbackSystemTapToGlobal(
        callID: Int64,
        bundleID: String,
        failedEngine: SystemAudioCaptureEngine
    ) async {
        guard var session = active,
              session.callID == callID,
              !stopping,
              !restartingSystem,
              session.system === failedEngine else { return }
        Log.audio.warning(
            "owner-scoped system tap silent for >=10s while \(bundleID, privacy: .public) output is active; falling back to global tap"
        )
        failedEngine.onStreamStopped = nil
        failedEngine.forceGlobalFallback()
        session.ownerBundleID = nil
        // Do not cancel the current task before restartSource runs; it returns immediately after this call.
        session.systemTask = nil
        active = session
        _ = await failedEngine.stopAndDrain(timeout: .seconds(5))
        await restartSource(.system, callID: callID, gapReason: .sourceRestart)
    }

    private func restartSource(
        _ source: CallAudioSource,
        callID: Int64,
        gapReason: AudioIngressGapReason = .sourceUnavailable
    ) async {
        guard let current = active, current.callID == callID, !stopping else { return }
        let generation = lifecycleGeneration
        if source == .me {
            active?.actual = CallSourceSelection(me: false, system: current.actual.system)
        } else {
            active?.actual = CallSourceSelection(me: current.actual.me, system: false)
        }
        switch source {
        case .me:
            guard !restartingMicrophone else { return }
            restartingMicrophone = true
        case .system:
            guard !restartingSystem else { return }
            restartingSystem = true
        }
        defer {
            switch source {
            case .me: restartingMicrophone = false
            case .system: restartingSystem = false
            }
        }

        let failedAtMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        try? await current.spool.record(gaps: [
            AudioIngressGap(
                source: source,
                epoch: -1,
                firstIngressSequence: 0,
                lastIngressSequence: 0,
                reason: gapReason,
                startMs: failedAtMs,
                endMs: nil
            ),
        ])

        var delay: Duration = .seconds(1)
        while let live = active, live.callID == callID, !stopping,
              lifecycleGeneration == generation, !Task.isCancelled {
            try? await Task.sleep(for: delay)
            guard var session = active, session.callID == callID, !stopping,
                  lifecycleGeneration == generation else { return }
            switch source {
            case .me:
                if let existing = session.microphone, !existing.stop().isConfirmedStopped {
                    delay = min(delay * 2, .seconds(10))
                    continue
                }
                // Re-resolve against currently alive audio devices so switching to AirPods or
                // unplugging a USB microphone mid-call never loops on a stale device UID.
                let engine = AudioCaptureEngine(
                    config: AudioConfig(),
                    inputDeviceUID: nil,
                    allowBluetoothDefault: true
                )
                engine.onConfigurationChange = { [weak self] in
                    Task { @MainActor in
                        await self?.restartSource(.me, callID: callID)
                    }
                }
                if let stream = try? engine.start() {
                    let spool = session.spool
                    session.microphone = engine
                    session.microphoneTask = Task {
                        for await frame in stream {
                            _ = await spool.consume(frame)
                        }
                    }
                    session.actual = CallSourceSelection(
                        me: true,
                        system: session.actual.system
                    )
                    active = session
                    return
                }
            case .system:
                let engine = session.system ?? SystemAudioCaptureEngine(
                    config: AudioConfig(),
                    ownerBundleID: session.ownerBundleID
                )
                engine.onStreamStopped = { [weak self] in
                    Task { @MainActor in
                        await self?.restartSource(.system, callID: callID)
                    }
                }
                if let stream = try? await engine.start() {
                    guard !stopping, lifecycleGeneration == generation else {
                        _ = await engine.stopAndDrain()
                        return
                    }
                    // The other leg may have recovered while start suspended.
                    guard let latest = active, latest.callID == callID else { return }
                    session = latest
                    let spool = session.spool
                    session.system = engine
                    session.systemTask = startSystemConsumptionTask(
                        stream: stream,
                        engine: engine,
                        spool: spool,
                        callID: callID
                    )
                    session.actual = CallSourceSelection(
                        me: session.actual.me,
                        system: true
                    )
                    active = session
                    return
                }
            }
            delay = min(delay * 2, .seconds(10))
        }
    }

    private func sessionDTO(_ session: ActiveSession) async -> CallAudioHelperSessionDTO {
        let audibleMs = await session.spool.lastAudibleTimestampMs()
        return CallAudioHelperSessionDTO(
            callID: session.callID,
            requestedMe: session.requested.me,
            requestedSystem: session.requested.system,
            actualMe: !stopping && session.actual.me,
            actualSystem: !stopping && session.actual.system,
            startedAtMs: session.startedAtMs,
            mediaGeneration: session.mediaGeneration,
            baselineMe: session.baselines.me,
            baselineSystem: session.baselines.system,
            acceptedMe: session.microphone?.latestAcceptedIngressSequence,
            acceptedSystem: session.system?.latestAcceptedIngressSequence,
            lastAudibleAtMs: audibleMs
        )
    }

    private func response(_ coverage: CallSpoolCoverage) -> CallAudioHelperResponse {
        CallAudioHelperResponse(
            ok: true,
            errorCode: nil,
            session: nil,
            coverage: CallAudioHelperCoverageDTO(
                meEndSample: coverage.meEndSample,
                systemEndSample: coverage.systemEndSample,
                meGap: coverage.meGap,
                systemGap: coverage.systemGap
            )
        )
    }
}
