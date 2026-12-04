import Foundation

enum AudioIngressRejectionReason: Sendable, Equatable {
    case terminated
}

enum AudioIngressYieldResult: Sendable, Equatable {
    case accepted(sequence: Int64, droppedGap: AudioIngressGap?)
    case rejected(sequence: Int64, reason: AudioIngressRejectionReason)
}

/// The only work capture callbacks do after producing mono samples: assign an
/// ingress sequence and yield into a bounded stream. The lock protects the
/// sequence/accepted-watermark snapshot; no actor hop, Task, logging, DB, or IO
/// occurs on the hardware callback.
final class AudioIngressPublisher: @unchecked Sendable {
    let stream: AsyncStream<AudioFrame>

    private let continuation: AsyncStream<AudioFrame>.Continuation
    private let source: CallAudioSource
    private let epoch: Int
    private let lock = NSLock()
    private var nextSequence: Int64 = 0
    private var latestAccepted: Int64?
    private var pendingGaps: [AudioIngressGap] = []
    private var finished = false

    init(
        source: CallAudioSource,
        epoch: Int,
        capacity: Int = 64,
        initialSequence: Int64 = 0
    ) {
        self.source = source
        self.epoch = epoch
        nextSequence = initialSequence
        pendingGaps.reserveCapacity(16)
        let pair = AsyncStream.makeStream(
            of: AudioFrame.self,
            bufferingPolicy: .bufferingNewest(max(1, capacity))
        )
        stream = pair.stream
        continuation = pair.continuation
    }

    var latestAcceptedIngressSequence: Int64? {
        lock.withLock { latestAccepted }
    }

    var nextAttemptedIngressSequence: Int64 {
        lock.withLock { nextSequence }
    }

    func drainGaps() -> [AudioIngressGap] {
        lock.withLock {
            let result = pendingGaps
            pendingGaps.removeAll(keepingCapacity: true)
            return result
        }
    }

    /// Called by the delivery worker, never from the hardware callback.
    func recordHardwareGap(startHostTimeNs: Int64, endHostTimeNs: Int64, callbackHostTimeNs callbackNs: Int64) {
        let now = Date()
        let start = AudioHostClockWallMapper.date(for: startHostTimeNs,
            callbackHostTimeNs: callbackNs, callbackWallDate: now)
        let end = AudioHostClockWallMapper.date(for: endHostTimeNs,
            callbackHostTimeNs: callbackNs, callbackWallDate: now)
        lock.withLock {
            guard !finished else { return }
            let sequence = nextSequence
            nextSequence += 1
            record(AudioIngressGap(source: source, epoch: epoch,
                firstIngressSequence: sequence, lastIngressSequence: sequence,
                reason: .consumerOverflow, startHostTimeNs: startHostTimeNs,
                endHostTimeNs: endHostTimeNs,
                startMs: Int64(start.timeIntervalSince1970 * 1_000),
                endMs: Int64(end.timeIntervalSince1970 * 1_000)))
        }
    }

    @discardableResult
    func yield(
        samples: [Float],
        rms: Float,
        captureSampleRate: Double,
        sourceSampleTime: Int64?,
        normalizedHostTimeNs: Int64,
        capturedAt: Date,
        provenance: AudioFrameTimingProvenance
    ) -> AudioIngressYieldResult {
        lock.withLock {
            let sequence = nextSequence
            nextSequence += 1
            guard !finished else {
                return .rejected(sequence: sequence, reason: .terminated)
            }
            let frame = AudioFrame(
                samples: samples,
                rms: rms,
                timing: AudioFrameTiming(
                    source: source,
                    epoch: epoch,
                    ingressSequence: sequence,
                    normalizedHostTimeNs: normalizedHostTimeNs,
                    sourceSampleTime: sourceSampleTime,
                    captureSampleRate: captureSampleRate,
                    frameCount: samples.count,
                    capturedAt: capturedAt,
                    provenance: provenance
                )
            )
            switch continuation.yield(frame) {
            case .enqueued:
                latestAccepted = sequence
                return .accepted(sequence: sequence, droppedGap: nil)
            case .dropped(let evicted):
                latestAccepted = sequence
                let evictedSequence = evicted.timing.ingressSequence
                let durationNs = Int64(
                    (Double(evicted.timing.frameCount)
                        / evicted.timing.captureSampleRate * 1_000_000_000).rounded()
                )
                let startMs = Int64(
                    (evicted.timing.capturedAt.timeIntervalSince1970 * 1_000).rounded()
                )
                let endMs = max(
                    startMs + 1,
                    startMs + Int64((Double(durationNs) / 1_000_000).rounded())
                )
                let gap = AudioIngressGap(
                    source: source,
                    epoch: epoch,
                    firstIngressSequence: evictedSequence,
                    lastIngressSequence: evictedSequence,
                    reason: .consumerOverflow,
                    startHostTimeNs: evicted.timing.normalizedHostTimeNs,
                    endHostTimeNs: evicted.timing.normalizedHostTimeNs + max(1, durationNs),
                    startMs: startMs,
                    endMs: endMs
                )
                record(gap)
                return .accepted(
                    sequence: sequence,
                    droppedGap: gap
                )
            case .terminated:
                finished = true
                return .rejected(sequence: sequence, reason: .terminated)
            @unknown default:
                finished = true
                return .rejected(sequence: sequence, reason: .terminated)
            }
        }
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            continuation.finish()
        }
    }


    private func record(_ gap: AudioIngressGap) {
        if let last = pendingGaps.last,
           last.reason == gap.reason,
           last.lastIngressSequence + 1 == gap.firstIngressSequence {
            pendingGaps[pendingGaps.count - 1] = AudioIngressGap(
                source: source,
                epoch: epoch,
                firstIngressSequence: last.firstIngressSequence,
                lastIngressSequence: gap.lastIngressSequence,
                reason: gap.reason,
                startHostTimeNs: [last.startHostTimeNs, gap.startHostTimeNs].compactMap { $0 }.min(),
                endHostTimeNs: [last.endHostTimeNs, gap.endHostTimeNs].compactMap { $0 }.max(),
                startMs: [last.startMs, gap.startMs].compactMap { $0 }.min(),
                endMs: [last.endMs, gap.endMs].compactMap { $0 }.max()
            )
            return
        }
        if pendingGaps.count < 16 {
            pendingGaps.append(gap)
            return
        }
        let first = pendingGaps.first?.firstIngressSequence ?? gap.firstIngressSequence
        let collapsed = pendingGaps + [gap]
        pendingGaps = [
            AudioIngressGap(
                source: source,
                epoch: epoch,
                firstIngressSequence: first,
                lastIngressSequence: gap.lastIngressSequence,
                reason: .telemetryOverflow,
                startHostTimeNs: collapsed.compactMap(\.startHostTimeNs).min(),
                endHostTimeNs: collapsed.compactMap(\.endHostTimeNs).max(),
                startMs: collapsed.compactMap(\.startMs).min(),
                endMs: collapsed.compactMap(\.endMs).max()
            )
        ]
    }
}

/// Streaming windowed-sinc converter. The low-pass cutoff follows the lower
/// Nyquist limit; retaining past and future input makes chunk boundaries inert.
struct CallPCM16Resampler: Sendable {
    private let inputStep: Double
    private let radius: Int
    private let kernels: [[Float]]
    private var pending: [Float] = []
    private var pendingBase: Int64 = 0
    private var outputCount: Int64 = 0
    private var isFinished = false
    private static let phases = 256

    init(inputSampleRate: Double, outputSampleRate: Double) {
        let valid = inputSampleRate.isFinite && outputSampleRate.isFinite
            && inputSampleRate > 0 && outputSampleRate > 0
        inputStep = valid ? inputSampleRate / outputSampleRate : 0
        radius = valid && inputSampleRate != outputSampleRate ? 64 : 0
        if radius == 0 {
            kernels = [[1]]
        } else {
            let cutoff = 0.47 * min(1, outputSampleRate / inputSampleRate)
            let r = radius
            kernels = (0..<Self.phases).map { phase in
                let fraction = Double(phase) / Double(Self.phases)
                var weights = (-r...r).map { offset -> Float in
                    let distance = Double(offset) - fraction
                    let x = 2 * cutoff * distance
                    let sinc = abs(x) < 1e-12 ? 1 : sin(.pi * x) / (.pi * x)
                    let u = distance / Double(r)
                    let window = abs(u) > 1 ? 0 : 0.42 + 0.5 * cos(.pi * u) + 0.08 * cos(2 * .pi * u)
                    return Float(2 * cutoff * sinc * window)
                }
                let sum = weights.reduce(0, +)
                for i in weights.indices { weights[i] /= sum }
                return weights
            }
        }
    }

    mutating func append(_ samples: [Float]) -> Data {
        guard !isFinished, inputStep > 0, !samples.isEmpty else { return Data() }
        pending.append(contentsOf: samples)
        return emit(final: false)
    }

    mutating func finish() -> Data {
        guard !isFinished else { return Data() }
        isFinished = true
        let result = emit(final: true)
        pending.removeAll()
        return result
    }

    private mutating func emit(final: Bool) -> Data {
        guard inputStep > 0 else { return Data() }
        let end = pendingBase + Int64(pending.count)
        var output = Data()
        while Double(outputCount) * inputStep < Double(end) {
            let position = Double(outputCount) * inputStep
            let center = Int64(floor(position))
            if !final && center + Int64(radius) >= end { break }
            let phase = min(Self.phases - 1, Int((position - floor(position)) * Double(Self.phases)))
            let weights = kernels[radius == 0 ? 0 : phase]
            var sample: Float = 0
            for i in weights.indices {
                let index = center + Int64(i - radius) - pendingBase
                // Zero extension only at the true stream boundaries.
                if index >= 0 && index < pending.count {
                    sample += pending[Int(index)] * weights[i]
                }
            }
            let clamped = sample.isFinite ? min(1, max(-1, sample)) : 0
            var pcm = (clamped <= -1 ? Int16.min : Int16((clamped * Float(Int16.max)).rounded())).littleEndian
            withUnsafeBytes(of: &pcm) { output.append(contentsOf: $0) }
            outputCount += 1
        }
        let keepFrom = Int64(floor(Double(outputCount) * inputStep)) - Int64(radius)
        let removable = min(pending.count, max(0, Int(keepFrom - pendingBase)))
        if removable > 0 {
            pending.removeFirst(removable)
            pendingBase += Int64(removable)
        }
        return output
    }
}
