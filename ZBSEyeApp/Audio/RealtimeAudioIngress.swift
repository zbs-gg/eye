import Foundation
import CoreAudio
import CEyeAudio

/// Only the C producer touches the hardware callback. This worker owns all
/// allocation, Swift/AsyncStream work, timing conversion and gap bookkeeping.
final class RealtimeAudioIngress: @unchecked Sendable {
    let ring: OpaquePointer
    let publisher: AudioIngressPublisher
    private let sampleRate: Double
    private let provenance: AudioFrameTimingProvenance
    private let queue = DispatchQueue(label: "gg.zbs.eye.audio-delivery", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private var droppedFrames: UInt64 = 0
    private var lastEndNs: Int64?
    private var finished = false
    private var lastProgress = ContinuousClock.now
    private var stallReported = false

    init(publisher: AudioIngressPublisher, sampleRate: Double,
         provenance: AudioFrameTimingProvenance) throws {
        guard let ring = EyeAudioRingCreate(256, 8192) else {
            throw AudioEngineError.engineStartFailed("Could not allocate audio capture buffers.")
        }
        self.ring = ring
        self.publisher = publisher
        self.sampleRate = sampleRate
        self.provenance = provenance
    }

    deinit {
        timer?.cancel()
        EyeAudioRingDestroy(ring)
        scratch.deallocate()
    }

    func start(onStall: @escaping @Sendable () -> Void) {
        queue.sync {
            guard timer == nil, !finished else { return }
            lastProgress = .now
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                drain()
                if !stallReported, lastProgress.duration(to: .now) > .seconds(3) {
                    stallReported = true
                    onStall()
                }
            }
            self.timer = timer
            timer.resume()
        }
    }

    /// Close producer admission first. The ring remains owned until the caller
    /// has physically disposed its queue/IOProc, even when that disposal fails.
    func finish() {
        EyeAudioRingClose(ring)
        queue.sync {
            guard !finished else { return }
            timer?.cancel(); timer = nil
            drain()
            recordLoss(total: EyeAudioRingDroppedFrames(ring), endingAt: nil)
            publisher.finish()
            finished = true
        }
    }

    private func drain() {
        var packet = EyeAudioPacket()
        // Bound each worker slice too; a busy producer cannot monopolize it.
        for _ in 0..<256 {
            guard EyeAudioRingRead(ring, scratch, 8192, &packet) else { break }
            let callbackNs = Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()))
            let validHost = packet.timestampFlags & AudioTimeStampFlags.hostTimeValid.rawValue != 0
            let hostNs = validHost ? Int64(AudioConvertHostTimeToNanos(packet.hostTime)) : callbackNs
            recordLoss(total: packet.droppedFrames, endingAt: hostNs)
            let samples = Array(UnsafeBufferPointer(start: scratch, count: Int(packet.frames)))
            let squareSum = samples.reduce(Float(0)) { $0 + $1 * $1 }
            let sampleTime = packet.sampleTime
            _ = publisher.yield(
                samples: samples, rms: sqrt(squareSum / Float(packet.frames)), captureSampleRate: sampleRate,
                sourceSampleTime: packet.timestampFlags & AudioTimeStampFlags.sampleTimeValid.rawValue != 0
                    && sampleTime.isFinite && abs(sampleTime) < Double(Int64.max) ? Int64(sampleTime) : nil,
                normalizedHostTimeNs: hostNs,
                capturedAt: AudioHostClockWallMapper.date(for: hostNs, callbackHostTimeNs: callbackNs, callbackWallDate: Date()),
                provenance: validHost ? provenance : .callbackFallback
            )
            lastEndNs = hostNs + Int64(Double(packet.frames) / sampleRate * 1_000_000_000)
            lastProgress = .now
        }
    }

    private func recordLoss(total: UInt64, endingAt: Int64?) {
        guard total > droppedFrames else { return }
        let duration = max(1, Int64(Double(total - droppedFrames) / sampleRate * 1_000_000_000))
        let end = endingAt ?? ((lastEndNs ?? Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()))) + duration)
        publisher.recordHardwareGap(startHostTimeNs: end - duration, endHostTimeNs: end,
            callbackHostTimeNs: Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())))
        droppedFrames = total
    }
}
