import AVFoundation
import Foundation
import Observation

struct CallPlaybackChunk: Sendable, Equatable {
    let relativePath: String
    let startSample: Int64
    let endSample: Int64
    let bytes: Int64
}

/// The transport and exports use the same original-Call clock and bounded PCM reader.
/// Every asynchronous load/callback is fenced so Stop or a new selection cannot resurrect audio.
@MainActor @Observable
final class CallPlaybackStore {
    private(set) var isPlaying = false
    private(set) var isPreparing = false
    private(set) var positionSeconds: Double = 0
    private(set) var errorMessage: String?
    private(set) var conversationSource: CallConversationSource = .combined
    private(set) var rate: Float = 1
    var source: CallAudioSource? {
        conversationSource == .microphone ? .me : conversationSource == .system ? .system : nil
    }

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored private let timePitch = AVAudioUnitTimePitch()
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var reader: CallConversationAudioReader?
    @ObservationIgnored private var nextSample: Int64 = 0
    @ObservationIgnored private var endSample: Int64 = 0
    @ObservationIgnored private var baseSeconds: Double = 0
    @ObservationIgnored private var activeCallID: Int64?

    func play(callID: Int64, source: CallConversationSource, startSeconds: Double,
              endSeconds: Double, service: CallEvidenceQueryService, mediaRoot: URL) {
        stop()
        guard startSeconds.isFinite, endSeconds.isFinite, endSeconds > startSeconds else { return }
        let fence = generation
        isPreparing = true
        errorMessage = nil
        conversationSource = source
        activeCallID = callID
        positionSeconds = max(0, startSeconds)
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await service.conversationAudio(callID: callID)
                try Task.checkCancellation()
                guard self.generation == fence else { return }
                guard min(endSeconds, snapshot.durationSeconds) > max(0, startSeconds) else {
                    throw CallConversationAudioError.invalidRange
                }
                let range = max(0, startSeconds)...min(endSeconds, snapshot.durationSeconds)
                let reader = CallConversationAudioReader(snapshot: snapshot, root: try SecureCallSpoolRoot(root: mediaRoot))
                guard range.upperBound > range.lowerBound, reader.hasAudio(in: range, source: source) else {
                    throw CallConversationAudioError.noAudio
                }
                self.reader = reader
                self.baseSeconds = range.lowerBound
                self.nextSample = Int64(range.lowerBound * 16_000)
                self.endSample = Int64(range.upperBound * 16_000)
                try self.startEngine()
                try await self.scheduleNext(fence: fence)
                guard self.generation == fence, !Task.isCancelled else { return }
                self.isPreparing = false
                self.isPlaying = true
                self.player.play()
                self.trackProgress(fence: fence)
            } catch {
                guard self.generation == fence else { return }
                self.stop()
                if !(error is CancellationError) { self.errorMessage = error.localizedDescription }
            }
        }
    }

    func toggleConversation(callID: Int64, source: CallConversationSource,
                            range: ClosedRange<Double>, service: CallEvidenceQueryService, mediaRoot: URL) {
        if isPreparing { stop(); return }
        if activeCallID == callID, isPlaying {
            updatePosition()
            player.pause()
            isPlaying = false
            return
        }
        if activeCallID == callID, conversationSource == source, let reader,
           abs(Double(endSample) / 16_000 - min(range.upperBound, reader.snapshot.durationSeconds)) < 0.001 {
            player.play()
            isPlaying = true
        } else {
            let start = range.contains(positionSeconds) && positionSeconds < range.upperBound
                ? positionSeconds : range.lowerBound
            play(callID: callID, source: source, startSeconds: start,
                 endSeconds: range.upperBound, service: service, mediaRoot: mediaRoot)
        }
    }

    func seek(to seconds: Double, callID: Int64, source: CallConversationSource,
              range: ClosedRange<Double>, service: CallEvidenceQueryService, mediaRoot: URL,
              startPlaying: Bool = false) {
        let resume = isPlaying || startPlaying
        stop()
        positionSeconds = min(range.upperBound, max(range.lowerBound, seconds))
        if resume, positionSeconds < range.upperBound {
            play(callID: callID, source: source, startSeconds: positionSeconds,
                 endSeconds: range.upperBound, service: service, mediaRoot: mediaRoot)
        }
    }

    func setRate(_ newRate: Float) {
        rate = min(2, max(0.5, newRate))
        timePitch.rate = rate
    }

    func toggle(callID: Int64, source: CallAudioSource, service: CallEvidenceQueryService, mediaRoot: URL) {
        let mode: CallConversationSource = source == .me ? .microphone : .system
        toggleConversation(callID: callID, source: mode, range: 0...Double.greatestFiniteMagnitude,
                           service: service, mediaRoot: mediaRoot)
    }

    func playRange(callID: Int64, source: CallAudioSource, startSeconds: Double, endSeconds: Double,
                   service: CallEvidenceQueryService, mediaRoot: URL) {
        play(callID: callID, source: source == .me ? .microphone : .system,
             startSeconds: startSeconds, endSeconds: endSeconds, service: service, mediaRoot: mediaRoot)
    }

    func stop() {
        generation &+= 1
        loadTask?.cancel(); loadTask = nil
        progressTask?.cancel(); progressTask = nil
        player.stop()
        engine.stop()
        reader = nil
        activeCallID = nil
        isPlaying = false
        isPreparing = false
    }

    private func startEngine() throws {
        if !engine.attachedNodes.contains(player) { engine.attach(player) }
        if !engine.attachedNodes.contains(timePitch) { engine.attach(timePitch) }
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(timePitch)
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        timePitch.rate = rate
        engine.prepare()
        try engine.start()
    }

    private func scheduleNext(fence: UInt64) async throws {
        guard generation == fence, let reader, nextSample < endSample else { return }
        let start = nextSample
        let count = Int(min(Int64(CallConversationAudioReader.maximumBlockSamples), endSample - start))
        nextSample += Int64(count)
        let last = nextSample == endSample
        let mode = conversationSource
        let data = try await Task.detached(priority: .userInitiated) {
            try reader.read(startSample: start, count: count, source: mode)
        }.value
        guard generation == fence, !Task.isCancelled else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?.pointee else { throw CallConversationAudioError.invalidPCM }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                channel[i] = Float(Int16(bitPattern: UInt16(bytes[i * 2]) | UInt16(bytes[i * 2 + 1]) << 8)) / 32_768
            }
        }
        player.scheduleBuffer(buffer, completionCallbackType: last ? .dataPlayedBack : .dataConsumed) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == fence else { return }
                if last {
                    self.positionSeconds = Double(self.endSample) / 16_000
                    self.stop()
                } else {
                    do { try await self.scheduleNext(fence: fence) }
                    catch {
                        guard self.generation == fence else { return }
                        self.stop()
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func trackProgress(fence: UInt64) {
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.generation == fence, !Task.isCancelled else { return }
                if self.isPlaying { self.updatePosition() }
            }
        }
    }

    private func updatePosition() {
        guard let renderTime = player.lastRenderTime, let time = player.playerTime(forNodeTime: renderTime) else { return }
        positionSeconds = min(Double(endSample) / 16_000, baseSeconds + Double(time.sampleTime) / time.sampleRate)
    }
}
