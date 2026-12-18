import CryptoKit
import Darwin
import Foundation

enum OverflowSpoolError: Error, LocalizedError, Equatable {
    case internalDiskFull
    case unsafePath
    case callNotFound(String)

    var errorDescription: String? {
        switch self {
        case .internalDiskFull:
            "Internal disk space is too low for local overflow buffering."
        case .unsafePath:
            "Overflow spool path escaped its managed root."
        case .callNotFound(let id):
            "Overflow spool call \(id) was not found."
        }
    }
}

struct SpooledTextBlock: Codable, Sendable, Equatable {
    let source: String
    let text: String
    let confidence: Double
    let bboxX: Double?
    let bboxY: Double?
    let bboxW: Double?
    let bboxH: Double?
}

struct SpooledTelemetry: Codable, Sendable, Equatable {
    let usefulTextChars: Int
    let nodeCount: Int
    let treeWasEmpty: Bool
    let hitBudgetLimit: Bool
    let ocrFallbackReason: String?
    let manualAccessibilityResult: String?
    let enhancedUiResult: String?
}

struct SpooledScreenCapture: Codable, Sendable, Equatable {
    let idempotencyKey: String
    let tsMs: Int64
    let bundleId: String
    let appName: String
    let windowTitle: String?
    let browserURL: String?
    let monitorId: String
    let pixelWidth: Int
    let pixelHeight: Int
    let heicFileName: String?
    let heicBytes: Int?
    let axQuality: String
    let telemetry: SpooledTelemetry
    let textBlocks: [SpooledTextBlock]
}

struct SpooledAudioCapture: Codable, Sendable, Equatable {
    let idempotencyKey: String
    let tsMs: Int64
    let audioFileName: String
    let relativePath: String
    let durationSec: Double
    let channel: String
    let bytes: Int?
}

struct SpooledCallChunk: Codable, Sendable, Equatable {
    let source: CallAudioSource
    let epoch: Int
    let sequence: Int
    let sampleRate: Int
    let startSample: Int64
    let endSample: Int64
    let startMs: Int64
    let endMs: Int64
    let relativePath: String
    let bytes: Int64
    let sha256: String
}

struct SpooledCallGap: Codable, Sendable, Equatable {
    let source: CallAudioSource
    let startMs: Int64
    let endMs: Int64
    let reason: String
}

struct SpooledCallManifest: Codable, Sendable, Equatable {
    let spoolCallUUID: String
    let idempotencyKey: String
    let startedAtMs: Int64
    var endedAtMs: Int64?
    let ownerBundleID: String?
    let ownerAppName: String?
    let recordingMode: CallRecordingMode
    let meRequested: Bool
    let systemRequested: Bool
    var meEndSample: Int64?
    var systemEndSample: Int64?
    var chunks: [SpooledCallChunk]
    var gaps: [SpooledCallGap]
    var stopReason: String?
    var finalized: Bool
    var interrupted: Bool
}

struct OverflowSpoolCounts: Sendable, Equatable {
    let frames: Int
    let audio: Int
    let calls: Int

    var total: Int { frames + audio + calls }
}

actor OverflowSpoolStore {
    static let defaultMaxSpoolBytes: Int64 = 5 * 1024 * 1024 * 1024
    static let defaultInternalReserveBytes: Int64 = 10 * 1024 * 1024 * 1024
    static let defaultCriticalFloorBytes: Int64 = 2 * 1024 * 1024 * 1024
    static let imageDropThresholdBytes: Int64 = 256 * 1024 * 1024

    let rootURL: URL
    var framesDirectory: URL { rootURL.appendingPathComponent("frames", isDirectory: true) }
    var audioDirectory: URL { rootURL.appendingPathComponent("audio", isDirectory: true) }
    var callsDirectory: URL { rootURL.appendingPathComponent("calls", isDirectory: true) }

    private let maxSpoolBytesOverride: Int64?
    private let criticalFloorBytes: Int64
    private let internalReserveBytes: Int64
    private let availableBytesProvider: (@Sendable () -> Int64?)?
    private var activeCallUUIDs: Set<String> = []

    init(
        rootURL: URL,
        maxSpoolBytesOverride: Int64? = nil,
        internalReserveBytes: Int64 = OverflowSpoolStore.defaultInternalReserveBytes,
        criticalFloorBytes: Int64 = OverflowSpoolStore.defaultCriticalFloorBytes,
        availableBytesProvider: (@Sendable () -> Int64?)? = nil
    ) throws {
        self.rootURL = rootURL.standardizedFileURL
        self.maxSpoolBytesOverride = maxSpoolBytesOverride
        self.internalReserveBytes = internalReserveBytes
        self.criticalFloorBytes = criticalFloorBytes
        self.availableBytesProvider = availableBytesProvider
        try Self.createDirectories(at: [
            self.rootURL,
            self.rootURL.appendingPathComponent("frames", isDirectory: true),
            self.rootURL.appendingPathComponent("audio", isDirectory: true),
            self.rootURL.appendingPathComponent("calls", isDirectory: true),
        ])
    }

    private static func createDirectories(at dirs: [URL]) throws {
        let fm = FileManager.default
        for dir in dirs {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private func ensureDirectories() throws {
        try Self.createDirectories(at: [rootURL, framesDirectory, audioDirectory, callsDirectory])
    }

    func availableInternalBytes() -> Int64? {
        if let availableBytesProvider {
            return availableBytesProvider()
        }
        let values = try? rootURL.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        guard let bytes = values?.volumeAvailableCapacityForImportantUsage,
              bytes >= 0 else { return nil }
        return Int64(bytes)
    }

    func canAcceptWrites() -> Bool {
        guard let free = availableInternalBytes() else { return false }
        return free >= criticalFloorBytes
    }

    func remainingBudgetBytes() -> Int64 {
        guard let free = availableInternalBytes(), free >= criticalFloorBytes else { return 0 }
        let cap = maxSpoolBytesOverride ?? Self.defaultMaxSpoolBytes
        let availableAboveReserve = max(Int64(0), free - internalReserveBytes)
        let allowedTotal = maxSpoolBytesOverride ?? min(cap, availableAboveReserve)
        let used = currentSpoolBytes()
        return max(0, allowedTotal - used)
    }

    func currentSpoolBytes() -> Int64 {
        guard let en = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in en {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    func counts() -> OverflowSpoolCounts {
        OverflowSpoolCounts(
            frames: listPendingScreenFiles().count,
            audio: listPendingAudioFiles().count,
            calls: listFinalizedCallDirectories().count
        )
    }

    // MARK: - Screen Captures

    @discardableResult
    func spoolScreenCapture(
        _ rec: ScreenCaptureRecord,
        primaryMediaDirectory: URL? = nil,
        idempotencyKey: String = UUID().uuidString
    ) throws -> URL {
        try ensureDirectories()
        guard canAcceptWrites() else { throw OverflowSpoolError.internalDiskFull }
        let remaining = remainingBudgetBytes()
        let allowImageBytes = remaining >= Self.imageDropThresholdBytes

        let tsMs = Int64(rec.timestamp.timeIntervalSince1970 * 1_000)
        let stem = String(format: "%016lld_%@", tsMs, idempotencyKey)

        var heicName: String?
        var heicBytes: Int?
        if allowImageBytes {
            switch rec.image {
            case .heicData(let data):
                if Int64(data.count) <= remaining {
                    let fileName = "\(stem).heic"
                    try Self.writeAtomically(
                        data,
                        to: framesDirectory.appendingPathComponent(fileName)
                    )
                    heicName = fileName
                    heicBytes = data.count
                }
            case .fileWritten(let relativePath):
                if let primaryMediaDirectory,
                   let src = try? Self.safeChildURL(base: primaryMediaDirectory, relative: relativePath) {
                    if let data = try? Data(contentsOf: src), Int64(data.count) <= remaining {
                        let fileName = "\(stem).heic"
                        try Self.writeAtomically(
                            data,
                            to: framesDirectory.appendingPathComponent(fileName)
                        )
                        heicName = fileName
                        heicBytes = data.count
                    }
                }
            case .none:
                break
            }
        }

        let payload = SpooledScreenCapture(
            idempotencyKey: idempotencyKey,
            tsMs: tsMs,
            bundleId: rec.bundleId,
            appName: rec.appName,
            windowTitle: rec.windowTitle,
            browserURL: rec.browserURL,
            monitorId: rec.monitorId,
            pixelWidth: rec.pixelWidth,
            pixelHeight: rec.pixelHeight,
            heicFileName: heicName,
            heicBytes: heicBytes,
            axQuality: rec.axQuality.rawValue,
            telemetry: SpooledTelemetry(
                usefulTextChars: rec.telemetry.usefulTextChars,
                nodeCount: rec.telemetry.nodeCount,
                treeWasEmpty: rec.telemetry.treeWasEmpty,
                hitBudgetLimit: rec.telemetry.hitBudgetLimit,
                ocrFallbackReason: rec.telemetry.ocrFallbackReason,
                manualAccessibilityResult: rec.telemetry.manualAccessibilityResult,
                enhancedUiResult: rec.telemetry.enhancedUiResult
            ),
            textBlocks: rec.textBlocks.map {
                SpooledTextBlock(
                    source: $0.source.rawValue,
                    text: $0.text,
                    confidence: $0.confidence,
                    bboxX: $0.bbox.map { Double($0.origin.x) },
                    bboxY: $0.bbox.map { Double($0.origin.y) },
                    bboxW: $0.bbox.map { Double($0.size.width) },
                    bboxH: $0.bbox.map { Double($0.size.height) }
                )
            }
        )
        let jsonData = try JSONEncoder().encode(payload)
        let jsonURL = framesDirectory.appendingPathComponent("\(stem).json")
        do {
            try Self.writeAtomically(jsonData, to: jsonURL)
        } catch {
            if let heicName {
                try? FileManager.default.removeItem(
                    at: framesDirectory.appendingPathComponent(heicName)
                )
            }
            throw error
        }
        return jsonURL
    }

    // MARK: - Timeline Audio Captures

    @discardableResult
    func spoolAudioCapture(
        _ rec: AudioCaptureRecord,
        sourceFileURL: URL?,
        idempotencyKey: String = UUID().uuidString
    ) throws -> URL {
        try ensureDirectories()
        guard canAcceptWrites() else { throw OverflowSpoolError.internalDiskFull }
        let tsMs = Int64(rec.timestamp.timeIntervalSince1970 * 1_000)
        let stem = String(format: "%016lld_%@", tsMs, idempotencyKey)
        let audioFileName = "\(stem).m4a"
        let dstAudioURL = audioDirectory.appendingPathComponent(audioFileName)

        var byteCount = rec.bytes
        if let sourceFileURL, FileManager.default.fileExists(atPath: sourceFileURL.path) {
            let data = try Data(contentsOf: sourceFileURL)
            try Self.writeAtomically(data, to: dstAudioURL)
            byteCount = data.count
        }
        let payload = SpooledAudioCapture(
            idempotencyKey: idempotencyKey,
            tsMs: tsMs,
            audioFileName: audioFileName,
            relativePath: rec.relativePath,
            durationSec: rec.durationSec,
            channel: rec.channel,
            bytes: byteCount
        )
        let jsonURL = audioDirectory.appendingPathComponent("\(stem).json")
        try Self.writeAtomically(try JSONEncoder().encode(payload), to: jsonURL)
        return jsonURL
    }

    // MARK: - Calls Spooling

    func beginSpooledCall(
        spoolCallUUID: String = UUID().uuidString,
        idempotencyKey: String,
        startedAtMs: Int64,
        ownerBundleID: String?,
        ownerAppName: String?,
        recordingMode: CallRecordingMode,
        meRequested: Bool,
        systemRequested: Bool
    ) throws -> SpooledCallManifest {
        try ensureDirectories()
        guard canAcceptWrites() else { throw OverflowSpoolError.internalDiskFull }
        let callDir = try callDirectory(for: spoolCallUUID)
        try FileManager.default.createDirectory(
            at: callDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let manifest = SpooledCallManifest(
            spoolCallUUID: spoolCallUUID,
            idempotencyKey: idempotencyKey,
            startedAtMs: startedAtMs,
            endedAtMs: nil,
            ownerBundleID: ownerBundleID,
            ownerAppName: ownerAppName,
            recordingMode: recordingMode,
            meRequested: meRequested,
            systemRequested: systemRequested,
            meEndSample: nil,
            systemEndSample: nil,
            chunks: [],
            gaps: [],
            stopReason: nil,
            finalized: false,
            interrupted: false
        )
        activeCallUUIDs.insert(spoolCallUUID)
        try writeCallManifest(manifest, in: callDir)
        return manifest
    }

    func appendSpooledCallChunk(
        spoolCallUUID: String,
        source: CallAudioSource,
        epoch: Int,
        sequence: Int,
        sampleRate: Int,
        startSample: Int64,
        endSample: Int64,
        startMs: Int64,
        endMs: Int64,
        pcm16LEData: Data
    ) throws -> SpooledCallManifest {
        guard canAcceptWrites() else { throw OverflowSpoolError.internalDiskFull }
        let callDir = try callDirectory(for: spoolCallUUID)
        var manifest = try readCallManifest(in: callDir)
        let relativePath = String(
            format: "%@/epoch-%04d/chunk-%06d.pcm",
            source.rawValue,
            epoch,
            sequence
        )
        let chunkURL = callDir.appendingPathComponent(relativePath)
        try Self.writeAtomically(pcm16LEData, to: chunkURL)
        let digest = SHA256.hash(data: pcm16LEData)
            .map { String(format: "%02x", $0) }
            .joined()
        let chunk = SpooledCallChunk(
            source: source,
            epoch: epoch,
            sequence: sequence,
            sampleRate: sampleRate,
            startSample: startSample,
            endSample: endSample,
            startMs: startMs,
            endMs: endMs,
            relativePath: relativePath,
            bytes: Int64(pcm16LEData.count),
            sha256: digest
        )
        manifest.chunks.append(chunk)
        switch source {
        case .me:
            manifest.meEndSample = max(manifest.meEndSample ?? 0, endSample)
        case .system:
            manifest.systemEndSample = max(manifest.systemEndSample ?? 0, endSample)
        }
        try writeCallManifest(manifest, in: callDir)
        return manifest
    }

    func recordSpooledCallGap(
        spoolCallUUID: String,
        gap: SpooledCallGap
    ) throws {
        let callDir = try callDirectory(for: spoolCallUUID)
        var manifest = try readCallManifest(in: callDir)
        manifest.gaps.append(gap)
        try writeCallManifest(manifest, in: callDir)
    }

    @discardableResult
    func finalizeSpooledCall(
        spoolCallUUID: String,
        endedAtMs: Int64,
        stopReason: String?,
        interrupted: Bool = false
    ) throws -> SpooledCallManifest {
        let callDir = try callDirectory(for: spoolCallUUID)
        var manifest = try readCallManifest(in: callDir)
        manifest.endedAtMs = max(manifest.startedAtMs, endedAtMs)
        manifest.stopReason = stopReason
        manifest.interrupted = interrupted
        manifest.finalized = true
        try writeCallManifest(manifest, in: callDir)
        activeCallUUIDs.remove(spoolCallUUID)
        return manifest
    }

    /// Marks any non-active, unfinalized call directories left by a previous crash as finalized/interrupted
    /// so they can be recovered and drained into the primary database on startup/reconnect.
    func finalizeCrashedCalls(nowMs: Int64) {
        for dir in allCallDirectories() {
            let uuid = dir.lastPathComponent
            guard !activeCallUUIDs.contains(uuid),
                  var manifest = try? readCallManifest(in: dir),
                  !manifest.finalized else { continue }
            let lastChunkEnd = manifest.chunks.map(\.endMs).max()
            manifest.endedAtMs = max(manifest.startedAtMs, lastChunkEnd ?? nowMs)
            manifest.stopReason = manifest.stopReason ?? "process_interrupted"
            manifest.interrupted = true
            manifest.finalized = true
            try? writeCallManifest(manifest, in: dir)
        }
    }

    // MARK: - Drain Enumeration & Cleanup

    func listPendingScreenFiles() -> [URL] {
        listSortedJSONFiles(in: framesDirectory)
    }

    func listPendingAudioFiles() -> [URL] {
        listSortedJSONFiles(in: audioDirectory)
    }

    func listFinalizedCallDirectories() -> [URL] {
        allCallDirectories().filter { dir in
            guard !activeCallUUIDs.contains(dir.lastPathComponent),
                  let manifest = try? readCallManifest(in: dir) else { return false }
            return manifest.finalized
        }
    }

    func removeScreenFiles(jsonURL: URL, heicFileName: String?) {
        try? FileManager.default.removeItem(at: jsonURL)
        if let heicFileName,
           !heicFileName.contains("/"),
           let safeURL = try? Self.safeChildURL(base: framesDirectory, relative: heicFileName) {
            try? FileManager.default.removeItem(at: safeURL)
        }
    }

    func removeAudioFiles(jsonURL: URL, audioFileName: String) {
        try? FileManager.default.removeItem(at: jsonURL)
        if !audioFileName.contains("/"),
           let safeURL = try? Self.safeChildURL(base: audioDirectory, relative: audioFileName) {
            try? FileManager.default.removeItem(at: safeURL)
        }
    }

    func removeCallDirectory(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    func cleanupOrphanHeicFiles(olderThanSeconds: TimeInterval = 60, now: Date = Date()) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: framesDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let jsonStems = Set(
            items
                .filter { $0.pathExtension == "json" }
                .map { $0.deletingPathExtension().lastPathComponent }
        )
        for item in items where item.pathExtension == "heic" {
            let stem = item.deletingPathExtension().lastPathComponent
            guard !jsonStems.contains(stem) else { continue }
            if let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
               now.timeIntervalSince(mtime) >= olderThanSeconds {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    static func isSafeSingleComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != ".." else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
                || scalar == "_"
        }
    }

    static func safeChildURL(base: URL, relative: String) throws -> URL {
        guard !relative.isEmpty,
              !relative.hasPrefix("/"),
              !relative.hasPrefix("~"),
              !relative.contains("\0"),
              !relative.contains("\\") else {
            throw OverflowSpoolError.unsafePath
        }
        let segments = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw OverflowSpoolError.unsafePath
        }
        let candidate = base.appendingPathComponent(relative)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw OverflowSpoolError.unsafePath
        }
        let baseResolved = base.resolvingSymlinksInPath().standardizedFileURL
        let candidateResolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let baseComponents = baseResolved.pathComponents
        let candidateComponents = candidateResolved.pathComponents
        guard candidateComponents.count > baseComponents.count,
              Array(candidateComponents.prefix(baseComponents.count)) == baseComponents else {
            throw OverflowSpoolError.unsafePath
        }
        return candidateResolved
    }

    func callDirectory(for spoolCallUUID: String) throws -> URL {
        guard Self.isSafeSingleComponent(spoolCallUUID) else {
            throw OverflowSpoolError.unsafePath
        }
        return try Self.safeChildURL(base: callsDirectory, relative: spoolCallUUID)
    }

    func readCallManifest(in callDir: URL) throws -> SpooledCallManifest {
        let url = callDir.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SpooledCallManifest.self, from: data)
    }

    private func writeCallManifest(_ manifest: SpooledCallManifest, in callDir: URL) throws {
        let url = callDir.appendingPathComponent("manifest.json")
        try Self.writeAtomically(try JSONEncoder().encode(manifest), to: url)
    }

    private func allCallDirectories() -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: callsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }
        return items.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func listSortedJSONFiles(in dir: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else { return [] }
        return items
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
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
            attributes: [.posixPermissions: 0o600]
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

actor OverflowCallSession {
    let spoolCallUUID: String
    let startedAtMs: Int64
    let ownerBundleID: String?
    let ownerAppName: String?
    let recordingMode: CallRecordingMode
    private let spool: OverflowSpoolStore
    private let maxChunkBytes = 160_000 * 2
    private var accepting = true
    private var meResampler: CallPCM16Resampler?
    private var meInputRate: Double?
    private var systemResampler: CallPCM16Resampler?
    private var systemInputRate: Double?
    private var meBuffer = Data()
    private var systemBuffer = Data()
    private var meSampleCursor: Int64 = 0
    private var systemSampleCursor: Int64 = 0
    private var meSequence = 0
    private var systemSequence = 0
    private var meChunkStartMs: Int64?
    private var systemChunkStartMs: Int64?
    private var meLastMs: Int64?
    private var systemLastMs: Int64?

    init(
        spool: OverflowSpoolStore,
        spoolCallUUID: String = UUID().uuidString,
        idempotencyKey: String,
        startedAtMs: Int64,
        ownerBundleID: String?,
        ownerAppName: String?,
        recordingMode: CallRecordingMode,
        meRequested: Bool,
        systemRequested: Bool
    ) async throws {
        self.spool = spool
        self.spoolCallUUID = spoolCallUUID
        self.startedAtMs = startedAtMs
        self.ownerBundleID = ownerBundleID
        self.ownerAppName = ownerAppName
        self.recordingMode = recordingMode
        _ = try await spool.beginSpooledCall(
            spoolCallUUID: spoolCallUUID,
            idempotencyKey: idempotencyKey,
            startedAtMs: startedAtMs,
            ownerBundleID: ownerBundleID,
            ownerAppName: ownerAppName,
            recordingMode: recordingMode,
            meRequested: meRequested,
            systemRequested: systemRequested
        )
    }

    func consume(_ frame: AudioFrame) async -> Bool {
        guard accepting else { return false }
        let tsMs = Int64((frame.timing.capturedAt.timeIntervalSince1970 * 1_000).rounded())
        switch frame.timing.source {
        case .me:
            if meResampler == nil || meInputRate != frame.timing.captureSampleRate {
                meInputRate = frame.timing.captureSampleRate
                meResampler = CallPCM16Resampler(
                    inputSampleRate: frame.timing.captureSampleRate,
                    outputSampleRate: 16_000
                )
            }
            guard var resampler = meResampler else { return false }
            let pcm = resampler.append(frame.samples)
            meResampler = resampler
            if meChunkStartMs == nil { meChunkStartMs = tsMs }
            meLastMs = tsMs
            if !pcm.isEmpty {
                meBuffer.append(pcm)
                if meBuffer.count >= maxChunkBytes {
                    await flushBuffer(source: .me, force: false)
                }
            }
            return true

        case .system:
            if systemResampler == nil || systemInputRate != frame.timing.captureSampleRate {
                systemInputRate = frame.timing.captureSampleRate
                systemResampler = CallPCM16Resampler(
                    inputSampleRate: frame.timing.captureSampleRate,
                    outputSampleRate: 16_000
                )
            }
            guard var resampler = systemResampler else { return false }
            let pcm = resampler.append(frame.samples)
            systemResampler = resampler
            if systemChunkStartMs == nil { systemChunkStartMs = tsMs }
            systemLastMs = tsMs
            if !pcm.isEmpty {
                systemBuffer.append(pcm)
                if systemBuffer.count >= maxChunkBytes {
                    await flushBuffer(source: .system, force: false)
                }
            }
            return true
        }
    }

    func finish(
        endedAtMs: Int64,
        stopReason: String?,
        interrupted: Bool = false
    ) async throws -> SpooledCallManifest {
        accepting = false
        if var resampler = meResampler {
            let tail = resampler.finish()
            meResampler = resampler
            meBuffer.append(tail)
        }
        if var resampler = systemResampler {
            let tail = resampler.finish()
            systemResampler = resampler
            systemBuffer.append(tail)
        }
        await flushBuffer(source: .me, force: true)
        await flushBuffer(source: .system, force: true)
        return try await spool.finalizeSpooledCall(
            spoolCallUUID: spoolCallUUID,
            endedAtMs: endedAtMs,
            stopReason: stopReason,
            interrupted: interrupted
        )
    }

    private func flushBuffer(source: CallAudioSource, force: Bool) async {
        switch source {
        case .me:
            while meBuffer.count >= maxChunkBytes || (force && !meBuffer.isEmpty) {
                let count = min(meBuffer.count, maxChunkBytes)
                let slice = Data(meBuffer.prefix(count))
                let samples = Int64(slice.count / 2)
                let startSample = meSampleCursor
                let endSample = startSample + samples
                let startMs = meChunkStartMs ?? startedAtMs
                let durationMs = Int64((Double(samples) / 16_000.0 * 1_000.0).rounded())
                let endMs = max(startMs, meLastMs ?? (startMs + durationMs))
                do {
                    _ = try await spool.appendSpooledCallChunk(
                        spoolCallUUID: spoolCallUUID,
                        source: .me,
                        epoch: 0,
                        sequence: meSequence,
                        sampleRate: 16_000,
                        startSample: startSample,
                        endSample: endSample,
                        startMs: startMs,
                        endMs: endMs,
                        pcm16LEData: slice
                    )
                    meBuffer.removeFirst(count)
                    meSampleCursor = endSample
                    meSequence += 1
                    meChunkStartMs = endMs
                } catch {
                    Log.audio.error(
                        "overflow_call_chunk_write_failed source=me error=\(String(describing: error), privacy: .public)"
                    )
                    if force || meBuffer.count > maxChunkBytes * 3 {
                        meBuffer.removeFirst(count)
                        meSampleCursor = endSample
                        meChunkStartMs = endMs
                        try? await spool.recordSpooledCallGap(
                            spoolCallUUID: spoolCallUUID,
                            gap: SpooledCallGap(
                                source: .me,
                                startMs: startMs,
                                endMs: endMs,
                                reason: "overflow_spool_write_failed"
                            )
                        )
                    } else {
                        break
                    }
                }
            }

        case .system:
            while systemBuffer.count >= maxChunkBytes || (force && !systemBuffer.isEmpty) {
                let count = min(systemBuffer.count, maxChunkBytes)
                let slice = Data(systemBuffer.prefix(count))
                let samples = Int64(slice.count / 2)
                let startSample = systemSampleCursor
                let endSample = startSample + samples
                let startMs = systemChunkStartMs ?? startedAtMs
                let durationMs = Int64((Double(samples) / 16_000.0 * 1_000.0).rounded())
                let endMs = max(startMs, systemLastMs ?? (startMs + durationMs))
                do {
                    _ = try await spool.appendSpooledCallChunk(
                        spoolCallUUID: spoolCallUUID,
                        source: .system,
                        epoch: 0,
                        sequence: systemSequence,
                        sampleRate: 16_000,
                        startSample: startSample,
                        endSample: endSample,
                        startMs: startMs,
                        endMs: endMs,
                        pcm16LEData: slice
                    )
                    systemBuffer.removeFirst(count)
                    systemSampleCursor = endSample
                    systemSequence += 1
                    systemChunkStartMs = endMs
                } catch {
                    Log.audio.error(
                        "overflow_call_chunk_write_failed source=system error=\(String(describing: error), privacy: .public)"
                    )
                    if force || systemBuffer.count > maxChunkBytes * 3 {
                        systemBuffer.removeFirst(count)
                        systemSampleCursor = endSample
                        systemChunkStartMs = endMs
                        try? await spool.recordSpooledCallGap(
                            spoolCallUUID: spoolCallUUID,
                            gap: SpooledCallGap(
                                source: .system,
                                startMs: startMs,
                                endMs: endMs,
                                reason: "overflow_spool_write_failed"
                            )
                        )
                    } else {
                        break
                    }
                }
            }
        }
    }
}

