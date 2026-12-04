import GRDB
import XCTest

final class MCPCallEvidenceRoutingTests: XCTestCase {
    func testMCPUsesTheSameProjectionAsRESTContract() async throws {
        let fixture = try CallAgentFixture()
        let ids = try await fixture.makeReadyCall(segmentCount: 4, micOnly: false)
        let coordinator = MCPCallEvidenceCoordinator(service: fixture.service)

        let directCandidate = try await fixture.service.envelope(callID: ids.callID)
        let direct = try XCTUnwrap(directCandidate)
        let routedCandidate = try await coordinator.envelope(callID: CallEvidenceIdentifier.call(ids.callID))
        let routed = try XCTUnwrap(routedCandidate)
        XCTAssertEqual(routed, direct)

        let transcript = try await coordinator.transcript(
            callID: CallEvidenceIdentifier.call(ids.callID),
            selector: "preferred",
            bookmarkID: nil,
            limit: 2,
            offset: 2
        )
        XCTAssertEqual(transcript.segments.map(\.text), ["line 2", "line 3"])
        XCTAssertFalse(transcript.hasMore)
    }

    func testDirectDatabaseModeIsActuallyReadOnly() async throws {
        let fixture = try CallAgentFixture()
        let ids = try await fixture.makeReadyCall(segmentCount: 1, micOnly: false)
        let path = fixture.root.appendingPathComponent("eye.sqlite").path
        let readOnly = try ZBSEyeDatabase(path: path, runMigrations: false, access: .readOnly)
        defer { try? readOnly.pool.close() }

        let service = CallEvidenceQueryService(database: readOnly)
        let envelope = try await service.envelope(callID: ids.callID)
        XCTAssertNotNil(envelope)
        do {
            try await readOnly.pool.write { db in
                try db.execute(sql: "UPDATE calls SET updatedAtMs = updatedAtMs + 1 WHERE id = ?", arguments: [ids.callID])
            }
            XCTFail("read-only MCP database accepted a write")
        } catch {
            XCTAssertTrue(true)
        }
    }

    func testCoordinatorRejectsRawAndCrossTypedIdentifiers() async throws {
        let fixture = try CallAgentFixture()
        let coordinator = MCPCallEvidenceCoordinator(service: fixture.service)

        await XCTAssertThrowsErrorAsync {
            _ = try await coordinator.envelope(callID: "1")
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await coordinator.transcript(
                callID: "bookmark:1",
                selector: "preferred",
                bookmarkID: nil,
                limit: 10,
                offset: 0
            )
        }
        XCTAssertTrue(MCPCallEvidenceCoordinator.requestsAlternateStorage(argumentKeys: ["call_id", "root"]))
        XCTAssertTrue(MCPCallEvidenceCoordinator.requestsAlternateStorage(argumentKeys: ["database_path"]))
        XCTAssertFalse(MCPCallEvidenceCoordinator.requestsAlternateStorage(argumentKeys: ["call_id", "limit"]))
    }

    func testTranscriptTurnsAttributesSpeakersDeduplicatesEchoAndRespectsSelfProfile() async throws {
        let fixture = try CallAgentFixture()
        let call = try await fixture.repository.createCall(startedAtMs: 10_000, idempotencyKey: UUID().uuidString)
        let callID = try XCTUnwrap(call.id)
        try await fixture.repository.renameCall(callID: callID, title: "Release sync", nowMs: 10_050)
        try await fixture.repository.saveSelfSpeakerName("Nik", nowMs: 10_060)

        let meSpan = try await fixture.repository.recordSourceSpan(CallSourceSpanDraft(
            callId: callID,
            source: .me,
            epoch: 0,
            sampleRate: 16_000,
            startedAtMs: 10_000,
            startSample: 0,
            startHostTimeNs: 0,
            availability: .available
        ))
        let sysSpan = try await fixture.repository.recordSourceSpan(CallSourceSpanDraft(
            callId: callID,
            source: .system,
            epoch: 0,
            sampleRate: 16_000,
            startedAtMs: 10_000,
            startSample: 0,
            startHostTimeNs: 0,
            availability: .available
        ))
        _ = try await fixture.repository.recordAudioChunk(CallAudioChunkDraft(
            callId: callID,
            sourceSpanId: try XCTUnwrap(meSpan.id),
            source: .me,
            epoch: 0,
            sequence: 0,
            mediaGeneration: 0,
            startSample: 0,
            endSample: 160_000,
            startMs: 10_000,
            endMs: 20_000,
            relativePath: "calls/\(callID)/me/chunk.pcm",
            bytes: 320_000,
            sha256: nil,
            finalized: true
        ))
        _ = try await fixture.repository.recordAudioChunk(CallAudioChunkDraft(
            callId: callID,
            sourceSpanId: try XCTUnwrap(sysSpan.id),
            source: .system,
            epoch: 0,
            sequence: 0,
            mediaGeneration: 0,
            startSample: 0,
            endSample: 160_000,
            startMs: 10_000,
            endMs: 20_000,
            relativePath: "calls/\(callID)/system/chunk.pcm",
            bytes: 320_000,
            sha256: nil,
            finalized: true
        ))
        _ = try await fixture.repository.endCall(callID: callID, idempotencyKey: UUID().uuidString, endedAtMs: 20_000)
        let finalCandidate = try await fixture.repository.claimNextTranscriptJob(nowMs: 20_100)
        let finalJob = try XCTUnwrap(finalCandidate)
        _ = try await fixture.repository.commitTranscriptJob(
            jobID: try XCTUnwrap(finalJob.id),
            segments: [
                CallTranscriptSegmentDraft(source: .me, startMs: 10_500, endMs: 12_000, text: "Let's ship Eye zero point nine."),
                CallTranscriptSegmentDraft(source: .system, startMs: 13_000, endMs: 15_500, text: "Sounds good, we will verify the release checklist today."),
                // Mic echo bleed duplicating the system segment above
                CallTranscriptSegmentDraft(source: .me, startMs: 13_100, endMs: 15_400, text: "Sounds good, we will verify the release checklist today."),
            ],
            language: "en",
            engine: "fixture",
            modelRevision: "fixture",
            degraded: false,
            nowMs: 20_200
        )
        let speakerRev = try await fixture.repository.createSpeakerRevision(
            callID: callID,
            mediaGeneration: 0,
            engine: "fixture",
            modelRevision: "fixture",
            clusters: [
                CallSpeakerClusterDraft(
                    clusterKey: "me:0",
                    displayName: nil,
                    namingProvenance: .anonymous,
                    intervals: [CallSpeakerIntervalDraft(source: .me, startMs: 10_500, endMs: 12_000)]
                ),
                CallSpeakerClusterDraft(
                    clusterKey: "system:0",
                    displayName: nil,
                    namingProvenance: .anonymous,
                    intervals: [CallSpeakerIntervalDraft(source: .system, startMs: 13_000, endMs: 15_500)]
                ),
            ],
            nowMs: 20_300
        )
        try await fixture.repository.setPreferredSpeakerRevision(
            callID: callID,
            revisionID: try XCTUnwrap(speakerRev.id)
        )
        try await fixture.repository.assignSpeakerNameInCall(
            callID: callID,
            clusterKey: "system:0",
            displayName: "Alice",
            nowMs: 20_400
        )

        let coordinator = MCPCallEvidenceCoordinator(service: fixture.service)
        let typedCallID = CallEvidenceIdentifier.call(callID)
        let turnsPage = try await coordinator.transcriptTurns(
            callID: typedCallID,
            selector: "preferred",
            bookmarkID: nil,
            limit: 10,
            offset: 0
        )

        XCTAssertEqual(turnsPage.title, "Release sync")
        XCTAssertEqual(turnsPage.hiddenDuplicates, 1)
        XCTAssertEqual(turnsPage.speakers, ["Nik", "Alice"])
        XCTAssertEqual(turnsPage.turns.count, 2)
        XCTAssertEqual(turnsPage.turns[0].speaker, "Nik")
        XCTAssertEqual(turnsPage.turns[0].source, .me)
        XCTAssertEqual(turnsPage.turns[0].text, "Let's ship Eye zero point nine.")
        XCTAssertEqual(turnsPage.turns[1].speaker, "Alice")
        XCTAssertEqual(turnsPage.turns[1].source, .system)
        XCTAssertEqual(turnsPage.turns[1].text, "Sounds good, we will verify the release checklist today.")
        XCTAssertFalse(turnsPage.hasMore)

        let paged = try await coordinator.transcriptTurns(
            callID: typedCallID,
            selector: "preferred",
            bookmarkID: nil,
            limit: 1,
            offset: 0
        )
        XCTAssertEqual(paged.turns.count, 1)
        XCTAssertTrue(paged.hasMore)
        XCTAssertEqual(paged.nextOffset, 1)

        // Raw mode preserves all 3 underlying segments.
        let raw = try await coordinator.transcript(
            callID: typedCallID,
            selector: "preferred",
            bookmarkID: nil,
            limit: 10,
            offset: 0
        )
        XCTAssertEqual(raw.segments.count, 3)
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("expected error", file: file, line: line)
    } catch {}
}
