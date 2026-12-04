import Foundation
import CoreAudio

struct AudioInputDevice: Sendable, Equatable {
    let id: AudioObjectID
    let uid: String
    let sampleRate: Double
    let isBluetooth: Bool
}

enum AudioInputSelectionPolicy {
    /// Follow the actual external input when it is unambiguous. A default
    /// Bluetooth input is never opened merely because an unrelated app uses USB.
    static func select(active: Set<String>, defaultUID: String?, bluetooth: Set<String>) -> String? {
        if active.count == 1 { return active.first }
        if !active.isEmpty { return nil }
        guard let defaultUID, !bluetooth.contains(defaultUID) else { return nil }
        return defaultUID
    }
}

enum AudioInputDevices {
    static func resolve(pinnedUID: String? = nil) throws -> AudioInputDevice {
        let devices = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            .compactMap(device)
        if let pinnedUID = pinnedUID ?? UserDefaults.standard.string(forKey: "zbseye.audio.inputDeviceUID") {
            guard let pinned = devices.first(where: { $0.uid == pinnedUID }) else {
                throw AudioEngineError.engineStartFailed("The selected microphone is unavailable.")
            }
            return pinned
        }
        let excluded = Set(UserDefaults.standard.stringArray(forKey: "zbseye.audio.autoCallExcludedApps") ?? [])
        var active = Set<String>()
        for process in ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard uint(process, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
            let bundle = string(process, kAudioProcessPropertyBundleID) ?? ""
            guard bundle != "gg.zbs.eye", !bundle.hasPrefix("gg.zbs.eye."),
                  !bundle.hasPrefix("com.apple."),
                  bundle != "ai.krisp.krispMac", !bundle.hasPrefix("ai.krisp.krispMac."),
                  !excluded.contains(bundle) else { continue }
            for id in ids(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) {
                if let input = devices.first(where: { $0.id == id }) { active.insert(input.uid) }
            }
        }
        let defaultID = uint(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        let defaultUID = devices.first(where: { $0.id == defaultID })?.uid
        guard let selected = AudioInputSelectionPolicy.select(
            active: active, defaultUID: defaultUID,
            bluetooth: Set(devices.filter(\.isBluetooth).map(\.uid))
        ), let result = devices.first(where: { $0.uid == selected }) else {
            throw AudioEngineError.engineStartFailed("No unambiguous microphone is available. Select a non-Bluetooth system input or use one microphone in the calling app.")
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
        return AudioInputDevice(id: id, uid: uid, sampleRate: rate,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE)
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
