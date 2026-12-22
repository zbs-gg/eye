import XCTest
import CoreAudio
import CEyeAudio

final class AudioCaptureSafetyTests: XCTestCase {
    func testWrongBluetoothDefaultDoesNotOverrideCallInput() {
        XCTAssertEqual(AudioInputSelectionPolicy.select(active: ["Krisp"], defaultUID: "BT", bluetooth: ["BT"]), "Krisp")
        XCTAssertNil(AudioInputSelectionPolicy.select(active: [], defaultUID: "BT", bluetooth: ["BT"], allowBluetoothDefault: false))
        XCTAssertEqual(AudioInputSelectionPolicy.select(active: [], defaultUID: "BT", bluetooth: ["BT"], allowBluetoothDefault: true), "BT")
        XCTAssertEqual(AudioInputSelectionPolicy.select(active: ["USB", "Krisp"], defaultUID: "BT", bluetooth: ["BT"]), "Krisp")
        XCTAssertEqual(AudioInputSelectionPolicy.select(active: ["USB", "BT"], defaultUID: "BT", bluetooth: ["BT"]), "BT")
    }

    func testUnavailablePinnedMicrophoneFallsBackAutomaticallyInsteadOfFailing() {
        let missingKrisp = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: "KrispAudioDeviceMic",
            availableUIDs: ["BuiltInMic", "AirPodsBT"],
            active: [],
            defaultUID: "BuiltInMic",
            bluetooth: ["AirPodsBT"],
            allowBluetoothDefault: true
        )
        XCTAssertEqual(missingKrisp.uid, "BuiltInMic")
        XCTAssertTrue(missingKrisp.fellBackFromMissingPin)

        let livePin = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: "BuiltInMic",
            availableUIDs: ["BuiltInMic", "AirPodsBT"],
            active: ["AirPodsBT"],
            defaultUID: "AirPodsBT",
            bluetooth: ["AirPodsBT"],
            allowBluetoothDefault: true
        )
        XCTAssertEqual(livePin.uid, "BuiltInMic")
        XCTAssertFalse(livePin.fellBackFromMissingPin)

        let missingPinBluetoothOnly = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: "KrispAudioDeviceMic",
            availableUIDs: ["AirPodsBT"],
            active: [],
            defaultUID: "AirPodsBT",
            bluetooth: ["AirPodsBT"],
            allowBluetoothDefault: true
        )
        XCTAssertEqual(missingPinBluetoothOnly.uid, "AirPodsBT")
        XCTAssertTrue(missingPinBluetoothOnly.fellBackFromMissingPin)
    }

    func testFailedTeardownRemainsFailedUntilTheActualResourceIsReleased() {
        var state = AudioResourceTeardown()
        var ioCalls = 0
        var aggregateCalls = 0
        var tapCalls = 0
        for _ in 0..<3 {
            let outcome = state.run(stop: { -1 }, destroyIO: { ioCalls += 1; return -1 },
                destroyAggregate: { aggregateCalls += 1; return noErr },
                destroyTap: { tapCalls += 1; return noErr })
            XCTAssertFalse(outcome.isConfirmedStopped)
        }
        XCTAssertEqual(ioCalls, 3)
        XCTAssertEqual(aggregateCalls, 0)
        XCTAssertEqual(tapCalls, 0)
        XCTAssertEqual(state.run(stop: { noErr }, destroyIO: { noErr },
            destroyAggregate: { -2 }, destroyTap: { XCTFail("aggregate still owned"); return noErr }), .failed("aggregate=-2"))
        XCTAssertTrue(state.ioReleased)
        XCTAssertEqual(state.run(stop: { XCTFail("already released"); return -1 },
            destroyIO: { XCTFail("already released"); return -1 },
            destroyAggregate: { noErr }, destroyTap: { noErr }), .stopped)
        XCTAssertEqual(state.run(stop: { -1 }, destroyIO: { -1 },
            destroyAggregate: { -1 }, destroyTap: { -1 }), .notNeeded)
    }

    func testRingWrapOverflowAndCloseRetainAlreadyAcceptedFrames() throws {
        let ring = try XCTUnwrap(EyeAudioRingCreate(2, 8))
        defer { EyeAudioRingDestroy(ring) }
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
        timestamp.mHostTime = 17
        func write(_ value: Float) {
            var samples = [value, value + 2, value, value + 2]
            samples.withUnsafeMutableBytes {
                var list = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32($0.count), mData: $0.baseAddress))
                EyeAudioRingWrite(ring, &list, &timestamp)
            }
        }
        var samples = [Float](repeating: 0, count: 8)
        var packet = EyeAudioPacket()
        func read() -> Bool { EyeAudioRingRead(ring, &samples, 8, &packet) }
        write(0); write(2); write(4)
        XCTAssertEqual(EyeAudioRingDroppedFrames(ring), 2)
        XCTAssertTrue(read()); XCTAssertEqual(samples[0], 1)
        write(6)
        EyeAudioRingClose(ring)
        write(8)
        XCTAssertTrue(read()); XCTAssertEqual(samples[0], 3)
        XCTAssertTrue(read()); XCTAssertEqual(samples[0], 7)
        XCTAssertEqual(packet.droppedFrames, 2)
        XCTAssertEqual(packet.hostTime, 17)
        XCTAssertFalse(read())
    }

    func testDownsamplingRejectsAliasingAndPreservesSpeechBand() {
        for rate in [44_100.0, 48_000.0] {
            func amplitude(_ frequency: Double) -> Double {
                let input = (0..<Int(rate)).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / rate)) }
                var converter = CallPCM16Resampler(inputSampleRate: rate, outputSampleRate: 16_000)
                var bytes = converter.append(input); bytes.append(converter.finish())
                XCTAssertEqual(bytes.count, 32_000)
                let samples = bytes.withUnsafeBytes { raw in
                    (0..<(raw.count / 2)).map { Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_767 }
                }
                let middle = samples.dropFirst(100).dropLast(100)
                return sqrt(middle.reduce(0) { $0 + $1 * $1 } / Double(middle.count)) * sqrt(2)
            }
            XCTAssertEqual(amplitude(1_000), 0.5, accuracy: 0.002)
            XCTAssertLessThan(amplitude(12_000), 0.001)
        }
    }

    func testIdentityResamplingAndFinishAreExact() {
        var converter = CallPCM16Resampler(inputSampleRate: 16_000, outputSampleRate: 16_000)
        var data = converter.append([0, 1, -1]); data.append(converter.finish())
        XCTAssertEqual(data, Data([0, 0, 255, 127, 0, 128]))
        XCTAssertTrue(converter.finish().isEmpty)
        XCTAssertTrue(converter.append([1]).isEmpty)
    }

    func testPinnedOutputDeviceRequiresDefaultOrActivePlayback() {
        // Stale Krisp virtual speaker still installed on Mac while real calls play on AirPods:
        XCTAssertFalse(AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
            pinnedUID: "KrispAudioDeviceSpeaker",
            defaultOutputUID: "AirPods-Out",
            isAlive: true,
            isRunningSomewhere: false
        ))
        // Active virtual speaker (either system default or actively playing audio):
        XCTAssertTrue(AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
            pinnedUID: "KrispAudioDeviceSpeaker",
            defaultOutputUID: "KrispAudioDeviceSpeaker",
            isAlive: true,
            isRunningSomewhere: false
        ))
        XCTAssertTrue(AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
            pinnedUID: "KrispAudioDeviceSpeaker",
            defaultOutputUID: "AirPods-Out",
            isAlive: true,
            isRunningSomewhere: true
        ))
        // Dead or empty pin never qualifies:
        XCTAssertFalse(AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
            pinnedUID: "KrispAudioDeviceSpeaker",
            defaultOutputUID: "KrispAudioDeviceSpeaker",
            isAlive: false,
            isRunningSomewhere: true
        ))
        XCTAssertFalse(AudioInputSelectionPolicy.shouldUsePinnedOutputDevice(
            pinnedUID: "  ",
            defaultOutputUID: "BuiltInSpeaker",
            isAlive: true,
            isRunningSomewhere: true
        ))
    }

    func testMissingPinDoesNotGrabBluetoothWhenDisallowed() {
        let timelineFallback = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: "KrispAudioDeviceMic",
            availableUIDs: ["AirPods-Mic"],
            active: [],
            defaultUID: "AirPods-Mic",
            bluetooth: ["AirPods-Mic"],
            allowBluetoothDefault: false
        )
        XCTAssertTrue(timelineFallback.fellBackFromMissingPin)
        XCTAssertNil(timelineFallback.uid)

        let callFallback = AudioInputSelectionPolicy.resolveUID(
            pinnedUID: "KrispAudioDeviceMic",
            availableUIDs: ["AirPods-Mic"],
            active: [],
            defaultUID: "AirPods-Mic",
            bluetooth: ["AirPods-Mic"],
            allowBluetoothDefault: true
        )
        XCTAssertTrue(callFallback.fellBackFromMissingPin)
        XCTAssertEqual(callFallback.uid, "AirPods-Mic")
    }

    func testOwnerTapPolicyRespectsFeatureFlagAndFallbacks() {
        // Flag disabled: stays global (or pinned device if usable), never owner-scoped.
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "us.zoom.xos",
                featureEnabled: false,
                ownerProcessObjectIDs: [42, 43],
                pinnedOutputUID: nil,
                pinnedOutputUsable: false
            ),
            .global
        )
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "us.zoom.xos",
                featureEnabled: false,
                ownerProcessObjectIDs: [42],
                pinnedOutputUID: "KrispAudioDeviceSpeaker",
                pinnedOutputUsable: true
            ),
            .pinnedDevice("KrispAudioDeviceSpeaker")
        )

        // Flag enabled + valid owner objects -> deduplicated sorted owner processes.
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "us.zoom.xos",
                featureEnabled: true,
                ownerProcessObjectIDs: [99, 42, 99],
                pinnedOutputUID: "KrispAudioDeviceSpeaker",
                pinnedOutputUsable: true
            ),
            .ownerProcesses(bundleID: "us.zoom.xos", objectIDs: [42, 99])
        )

        // Krisp relay can never be an owner tap target.
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "ai.krisp.krispMac",
                featureEnabled: true,
                ownerProcessObjectIDs: [144],
                pinnedOutputUID: nil,
                pinnedOutputUsable: false
            ),
            .global
        )

        // Empty owner objects fall back cleanly to pinned device (if usable) or global.
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "com.apple.Safari",
                featureEnabled: true,
                ownerProcessObjectIDs: [],
                pinnedOutputUID: nil,
                pinnedOutputUsable: false
            ),
            .global
        )
        XCTAssertEqual(
            SystemAudioOwnerTapPolicy.resolveTarget(
                ownerBundleID: "com.apple.Safari",
                featureEnabled: true,
                ownerProcessObjectIDs: [],
                pinnedOutputUID: "KrispAudioDeviceSpeaker",
                pinnedOutputUsable: true
            ),
            .pinnedDevice("KrispAudioDeviceSpeaker")
        )
    }

    func testOwnerTapRebuildPolicyIgnoresDisappearingHelpersAndRebuildsOnlyOnNewProcesses() {
        XCTAssertFalse(
            SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
                tappedObjectIDs: [42, 99],
                currentObjectIDs: [42, 99]
            )
        )
        // Disappearing or idle helper tabs must not trigger a teardown/restart cycle.
        XCTAssertFalse(
            SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
                tappedObjectIDs: [42, 99],
                currentObjectIDs: [42]
            )
        )
        XCTAssertFalse(
            SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
                tappedObjectIDs: [42],
                currentObjectIDs: []
            )
        )

        // A genuinely new CoreAudio process object under the owner requires refresh.
        XCTAssertTrue(
            SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
                tappedObjectIDs: [42],
                currentObjectIDs: [42, 99]
            )
        )
        XCTAssertTrue(
            SystemAudioOwnerTapPolicy.shouldRebuildOwnerTap(
                tappedObjectIDs: [42],
                currentObjectIDs: [100]
            )
        )
    }

    @MainActor
    func testAudioSettingsStoreDefaultsOwnerScopedSystemAudioToFalseAndPersists() {
        let suiteName = "AudioCaptureSafetyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AudioSettingsStore(
            defaults: defaults,
            applicationNameLookup: { _ in nil },
            applicationPicker: { nil }
        )
        XCTAssertFalse(store.ownerScopedSystemAudio)
        store.ownerScopedSystemAudio = true
        XCTAssertTrue(defaults.bool(forKey: SystemAudioOwnerTapPolicy.featureFlagKey))
    }

    func testAudioInputSelectionAcceptsAvconferencedTwoSidedAndPhoneWhileHonoringExclusions() {
        XCTAssertTrue(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.avconferenced",
                excluded: [],
                outputActive: true
            )
        )
        XCTAssertFalse(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.avconferenced",
                excluded: [],
                outputActive: false
            ),
            "One-way Continuity mic capture via avconferenced must not steal input selection."
        )
        XCTAssertTrue(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.mobilephone",
                excluded: []
            )
        )
        XCTAssertTrue(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.FaceTime",
                excluded: []
            )
        )
        for excludedMember in [
            "com.apple.mobilephone",
            "com.apple.FaceTime",
            "com.apple.avconferenced",
        ] {
            XCTAssertFalse(
                AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                    bundleID: "com.apple.avconferenced",
                    excluded: [excludedMember],
                    outputActive: true
                ),
                "Excluding \(excludedMember) must prevent avconferenced from steering mic selection."
            )
        }
        XCTAssertFalse(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.assistantd",
                excluded: []
            )
        )
        XCTAssertFalse(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "com.apple.replayd",
                excluded: []
            )
        )
        XCTAssertFalse(
            AudioInputSelectionPolicy.isEligibleActiveInputProcess(
                bundleID: "ai.krisp.krispMac",
                excluded: []
            )
        )
    }
}
