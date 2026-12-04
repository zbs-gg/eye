import Foundation
import AudioToolbox
import CoreAudio
import CEyeAudio

enum AudioEngineError: LocalizedError {
    case noInputDevice
    case engineStartFailed(String)
    var errorDescription: String? {
        switch self {
        case .noInputDevice: "No audio input device (microphone)."
        case .engineStartFailed(let message): "Failed to start the audio engine: \(message)"
        }
    }
}

/// An input-only AudioQueue, pinned before Start to one attested device UID.
/// It never creates an AVAudioEngine default input/output aggregate. The C
/// callback copies into preallocated storage; Swift runs on the delivery worker.
@MainActor
final class AudioCaptureEngine {
    private let config: AudioConfig
    private var queue: AudioQueueRef?
    private var delivery: RealtimeAudioIngress?
    private var callbackLease: Unmanaged<RealtimeAudioIngress>?
    private var running = false
    private var epoch = -1
    private var nextIngressSequence: Int64 = 0
    private var lastAcceptedIngressSequence: Int64?
    private var completedGaps: [AudioIngressGap] = []
    private let explicitDeviceUID: String?
    private let allowBluetoothDefault: Bool
    private(set) var inputDeviceUID: String?
    var onConfigurationChange: (@Sendable () -> Void)?

    init(
        config: AudioConfig,
        inputDeviceUID: String? = nil,
        allowBluetoothDefault: Bool = false
    ) {
        self.config = config
        self.explicitDeviceUID = inputDeviceUID
        self.allowBluetoothDefault = allowBluetoothDefault
        self.inputDeviceUID = inputDeviceUID
    }

    var latestAcceptedIngressSequence: Int64? {
        delivery?.publisher.latestAcceptedIngressSequence ?? lastAcceptedIngressSequence
    }

    func drainIngressGaps() -> [AudioIngressGap] {
        let result = completedGaps + (delivery?.publisher.drainGaps() ?? [])
        completedGaps.removeAll(keepingCapacity: true)
        return result
    }

    func start() throws -> AsyncStream<AudioFrame> {
        guard !running else { throw AudioEngineError.engineStartFailed("already running") }
        guard stop().isConfirmedStopped else {
            throw AudioEngineError.engineStartFailed("The previous microphone is still stopping.")
        }
        let device = try AudioInputDevices.resolve(
            pinnedUID: explicitDeviceUID,
            allowBluetoothDefault: allowBluetoothDefault
        )
        inputDeviceUID = device.uid
        epoch += 1
        let publisher = AudioIngressPublisher(source: .me, epoch: epoch,
            capacity: config.ingressFrameCapacity, initialSequence: nextIngressSequence)
        let delivery = try RealtimeAudioIngress(publisher: publisher,
            sampleRate: device.sampleRate, provenance: .microphone)
        self.delivery = delivery
        do {
            let status = EyeAudioQueueCreate(delivery.ring, device.sampleRate, device.uid as CFString, &queue)
            if queue != nil { callbackLease = .passRetained(delivery) }
            try check(status, "Create input-only microphone queue")
            guard let queue else { throw AudioEngineError.noInputDevice }
            try check(AudioQueueStart(queue, nil), "Start microphone")
            running = true
            delivery.start { [weak self] in
                Task { @MainActor in
                    guard let self, self.running else { return }
                    _ = self.stop()
                    self.onConfigurationChange?()
                }
            }
            Log.audio.info("microphone_input_only_started rate=\(device.sampleRate, privacy: .public) bluetooth=\(device.isBluetooth, privacy: .public)")
            return publisher.stream
        } catch {
            _ = stop()
            throw error
        }
    }

    /// A failed disposal keeps the exact queue and callback storage for retry.
    @discardableResult
    func stop() -> SystemAudioCaptureTeardownOutcome {
        running = false
        delivery?.finish()
        if let queue {
            let stopStatus = AudioQueueStop(queue, true)
            let disposeStatus = AudioQueueDispose(queue, true)
            guard disposeStatus == noErr else {
                return .failed("microphone_stop=\(stopStatus),dispose=\(disposeStatus)")
            }
            self.queue = nil
            callbackLease?.release(); callbackLease = nil
        }
        guard let delivery else { return .notNeeded }
        let publisher = delivery.publisher
        lastAcceptedIngressSequence = publisher.latestAcceptedIngressSequence ?? lastAcceptedIngressSequence
        nextIngressSequence = publisher.nextAttemptedIngressSequence
        completedGaps.append(contentsOf: publisher.drainGaps())
        self.delivery = nil
        return .stopped
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw AudioEngineError.engineStartFailed("\(operation): Core Audio \(status)")
        }
    }
}
