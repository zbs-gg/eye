import Foundation

/// Bounded installed-binary qualification of the real engines. No database,
/// recordings, transcription, playback, or settings writes; prints metrics only.
@MainActor
enum AudioCaptureProbe {
    static let flag = "--audio-capture-probe"

    private struct Metrics: Codable {
        var buffers = 0
        var frames = 0
        var peak: Float = 0
        var sampleRate: Double = 0
        var nonzeroBuffers = 0
        var largestTimestampGapMs: Double = 0
        var lastEndNs: Int64?
        mutating func consume(_ frame: AudioFrame) {
            buffers += 1; frames += frame.samples.count
            sampleRate = frame.timing.captureSampleRate
            let value = frame.samples.reduce(Float(0)) { max($0, abs($1)) }
            peak = max(peak, value)
            if value > 0.000_01 { nonzeroBuffers += 1 }
            let start = frame.timing.normalizedHostTimeNs
            if let lastEndNs { largestTimestampGapMs = max(largestTimestampGapMs, Double(start - lastEndNs) / 1_000_000) }
            lastEndNs = start + Int64(Double(frame.samples.count) / sampleRate * 1_000_000_000)
        }
    }
    private struct Report: Codable {
        let microphoneUID: String?
        let speakerUID: String?
        let systemTapMode: String
        let microphone: Metrics
        let system: Metrics
        let microphoneGaps: Int
        let systemGaps: Int
        let microphoneStopped: Bool
        let systemStopped: Bool
        let errors: [String]
    }

    private static func argumentValue(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        let raw = args[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    static func run() async -> Int32 {
        if let root = try? StorageLocation.requireAvailableDataRoot(),
           CallAudioHelperStateStore(dataRoot: root).hasActiveDescriptor {
            print("{\"error\":\"active_call_owns_audio\"}")
            return 2
        }
        // Independent wall deadline also covers a synchronous OS call that never
        // returns. Process exit releases only this probe's ephemeral resources.
        let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        deadline.schedule(deadline: .now() + 25)
        deadline.setEventHandler {
            FileHandle.standardError.write(Data("Audio probe exceeded 25-second OS deadline.\n".utf8))
            exit(3)
        }
        deadline.resume()
        defer { deadline.cancel() }
        let inputOverride = argumentValue(after: "--input")
        let ownerOverride = argumentValue(after: "--owner")
        let mic = AudioCaptureEngine(
            config: AudioConfig(),
            inputDeviceUID: inputOverride,
            allowBluetoothDefault: inputOverride != nil
        )
        let system = SystemAudioCaptureEngine(
            config: AudioConfig(),
            ownerBundleID: ownerOverride,
            forceOwnerTap: ownerOverride != nil
        )
        var micMetrics = Metrics(), systemMetrics = Metrics()
        var errors: [String] = []
        var micTask: Task<Void, Never>?, systemTask: Task<Void, Never>?
        do {
            let stream = try mic.start()
            micTask = Task { for await frame in stream { micMetrics.consume(frame) } }
        } catch { errors.append("microphone: \(error.localizedDescription)") }
        do {
            let stream = try await system.start()
            systemTask = Task { for await frame in stream { systemMetrics.consume(frame) } }
        } catch { errors.append("system: \(error.localizedDescription)") }
        try? await Task.sleep(for: .seconds(12))
        let micStop = mic.stop()
        let systemStop = await system.stopAndDrain(timeout: .seconds(5))
        await micTask?.value; await systemTask?.value
        let report = Report(microphoneUID: mic.inputDeviceUID,
            speakerUID: UserDefaults.standard.string(forKey: "zbseye.audio.outputDeviceUID"),
            systemTapMode: system.activeTapTarget.descriptionTag,
            microphone: micMetrics, system: systemMetrics,
            microphoneGaps: mic.drainIngressGaps().count, systemGaps: system.drainIngressGaps().count,
            microphoneStopped: micStop.isConfirmedStopped, systemStopped: systemStop.isConfirmedStopped,
            errors: errors)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) { FileHandle.standardOutput.write(data); print("") }
        return errors.isEmpty && micStop.isConfirmedStopped && systemStop.isConfirmedStopped
            && micMetrics.buffers > 0 && systemMetrics.buffers > 0 ? 0 : 1
    }
}
