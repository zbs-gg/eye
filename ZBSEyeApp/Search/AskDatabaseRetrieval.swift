import Foundation
import GRDB

/// Narrow search seam keeps Ask's database-bound behavior testable without
/// loading the semantic model. SearchService is the production conformer.
protocol AskSearchProviding: Sendable {
    func search(
        query: String,
        filters: SearchFilters
    ) async throws -> [SearchResult]
}

/// The live retrieval seam for Ask. Search ranking stays in SearchService;
/// this actor expands ranked rows into citation-ready excerpts and verifies
/// that every source still exists inside the frozen request scope.
actor AskDatabaseRetrieval: AskRetrievalProviding {
    private let search: any AskSearchProviding
    private let db: ZBSEyeDatabase

    init(search: any AskSearchProviding, db: ZBSEyeDatabase) {
        self.search = search
        self.db = db
    }

    /// Compatibility for legacy/evaluation callers remains explicit all-history.
    func retrieve(question: String, limit: Int) async throws -> [AskRetrievedEvidence] {
        try await retrieve(
            question: question,
            scope: .allHistory,
            limit: limit
        )
    }

    func retrieve(
        question: String,
        scope: AskScopeSnapshot,
        limit: Int
    ) async throws -> [AskRetrievedEvidence] {
        if let callID = scope.callID {
            return try await retrieveCall(
                callID: callID,
                question: question,
                limit: limit
            )
        }
        let filters = scope.searchFilters(limit: limit)
        let hits = try await search.search(query: question, filters: filters)
        guard !hits.isEmpty else { return [] }

        // Ranked search and expansion are separate reads. Retention may remove
        // a hit between them, so expansion re-reads the parent, timestamp, and
        // current text. A cached search snippet is never evidence fallback.
        return try await db.pool.read { dbc in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.dateFormat = "d MMM, HH:mm"

            return try hits.compactMap { hit in
                switch hit.kind {
                case .screen:
                    guard let row = try Row.fetchOne(
                        dbc,
                        sql: """
                        SELECT c.id, c.ts, c.windowTitle, c.browserUrl,
                               c.relativePath, a.bundleId, a.name AS appName
                        FROM screen_captures c
                        LEFT JOIN apps a ON a.id = c.appId
                        WHERE c.id = ?
                        """,
                        arguments: [hit.id]
                    ) else { return nil }
                    let timestamp = dateFromMs(row["ts"] as Int64)
                    guard filters.includes(timestamp: timestamp),
                          let raw = try String.fetchOne(
                            dbc,
                            sql: """
                            SELECT group_concat(text, ' ')
                            FROM (
                                SELECT text FROM text_blocks
                                WHERE captureId = ? ORDER BY id
                            )
                            """,
                            arguments: [hit.id]
                          ),
                          !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return nil }

                    let bundleID: String? = row["bundleId"]
                    let appName: String? = row["appName"]
                    guard !SystemAppFilter.isProtectedCaptureSurface(
                        bundleId: bundleID,
                        appName: appName
                    ) else { return nil }
                    let windowTitle: String? = row["windowTitle"]
                    let label = [appName ?? bundleID ?? "screen", windowTitle]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " — ")
                    let current = SearchResult(
                        id: row["id"],
                        kind: .screen,
                        ts: timestamp,
                        bundleId: bundleID,
                        appName: appName,
                        windowTitle: windowTitle,
                        browserURL: row["browserUrl"],
                        snippet: Self.snippet(raw),
                        relativePath: row["relativePath"]
                    )
                    return AskRetrievedEvidence(
                        source: current,
                        text: Self.evidenceText(
                            timestamp: timestamp,
                            label: label,
                            raw: raw,
                            formatter: formatter
                        )
                    )

                case .audio:
                    guard let row = try Row.fetchOne(
                        dbc,
                        sql: """
                        SELECT id, ts, relativePath, channel
                        FROM audio_captures WHERE id = ?
                        """,
                        arguments: [hit.id]
                    ) else { return nil }
                    let timestamp = dateFromMs(row["ts"] as Int64)
                    guard filters.includes(timestamp: timestamp),
                          let raw = try String.fetchOne(
                            dbc,
                            sql: """
                            SELECT group_concat(text, ' ')
                            FROM (
                                SELECT text FROM transcriptions
                                WHERE audioId = ? ORDER BY id
                            )
                            """,
                            arguments: [hit.id]
                          ),
                          !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return nil }

                    let label = Self.audioLabel(row["channel"])
                    let current = SearchResult(
                        id: row["id"],
                        kind: .audio,
                        ts: timestamp,
                        bundleId: nil,
                        appName: label,
                        windowTitle: nil,
                        browserURL: nil,
                        snippet: Self.snippet(raw),
                        relativePath: row["relativePath"]
                    )
                    return AskRetrievedEvidence(
                        source: current,
                        text: Self.evidenceText(
                            timestamp: timestamp,
                            label: label,
                            raw: raw,
                            formatter: formatter
                        )
                    )

                case .call:
                    guard let row = try Row.fetchOne(
                        dbc,
                        sql: """
                            SELECT c.id, c.startTs, c.endTs, r.kind, r.text
                            FROM calls c
                            JOIN call_transcript_revisions r ON r.id = c.preferredRevisionId
                            WHERE c.id = ? AND r.state = 'ready'
                            """,
                        arguments: [hit.id]
                    ) else { return nil }
                    let timestamp = dateFromMs(row["startTs"] as Int64)
                    let endTimestamp = (row["endTs"] as Int64?).map(dateFromMs)
                    if let from = filters.from, (endTimestamp ?? timestamp) < from { return nil }
                    if let to = filters.to, timestamp > to { return nil }
                    let rawTranscript: String = row["text"]
                    guard !rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return nil
                    }
                    let attributed = try Self.speakerAttributedCallText(callID: row["id"], dbc: dbc)
                        ?? rawTranscript
                    let callTitle = try String.fetchOne(
                        dbc,
                        sql: "SELECT title FROM call_context WHERE callId = ?",
                        arguments: [row["id"]]
                    )?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let revisionKind: String = row["kind"]
                    let fallbackLabel = revisionKind == CallTranscriptRevisionKind.final.rawValue
                        ? "Call — Final transcript"
                        : "Call — Provisional transcript"
                    let label = (callTitle?.isEmpty == false) ? callTitle! : fallbackLabel
                    let current = SearchResult(
                        id: row["id"],
                        kind: .call,
                        ts: timestamp,
                        endTs: endTimestamp,
                        bundleId: nil,
                        appName: "Call",
                        windowTitle: label,
                        browserURL: nil,
                        snippet: Self.snippet(attributed),
                        relativePath: nil
                    )
                    return AskRetrievedEvidence(
                        source: current,
                        text: Self.evidenceText(
                            timestamp: timestamp,
                            label: label,
                            raw: attributed,
                            formatter: formatter
                        )
                    )
                }
            }
        }
    }

    private func retrieveCall(
        callID: Int64,
        question: String,
        limit: Int
    ) async throws -> [AskRetrievedEvidence] {
        guard limit > 0, callID > 0 else { return [] }
        return try await db.pool.read { dbc in
            guard let call = try CallRow.fetchOne(dbc, key: callID),
                  let revisionID = call.preferredRevisionId,
                  let revision = try CallTranscriptRevisionRow.fetchOne(dbc, key: revisionID),
                  revision.state == .ready else { return [] }

            let segments = try CallTranscriptSegmentRow.fetchAll(
                dbc,
                sql: "SELECT * FROM call_transcript_segments WHERE revisionId = ? ORDER BY ordinal, id",
                arguments: [revisionID]
            )
            guard !segments.isEmpty else { return [] }

            let context = try CallContextRow.fetchOne(dbc, key: callID)
            let speakers = try Self.loadSpeakers(call: call, dbc: dbc)
            let selection = Self.loadConversationSelection(call: call, dbc: dbc)
            let selfName = try String.fetchOne(
                dbc,
                sql: "SELECT displayName FROM call_speaker_profiles WHERE isSelf = 1 LIMIT 1"
            )
            let customVocab = (try? CallVocabularyService.loadEffectiveVocabulary(forCallID: callID, db: dbc))?.map
            let duration = max(1, Double((call.endTs ?? revision.logicalEndMs) - call.startTs) / 1_000)
            let conversation = CallConversationSnapshot.make(
                segments: segments,
                speakers: speakers,
                callStartMs: call.startTs,
                duration: duration,
                selection: selection,
                selfDisplayName: selfName,
                customExactVocabulary: customVocab
            )
            guard !conversation.turns.isEmpty else { return [] }

            let title = context?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (title?.isEmpty == false) ? title! : "Call"
            let maxBlockChars = 1_500
            struct PassageBlock {
                let index: Int
                let startSeconds: Double
                let endSeconds: Double
                let text: String
            }
            var blocks: [PassageBlock] = []
            var currentLines: [String] = []
            var currentLen = 0
            var blockStart = conversation.turns[0].startSeconds
            var blockEnd = conversation.turns[0].endSeconds

            for turn in conversation.turns {
                let stamp = CallConversationSnapshot.shortClock(turn.startSeconds)
                let line = "[\(stamp)] \(turn.speakerLabel): \(turn.text)"
                if !currentLines.isEmpty, currentLen + line.count + 1 > maxBlockChars {
                    blocks.append(PassageBlock(
                        index: blocks.count,
                        startSeconds: blockStart,
                        endSeconds: blockEnd,
                        text: currentLines.joined(separator: "\n")
                    ))
                    currentLines = [line]
                    currentLen = line.count
                    blockStart = turn.startSeconds
                    blockEnd = turn.endSeconds
                } else {
                    if currentLines.isEmpty { blockStart = turn.startSeconds }
                    currentLines.append(line)
                    currentLen += line.count + 1
                    blockEnd = turn.endSeconds
                }
            }
            if !currentLines.isEmpty {
                blocks.append(PassageBlock(
                    index: blocks.count,
                    startSeconds: blockStart,
                    endSeconds: blockEnd,
                    text: currentLines.joined(separator: "\n")
                ))
            }

            let selectedBlocks: [PassageBlock]
            if blocks.count <= limit {
                selectedBlocks = blocks
            } else {
                let queryTokens = Set(CallConversationSnapshot.tokens(question).filter { $0.count >= 2 })
                let ranked = blocks.map { block -> (PassageBlock, Int) in
                    guard !queryTokens.isEmpty else { return (block, 0) }
                    let blockTokens = CallConversationSnapshot.tokens(block.text)
                    let hits = blockTokens.reduce(0) { $0 + (queryTokens.contains($1) ? 1 : 0) }
                    return (block, hits)
                }
                if queryTokens.isEmpty || ranked.allSatisfy({ $0.1 == 0 }) {
                    // Evenly sample across the call (beginning, middle, end) when summarizing.
                    let step = Double(blocks.count - 1) / Double(max(1, limit - 1))
                    var indices: [Int] = []
                    for i in 0..<limit {
                        let candidate = min(blocks.count - 1, Int((Double(i) * step).rounded()))
                        if !indices.contains(candidate) { indices.append(candidate) }
                    }
                    selectedBlocks = indices.map { blocks[$0] }
                } else {
                    selectedBlocks = ranked
                        .sorted { ($0.1, -$0.0.index) > ($1.1, -$1.0.index) }
                        .prefix(limit)
                        .map(\.0)
                        .sorted { $0.index < $1.index }
                }
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.dateFormat = "d MMM, HH:mm"

            return selectedBlocks.map { block in
                let ts = dateFromMs(call.startTs + Int64(block.startSeconds * 1_000))
                let endTs = dateFromMs(call.startTs + Int64(block.endSeconds * 1_000))
                let rangeLabel = "\(label) · \(CallConversationSnapshot.shortClock(block.startSeconds))"
                let source = SearchResult(
                    id: callID,
                    kind: .call,
                    ts: ts,
                    endTs: endTs,
                    bundleId: context?.sourceAppBundleID,
                    appName: context?.sourceAppName ?? "Call",
                    windowTitle: rangeLabel,
                    browserURL: nil,
                    snippet: Self.snippet(block.text),
                    relativePath: nil
                )
                return AskRetrievedEvidence(
                    source: source,
                    text: Self.evidenceText(
                        timestamp: ts,
                        label: rangeLabel,
                        raw: block.text,
                        formatter: formatter
                    )
                )
            }
        }
    }

    private static func speakerAttributedCallText(callID: Int64, dbc: Database) throws -> String? {
        guard let call = try CallRow.fetchOne(dbc, key: callID),
              let revisionID = call.preferredRevisionId else { return nil }
        let segments = try CallTranscriptSegmentRow.fetchAll(
            dbc,
            sql: "SELECT * FROM call_transcript_segments WHERE revisionId = ? ORDER BY ordinal, id LIMIT 400",
            arguments: [revisionID]
        )
        guard !segments.isEmpty else { return nil }
        let speakers = try loadSpeakers(call: call, dbc: dbc)
        let selection = loadConversationSelection(call: call, dbc: dbc)
        let selfName = try String.fetchOne(
            dbc,
            sql: "SELECT displayName FROM call_speaker_profiles WHERE isSelf = 1 LIMIT 1"
        )
        let customVocab = (try? CallVocabularyService.loadEffectiveVocabulary(forCallID: callID, db: dbc))?.map
        let duration = max(1, Double((call.endTs ?? segments.last!.endMs) - call.startTs) / 1_000)
        let conversation = CallConversationSnapshot.make(
            segments: segments,
            speakers: speakers,
            callStartMs: call.startTs,
            duration: duration,
            selection: selection,
            selfDisplayName: selfName,
            customExactVocabulary: customVocab
        )
        guard !conversation.turns.isEmpty else { return nil }
        return conversation.turns.map { turn -> String in
            "[\(CallConversationSnapshot.shortClock(turn.startSeconds))] \(turn.speakerLabel): \(turn.text)"
        }.joined(separator: "\n")
    }

    private static func loadSpeakers(call: CallRow, dbc: Database) throws -> [CallEvidenceSpeaker] {
        guard let speakerRevisionID = call.preferredSpeakerRevisionId,
              let speakerRev = try CallSpeakerRevisionRow.fetchOne(dbc, key: speakerRevisionID),
              speakerRev.state == .ready,
              speakerRev.mediaGeneration == call.mediaGeneration else { return [] }
        let clusters = try CallSpeakerClusterRow.fetchAll(
            dbc,
            sql: "SELECT * FROM call_speaker_clusters WHERE revisionId = ? ORDER BY ordinal, id",
            arguments: [speakerRevisionID]
        )
        let intervals = try CallSpeakerIntervalRow.fetchAll(
            dbc,
            sql: "SELECT * FROM call_speaker_intervals WHERE revisionId = ? ORDER BY startMs, id",
            arguments: [speakerRevisionID]
        )
        let byCluster = Dictionary(grouping: intervals, by: \.clusterId)
        return clusters.compactMap { cluster in
            guard let cid = cluster.id else { return nil }
            return CallEvidenceSpeaker(
                clusterKey: cluster.clusterKey,
                label: cluster.displayName ?? "Speaker \(cluster.ordinal + 1)",
                namingProvenance: cluster.namingProvenance,
                intervals: (byCluster[cid] ?? []).map {
                    CallEvidenceSpeakerInterval(source: $0.source, startMs: $0.startMs, endMs: $0.endMs)
                }
            )
        }
    }

    private static func loadConversationSelection(call: CallRow, dbc: Database) -> CallConversationSelection {
        guard let callID = call.id,
              let json = try? String.fetchOne(
                  dbc,
                  sql: """
                      SELECT selectionJSON FROM call_conversation_settings
                      WHERE callId = ? AND mediaGeneration = ?
                      """,
                  arguments: [callID, call.mediaGeneration]
              ),
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(CallConversationSelection.self, from: data)
        else { return CallConversationSelection() }
        return decoded
    }

    private static func audioLabel(_ channel: String?) -> String {
        switch channel {
        case "mic": return "Microphone (me)"
        case "system": return "System audio (other party)"
        default: return "Audio"
        }
    }

    private static func evidenceText(
        timestamp: Date,
        label: String,
        raw: String,
        formatter: DateFormatter
    ) -> String {
        let source = label.isEmpty ? "—" : label
        return "\(formatter.string(from: timestamp)) · \(source) — \(raw)"
    }

    private static func snippet(_ raw: String) -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > 240 else { return normalized }
        return String(normalized.prefix(240)) + "…"
    }

}
