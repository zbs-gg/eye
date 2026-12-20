import Foundation
import XCTest

final class CallConversationTests: XCTestCase {
    /// Explicit local qualification only. Never reads a live database or a hardcoded personal path.
    func testOptInLocalCopySearchAndExport() async throws {
        guard let configPath = ProcessInfo.processInfo.environment["ZBS_EYE_CALL_WORKSPACE_PROBE"] else {
            throw XCTSkip("Set ZBS_EYE_CALL_WORKSPACE_PROBE to a private-copy configuration")
        }
        struct Config: Decodable {
            let database: String; let mediaRoot: String; let output: String
            let callID: Int64; let start: Double; let end: Double; let query: String
        }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        let database = try ZBSEyeDatabase(path: config.database)
        defer { try? database.pool.close() }
        let service = CallEvidenceQueryService(database: database)
        let repository = CallRepository(database: database)
        let firstPage = try await service.call(id: config.callID, segmentLimit: 200)
        let page = try XCTUnwrap(firstPage)
        var rows = page.segments
        var hasMore = page.hasMoreSegments
        while hasMore {
            let candidate = try await service.call(id: config.callID, segmentOffset: rows.count, segmentLimit: 200)
            let next = try XCTUnwrap(candidate)
            XCTAssertEqual(next.preferredRevision?.id, page.preferredRevision?.id)
            rows += next.segments
            hasMore = next.hasMoreSegments
        }
        let envelope = try await service.envelope(callID: config.callID)
        let audio = try await service.conversationAudio(callID: config.callID)
        let selection = CallConversationSelection(startSeconds: config.start, endSeconds: config.end, source: .system)
        try await repository.saveConversationSelection(callID: config.callID,
            mediaGeneration: audio.mediaGeneration, selection: selection)
        let saved = try await service.conversationSelection(callID: config.callID)
        XCTAssertEqual(saved, selection)
        let conversation = CallConversationSnapshot.make(segments: rows,
            speakers: envelope?.preferredSpeakerRevision?.speakers ?? [], callStartMs: page.call.startTs,
            duration: audio.durationSeconds, selection: saved)
        let match = try XCTUnwrap(conversation.matching(config.query).first)
        let range = match.startSeconds...min(config.end, match.endSeconds + 1)
        let result = try await CallConversationExport.save(callID: config.callID, expectedGeneration: audio.mediaGeneration,
            title: "Local conversation check", conversation: conversation, range: range, source: .system,
            destination: URL(fileURLWithPath: config.output), mediaRoot: URL(fileURLWithPath: config.mediaRoot), service: service)
        let wav = try Data(contentsOf: result.appendingPathComponent("Audio.wav"))
        XCTAssertEqual(wav.count, 44 + Int(Int64(range.upperBound * 16_000) - Int64(range.lowerBound * 16_000)) * 2)
        let text = try String(contentsOf: result.appendingPathComponent("Transcript.txt"), encoding: .utf8)
        XCTAssertTrue(text.localizedStandardContains(config.query))
        XCTAssertTrue(text.contains("[00:00:00]"))
        let verification: [String: Any] = ["allSegments": rows.count, "visibleTurns": conversation.turns.count,
            "visibleParticipants": conversation.participants.count, "matchingTurns": conversation.matching(config.query).count,
            "exportStart": range.lowerBound, "exportEnd": range.upperBound, "wavBytes": wav.count,
            "exportDirectory": result.lastPathComponent, "mediaGeneration": audio.mediaGeneration]
        try JSONSerialization.data(withJSONObject: verification, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: config.output).appendingPathComponent("verification.json"))
    }

    private func segment(_ id: Int64, _ source: CallAudioSource, _ start: Int64, _ end: Int64, _ text: String) -> CallTranscriptSegmentRow {
        .init(id: id, revisionId: 1, ordinal: Int(id), source: source, startMs: start, endMs: end, text: text)
    }

    func testSelectionSearchIncludesLateSpeechAndOnlyVisibleParticipants() {
        let rows = [segment(1, .system, 0, 8_000, "Unrelated video"),
                    segment(2, .system, 500_000, 510_000, "Let's discuss the project"),
                    segment(3, .system, 3_500_000, 3_510_000, "The price is 160 thousand")]
        let speakers: [CallEvidenceSpeaker] = [
            .init(clusterKey: "video", label: "Speaker 1", namingProvenance: .anonymous,
                  intervals: [.init(source: .system, startMs: 0, endMs: 8_000)]),
            .init(clusterKey: "call", label: "Speaker 14", namingProvenance: .anonymous,
                  intervals: [.init(source: .system, startMs: 500_000, endMs: 3_510_000)])]
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 3_600, selection: .init(startSeconds: 480, endSeconds: 3_600, source: .system))
        XCTAssertEqual(view.participants.map(\.id), ["call"])
        XCTAssertFalse(view.participants[0].label.contains("14"))
        XCTAssertEqual(view.matching("160").map(\.id), [3])
        XCTAssertEqual(view.turns.count, 2)
        let text = view.transcript(title: "Meeting", range: 3_499...3_512)
        XCTAssertTrue(text.contains("[00:00:01]"))
        XCTAssertFalse(text.contains("Unrelated video"))
    }

    func testDuplicateSuppressionWithoutDiarizationHidesMicBleedAndIsReversible() {
        // No diarization: every phrase is on both tracks, so neither side proves direction and the
        // legacy rule (the microphone heard the speakers) keeps the system originals.
        let text = "This is a complete repeated sentence with several words"
        let rows = [segment(1, .me, 0, 2_000, text), segment(2, .system, 0, 2_000, text),
                    segment(3, .me, 4_000, 4_500, "Yes"), segment(4, .system, 4_000, 4_500, "Yes")]
        let view = CallConversationSnapshot.make(segments: rows, speakers: [], callStartMs: 0, duration: 5, selection: .init())
        XCTAssertEqual(view.hiddenDuplicates, 2)
        XCTAssertEqual(view.turns.flatMap(\.segments).map(\.source), [.system, .system])
        let original = CallConversationSnapshot.make(segments: rows, speakers: [], callStartMs: 0,
            duration: 5, selection: .init(hideDuplicates: false))
        XCTAssertEqual(original.turns.flatMap(\.segments).count, 4)
    }

    // MARK: Owner voice relayed into the system track (Krisp-style local leak)

    private func interval(_ source: CallAudioSource, _ start: Int64, _ end: Int64) -> CallEvidenceSpeakerInterval {
        .init(source: source, startMs: start, endMs: end)
    }

    private func cluster(
        _ key: String, _ intervals: [CallEvidenceSpeakerInterval],
        name: String? = nil, provenance: CallSpeakerNamingProvenance = .anonymous
    ) -> CallEvidenceSpeaker {
        .init(clusterKey: key, label: name ?? key, namingProvenance: provenance, intervals: intervals)
    }

    /// Owner talks 0-30 s and 60-70 s; the system track repeats that 10 ms later (`system:echo`).
    /// Two remote people speak 30-60 s and 70-100 s.
    private func leakFixture() -> (rows: [CallTranscriptSegmentRow], speakers: [CallEvidenceSpeaker]) {
        let rows = [
            segment(1, .me, 0, 10_000, "во первых я думаю что это будет формально прибыль"),
            segment(2, .system, 300, 9_800, "Во-первых, я думаю, что это будет формально прибыль."),
            segment(3, .me, 11_000, 12_000, "да точно"),
            segment(4, .system, 11_100, 12_100, "Да, точно."),
            segment(5, .system, 30_000, 45_000, "Слушай, отчёт надо закончить до пятницы, иначе не успеем"),
            segment(6, .system, 45_000, 60_000, "Согласна, я возьму на себя анкету и регистрацию"),
            segment(7, .me, 60_000, 70_000, "хорошо тогда я напишу фидбек к отчёту сегодня"),
            segment(8, .system, 60_050, 70_000, "Хорошо, тогда я напишу фидбек к отчёту сегодня."),
            segment(9, .system, 70_000, 100_000, "И ещё нужно проверить доступ без впн из России"),
        ]
        let speakers = [
            cluster("me:S1", [interval(.me, 0, 13_000), interval(.me, 60_000, 70_000)]),
            cluster("system:echo", [interval(.system, 300, 13_100), interval(.system, 60_050, 70_000)]),
            cluster("system:A", [interval(.system, 30_000, 45_000), interval(.system, 70_000, 100_000)]),
            cluster("system:B", [interval(.system, 45_000, 60_000)]),
        ]
        return (rows, speakers)
    }

    func testOwnerVoiceRelayedIntoSystemKeepsMicrophoneOriginal() {
        let (rows, speakers) = leakFixture()
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        let visible = view.turns.flatMap(\.segments)
        XCTAssertEqual(view.hiddenDuplicates, 3)
        XCTAssertEqual(Set(visible.compactMap(\.id)), [1, 3, 5, 6, 7, 9], "system copies hide, microphone stays")
        XCTAssertEqual(visible.count + view.hiddenDuplicates, rows.count)
        XCTAssertEqual(view.turns.map(\.speakerLabel), ["Nik", "Speaker 1", "Speaker 2", "Nik", "Speaker 1"])
        XCTAssertEqual(view.turns.map(\.speakerKind), [.owner, .remote, .remote, .owner, .remote])
        XCTAssertEqual(view.turns.first?.speakerId, "owner")
        XCTAssertFalse(view.participants.contains { $0.id == "system:echo" }, "the echo is not a separate person")
    }

    func testEchoClusterLeftoverIsUnknownVoiceNotOwnerOrNewSpeaker() {
        var (rows, speakers) = leakFixture()
        // A remote interjection the diarizer lumped into the echo cluster: no microphone copy text.
        rows[1] = segment(2, .system, 300, 9_800, "мы просто созванивались вот сегодня")
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        let leftover = view.turns.first { $0.segments.contains { $0.id == 2 } }
        XCTAssertEqual(leftover?.speakerLabel, CallSpeakerDirectory.unknownVoiceLabel)
        XCTAssertEqual(leftover?.speakerKind, .uncertain)
        // The confirmed copy in a system-only view still belongs to the owner.
        let systemOnly = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(source: .system), selfDisplayName: "Nik")
        XCTAssertEqual(systemOnly.turns.first { $0.segments.contains { $0.id == 8 } }?.speakerLabel, "Nik")
    }

    func testMicrophoneGapKeepsTheOnlyCopyAndRemoteSpeechIsNeverHidden() {
        var (rows, speakers) = leakFixture()
        rows.removeAll { $0.id == 7 }  // microphone dropped (headphone disconnected)
        speakers[0] = cluster("me:S1", [interval(.me, 0, 13_000)])
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        let visible = Set(view.turns.flatMap(\.segments).compactMap(\.id))
        XCTAssertTrue(visible.contains(8), "with no microphone copy the system text is the only record")
        XCTAssertTrue(visible.isSuperset(of: [5, 6, 9]), "remote speech with low containment stays")
    }

    func testSingleSourceViewIsRawAndNothingIsHidden() {
        let (rows, speakers) = leakFixture()
        let systemOnly = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(source: .system), selfDisplayName: "Nik")
        XCTAssertEqual(systemOnly.hiddenDuplicates, 0)
        XCTAssertEqual(systemOnly.turns.flatMap(\.segments).count, rows.filter { $0.source == .system }.count)
    }

    func testAllMicrophoneClustersAreOneOwnerAndDoNotConsumeRemoteNumbers() {
        var (rows, speakers) = leakFixture()
        // Headphone reconnect split the owner's voice into a second anonymous microphone cluster.
        speakers[0] = cluster("me:S1", [interval(.me, 0, 13_000)])
        speakers.append(cluster("me:S2", [interval(.me, 60_000, 70_000)]))
        rows.removeAll { $0.id == 8 }
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(Set(view.turns.filter { $0.speakerKind == .owner }.map(\.speakerLabel)), ["Nik"])
        XCTAssertEqual(view.participants.filter { $0.kind == .owner }.count, 1)
        XCTAssertTrue(view.turns.contains { $0.speakerLabel == "Speaker 1" })
        XCTAssertFalse(view.turns.contains { $0.speakerLabel == "Speaker 3" })
    }

    func testManuallyNamedSecondMicrophoneVoiceStaysSeparate() {
        var (rows, speakers) = leakFixture()
        speakers[0] = cluster("me:S1", [interval(.me, 0, 13_000)])
        speakers.append(cluster("me:S2", [interval(.me, 60_000, 70_000)], name: "Olga", provenance: .manual))
        rows.removeAll { $0.id == 8 }
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(view.turns.first { $0.segments.contains { $0.id == 7 } }?.speakerLabel, "Olga")
        XCTAssertEqual(view.turns.first { $0.segments.contains { $0.id == 1 } }?.speakerLabel, "Nik")
    }

    func testRemoteNumbersStayStableAcrossRangeAndRenames() {
        let (rows, speakers) = leakFixture()
        let late = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(startSeconds: 44, endSeconds: 100), selfDisplayName: "Nik")
        XCTAssertEqual(late.turns.first { $0.segments.contains { $0.id == 6 } }?.speakerLabel, "Speaker 2",
                       "a range that starts after Speaker 1 still calls the second voice Speaker 2")
        var renamed = speakers
        renamed[2] = cluster("system:A", speakers[2].intervals, name: "Маша", provenance: .manual)
        let view = CallConversationSnapshot.make(segments: rows, speakers: renamed, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(view.turns.first { $0.segments.contains { $0.id == 5 } }?.speakerLabel, "Маша")
        XCTAssertEqual(view.turns.first { $0.segments.contains { $0.id == 6 } }?.speakerLabel, "Speaker 2")
    }

    func testTinyRemoteClusterIsUnknownVoiceButTextStays() {
        var (rows, speakers) = leakFixture()
        rows.append(segment(10, .system, 101_000, 102_000, "алло меня слышно"))
        speakers.append(cluster("system:tiny", [interval(.system, 101_000, 102_000)]))
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 200, selection: .init(), selfDisplayName: "Nik")
        let tiny = view.turns.first { $0.segments.contains { $0.id == 10 } }
        XCTAssertEqual(tiny?.speakerLabel, CallSpeakerDirectory.unknownVoiceLabel)
        XCTAssertEqual(tiny?.speakerKind, .uncertain)
        XCTAssertEqual(tiny?.text, "алло меня слышно")
        XCTAssertFalse(view.turns.contains { $0.speakerLabel == "Speaker 3" })
    }

    func testEqualOverlapOnSystemIsUnknownVoiceNotBareSpeaker() {
        let (rows, speakers) = leakFixture()
        var tied = speakers
        tied.append(cluster("system:C", [interval(.system, 45_000, 60_000)]))
        let view = CallConversationSnapshot.make(segments: rows, speakers: tied, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        let turn = view.turns.first { $0.segments.contains { $0.id == 6 } }
        XCTAssertEqual(turn?.speakerLabel, CallSpeakerDirectory.unknownVoiceLabel)
        XCTAssertEqual(turn?.speakerKind, .uncertain)
        XCTAssertNil(turn?.speakerId)
    }

    func testOrdinaryHeadphoneCallNeverHidesARemoteInterjection() {
        // Owner talks 10% of the Call; a remote person says "да это так" inside the owner's monologue.
        // Shared time is only crosstalk, so no echo direction is proven and nothing is hidden.
        let rows = [
            segment(1, .me, 0, 20_000, "ну вот я думаю что да это так и есть на самом деле"),
            segment(2, .system, 5_000, 6_000, "да это так"),
            segment(3, .system, 20_000, 200_000, "давайте теперь обсудим бюджет на следующий квартал и сроки"),
        ]
        let speakers = [
            cluster("me:S1", [interval(.me, 0, 20_000)]),
            cluster("system:A", [interval(.system, 5_000, 6_000), interval(.system, 20_000, 200_000)]),
        ]
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 200, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(view.hiddenDuplicates, 0)
        XCTAssertEqual(view.turns.first { $0.segments.contains { $0.id == 2 } }?.speakerLabel, "Speaker 1")
        // The same without diarization: text alone is also too weak to fold anything.
        let undiarized = CallConversationSnapshot.make(segments: rows, speakers: [], callStartMs: 0,
            duration: 200, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(undiarized.hiddenDuplicates, 0)
    }

    func testOwnerNameComesFromAnyExplicitlyNamedMicrophoneCluster() {
        var (rows, speakers) = leakFixture()
        speakers[0] = cluster("me:S1", [interval(.me, 0, 13_000)])
        speakers.append(cluster("me:S2", [interval(.me, 60_000, 70_000)], name: "Nik", provenance: .manual))
        rows.removeAll { $0.id == 8 }
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: nil)
        XCTAssertEqual(Set(view.turns.filter { $0.segments.first?.source == .me }.map(\.speakerLabel)), ["Nik"])
        XCTAssertEqual(view.participants.filter { $0.kind == .owner }.count, 1)
    }

    func testMicrophoneHearingSpeakersStillHidesTheMicrophoneCopy() {
        // No headphones: remote voices leak into the microphone. The system track is the original.
        let rows = [
            segment(1, .me, 0, 3_000, "Let's ship Eye zero point nine."),
            segment(2, .system, 4_000, 9_000, "Sounds good, we will verify the release checklist today."),
            segment(3, .me, 4_100, 8_900, "Sounds good, we will verify the release checklist today."),
        ]
        let speakers = [
            cluster("me:0", [interval(.me, 0, 3_000), interval(.me, 4_100, 8_900)]),
            cluster("system:0", [interval(.system, 4_000, 9_000)], name: "Alice", provenance: .currentCall),
        ]
        let view = CallConversationSnapshot.make(segments: rows, speakers: speakers, callStartMs: 0,
            duration: 10, selection: .init(), selfDisplayName: "Nik")
        XCTAssertEqual(view.hiddenDuplicates, 1)
        XCTAssertEqual(view.turns.map(\.speakerLabel), ["Nik", "Alice"])
        XCTAssertEqual(view.turns.last?.segments.first?.source, .system)
    }

    func testRemoteVoiceSampleAvoidsMomentsTheOwnerSpeaks() {
        let (rows, speakers) = leakFixture()
        var withOverlap = speakers
        // Remote A's longest interval collides with the owner; the sample must use a clean one.
        withOverlap[2] = cluster("system:A", [interval(.system, 30_000, 45_000), interval(.system, 55_000, 100_000)])
        let view = CallConversationSnapshot.make(segments: rows, speakers: withOverlap, callStartMs: 0,
            duration: 100, selection: .init(), selfDisplayName: "Nik")
        let sample = view.participants.first { $0.id == "system:A" }
        XCTAssertEqual(sample?.sampleStartSeconds, 30)
    }

    func testOverlappingEqualSpeakerEvidenceStaysUnknown() {
        let row = segment(1, .system, 100, 1_000, "Overlapping voices")
        let speakers = ["a", "b"].map {
            CallEvidenceSpeaker(clusterKey: $0, label: $0, namingProvenance: .anonymous,
                intervals: [.init(source: .system, startMs: 100, endMs: 1_000)])
        }
        XCTAssertNil(CallConversationSnapshot.speaker(for: row, among: speakers))
    }

    func testClockEditorRejectsInvalidInputAndClampHandlesEmptyRecording() {
        XCTAssertEqual(CallConversationSelection.parseClock("01:02:03.5"), 3_723.5)
        XCTAssertEqual(CallConversationSelection.parseClock("07:57"), 477)
        for value in ["", "1:70", "-2", "nan", "inf", "1::3", "1:2:3:4"] {
            XCTAssertNil(CallConversationSelection.parseClock(value), value)
        }
        XCTAssertEqual(CallConversationSelection(startSeconds: 8, endSeconds: 1).clamped(to: 0).endSeconds, 0)
    }

    func testSelfDisplayNameFallbackAndCleanMarkdownExportWithoutDisclaimers() throws {
        let rows = [
            segment(1, .me, 1_000, 4_000, "Привет, Макс"),
            segment(2, .system, 25_000, 30_000, "Слушай, Рома"),
        ]
        let undiarized = CallConversationSnapshot.make(
            segments: rows,
            speakers: [],
            callStartMs: 0,
            duration: 60,
            selection: .init(),
            selfDisplayName: "Никита"
        )
        XCTAssertEqual(undiarized.turns.map(\.speakerLabel), ["Никита", "Speaker 1"])

        let md = undiarized.markdown(
            title: "Свобода team <> Build Vision Sync",
            startedAtMs: 1_763_450_460_000,
            range: 0...60,
            aiNotes: "- Согласовали план"
        )
        XCTAssertTrue(md.contains("# Свобода team <> Build Vision Sync"), md)
        XCTAssertTrue(md.contains("**Никита** `00:01`\nПривет, Макс"), md)
        XCTAssertTrue(md.contains("**Speaker 1** `00:25`\nСлушай, Рома"), md)
        XCTAssertTrue(md.contains("## Notes\n\n- Согласовали план"))
        XCTAssertFalse(md.contains("verify exact quotations"))

        let suggested = CallConversationExport.suggestedMarkdownFilename(
            title: "Свобода team <> Build: Vision / Sync",
            startTs: 1_763_450_460_000
        )
        XCTAssertTrue(suggested.hasSuffix(".md"))
        XCTAssertFalse(suggested.contains("/"))
        XCTAssertFalse(suggested.contains(":"))
    }

    func testBoundedPCMAlignsDelayedSourcesGapsAndClipsExport() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let root = try SecureCallSpoolRoot(root: rootURL)
        try FileManager.default.createDirectory(at: rootURL.appendingPathComponent("calls"), withIntermediateDirectories: true)
        func file(_ name: String, _ samples: [Int16]) throws -> String {
            let path = "calls/\(name).pcm"
            var data = Data()
            for sample in samples { var v = sample.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
            try data.write(to: rootURL.appendingPathComponent(path))
            return path
        }
        let mic = try file("mic", [1_000, 2_000, 3_000, 4_000])
        let system = try file("system", [5_000, 6_000])
        let later = try file("epoch2", [-1_000, -2_000])
        let snapshot = CallConversationAudioSnapshot(callID: 1, mediaGeneration: 0, durationSeconds: 8.0 / 16_000,
            microphone: [.init(relativePath: mic, startSample: 0, endSample: 4, bytes: 8)],
            system: [.init(relativePath: system, startSample: 2, endSample: 4, bytes: 4),
                     .init(relativePath: later, startSample: 6, endSample: 8, bytes: 4)])
        let reader = CallConversationAudioReader(snapshot: snapshot, root: root)
        func samples(_ data: Data) -> [Int16] {
            stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8) }
        }
        XCTAssertEqual(samples(try reader.read(startSample: 0, count: 8, source: .combined)),
                       [1_000, 2_000, 4_000, 5_000, 0, 0, -1_000, -2_000])
        XCTAssertEqual(samples(try reader.read(startSample: 0, count: 4, source: .system)), [0, 0, 5_000, 6_000])
        let wav = rootURL.appendingPathComponent("clip.wav")
        try reader.writeWAV(to: wav, range: (2.0 / 16_000)...(7.0 / 16_000), source: .combined)
        let data = try Data(contentsOf: wav)
        XCTAssertEqual(data.count, 44 + 10)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(samples(Data(data.dropFirst(44))), [4_000, 5_000, 0, 0, -1_000])
        XCTAssertThrowsError(try reader.writeWAV(to: wav, range: 0...(8.0 / 16_000), source: .combined), "Never overwrite an export")
        XCTAssertThrowsError(try reader.read(startSample: 0, count: 32_001, source: .system))
    }

    func testMissingPCMDoesNotLeavePartialExport() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let reader = CallConversationAudioReader(snapshot: .init(callID: 1, mediaGeneration: 0,
            durationSeconds: 1, microphone: [], system: [.init(relativePath: "calls/missing.pcm", startSample: 0, endSample: 16_000, bytes: 32_000)]),
            root: try SecureCallSpoolRoot(root: rootURL))
        let wav = rootURL.appendingPathComponent("clip.wav")
        XCTAssertThrowsError(try reader.writeWAV(to: wav, range: 0...1, source: .system))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
    }

    func testSpeakerIntervalIndexMatchesBruteForceReference() {
        var state: UInt64 = 0x5EED_CAFE_BABE_1234
        func nextUInt64() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        func nextRange(_ maxStart: Int64, _ maxLen: Int64) -> (Int64, Int64) {
            let start = Int64(nextUInt64() % UInt64(maxStart))
            let len = Int64(nextUInt64() % UInt64(maxLen))
            return (start, start + len)
        }
        func bruteForce(_ segment: CallTranscriptSegmentRow, among speakers: [CallEvidenceSpeaker]) -> String? {
            let ranked = speakers.map { speaker in
                (speaker, speaker.intervals.reduce(Int64(0)) { total, interval in
                    guard interval.source == segment.source else { return total }
                    return total + max(0, min(segment.endMs, interval.endMs) - max(segment.startMs, interval.startMs))
                })
            }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
            guard let best = ranked.first, ranked.count == 1 || best.1 > ranked[1].1 else { return nil }
            return best.0.clusterKey
        }

        var perSpeakerIntervals: [[CallEvidenceSpeakerInterval]] = Array(repeating: [], count: 5)
        for idx in 0..<200 {
            let source: CallAudioSource = (idx % 3 == 0) ? .me : .system
            let (s, e) = nextRange(120_000, 12_000)
            perSpeakerIntervals[Int(nextUInt64() % 5)].append(.init(source: source, startMs: s, endMs: e))
        }
        let speakers = perSpeakerIntervals.enumerated().map { idx, ivs in
            CallEvidenceSpeaker(clusterKey: "spk:\(idx)", label: "S\(idx)", namingProvenance: .anonymous, intervals: ivs)
        }
        let index = CallSpeakerIntervalIndex(speakers)

        for i in 0..<300 {
            let source: CallAudioSource = (i % 4 == 0) ? .me : .system
            let (s, e) = nextRange(125_000, 8_000)
            let seg = segment(Int64(i + 1), source, s, e, "word \(i)")
            let expected = bruteForce(seg, among: speakers)
            let actual = index.best(for: seg).map { speakers[$0].clusterKey }
            XCTAssertEqual(actual, expected, "mismatch on segment \(i) [\(s), \(e)) \(source)")
        }

        // Exact boundary + equal-overlap tie check
        let tieSpeakers = [
            cluster("a", [interval(.system, 100, 500)]),
            cluster("b", [interval(.system, 100, 500)]),
        ]
        XCTAssertNil(CallSpeakerIntervalIndex(tieSpeakers).best(for: segment(999, .system, 100, 500, "tie")))
        XCTAssertNil(CallSpeakerIntervalIndex(tieSpeakers).best(for: segment(1000, .system, 500, 900, "boundary")))
    }

    func testEightHourCallConversationProjectionCompletesUnderBudget() {
        let totalSegments = 11_000
        let totalIntervals = 11_000
        var rows: [CallTranscriptSegmentRow] = []
        rows.reserveCapacity(totalSegments)
        var speakerBuckets: [[CallEvidenceSpeakerInterval]] = Array(repeating: [], count: 6)
        for i in 0..<totalSegments {
            let start = Int64(i) * 2_600
            let end = start + 2_200
            let source: CallAudioSource = (i % 5 == 0) ? .me : .system
            rows.append(segment(Int64(i + 1), source, start, end, "Segment number \(i) discussing project schedule"))
        }
        for i in 0..<totalIntervals {
            let start = Int64(i) * 2_600
            let end = start + 2_400
            let bucket = (i % 5 == 0) ? (i % 2) : (2 + (i % 4))
            let source: CallAudioSource = bucket < 2 ? .me : .system
            speakerBuckets[bucket].append(interval(source, start, end))
        }
        let speakers = speakerBuckets.enumerated().map { idx, ivs in
            let prefix = idx < 2 ? "me" : "system"
            return cluster("\(prefix):S\(idx)", ivs)
        }

        var customVocab: [String: String] = [:]
        for w in 0..<25 {
            customVocab["термин\(w)"] = "Term\(w)"
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let snapshot = CallConversationSnapshot.make(
            segments: rows,
            speakers: speakers,
            callStartMs: 0,
            duration: Double(totalSegments) * 2.6,
            selection: .init(),
            selfDisplayName: "Nik",
            customExactVocabulary: customVocab
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        print(String(format: "8h synthetic projection (11k segs, 11k intervals, 25 custom words): %.1f ms, turns=%d", elapsed * 1000, snapshot.turns.count))
        XCTAssertFalse(snapshot.turns.isEmpty)
        XCTAssertLessThan(elapsed, 0.5, "8-hour projection must stay well under 500 ms (took \(elapsed)s)")
    }

    func testCallTranscriptNormalizerFixesExactTechTermsWithoutFuzzyCorruption() {
        let raw = """
        Вчера пробовали вайп-кодить с аж темелькой в антигравити и опенкоде, сравнили с криспом. \
        Написали промты и промт-инъекции для клод код, клаудру и гемини. \
        Проверили проекты Cyber Eddie, CyberEdge, сайберуса и спутник аи.
        """
        let normalized = CallTranscriptNormalizer.normalize(raw, customExactVocabulary: [:])
        XCTAssertTrue(normalized.contains("вайбкодить"), normalized)
        XCTAssertTrue(normalized.contains("HTML-кой"), normalized)
        XCTAssertTrue(normalized.contains("Antigravity"), normalized)
        XCTAssertTrue(normalized.contains("OpenCode"), normalized)
        XCTAssertTrue(normalized.contains("Krisp-ом"), normalized)
        XCTAssertTrue(normalized.contains("промпты и промпт-инъекции"), normalized)
        XCTAssertTrue(normalized.contains("Claude Code"), normalized)
        XCTAssertTrue(normalized.contains("Claude.ru"), normalized)
        XCTAssertTrue(normalized.contains("Gemini"), normalized)
        XCTAssertEqual(normalized.components(separatedBy: "CyberED").count - 1, 3, normalized)
        XCTAssertTrue(normalized.contains("Sputnik AI"), normalized)

        // Contextual МСП -> MCP only when unambiguous AI/tooling context or direct МСП+сервер/клиент adjacency is present.
        let techMCP = CallTranscriptNormalizer.normalize(
            "Слушай, а можно подключить МСП сервер к этому проекту?",
            customExactVocabulary: [:]
        )
        XCTAssertEqual(techMCP, "Слушай, а можно подключить MCP сервер к этому проекту?")

        let agentMCP = CallTranscriptNormalizer.normalize(
            "В антигравити мы уже проверили этот МСП вчера.",
            customExactVocabulary: [:]
        )
        XCTAssertEqual(agentMCP, "В Antigravity мы уже проверили этот MCP вчера.")

        let businessMSP = CallTranscriptNormalizer.normalize(
            "Мы подключили новых клиентов из сегмента МСП и разобрали домашку по продажам.",
            customExactVocabulary: [:]
        )
        XCTAssertEqual(businessMSP, "Мы подключили новых клиентов из сегмента МСП и разобрали домашку по продажам.")

        // Custom exact dictionary must never fuzzy-corrupt similar short words (unlike Handy's Levenshtein 0.18).
        let custom = CallTranscriptNormalizer.normalize(
            "Мы обсудили раг, шаг, маг и збс ай на звонке.",
            customExactVocabulary: ["раг": "RAG", "збс ай": "ZBS Eye"]
        )
        XCTAssertEqual(custom, "Мы обсудили RAG, шаг, маг и ZBS Eye на звонке.")
    }

    func testSnapshotFiltersHistoricalSilencePhantomsAndPreservesRawSegmentEvidence() {
        let rows = [
            segment(1, .me, 1_000, 2_000, "The"),
            segment(2, .me, 3_000, 4_000, "you"),
            segment(3, .system, 5_000, 6_000, "Gracias."),
            segment(4, .system, 7_000, 8_000, "Продолжение следует..."),
            segment(5, .me, 10_000, 15_000, "Давай попробуем вайп-кодить с аж темелькой"),
            segment(6, .system, 16_000, 20_000, "Thank you, проверим в антигравити"),
        ]
        let view = CallConversationSnapshot.make(
            segments: rows,
            speakers: [],
            callStartMs: 0,
            duration: 30,
            selection: .init(),
            selfDisplayName: "Nik"
        )
        XCTAssertEqual(view.turns.count, 2)
        XCTAssertEqual(view.turns[0].text, "Давай попробуем вайбкодить с HTML-кой")
        // Underlying segment row remains untouched immutable evidence.
        XCTAssertEqual(view.turns[0].segments.first?.text, "Давай попробуем вайп-кодить с аж темелькой")
        XCTAssertEqual(view.turns[1].text, "Thank you, проверим в Antigravity")
        XCTAssertEqual(view.matching("HTML-кой").count, 1)

        // Markdown and TXT exports must also emit normalized text (both full range and boundary-clipped).
        let md = view.markdown(title: "Test Call", range: 0...30)
        XCTAssertTrue(md.contains("Давай попробуем вайбкодить с HTML-кой"), md)
        XCTAssertTrue(md.contains("Thank you, проверим в Antigravity"), md)
        XCTAssertFalse(md.contains("вайп-кодить"), md)

        let txt = view.transcript(title: "Test Call", range: 0...30)
        XCTAssertTrue(txt.contains("Давай попробуем вайбкодить с HTML-кой"), txt)
        XCTAssertTrue(txt.contains("Thank you, проверим в Antigravity"), txt)
    }
}
