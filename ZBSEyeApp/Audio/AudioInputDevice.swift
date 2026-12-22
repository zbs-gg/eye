import Foundation
import CoreAudio

struct AudioInputDevice: Sendable, Equatable, Identifiable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
    let isBluetooth: Bool
}

enum AudioInputSelectionPolicy {
    /// Follow the actual external input when unambiguous; deterministically break ties
    /// across multiple active inputs without failing capture. A default Bluetooth input
    /// is never opened for background Timeline audio, while active Calls permit it when
    /// no other input is active (e.g., AirPods calls).
    static func select(
        active: Set<String>,
        defaultUID: String?,
        bluetooth: Set<String>,
        allowBluetoothDefault: Bool = false
    ) -> String? {
        if active.count == 1 { return active.first }
        if active.count > 1 {
            if let defaultUID, active.contains(defaultUID) { return defaultUID }
            if let nonBluetooth = active.filter({ !bluetooth.contains($0) }).sorted().first {
                return nonBluetooth
            }
            return active.sorted().first
        }
        guard let defaultUID else { return nil }
        if !allowBluetoothDefault, bluetooth.contains(defaultUID) { return nil }
        return defaultUID
    }

    /// Resolve an optional user-pinned input UID against live devices, falling back
    /// cleanly to automatic selection if the pinned device (for example a removed
    /// virtual driver like Krisp) is no longer present.
    static func resolveUID(
        pinnedUID: String?,
        availableUIDs: Set<String>,
        active: Set<String>,
        defaultUID: String?,
        bluetooth: Set<String>,
        allowBluetoothDefault: Bool = false
    ) -> (uid: String?, fellBackFromMissingPin: Bool) {
        let trimmedPin = pinnedUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedPin, !trimmedPin.isEmpty {
            if availableUIDs.contains(trimmedPin) {
                return (trimmedPin, false)
            }
            let fallback = select(
                active: active.intersection(availableUIDs),
                defaultUID: defaultUID.flatMap { availableUIDs.contains($0) ? $0 : nil },
                bluetooth: bluetooth,
                allowBluetoothDefault: allowBluetoothDefault
            ) ?? availableUIDs.filter { !bluetooth.contains($0) }.sorted().first
              ?? (allowBluetoothDefault ? availableUIDs.sorted().first : nil)
            return (fallback, true)
        }
        let selected = select(
            active: active.intersection(availableUIDs),
            defaultUID: defaultUID.flatMap { availableUIDs.contains($0) ? $0 : nil },
            bluetooth: bluetooth,
            allowBluetoothDefault: allowBluetoothDefault
        )
        return (selected, false)
    }

    /// Whether a CoreAudio input-running process should contribute its input device
    /// to automatic microphone selection. Excludes Eye itself, Krisp's relay leg
    /// (so Krisp's physical mic capture doesn't compete with the calling app's
    /// virtual Krisp Microphone), user-excluded apps (fail-closed across the Apple
    /// conferencing family), and macOS system daemons — while preserving Safari/WebKit,
    /// FaceTime, Phone, and two-sided `avconferenced` call processes.
    static func isEligibleActiveInputProcess(
        bundleID: String,
        excluded: Set<String>,
        outputActive: Bool = true
    ) -> Bool {
        guard bundleID != "gg.zbs.eye", !bundleID.hasPrefix("gg.zbs.eye."),
              bundleID != "ai.krisp.krispMac", !bundleID.hasPrefix("ai.krisp.krispMac."),
              !AppleConferencingAudioPolicy.isExcluded(
                  ownerBundleID: bundleID,
                  excludedBundleIDs: excluded
              ) else {
            return false
        }
        if bundleID.hasPrefix("com.apple.") {
            return bundleID == "com.apple.Safari"
                || bundleID.hasPrefix("com.apple.WebKit.")
                || bundleID == AppleConferencingAudioPolicy.faceTimeBundleID
                || bundleID == AppleConferencingAudioPolicy.phoneBundleID
                || (bundleID == AppleConferencingAudioPolicy.daemonBundleID && outputActive)
        }
        return true
    }

    /// A pinned virtual output device (such as KrispAudioDeviceSpeaker) is only safe for a
    /// device-scoped process tap when it is alive AND currently active (either macOS's default
    /// output device or actively running audio somewhere). Otherwise a stale virtual driver left
    /// installed on the Mac would record 100% silence while real audio plays on AirPods/speakers.
    static func shouldUsePinnedOutputDevice(
        pinnedUID: String?,
        defaultOutputUID: String?,
        isAlive: Bool,
        isRunningSomewhere: Bool
    ) -> Bool {
        guard let pinned = pinnedUID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pinned.isEmpty,
              isAlive else {
            return false
        }
        return pinned == defaultOutputUID || isRunningSomewhere
    }
}

enum AudioInputDevices {
    static let preferredInputDeviceUIDKey = "zbseye.audio.inputDeviceUID"
    static let preferredOutputDeviceUIDKey = "zbseye.audio.outputDeviceUID"

    static func listAvailableInputs() -> [AudioInputDevice] {
        ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            .compactMap(device)
            .sorted {
                if $0.name.localizedCaseInsensitiveCompare($1.name) != .orderedSame {
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                return $0.uid < $1.uid
            }
    }

    static func hasAliveOutputDevice(uid: String) -> Bool {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for id in ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            guard uint(id, kAudioDevicePropertyDeviceIsAlive) == 1,
                  !ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty,
                  let candidateUID = string(id, kAudioDevicePropertyDeviceUID) else { continue }
            if candidateUID == trimmed { return true }
        }
        return false
    }

    static func shouldUsePinnedOutputDevice(uid: String) -> Bool {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let defaultOutputID = uint(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        let defaultOutputUID = defaultOutputID.flatMap { string(AudioObjectID($0), kAudioDevicePropertyDeviceUID) }
        for id in ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            guard uint(id, kAudioDevicePropertyDeviceIsAlive) == 1,
                  !ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty,
                  let candidateUID = string(id, kAudioDevicePropertyDeviceUID),
                  candidateUID == trimmed else { continue }
            let isRunning = uint(id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
            return AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
                pinnedUID: trimmed,
                defaultOutputUID: defaultOutputUID,
                isAlive: true,
                isRunningSomewhere: isRunning
            )
        }
        return false
    }

    static func resolve(
        pinnedUID: String? = nil,
        allowBluetoothDefault: Bool = false
    ) throws -> AudioInputDevice {
        let devices = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            .compactMap(device)
        let configuredPin = pinnedUID ?? UserDefaults.standard.string(forKey: preferredInputDeviceUIDKey)
        let excluded = Set(UserDefaults.standard.stringArray(forKey: "zbseye.audio.autoCallExcludedApps") ?? [])
        var active = Set<String>()
        for process in ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard uint(process, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
            let bundle = string(process, kAudioProcessPropertyBundleID) ?? ""
            let outputActive = bundle == AppleConferencingAudioPolicy.daemonBundleID
                ? uint(process, kAudioProcessPropertyIsRunningOutput) == 1
                : true
            guard AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: bundle,
                excluded: excluded,
                outputActive: outputActive
            ) else { continue }
            for id in ids(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) {
                if let input = devices.first(where: { $0.id == id }) { active.insert(input.uid) }
            }
        }
        let defaultID = uint(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        let defaultUID = devices.first(where: { $0.id == defaultID })?.uid
        let resolution = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: configuredPin,
            availableUIDs: Set(devices.map(\.uid)),
            active: active,
            defaultUID: defaultUID,
            bluetooth: Set(devices.filter(\.isBluetooth).map(\.uid)),
            allowBluetoothDefault: allowBluetoothDefault
        )
        if resolution.fellBackFromMissingPin {
            Log.audio.warning("microphone_pinned_unavailable_fallback_auto")
        }
        guard let selected = resolution.uid,
              let result = devices.first(where: { $0.uid == selected }) else {
            throw AudioEngineError.engineStartFailed("No usable microphone is available.")
        }
        return result
    }

    private static func device(_ id: AudioObjectID) -> AudioInputDevice? {
        guard uint(id, kAudioDevicePropertyDeviceIsAlive) == 1,
              !ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty,
              let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate > 0 else { return nil }
        let transport = uint(id, kAudioDevicePropertyTransportType)
        let name = string(id, kAudioObjectPropertyName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AudioInputDevice(
            id: id,
            uid: uid,
            name: (name?.isEmpty == false) ? name! : uid,
            sampleRate: rate,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
        )
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size > 0, size <= 1_048_576, size % 4 == 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        let status = values.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(size) / 4)) : []
    }

    private static func uint(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value as String : nil
    }
}
