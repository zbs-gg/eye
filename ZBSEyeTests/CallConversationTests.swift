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

    func testDuplicateSuppressionKeepsShortAnswersAndIsReversible() {
        let text = "This is a complete repeated sentence with several words"
        let rows = [segment(1, .me, 0, 2_000, text), segment(2, .system, 0, 2_000, text),
                    segment(3, .me, 4_000, 4_500, "Yes"), segment(4, .system, 4_000, 4_500, "Yes")]
        let view = CallConversationSnapshot.make(segments: rows, speakers: [], callStartMs: 0, duration: 5, selection: .init())
        XCTAssertEqual(view.hiddenDuplicates, 1)
        XCTAssertEqual(view.turns.flatMap(\.segments).count, 3)
        let original = CallConversationSnapshot.make(segments: rows, speakers: [], callStartMs: 0,
            duration: 5, selection: .init(hideDuplicates: false))
        XCTAssertEqual(original.turns.flatMap(\.segments).count, 4)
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
}
