import Foundation
import GRDB

enum CallTranscriptSelector: String, Codable, Sendable {
    case preferred
    case bookmark
}

enum CallEvidenceStatus: String, Codable, Sendable {
    case recording
    case processing
    case retryable
    case ready
    case degraded
}

enum CallEvidenceSourceHealth: String, Codable, Sendable {
    case available
    case gapped
    case missing
}

enum CallSpeakerEvidenceStatus: String, Codable, Sendable {
    case unavailable
    case processing
    case ready
    case degraded
}

enum CallEvidenceRequestError: Error, Equatable, Sendable {
    case invalidIdentifier
    case invalidPagination
    case invalidSelector
    case bookmarkRequired
    case bookmarkDoesNotBelongToCall
    case notFound
}

enum CallEvidenceContract {
    static let maximumPage = 100
    static let maximumOffset = 1_000_000
    static let maximumEvidenceReferences = 200
}

struct CallEvidencePageRequest: Sendable, Equatable {
    let limit: Int
    let offset: Int

    init(limit: Int, offset: Int) throws {
        guard (1...CallEvidenceContract.maximumPage).contains(limit),
              offset >= 0,
              offset <= CallEvidenceContract.maximumOffset,
              offset <= Int.max - limit else {
            throw CallEvidenceRequestError.invalidPagination
        }
        self.limit = limit
        self.offset = offset
    }
}

enum CallEvidenceIdentifier {
    static func call(_ id: Int64) -> String { "call:\(id)" }
    static func bookmark(_ id: Int64) -> String { "bookmark:\(id)" }
    static func revision(_ id: Int64) -> String { "call-transcript-revision:\(id)" }
    static func speakerRevision(_ id: Int64) -> String { "call-speaker-revision:\(id)" }
    static func segment(_ id: Int64) -> String { "call-transcript-segment:\(id)" }
    static func audioChunk(_ id: Int64) -> String { "call-audio-chunk:\(id)" }
    static func videoSegment(_ id: Int64) -> String { "call-video-segment:\(id)" }

    static func parseCall(_ value: String) -> Int64? { parse(value, prefix: "call:") }
    static func parseBookmark(_ value: String) -> Int64? { parse(value, prefix: "bookmark:") }
    static func parseAudioChunk(_ value: String) -> Int64? { parse(value, prefix: "call-audio-chunk:") }
    static func parseVideoSegment(_ value: String) -> Int64? { parse(value, prefix: "call-video-segment:") }

    private static func parse(_ value: String, prefix: String) -> Int64? {
        guard value.hasPrefix(prefix),
              let id = Int64(value.dropFirst(prefix.count)),
              id > 0 else { return nil }
        return id
    }
}

struct CallEvidenceSummary: Codable, Sendable, Equatable {
    let callId: String
    let startTs: Int64
    let endTs: Int64?
    let state: CallLifecycleState
    let status: CallEvidenceStatus
    let retryable: Bool
    let preferredRevisionKind: CallTranscriptRevisionKind?
    let title: String?
    let participants: [String]
    let sourceApp: String?
    let bookmarkCount: Int
    let speakerStatus: CallSpeakerEvidenceStatus
    let recordingMode: CallRecordingMode
}

struct CallEvidenceListPage: Codable, Sendable, Equatable {
    let query: String?
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let nextOffset: Int?
    let calls: [CallEvidenceSummary]
}

struct CallEvidenceSource: Codable, Sendable, Equatable {
    let source: CallAudioSource
    let health: CallEvidenceSourceHealth
    let spanCount: Int
    let gapCount: Int
    let coveredFromMs: Int64?
    let coveredToMs: Int64?
}

struct CallEvidenceCoverage: Codable, Sendable, Equatable {
    let logicalStartMs: Int64
    let logicalEndMs: Int64?
    let complete: Bool
    let hasExplicitGaps: Bool
}

struct CallEvidenceRevision: Codable, Sendable, Equatable {
    let revisionId: String
    let kind: CallTranscriptRevisionKind
    let state: CallTranscriptRevisionState
    let language: String
    let engine: String
    let modelRevision: String
    let logicalStartMs: Int64
    let logicalEndMs: Int64
}

struct CallEvidenceReference: Codable, Sendable, Equatable {
    let evidenceId: String
    let source: CallAudioSource
    let startMs: Int64
    let endMs: Int64
    let bytes: Int64
}

struct CallEvidenceVideoSegment: Codable, Sendable, Equatable {
    let evidenceId: String
    let startMs: Int64
    let endMs: Int64
    let width: Int
    let height: Int
    let fps: Int
    let codec: CallVideoCodec
    let bytes: Int64
    let audioMuxed: Bool
}

struct CallEvidenceVideoGap: Codable, Sendable, Equatable {
    let startMs: Int64
    let endMs: Int64
    let reason: String
}

struct CallEvidenceVideo: Codable, Sendable, Equatable {
    let requested: Bool
    let available: Bool
    let segments: [CallEvidenceVideoSegment]
    let gaps: [CallEvidenceVideoGap]
    let truncated: Bool
}

struct CallEvidenceContext: Codable, Sendable, Equatable {
    let captureOwner: CallCaptureOwner
    let disposition: CallCaptureDisposition
    let title: String?
    let participants: [String]
    let sourceApp: String?
}

struct CallEvidenceSpeakerInterval: Codable, Sendable, Equatable {
    let source: CallAudioSource
    let startMs: Int64
    let endMs: Int64
}

struct CallEvidenceSpeaker: Codable, Sendable, Equatable {
    let clusterKey: String
    var label: String
    let namingProvenance: CallSpeakerNamingProvenance
    let intervals: [CallEvidenceSpeakerInterval]
    /// Same labeling as transcript turns (`CallSpeakerDirectory`); nil only for legacy payloads.
    var kind: CallSpeakerKind? = nil
}

struct CallEvidenceSpeakerRevision: Codable, Sendable, Equatable {
    let revisionId: String
    let state: CallSpeakerRevisionState
    let engine: String
    let modelRevision: String
    let canUndoCorrection: Bool
    let speakers: [CallEvidenceSpeaker]
    let intervalsTruncated: Bool
}

struct CallEvidenceEnvelope: Codable, Sendable, Equatable {
    let callId: String
    let startTs: Int64
    let endTs: Int64?
    let state: CallLifecycleState
    let status: CallEvidenceStatus
    let retryable: Bool
    let degradationCode: String?
    let coverage: CallEvidenceCoverage
    let sources: [CallEvidenceSource]
    let context: CallEvidenceContext?
    let preferredRevision: CallEvidenceRevision?
    let preferredSpeakerRevision: CallEvidenceSpeakerRevision?
    let speakerStatus: CallSpeakerEvidenceStatus
    let bookmarkCount: Int
    let evidence: [CallEvidenceReference]
    let evidenceTruncated: Bool
    let initialRecordingMode: CallRecordingMode
    let recordingMode: CallRecordingMode
    let video: CallEvidenceVideo
}

struct CallEvidenceBookmark: Codable, Sendable, Equatable {
    let bookmarkId: String
    let callId: String
    let ordinal: Int
    let acceptedAtMs: Int64
    let logicalStartMs: Int64
    let logicalEndMs: Int64
    let state: CallBookmarkState
    let retryable: Bool
}

struct CallEvidenceBookmarkPage: Codable, Sendable, Equatable {
    let callId: String
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let nextOffset: Int?
    let bookmarks: [CallEvidenceBookmark]
}

struct CallEvidenceTranscriptSegment: Codable, Sendable, Equatable {
    let segmentId: String
    let ordinal: Int
    let source: CallAudioSource
    let startMs: Int64
    let endMs: Int64
    let text: String
}

struct CallEvidenceTranscriptPage: Codable, Sendable, Equatable {
    let callId: String
    let selector: CallTranscriptSelector
    let bookmarkId: String?
    let revision: CallEvidenceRevision?
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let nextOffset: Int?
    let segments: [CallEvidenceTranscriptSegment]
}

struct CallEvidenceTranscriptTurn: Codable, Sendable, Equatable {
    let ordinal: Int
    let speaker: String
    /// Stable for the whole Call: `owner`, a cluster key, or nil for an undetermined voice.
    let speakerId: String?
    let speakerKind: CallSpeakerKind
    let source: CallAudioSource
    let startClock: String
    let startMs: Int64
    let endMs: Int64
    let text: String
}

struct CallEvidenceTurnsPage: Codable, Sendable, Equatable {
    let callId: String
    let title: String?
    let selector: CallTranscriptSelector
    let bookmarkId: String?
    let revision: CallEvidenceRevision?
    let speakers: [String]
    let hiddenDuplicates: Int
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let nextOffset: Int?
    let turns: [CallEvidenceTranscriptTurn]
}

struct CallAudioEvidenceFile: Sendable, Equatable {
    let reference: CallEvidenceReference
    let relativePath: String
}

struct CallVideoEvidenceFile: Sendable, Equatable {
    let reference: CallEvidenceVideoSegment
    let relativePath: String
}

struct CallTranscriptRevisionSummary: Sendable, Equatable, FetchableRecord, Decodable {
    let id: Int64
    let kind: CallTranscriptRevisionKind
    let state: CallTranscriptRevisionState
}

struct CallEvidencePage: Sendable, Equatable {
    let call: CallRow
    let sourceSpans: [CallSourceSpanRow]
    let sourceSpansTruncated: Bool
    let sourceGaps: [CallSourceGapRow]
    let sourceGapsTruncated: Bool
    let bookmarks: [CallBookmarkRow]
    let bookmarksTruncated: Bool
    let finalJob: CallTranscriptJobRow?
    let preferredRevision: CallTranscriptRevisionSummary?
    let projectionGaps: [CallTranscriptProjectionGapRow]
    let projectionGapsTruncated: Bool
    let segments: [CallTranscriptSegmentRow]
    let segmentOffset: Int
    let hasMoreSegments: Bool
    let videoSpans: [CallVideoSpanRow]
    let videoSegments: [CallVideoSegmentRow]
    let videoGaps: [CallVideoGapRow]
    let videoTruncated: Bool

    init(
        call: CallRow,
        sourceSpans: [CallSourceSpanRow],
        sourceSpansTruncated: Bool,
        sourceGaps: [CallSourceGapRow],
        sourceGapsTruncated: Bool,
        bookmarks: [CallBookmarkRow],
        bookmarksTruncated: Bool,
        finalJob: CallTranscriptJobRow?,
        preferredRevision: CallTranscriptRevisionSummary?,
        projectionGaps: [CallTranscriptProjectionGapRow],
        projectionGapsTruncated: Bool,
        segments: [CallTranscriptSegmentRow],
        segmentOffset: Int,
        hasMoreSegments: Bool,
        videoSpans: [CallVideoSpanRow] = [],
        videoSegments: [CallVideoSegmentRow] = [],
        videoGaps: [CallVideoGapRow] = [],
        videoTruncated: Bool = false
    ) {
        self.call = call
        self.sourceSpans = sourceSpans
        self.sourceSpansTruncated = sourceSpansTruncated
        self.sourceGaps = sourceGaps
        self.sourceGapsTruncated = sourceGapsTruncated
        self.bookmarks = bookmarks
        self.bookmarksTruncated = bookmarksTruncated
        self.finalJob = finalJob
        self.preferredRevision = preferredRevision
        self.projectionGaps = projectionGaps
        self.projectionGapsTruncated = projectionGapsTruncated
        self.segments = segments
        self.segmentOffset = segmentOffset
        self.hasMoreSegments = hasMoreSegments
        self.videoSpans = videoSpans
        self.videoSegments = videoSegments
        self.videoGaps = videoGaps
        self.videoTruncated = videoTruncated
    }
}

/// Bounded, read-only projection used by the compact call strip and Call
/// Detail. Search/Timeline/REST/MCP extend this same evidence vocabulary in
/// later units instead of teaching each surface its own call semantics.
actor CallEvidenceQueryService {
    static let maximumSegmentPage = 200
    static let maximumSourceSpans = 512
    static let maximumSourceGaps = 1_000
    static let maximumBookmarks = 1_000
    static let maximumProjectionGaps = 1_000
    static let maximumSpeakerIntervals = 5_000
    static let maximumVideoItems = 2_000

    private struct TurnsSnapshotCacheKey: Equatable, Sendable {
        let callID: Int64
        let mediaGeneration: Int
        let revisionID: Int64
        let speakerRevisionID: Int64?
        let selectionJSON: String?
        let selfName: String?
        let callEndTs: Int64?
        let customVocabulary: [String: String]?
    }

    private struct CachedTurnsSnapshot: Sendable {
        let key: TurnsSnapshotCacheKey
        let snapshot: CallConversationSnapshot
    }

    private let database: ZBSEyeDatabase
    private var cachedTurnsSnapshot: CachedTurnsSnapshot?

    init(database: ZBSEyeDatabase) {
        self.database = database
    }

    func effectiveVocabulary(callID: Int64) async throws -> CallEffectiveVocabularySnapshot {
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }
        return try await database.pool.read { db in
            try CallVocabularyService.loadEffectiveVocabulary(forCallID: callID, db: db)
        }
    }

    func mediaBytes(callID: Int64) async throws -> Int64 {
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }
        return try await database.pool.read { db in
            let audio = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(bytes), 0) FROM call_audio_chunks WHERE callId = ?",
                arguments: [callID]
            ) ?? 0
            let video = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(bytes), 0) FROM call_video_segments WHERE callId = ?",
                arguments: [callID]
            ) ?? 0
            let sum = audio.addingReportingOverflow(video)
            return sum.overflow ? Int64.max : sum.partialValue
        }
    }

    func playbackChunks(callID: Int64, source: CallAudioSource) async throws -> [CallPlaybackChunk] {
        let snapshot = try await conversationAudio(callID: callID)
        return source == .me ? snapshot.microphone : snapshot.system
    }

    func conversationAudio(callID: Int64) async throws -> CallConversationAudioSnapshot {
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }
        return try await database.pool.read { db in
            guard let call = try CallRow.fetchOne(db, key: callID) else {
                throw CallEvidenceRequestError.notFound
            }
            let rows = try CallAudioChunkRow.fetchAll(db, sql: """
                SELECT * FROM call_audio_chunks
                WHERE callId = ? AND mediaGeneration = ? AND finalized = 1
                ORDER BY startMs, epoch, sequence, id
                """, arguments: [callID, call.mediaGeneration])
            func chunks(_ source: CallAudioSource) -> [CallPlaybackChunk] {
                rows.filter { $0.source == source }.map { row in
                    let start = max(0, (row.startMs - call.startTs) * 16)
                    return CallPlaybackChunk(relativePath: row.relativePath, startSample: start,
                        endSample: start + row.endSample - row.startSample, bytes: row.bytes)
                }
            }
            return CallConversationAudioSnapshot(callID: callID, mediaGeneration: call.mediaGeneration,
                durationSeconds: max(0, Double((call.endTs ?? call.startTs) - call.startTs) / 1_000),
                microphone: chunks(.me), system: chunks(.system))
        }
    }

    func conversationSelection(callID: Int64) async throws -> CallConversationSelection {
        try await database.pool.read { db in
            guard let json = try String.fetchOne(db, sql: """
                SELECT s.selectionJSON FROM call_conversation_settings s
                JOIN calls c ON c.id = s.callId AND c.mediaGeneration = s.mediaGeneration
                WHERE s.callId = ?
                """, arguments: [callID]), let data = json.data(using: .utf8) else {
                return CallConversationSelection()
            }
            return try JSONDecoder().decode(CallConversationSelection.self, from: data)
        }
    }

    func knownSpeakers() async throws -> (speakers: [CallKnownSpeaker], selfName: String?) {
        try await database.pool.read { db in
            let rows = try CallSpeakerProfileRow.fetchAll(
                db,
                sql: "SELECT * FROM call_speaker_profiles ORDER BY isSelf DESC, updatedAtMs DESC, displayName ASC"
            )
            let speakers = rows.map {
                CallKnownSpeaker(
                    displayName: $0.displayName,
                    isSelf: $0.isSelf,
                    hasVoiceprint: $0.embeddingBlob != nil
                )
            }
            let selfName = rows.first(where: \.isSelf)?.displayName
            return (speakers, selfName)
        }
    }

    func listCalls(
        query: String? = nil,
        fromMs: Int64? = nil,
        toMs: Int64? = nil,
        limit: Int = 25,
        offset: Int = 0
    ) async throws -> CallEvidenceListPage {
        let page = try CallEvidencePageRequest(limit: limit, offset: offset)
        let normalizedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let from = fromMs ?? 0
        let to = toMs ?? Int64.max
        guard from <= to else { throw CallEvidenceRequestError.invalidPagination }
        let match = normalizedQuery.map(SearchService.ftsQuery) ?? ""
        let (hasMore, calls): (Bool, [CallEvidenceSummary]) = try await database.pool.read { db in
            let commonProjection = """
                SELECT c.*,
                       r.kind AS revisionKind,
                       r.state AS revisionState,
                       ctx.title AS callTitle,
                       ctx.participantsJSON AS participantsJSON,
                       (SELECT json_group_array(named.displayName)
                        FROM (
                            SELECT displayName FROM call_speaker_clusters
                            WHERE revisionId = c.preferredSpeakerRevisionId
                              AND displayName IS NOT NULL
                            ORDER BY ordinal, id
                        ) named) AS namedSpeakersJSON,
                       ctx.sourceAppName AS sourceAppName,
                       (SELECT COUNT(*) FROM call_bookmarks b WHERE b.callId = c.id) AS bookmarkCount,
                       sr.state AS speakerRevisionState,
                       (SELECT j.state FROM call_transcript_jobs j
                        WHERE j.callId = c.id AND j.mediaGeneration = c.mediaGeneration AND j.kind = 'final'
                        ORDER BY j.id DESC LIMIT 1) AS finalJobState
                """
            let rows: [Row]
            if let normalizedQuery, !normalizedQuery.isEmpty {
                guard !match.isEmpty else { return (false, []) }
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        WITH transcript_hits AS (
                            SELECT DISTINCT call_id
                            FROM call_transcript_fts
                            WHERE call_transcript_fts MATCH ?
                        ), hits AS (
                            SELECT c.id AS call_id, c.startTs
                            FROM calls c
                            LEFT JOIN call_context context_match ON context_match.callId = c.id
                            WHERE (
                                  c.id IN (SELECT call_id FROM transcript_hits)
                                  OR eye_icontains(COALESCE(context_match.title, ''), ?)
                                  OR eye_icontains(COALESCE(context_match.participantsJSON, ''), ?)
                                  OR eye_icontains(COALESCE(context_match.sourceAppName, ''), ?)
                                  OR EXISTS (
                                      SELECT 1 FROM call_speaker_clusters sc
                                      WHERE sc.revisionId = c.preferredSpeakerRevisionId
                                        AND eye_icontains(COALESCE(sc.displayName, ''), ?)
                                  )
                                )
                              AND c.startTs <= ?
                              AND COALESCE(c.endTs, c.startTs) >= ?
                            ORDER BY c.startTs DESC, c.id DESC
                            LIMIT ? OFFSET ?
                        )
                        \(commonProjection)
                        FROM hits h
                        JOIN calls c ON c.id = h.call_id
                        LEFT JOIN call_transcript_revisions r ON r.id = c.preferredRevisionId
                        LEFT JOIN call_context ctx ON ctx.callId = c.id
                        LEFT JOIN call_speaker_revisions sr ON sr.id = COALESCE(
                            c.preferredSpeakerRevisionId,
                            (
                                SELECT latest.id FROM call_speaker_revisions latest
                                WHERE latest.callId = c.id
                                  AND latest.mediaGeneration = c.mediaGeneration
                                ORDER BY latest.createdAtMs DESC, latest.id DESC LIMIT 1
                            )
                        )
                        ORDER BY c.startTs DESC, c.id DESC
                        """,
                    arguments: [
                        match,
                        normalizedQuery,
                        normalizedQuery,
                        normalizedQuery,
                        normalizedQuery,
                        to,
                        from,
                        page.limit + 1,
                        page.offset,
                    ]
                )
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        \(commonProjection)
                        FROM calls c
                        LEFT JOIN call_transcript_revisions r ON r.id = c.preferredRevisionId
                        LEFT JOIN call_context ctx ON ctx.callId = c.id
                        LEFT JOIN call_speaker_revisions sr ON sr.id = COALESCE(
                            c.preferredSpeakerRevisionId,
                            (
                                SELECT latest.id FROM call_speaker_revisions latest
                                WHERE latest.callId = c.id
                                  AND latest.mediaGeneration = c.mediaGeneration
                                ORDER BY latest.createdAtMs DESC, latest.id DESC LIMIT 1
                            )
                        )
                        WHERE c.startTs <= ? AND COALESCE(c.endTs, c.startTs) >= ?
                        ORDER BY c.startTs DESC, c.id DESC
                        LIMIT ? OFFSET ?
                        """,
                    arguments: [to, from, page.limit + 1, page.offset]
                )
            }
            let hasMore = rows.count > page.limit
            let calls = try rows.prefix(page.limit).map(Self.summary)
            return (hasMore, calls)
        }
        return CallEvidenceListPage(
            query: normalizedQuery?.isEmpty == false ? normalizedQuery : nil,
            limit: page.limit,
            offset: page.offset,
            hasMore: hasMore,
            nextOffset: hasMore ? page.offset + calls.count : nil,
            calls: calls
        )
    }

    func envelope(callID: Int64, includeAllSpeakerIntervals: Bool = false) async throws -> CallEvidenceEnvelope? {
        guard callID > 0, let page = try await call(id: callID, segmentLimit: 1) else { return nil }
        let extra = try await database.pool.read { db -> (
            CallTranscriptRevisionRow?, Int, [CallAudioChunkRow], CallContextRow?,
            CallSpeakerRevisionRow?, [CallSpeakerClusterRow], [CallSpeakerIntervalRow],
            CallSpeakerRevisionState?
        ) in
            let revision = try page.call.preferredRevisionId.flatMap { try CallTranscriptRevisionRow.fetchOne(db, key: $0) }
            let context = try CallContextRow.fetchOne(db, key: callID)
            let speakerRevision = try page.call.preferredSpeakerRevisionId.flatMap {
                try CallSpeakerRevisionRow.fetchOne(db, key: $0)
            }
            let latestSpeakerState = try String.fetchOne(
                db,
                sql: """
                    SELECT state FROM call_speaker_revisions
                    WHERE callId = ? AND mediaGeneration = ?
                    ORDER BY createdAtMs DESC, id DESC LIMIT 1
                    """,
                arguments: [callID, page.call.mediaGeneration]
            ).flatMap(CallSpeakerRevisionState.init(rawValue:))
            let speakerClusters: [CallSpeakerClusterRow]
            let speakerIntervals: [CallSpeakerIntervalRow]
            if let speakerRevisionID = speakerRevision?.id {
                speakerClusters = try CallSpeakerClusterRow.fetchAll(
                    db,
                    sql: "SELECT * FROM call_speaker_clusters WHERE revisionId = ? ORDER BY ordinal, id",
                    arguments: [speakerRevisionID]
                )
                speakerIntervals = try CallSpeakerIntervalRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM call_speaker_intervals
                        WHERE revisionId = ? ORDER BY startMs, id
                        """,
                    arguments: [speakerRevisionID]
                )
            } else {
                speakerClusters = []
                speakerIntervals = []
            }
            let bookmarkCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM call_bookmarks WHERE callId = ?",
                arguments: [callID]
            ) ?? 0
            let chunks = try CallAudioChunkRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_audio_chunks
                    WHERE callId = ? AND mediaGeneration = ? AND finalized = 1
                    ORDER BY startMs, source, epoch, sequence, id
                    LIMIT ?
                    """,
                arguments: [callID, page.call.mediaGeneration, CallEvidenceContract.maximumEvidenceReferences + 1]
            )
            return (
                revision, bookmarkCount, chunks, context,
                speakerRevision, speakerClusters, speakerIntervals, latestSpeakerState
            )
        }
        let (
            revisionRow, bookmarkCount, chunkRows, contextRow,
            speakerRevisionRow, speakerClusterRows, speakerIntervalRows, latestSpeakerState
        ) = extra
        let selfName = try await database.pool.read { db in try Self.selfSpeakerName(db) }
        let sourceGaps = page.sourceGaps
        let sources = CallAudioSource.allCasesForEvidence.map { source in
            Self.sourceProjection(source: source, spans: page.sourceSpans, gaps: sourceGaps)
        }
        let hasExplicitGaps = sources.contains { $0.health != .available }
        let status = Self.status(call: page.call, finalJobState: page.finalJob?.state, preferredKind: revisionRow?.kind)
        let evidenceRows = Array(chunkRows.prefix(CallEvidenceContract.maximumEvidenceReferences))
        let videoSegments = page.videoSegments.compactMap(Self.videoProjection)
        let video = CallEvidenceVideo(
            requested: page.call.initialRecordingMode.recordsVideo
                || page.call.recordingMode.recordsVideo
                || !page.videoSpans.isEmpty,
            available: !videoSegments.isEmpty,
            segments: videoSegments,
            gaps: page.videoGaps.map {
                CallEvidenceVideoGap(startMs: $0.startMs, endMs: $0.endMs, reason: $0.reason)
            },
            truncated: page.videoTruncated
        )
        return CallEvidenceEnvelope(
            callId: CallEvidenceIdentifier.call(callID),
            startTs: page.call.startTs,
            endTs: page.call.endTs,
            state: page.call.state,
            status: status,
            retryable: status == .retryable,
            degradationCode: page.call.degradationReason,
            coverage: CallEvidenceCoverage(
                logicalStartMs: page.call.startTs,
                logicalEndMs: page.call.endTs,
                complete: page.call.endTs != nil && !hasExplicitGaps,
                hasExplicitGaps: hasExplicitGaps
            ),
            sources: sources,
            context: contextRow.map(Self.contextProjection),
            preferredRevision: revisionRow.map(Self.revisionProjection),
            preferredSpeakerRevision: Self.speakerProjection(
                revision: speakerRevisionRow,
                clusters: speakerClusterRows,
                intervals: speakerIntervalRows,
                selfDisplayName: selfName,
                truncateIntervals: !includeAllSpeakerIntervals
            ),
            speakerStatus: Self.speakerStatus(
                call: page.call,
                revisionState: latestSpeakerState
            ),
            bookmarkCount: bookmarkCount,
            evidence: evidenceRows.compactMap(Self.evidenceProjection),
            evidenceTruncated: chunkRows.count > CallEvidenceContract.maximumEvidenceReferences,
            initialRecordingMode: page.call.initialRecordingMode,
            recordingMode: page.call.recordingMode,
            video: video
        )
    }

    func bookmarks(
        callID: Int64,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> CallEvidenceBookmarkPage {
        let page = try CallEvidencePageRequest(limit: limit, offset: offset)
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }
        let rows = try await database.pool.read { db in
            guard try CallRow.fetchOne(db, key: callID) != nil else {
                throw CallEvidenceRequestError.notFound
            }
            return try CallBookmarkRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_bookmarks WHERE callId = ?
                    ORDER BY ordinal, id LIMIT ? OFFSET ?
                    """,
                arguments: [callID, page.limit + 1, page.offset]
            )
        }
        let hasMore = rows.count > page.limit
        let items = rows.prefix(page.limit).compactMap { row -> CallEvidenceBookmark? in
            guard let id = row.id else { return nil }
            return CallEvidenceBookmark(
                bookmarkId: CallEvidenceIdentifier.bookmark(id),
                callId: CallEvidenceIdentifier.call(callID),
                ordinal: row.ordinal,
                acceptedAtMs: row.acceptedAtMs,
                logicalStartMs: row.logicalStartMs,
                logicalEndMs: row.logicalEndMs,
                state: row.state,
                retryable: row.state == .failed
            )
        }
        return CallEvidenceBookmarkPage(
            callId: CallEvidenceIdentifier.call(callID),
            limit: page.limit,
            offset: page.offset,
            hasMore: hasMore,
            nextOffset: hasMore ? page.offset + items.count : nil,
            bookmarks: items
        )
    }

    func transcript(
        callID: Int64,
        selector: CallTranscriptSelector,
        bookmarkID: Int64?,
        limit: Int = 80,
        offset: Int = 0
    ) async throws -> CallEvidenceTranscriptPage {
        let page = try CallEvidencePageRequest(limit: limit, offset: offset)
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }
        return try await database.pool.read { db in
            guard let call = try CallRow.fetchOne(db, key: callID) else {
                throw CallEvidenceRequestError.notFound
            }
            var selectedBookmark: CallBookmarkRow?
            let revisionID: Int64?
            switch selector {
            case .preferred:
                guard bookmarkID == nil else { throw CallEvidenceRequestError.invalidSelector }
                revisionID = call.preferredRevisionId
            case .bookmark:
                guard let bookmarkID else { throw CallEvidenceRequestError.bookmarkRequired }
                guard let bookmark = try CallBookmarkRow.fetchOne(db, key: bookmarkID), bookmark.callId == callID else {
                    throw CallEvidenceRequestError.bookmarkDoesNotBelongToCall
                }
                selectedBookmark = bookmark
                let checkpointRevisionID = try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT r.id
                        FROM call_transcript_revisions r
                        JOIN call_transcript_jobs j ON j.id = r.jobId
                        WHERE r.callId = ? AND r.mediaGeneration = ? AND r.state = 'ready'
                          AND j.bookmarkId = ?
                        ORDER BY r.createdAtMs DESC, r.id DESC LIMIT 1
                        """,
                    arguments: [callID, call.mediaGeneration, bookmarkID]
                )
                if let checkpointRevisionID {
                    revisionID = checkpointRevisionID
                } else {
                    // A selected-conversation pass may cover only the middle of the Call.
                    // Preserve older bookmarks using the saved final that covers their whole range.
                    // A privacy mutation changes the generation, so old evidence cannot reappear.
                    revisionID = try Int64.fetchOne(db, sql: """
                        SELECT id FROM call_transcript_revisions
                        WHERE callId = ? AND mediaGeneration = ? AND kind = ? AND state = ?
                          AND logicalStartMs <= ? AND logicalEndMs >= ?
                        ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END, createdAtMs DESC, id DESC
                        LIMIT 1
                        """, arguments: [callID, call.mediaGeneration,
                            CallTranscriptRevisionKind.final.rawValue, CallTranscriptRevisionState.ready.rawValue,
                            bookmark.logicalStartMs, bookmark.logicalEndMs, call.preferredRevisionId ?? -1])
                }
            }
            let revision = try revisionID.flatMap { try CallTranscriptRevisionRow.fetchOne(db, key: $0) }
            guard let revision else {
                return CallEvidenceTranscriptPage(
                    callId: CallEvidenceIdentifier.call(callID),
                    selector: selector,
                    bookmarkId: bookmarkID.map(CallEvidenceIdentifier.bookmark),
                    revision: nil,
                    limit: page.limit,
                    offset: page.offset,
                    hasMore: false,
                    nextOffset: nil,
                    segments: []
                )
            }
            var arguments: StatementArguments = [revision.id ?? 0]
            var rangeClause = ""
            if let bookmark = selectedBookmark, revision.kind == .final {
                rangeClause = "AND endMs > ? AND startMs < ?"
                arguments += [bookmark.logicalStartMs, bookmark.logicalEndMs]
            }
            arguments += [page.limit + 1, page.offset]
            let rows = try CallTranscriptSegmentRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_transcript_segments
                    WHERE revisionId = ? \(rangeClause)
                    ORDER BY ordinal, id LIMIT ? OFFSET ?
                    """,
                arguments: arguments
            )
            let hasMore = rows.count > page.limit
            let segments = rows.prefix(page.limit).compactMap { row -> CallEvidenceTranscriptSegment? in
                guard let id = row.id else { return nil }
                return CallEvidenceTranscriptSegment(
                    segmentId: CallEvidenceIdentifier.segment(id),
                    ordinal: row.ordinal,
                    source: row.source,
                    startMs: row.startMs,
                    endMs: row.endMs,
                    text: row.text
                )
            }
            return CallEvidenceTranscriptPage(
                callId: CallEvidenceIdentifier.call(callID),
                selector: selector,
                bookmarkId: bookmarkID.map(CallEvidenceIdentifier.bookmark),
                revision: Self.revisionProjection(revision),
                limit: page.limit,
                offset: page.offset,
                hasMore: hasMore,
                nextOffset: hasMore ? page.offset + segments.count : nil,
                segments: segments
            )
        }
    }

    /// Returns speaker-attributed, echo-deduplicated conversation turns built through the same
    /// `CallConversationSnapshot` projector used by the Call UI and Call-scoped Ask.
    func transcriptTurns(
        callID: Int64,
        selector: CallTranscriptSelector = .preferred,
        bookmarkID: Int64? = nil,
        limit: Int = 80,
        offset: Int = 0
    ) async throws -> CallEvidenceTurnsPage {
        let page = try CallEvidencePageRequest(limit: limit, offset: offset)
        guard callID > 0 else { throw CallEvidenceRequestError.invalidIdentifier }

        let meta = try await database.pool.read { db -> (
            call: CallRow,
            title: String?,
            revision: CallTranscriptRevisionRow?,
            selectedBookmark: CallBookmarkRow?,
            speakerRevision: CallSpeakerRevisionRow?,
            selectionJSON: String?,
            selfName: String?
        ) in
            guard let call = try CallRow.fetchOne(db, key: callID) else {
                throw CallEvidenceRequestError.notFound
            }
            let context = try CallContextRow.fetchOne(db, key: callID)
            var selectedBookmark: CallBookmarkRow?
            let revisionID: Int64?
            switch selector {
            case .preferred:
                guard bookmarkID == nil else { throw CallEvidenceRequestError.invalidSelector }
                revisionID = call.preferredRevisionId
            case .bookmark:
                guard let bookmarkID else { throw CallEvidenceRequestError.bookmarkRequired }
                guard let bookmark = try CallBookmarkRow.fetchOne(db, key: bookmarkID),
                      bookmark.callId == callID else {
                    throw CallEvidenceRequestError.bookmarkDoesNotBelongToCall
                }
                selectedBookmark = bookmark
                let checkpointRevisionID = try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT r.id
                        FROM call_transcript_revisions r
                        JOIN call_transcript_jobs j ON j.id = r.jobId
                        WHERE r.callId = ? AND r.mediaGeneration = ? AND r.state = 'ready'
                          AND j.bookmarkId = ?
                        ORDER BY r.createdAtMs DESC, r.id DESC LIMIT 1
                        """,
                    arguments: [callID, call.mediaGeneration, bookmarkID]
                )
                if let checkpointRevisionID {
                    revisionID = checkpointRevisionID
                } else {
                    revisionID = try Int64.fetchOne(db, sql: """
                        SELECT id FROM call_transcript_revisions
                        WHERE callId = ? AND mediaGeneration = ? AND kind = ? AND state = ?
                          AND logicalStartMs <= ? AND logicalEndMs >= ?
                        ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END, createdAtMs DESC, id DESC
                        LIMIT 1
                        """, arguments: [callID, call.mediaGeneration,
                            CallTranscriptRevisionKind.final.rawValue, CallTranscriptRevisionState.ready.rawValue,
                            bookmark.logicalStartMs, bookmark.logicalEndMs, call.preferredRevisionId ?? -1])
                }
            }
            let revision = try revisionID.flatMap { try CallTranscriptRevisionRow.fetchOne(db, key: $0) }
            let speakerRevision: CallSpeakerRevisionRow?
            if let speakerRevID = call.preferredSpeakerRevisionId,
               let row = try CallSpeakerRevisionRow.fetchOne(db, key: speakerRevID),
               row.state == .ready,
               row.mediaGeneration == call.mediaGeneration {
                speakerRevision = row
            } else {
                speakerRevision = nil
            }
            let selfName = try Self.selfSpeakerName(db)
            let selectionJSON: String?
            if selector == .preferred,
               (try? db.tableExists("call_conversation_settings")) == true {
                selectionJSON = try String.fetchOne(db, sql: """
                    SELECT s.selectionJSON FROM call_conversation_settings s
                    JOIN calls c ON c.id = s.callId AND c.mediaGeneration = s.mediaGeneration
                    WHERE s.callId = ?
                    """, arguments: [callID])
            } else {
                selectionJSON = nil
            }
            return (call, context?.title, revision, selectedBookmark, speakerRevision, selectionJSON, selfName)
        }

        guard let revision = meta.revision, let revisionID = revision.id else {
            return CallEvidenceTurnsPage(
                callId: CallEvidenceIdentifier.call(callID),
                title: meta.title,
                selector: selector,
                bookmarkId: bookmarkID.map(CallEvidenceIdentifier.bookmark),
                revision: nil,
                speakers: [],
                hiddenDuplicates: 0,
                limit: page.limit,
                offset: page.offset,
                hasMore: false,
                nextOffset: nil,
                turns: []
            )
        }

        let activeVocabulary = try await database.pool.read { db in
            try CallVocabularyService.loadEffectiveVocabulary(forCallID: callID, db: db).map
        }
        let cacheKey: TurnsSnapshotCacheKey? = selector == .preferred
            ? TurnsSnapshotCacheKey(
                callID: callID,
                mediaGeneration: meta.call.mediaGeneration,
                revisionID: revisionID,
                speakerRevisionID: meta.speakerRevision?.id,
                selectionJSON: meta.selectionJSON,
                selfName: meta.selfName,
                callEndTs: meta.call.endTs,
                customVocabulary: activeVocabulary
            )
            : nil

        let snapshot: CallConversationSnapshot
        if let cacheKey, let cached = cachedTurnsSnapshot, cached.key == cacheKey {
            snapshot = cached.snapshot
        } else {
            let loaded = try await database.pool.read { db -> (
                rows: [CallTranscriptSegmentRow],
                speakers: [CallEvidenceSpeaker]
            ) in
                var arguments: StatementArguments = [revisionID]
                var rangeClause = ""
                if let bookmark = meta.selectedBookmark, revision.kind == .final {
                    rangeClause = "AND endMs > ? AND startMs < ?"
                    arguments += [bookmark.logicalStartMs, bookmark.logicalEndMs]
                }
                let rows = try CallTranscriptSegmentRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM call_transcript_segments
                        WHERE revisionId = ? \(rangeClause)
                        ORDER BY ordinal, id
                        """,
                    arguments: arguments
                )
                let speakers: [CallEvidenceSpeaker]
                if let speakerRev = meta.speakerRevision, let speakerRevID = speakerRev.id {
                    let clusters = try CallSpeakerClusterRow.fetchAll(
                        db,
                        sql: "SELECT * FROM call_speaker_clusters WHERE revisionId = ? ORDER BY ordinal, id",
                        arguments: [speakerRevID]
                    )
                    let intervals = try CallSpeakerIntervalRow.fetchAll(
                        db,
                        sql: """
                            SELECT * FROM call_speaker_intervals
                            WHERE revisionId = ?
                            ORDER BY startMs, id
                            """,
                        arguments: [speakerRevID]
                    )
                    speakers = Self.speakerProjection(
                        revision: speakerRev,
                        clusters: clusters,
                        intervals: intervals,
                        truncateIntervals: false
                    )?.speakers ?? []
                } else {
                    speakers = []
                }
                return (rows, speakers)
            }
            let selection: CallConversationSelection
            if let json = meta.selectionJSON,
               let data = json.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(CallConversationSelection.self, from: data) {
                selection = decoded
            } else {
                selection = CallConversationSelection()
            }
            let maxSegmentEnd = loaded.rows.map(\.endMs).max() ?? revision.logicalEndMs
            let duration = max(1, Double(max(meta.call.endTs ?? maxSegmentEnd, maxSegmentEnd) - meta.call.startTs) / 1_000)
            let built = CallConversationSnapshot.make(
                segments: loaded.rows,
                speakers: loaded.speakers,
                callStartMs: meta.call.startTs,
                duration: duration,
                selection: selection,
                selfDisplayName: meta.selfName,
                customExactVocabulary: activeVocabulary
            )
            if let cacheKey {
                cachedTurnsSnapshot = CachedTurnsSnapshot(key: cacheKey, snapshot: built)
            }
            snapshot = built
        }

        let allTurns = snapshot.turns
        let sliceStart = min(page.offset, allTurns.count)
        let sliceEnd = min(sliceStart + page.limit, allTurns.count)
        let hasMore = sliceEnd < allTurns.count
        let projectedTurns = allTurns[sliceStart..<sliceEnd].enumerated().map { idx, turn in
            CallEvidenceTranscriptTurn(
                ordinal: sliceStart + idx,
                speaker: turn.speakerLabel,
                speakerId: turn.speakerId,
                speakerKind: turn.speakerKind,
                source: turn.segments.first?.source ?? .system,
                startClock: CallConversationSnapshot.shortClock(turn.startSeconds),
                startMs: meta.call.startTs + Int64((turn.startSeconds * 1_000).rounded()),
                endMs: meta.call.startTs + Int64((turn.endSeconds * 1_000).rounded()),
                text: turn.text
            )
        }
        var speakerNames: [String] = []
        for turn in allTurns where !speakerNames.contains(turn.speakerLabel) {
            speakerNames.append(turn.speakerLabel)
        }
        return CallEvidenceTurnsPage(
            callId: CallEvidenceIdentifier.call(callID),
            title: meta.title,
            selector: selector,
            bookmarkId: bookmarkID.map(CallEvidenceIdentifier.bookmark),
            revision: Self.revisionProjection(revision),
            speakers: speakerNames,
            hiddenDuplicates: snapshot.hiddenDuplicates,
            limit: page.limit,
            offset: page.offset,
            hasMore: hasMore,
            nextOffset: hasMore ? sliceEnd : nil,
            turns: projectedTurns
        )
    }

    func audioEvidence(reference: String) async throws -> CallAudioEvidenceFile? {
        guard let chunkID = CallEvidenceIdentifier.parseAudioChunk(reference) else {
            throw CallEvidenceRequestError.invalidIdentifier
        }
        return try await database.pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT ch.* FROM call_audio_chunks ch
                    JOIN calls c ON c.id = ch.callId AND c.mediaGeneration = ch.mediaGeneration
                    WHERE ch.id = ? AND ch.finalized = 1
                    """,
                arguments: [chunkID]
            ) else { return nil }
            let chunk = try CallAudioChunkRow(row: row)
            guard let projected = Self.evidenceProjection(chunk) else { return nil }
            return CallAudioEvidenceFile(reference: projected, relativePath: chunk.relativePath)
        }
    }

    func videoEvidence(reference: String) async throws -> CallVideoEvidenceFile? {
        guard let segmentID = CallEvidenceIdentifier.parseVideoSegment(reference) else {
            throw CallEvidenceRequestError.invalidIdentifier
        }
        return try await database.pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT segment.* FROM call_video_segments segment
                    JOIN calls c ON c.id = segment.callId
                        AND c.mediaGeneration = segment.mediaGeneration
                    WHERE segment.id = ? AND segment.finalized = 1
                    """,
                arguments: [segmentID]
            ) else { return nil }
            let segment = try CallVideoSegmentRow(row: row)
            guard let projected = Self.videoProjection(segment) else { return nil }
            return CallVideoEvidenceFile(reference: projected, relativePath: segment.relativePath)
        }
    }

    func latestCall(
        segmentOffset: Int = 0,
        segmentLimit: Int = 80
    ) async throws -> CallEvidencePage? {
        let callID = try await database.pool.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT id FROM calls ORDER BY startTs DESC, id DESC LIMIT 1"
            )
        }
        guard let callID else { return nil }
        return try await call(
            id: callID,
            segmentOffset: segmentOffset,
            segmentLimit: segmentLimit
        )
    }

    func call(
        id callID: Int64,
        segmentOffset: Int = 0,
        segmentLimit: Int = 80
    ) async throws -> CallEvidencePage? {
        let offset = max(0, segmentOffset)
        let limit = min(Self.maximumSegmentPage, max(1, segmentLimit))
        return try await database.pool.read { db in
            guard let call = try CallRow.fetchOne(db, key: callID) else { return nil }
            let sourceRows = try CallSourceSpanRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_source_spans
                    WHERE callId = ?
                    ORDER BY
                      CASE WHEN availability = ? OR gapReason IS NOT NULL THEN 0 ELSE 1 END,
                      source, epoch DESC, id DESC
                    LIMIT ?
                    """,
                arguments: [
                    callID,
                    CallSourceAvailability.gap.rawValue,
                    Self.maximumSourceSpans + 1,
                ]
            )
            let bookmarkRows = try CallBookmarkRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_bookmarks
                    WHERE callId = ? ORDER BY ordinal, id LIMIT ?
                    """,
                arguments: [callID, Self.maximumBookmarks + 1]
            )
            let sourceSpans = Array(sourceRows.prefix(Self.maximumSourceSpans))
            let sourceGapRows = try CallSourceGapRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_source_gaps
                    WHERE callId = ? AND mediaGeneration = ?
                    ORDER BY startMs, source, id LIMIT ?
                    """,
                arguments: [callID, call.mediaGeneration, Self.maximumSourceGaps + 1]
            )
            let bookmarks = Array(bookmarkRows.prefix(Self.maximumBookmarks))
            let finalJob = try CallTranscriptJobRow.fetchOne(
                db,
                sql: """
                    SELECT * FROM call_transcript_jobs
                    WHERE callId = ? AND mediaGeneration = ? AND kind = ?
                    ORDER BY id DESC LIMIT 1
                    """,
                arguments: [
                    callID,
                    call.mediaGeneration,
                    CallTranscriptJobKind.final.rawValue,
                ]
            )
            let revision = try call.preferredRevisionId.flatMap { revisionID in
                try CallTranscriptRevisionSummary.fetchOne(
                    db,
                    sql: """
                        SELECT id, kind, state
                        FROM call_transcript_revisions WHERE id = ?
                        """,
                    arguments: [revisionID]
                )
            }
            let gapRows: [CallTranscriptProjectionGapRow]
            let segmentRows: [CallTranscriptSegmentRow]
            if let revisionID = revision?.id {
                gapRows = try CallTranscriptProjectionGapRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM call_transcript_projection_gaps
                        WHERE revisionId = ? ORDER BY ordinal, bookmarkId
                        LIMIT ?
                        """,
                    arguments: [revisionID, Self.maximumProjectionGaps + 1]
                )
                segmentRows = try CallTranscriptSegmentRow.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM call_transcript_segments
                        WHERE revisionId = ?
                        ORDER BY ordinal, id
                        LIMIT ? OFFSET ?
                        """,
                    arguments: [revisionID, limit + 1, offset]
                )
            } else {
                gapRows = []
                segmentRows = []
            }
            let videoSpanRows = try CallVideoSpanRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_video_spans
                    WHERE callId = ? AND mediaGeneration = ?
                    ORDER BY startedAtMs, epoch, id LIMIT ?
                    """,
                arguments: [callID, call.mediaGeneration, Self.maximumVideoItems + 1]
            )
            let videoSegmentRows = try CallVideoSegmentRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_video_segments
                    WHERE callId = ? AND mediaGeneration = ? AND finalized = 1
                    ORDER BY startMs, epoch, sequence, id LIMIT ?
                    """,
                arguments: [callID, call.mediaGeneration, Self.maximumVideoItems + 1]
            )
            let videoGapRows = try CallVideoGapRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM call_video_gaps
                    WHERE callId = ? AND mediaGeneration = ?
                    ORDER BY startMs, id LIMIT ?
                    """,
                arguments: [callID, call.mediaGeneration, Self.maximumVideoItems + 1]
            )
            return CallEvidencePage(
                call: call,
                sourceSpans: sourceSpans,
                sourceSpansTruncated: sourceRows.count > Self.maximumSourceSpans,
                sourceGaps: Array(sourceGapRows.prefix(Self.maximumSourceGaps)),
                sourceGapsTruncated: sourceGapRows.count > Self.maximumSourceGaps,
                bookmarks: bookmarks,
                bookmarksTruncated: bookmarkRows.count > Self.maximumBookmarks,
                finalJob: finalJob,
                preferredRevision: revision,
                projectionGaps: Array(gapRows.prefix(Self.maximumProjectionGaps)),
                projectionGapsTruncated: gapRows.count > Self.maximumProjectionGaps,
                segments: Array(segmentRows.prefix(limit)),
                segmentOffset: offset,
                hasMoreSegments: segmentRows.count > limit,
                videoSpans: Array(videoSpanRows.prefix(Self.maximumVideoItems)),
                videoSegments: Array(videoSegmentRows.prefix(Self.maximumVideoItems)),
                videoGaps: Array(videoGapRows.prefix(Self.maximumVideoItems)),
                videoTruncated: videoSpanRows.count > Self.maximumVideoItems
                    || videoSegmentRows.count > Self.maximumVideoItems
                    || videoGapRows.count > Self.maximumVideoItems
            )
        }
    }

    private static func summary(_ row: Row) throws -> CallEvidenceSummary {
        let call = try CallRow(row: row)
        guard let id = call.id else { throw CallEvidenceRequestError.invalidIdentifier }
        let revisionKind = (row["revisionKind"] as String?).flatMap(CallTranscriptRevisionKind.init(rawValue:))
        let finalJobState = (row["finalJobState"] as String?).flatMap(CallTranscriptJobState.init(rawValue:))
        let speakerRevisionState = (row["speakerRevisionState"] as String?)
            .flatMap(CallSpeakerRevisionState.init(rawValue:))
        let status = status(call: call, finalJobState: finalJobState, preferredKind: revisionKind)
        let contextParticipants = decodeParticipants(row["participantsJSON"] as String?)
        let namedSpeakers = decodeParticipants(row["namedSpeakersJSON"] as String?)
        var participants: [String] = []
        for candidate in contextParticipants + namedSpeakers {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !participants.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                continue
            }
            participants.append(trimmed)
        }
        return CallEvidenceSummary(
            callId: CallEvidenceIdentifier.call(id),
            startTs: call.startTs,
            endTs: call.endTs,
            state: call.state,
            status: status,
            retryable: status == .retryable,
            preferredRevisionKind: revisionKind,
            title: row["callTitle"],
            participants: participants,
            sourceApp: row["sourceAppName"],
            bookmarkCount: row["bookmarkCount"],
            speakerStatus: speakerStatus(call: call, revisionState: speakerRevisionState),
            recordingMode: call.recordingMode
        )
    }

    private static func decodeParticipants(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return names.lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(12)
            .map { String($0.prefix(80)) }
    }

    private static func speakerStatus(
        call: CallRow,
        revisionState: CallSpeakerRevisionState?
    ) -> CallSpeakerEvidenceStatus {
        switch revisionState {
        case .ready: return .ready
        case .failed: return .degraded
        case .writing: return .processing
        case nil: return .unavailable
        }
    }

    private static func status(
        call: CallRow,
        finalJobState: CallTranscriptJobState?,
        preferredKind: CallTranscriptRevisionKind?
    ) -> CallEvidenceStatus {
        if call.state == .recording { return .recording }
        if call.state == .failed || finalJobState == .failed { return .retryable }
        if call.degradationReason != nil || finalJobState == .readyDegraded { return .degraded }
        if call.state == .ready && preferredKind == .final { return .ready }
        return .processing
    }

    private static func sourceProjection(
        source: CallAudioSource,
        spans: [CallSourceSpanRow],
        gaps: [CallSourceGapRow]
    ) -> CallEvidenceSource {
        let selected = spans.filter { $0.source == source }
        let available = selected.filter { $0.availability == .available }
        let gapCount = selected.filter { $0.availability != .available || $0.gapReason != nil }.count
            + gaps.filter { $0.source == source }.count
        let health: CallEvidenceSourceHealth = available.isEmpty ? .missing : (gapCount > 0 ? .gapped : .available)
        return CallEvidenceSource(
            source: source,
            health: health,
            spanCount: selected.count,
            gapCount: gapCount,
            coveredFromMs: available.map(\.startedAtMs).min(),
            coveredToMs: available.compactMap(\.endedAtMs).max()
        )
    }

    private static func revisionProjection(_ row: CallTranscriptRevisionRow) -> CallEvidenceRevision {
        CallEvidenceRevision(
            revisionId: CallEvidenceIdentifier.revision(row.id ?? 0),
            kind: row.kind,
            state: row.state,
            language: row.language,
            engine: row.engine,
            modelRevision: row.modelRevision,
            logicalStartMs: row.logicalStartMs,
            logicalEndMs: row.logicalEndMs
        )
    }

    private static func contextProjection(_ row: CallContextRow) -> CallEvidenceContext {
        CallEvidenceContext(
            captureOwner: row.captureOwner,
            disposition: row.disposition,
            title: row.title,
            participants: decodeParticipants(row.participantsJSON),
            sourceApp: row.sourceAppName
        )
    }

    private static func selfSpeakerName(_ db: Database) throws -> String? {
        guard (try? db.tableExists("call_speaker_profiles")) == true else { return nil }
        return try String.fetchOne(
            db,
            sql: "SELECT displayName FROM call_speaker_profiles WHERE isSelf = 1 LIMIT 1"
        )
    }

    private static func speakerProjection(
        revision: CallSpeakerRevisionRow?,
        clusters: [CallSpeakerClusterRow],
        intervals: [CallSpeakerIntervalRow],
        selfDisplayName: String? = nil,
        truncateIntervals: Bool = true
    ) -> CallEvidenceSpeakerRevision? {
        guard let revision, let revisionID = revision.id else { return nil }
        // Labels are decided from every interval so UI, MCP turns and get_call agree on long Calls;
        // only the interval payload returned to callers is bounded.
        let ordered = intervals.sorted { ($0.startMs, $0.id ?? 0) < ($1.startMs, $1.id ?? 0) }
        func speakers(from rows: [CallSpeakerIntervalRow]) -> [CallEvidenceSpeaker] {
            let byCluster = Dictionary(grouping: rows, by: \.clusterId)
            return clusters.compactMap { cluster -> CallEvidenceSpeaker? in
                guard let clusterID = cluster.id else { return nil }
                return CallEvidenceSpeaker(
                    clusterKey: cluster.clusterKey,
                    label: cluster.displayName ?? "Speaker \(cluster.ordinal + 1)",
                    namingProvenance: cluster.namingProvenance,
                    intervals: (byCluster[clusterID] ?? []).map {
                        CallEvidenceSpeakerInterval(source: $0.source, startMs: $0.startMs, endMs: $0.endMs)
                    }
                )
            }
        }
        let trimmedSelf = selfDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = CallSpeakerDirectory(
            speakers: speakers(from: ordered),
            selfDisplayName: (trimmedSelf?.isEmpty == false) ? trimmedSelf : nil
        )
        let truncated = truncateIntervals && ordered.count > Self.maximumSpeakerIntervals
        let payload = truncated ? Array(ordered.prefix(Self.maximumSpeakerIntervals)) : ordered
        let labeledSpeakers = speakers(from: payload).map { speaker -> CallEvidenceSpeaker in
            guard let entry = directory.entry(for: speaker.clusterKey) else { return speaker }
            var labeled = speaker
            labeled.label = entry.label
            labeled.kind = entry.kind
            return labeled
        }
        return CallEvidenceSpeakerRevision(
            revisionId: CallEvidenceIdentifier.speakerRevision(revisionID),
            state: revision.state,
            engine: revision.engine,
            modelRevision: revision.modelRevision,
            canUndoCorrection: revision.previousRevisionId != nil,
            speakers: labeledSpeakers,
            intervalsTruncated: truncated
        )
    }

    private static func evidenceProjection(_ row: CallAudioChunkRow) -> CallEvidenceReference? {
        guard let id = row.id else { return nil }
        return CallEvidenceReference(
            evidenceId: CallEvidenceIdentifier.audioChunk(id),
            source: row.source,
            startMs: row.startMs,
            endMs: row.endMs,
            bytes: row.bytes
        )
    }

    private static func videoProjection(_ row: CallVideoSegmentRow) -> CallEvidenceVideoSegment? {
        guard let id = row.id else { return nil }
        return CallEvidenceVideoSegment(
            evidenceId: CallEvidenceIdentifier.videoSegment(id),
            startMs: row.startMs,
            endMs: row.endMs,
            width: row.width,
            height: row.height,
            fps: row.fps,
            codec: row.codec,
            bytes: row.bytes,
            audioMuxed: row.audioMuxed
        )
    }
}

private extension CallAudioSource {
    static let allCasesForEvidence: [CallAudioSource] = [.me, .system]
}
