import XCTest

@MainActor
private final class PickedApplicationBox {
    var value: AutoCallExcludedApplication?

    init(_ value: AutoCallExcludedApplication?) {
        self.value = value
    }
}

@MainActor
final class AudioSettingsStoreTests: XCTestCase {
    func testExistingProfileDefaultsCallsToAudioAndNeverVideo() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AudioMode.always.rawValue, forKey: "zbseye.audio.audioMode")

        let store = makeStore(defaults: defaults)

        XCTAssertEqual(store.callRecordingMode, .audio)
        XCTAssertEqual(defaults.string(forKey: "zbseye.calls.recordingMode"), "audio")
    }

    func testExistingAudioOffProfileMigratesCallsToOff() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AudioMode.off.rawValue, forKey: "zbseye.audio.audioMode")

        let store = makeStore(defaults: defaults)

        XCTAssertEqual(store.callRecordingMode, .off)
        XCTAssertEqual(defaults.string(forKey: "zbseye.calls.recordingMode"), "off")
    }

    func testCallRecordingModePersistsAndNotifiesExactlyOnce() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)
        var changes: [CallRecordingMode] = []
        store.onCallRecordingModeChanged = { changes.append($0) }

        store.callRecordingMode = .off
        store.callRecordingMode = .off

        XCTAssertEqual(changes, [.off])
        XCTAssertEqual(makeStore(defaults: defaults).callRecordingMode, .off)
    }

    func testPersistedOrRequestedAudioVideoCoercesToAudioWhileLocalVideoIsDisabled() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(CallRecordingMode.audioVideo.rawValue, forKey: "zbseye.calls.recordingMode")

        let store = makeStore(defaults: defaults)
        XCTAssertEqual(store.callRecordingMode, .audio)
        XCTAssertEqual(defaults.string(forKey: "zbseye.calls.recordingMode"), "audio")

        store.callRecordingMode = .off
        store.callRecordingMode = .audioVideo
        XCTAssertEqual(store.callRecordingMode, .audio)
        XCTAssertEqual(CallRecordingMode.availableLocalModes, [.off, .audio])
    }

    func testMicInUseKeepsMeetingsOnlyRawValueForCompatibility() {
        XCTAssertEqual(AudioMode.meetingsOnly.rawValue, "meetingsOnly")
        XCTAssertEqual(AudioMode.meetingsOnly.label, "Mic in use")
    }

    func testSystemAudioPersistsAndSynchronizesWithoutChangingMicrophoneMode() throws {
        let suite = "AudioSettingsStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var synchronizationCount = 0
        let store = AudioSettingsStore(defaults: defaults)
        store.onCaptureConfigurationChanged = { synchronizationCount += 1 }
        let originalMode = store.audioMode

        store.recordSystemAudio = false

        XCTAssertEqual(synchronizationCount, 1)
        XCTAssertEqual(store.audioMode, originalMode)
        XCTAssertFalse(AudioSettingsStore(defaults: defaults).recordSystemAudio)
    }

    func testAudioModeChangeSynchronizesExactlyOnceAndClearsSessionOverride() throws {
        let suite = "AudioSettingsStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var synchronizationCount = 0
        let store = AudioSettingsStore(defaults: defaults)
        store.onCaptureConfigurationChanged = { synchronizationCount += 1 }
        store.manualAudioOverride = true

        store.audioMode = store.audioMode == .off ? .always : .off

        XCTAssertEqual(synchronizationCount, 1)
        XCTAssertNil(store.manualAudioOverride)
    }

    func testAudioOffCannotBeBypassedByAStaleForceOnOverride() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)

        store.audioMode = .off
        store.manualAudioOverride = true

        XCTAssertFalse(store.audioShouldCapture())
    }

    func testAutoCallExclusionsDefaultToEmptyAndUseExactBundleIDMatches() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)

        XCTAssertTrue(store.autoCallExcludedBundleIDs.isEmpty)
        XCTAssertFalse(store.isAutoCallExcluded("com.example.Chat"))

        XCTAssertTrue(store.addAutoCallExcludedApp(bundleID: "com.example.Chat"))
        XCTAssertTrue(store.isAutoCallExcluded("com.example.Chat"))
        XCTAssertFalse(store.isAutoCallExcluded("com.example.Chat.Helper"))
        XCTAssertFalse(store.isAutoCallExcluded("com.example.chat"))
    }

    func testAutoCallExclusionsPersistCanonicalIDsAndDeduplicateWithoutExtraCallback() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var exclusionChanges: [Set<String>] = []
        let store = makeStore(defaults: defaults)
        store.onAutoCallExclusionsChanged = { exclusionChanges.append($0) }

        XCTAssertTrue(store.addAutoCallExcludedApp(
            bundleID: "  com.example.Chat  ",
            displayName: "Chat"
        ))
        XCTAssertFalse(store.addAutoCallExcludedApp(
            bundleID: "com.example.Chat",
            displayName: "Conflicting duplicate"
        ))
        XCTAssertFalse(store.addAutoCallExcludedApp(bundleID: "  \n"))

        XCTAssertEqual(store.autoCallExcludedBundleIDs, ["com.example.Chat"])
        XCTAssertEqual(store.autoCallExcludedDisplayNames["com.example.Chat"], "Chat")
        XCTAssertEqual(exclusionChanges, [Set(["com.example.Chat"])])

        let relaunched = makeStore(defaults: defaults)
        XCTAssertEqual(relaunched.autoCallExcludedBundleIDs, ["com.example.Chat"])
        XCTAssertEqual(relaunched.autoCallExcludedDisplayNames["com.example.Chat"], "Installed Chat")
    }

    func testPersistedExclusionsAreSanitizedWithoutChangingExactCase() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(
            [" com.example.Chat ", "", "com.example.Chat", "com.example.chat"],
            forKey: "zbseye.audio.autoCallExcludedApps"
        )

        let store = makeStore(defaults: defaults)

        XCTAssertEqual(
            store.autoCallExcludedBundleIDs,
            ["com.example.Chat", "com.example.chat"]
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: "zbseye.audio.autoCallExcludedApps"),
            ["com.example.Chat", "com.example.chat"]
        )
    }

    func testRemovingExclusionPersistsAndCallsBackOnlyWhenChanged() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)
        XCTAssertTrue(store.addAutoCallExcludedApp(bundleID: "com.example.Chat"))

        var exclusionChanges: [Set<String>] = []
        store.onAutoCallExclusionsChanged = { exclusionChanges.append($0) }
        XCTAssertTrue(store.removeAutoCallExcludedApp("com.example.Chat"))
        XCTAssertFalse(store.removeAutoCallExcludedApp("com.example.Chat"))

        XCTAssertEqual(exclusionChanges, [Set<String>()])
        XCTAssertFalse(store.isAutoCallExcluded("com.example.Chat"))
        XCTAssertTrue(makeStore(defaults: defaults).autoCallExcludedBundleIDs.isEmpty)
    }

    func testInjectedPickerAddsApplicationAndCancelDoesNothing() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let pickedApp = PickedApplicationBox(
            .init(
                bundleID: "com.example.Picked",
                displayName: "Picked App"
            )
        )
        let store = AudioSettingsStore(
            defaults: defaults,
            applicationNameLookup: { _ in nil },
            applicationPicker: { pickedApp.value }
        )
        var exclusionChanges: [Set<String>] = []
        store.onAutoCallExclusionsChanged = { exclusionChanges.append($0) }

        XCTAssertTrue(store.addAutoCallExcludedAppViaPanel())
        XCTAssertEqual(store.autoCallExcludedDisplayNames["com.example.Picked"], "Picked App")
        pickedApp.value = nil
        XCTAssertFalse(store.addAutoCallExcludedAppViaPanel())
        XCTAssertEqual(exclusionChanges, [Set(["com.example.Picked"])])
    }

    func testResettingPreferredMicrophoneToAutoAlsoClearsLegacyOutputDevicePin() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("KrispAudioDeviceMic", forKey: AudioInputDevices.preferredInputDeviceUIDKey)
        defaults.set("KrispAudioDeviceSpeaker", forKey: AudioInputDevices.preferredOutputDeviceUIDKey)

        let store = makeStore(defaults: defaults)
        XCTAssertEqual(store.preferredInputDeviceUID, "KrispAudioDeviceMic")

        store.preferredInputDeviceUID = nil

        XCTAssertNil(defaults.string(forKey: AudioInputDevices.preferredInputDeviceUIDKey))
        XCTAssertNil(defaults.string(forKey: AudioInputDevices.preferredOutputDeviceUIDKey))
    }

    func testAvconferencedExclusionResolvesReadableDisplayName() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(
            ["com.apple.avconferenced"],
            forKey: "zbseye.audio.autoCallExcludedApps"
        )

        let relaunched = makeStore(defaults: defaults)
        XCTAssertEqual(
            relaunched.autoCallExcludedDisplayNames["com.apple.avconferenced"],
            "Phone / FaceTime"
        )

        let freshDefaults = try makeDefaults()
        defer { freshDefaults.0.removePersistentDomain(forName: freshDefaults.1) }
        let store = makeStore(defaults: freshDefaults.0)
        XCTAssertTrue(store.addAutoCallExcludedApp(bundleID: "com.apple.avconferenced"))
        XCTAssertEqual(
            store.autoCallExcludedDisplayNames["com.apple.avconferenced"],
            "Phone / FaceTime"
        )
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "AudioSettingsStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeStore(defaults: UserDefaults) -> AudioSettingsStore {
        AudioSettingsStore(
            defaults: defaults,
            applicationNameLookup: { bundleID in
                bundleID == "com.example.Chat" ? "Installed Chat" : nil
            },
            applicationPicker: { nil }
        )
    }
}
