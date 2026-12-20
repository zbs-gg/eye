import Foundation
import GRDB
import XCTest

final class CallVocabularyServiceTests: XCTestCase {
    private final class TempDB {
        let dir: URL
        let database: ZBSEyeDatabase

        init() throws {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("zbseye-call-vocab-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            database = try ZBSEyeDatabase(path: dir.appendingPathComponent("zbseye.sqlite").path)
        }

        func cleanup() {
            try? database.pool.close()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private struct EmptyAskSearch: AskSearchProviding {
        func search(query: String, filters: SearchFilters) async throws -> [SearchResult] { [] }
    }

    private final class SpyLLMRouter: AIConsumerLLMRouting, @unchecked Sendable {
        var requests: [LLMRequest] = []
        var cannedResponse: String = "[]"

        func generate(_ request: LLMRequest) async throws -> LLMResponse {
            requests.append(request)
            return LLMResponse(
                content: cannedResponse,
                truncated: false,
                provenance: AIExecutionProvenance(
                    providerID: "claudeCode",
                    modelID: "claude-sonnet-5",
                    executedLocally: false,
                    generatedAt: Date(),
                    brokerUpstream: nil
                )
            )
        }

        func generate(
            _ request: LLMRequest,
            expectedSelection: ProviderSelectionSnapshot
        ) async throws -> LLMResponse {
            try await generate(request)
        }
    }

    private func seedReadyCall(
        in db: ZBSEyeDatabase,
        key: String,
        startTs: Int64,
        endTs: Int64,
        segments: [String]
    ) async throws -> Int64 {
        try await db.pool.write { conn in
            try conn.execute(
                sql: """
                    INSERT INTO calls (
                        startIdempotencyKey, endIdempotencyKey, startTs, endTs,
                        state, interrupted, mediaGeneration, createdAtMs, updatedAtMs
                    ) VALUES (?, ?, ?, ?, 'ready', 0, 0, ?, ?)
                    """,
                arguments: [key, "\(key)-end", startTs, endTs, startTs, endTs]
            )
            let callID = conn.lastInsertedRowID
            try conn.execute(
                sql: """
                    INSERT INTO call_context (
                        callId, captureOwner, disposition, sourceAppBundleID, sourceAppName,
                        createdAtMs, updatedAtMs
                    ) VALUES (?, 'automatic', 'confirmed', 'us.zoom.xos', 'zoom.us', ?, ?)
                    """,
                arguments: [callID, startTs, endTs]
            )
            try conn.execute(
                sql: """
                    INSERT INTO call_transcript_revisions (
                        callId, projectionKey, kind, mediaGeneration, state, text, language,
                        engine, modelRevision, logicalStartMs, logicalEndMs, createdAtMs
                    ) VALUES (?, ?, 'final', 0, 'ready', ?, 'ru', 'handy/transcribe-cpp', 'test', ?, ?, ?)
                    """,
                arguments: [callID, "\(key)-rev", segments.joined(separator: "\n"), startTs, endTs, endTs]
            )
            let revID = conn.lastInsertedRowID
            try conn.execute(
                sql: "UPDATE calls SET preferredRevisionId = ? WHERE id = ?",
                arguments: [revID, callID]
            )
            for (idx, text) in segments.enumerated() {
                let segStart = startTs + Int64(idx * 3_000)
                try conn.execute(
                    sql: """
                        INSERT INTO call_transcript_segments (
                            revisionId, ordinal, source, startMs, endMs, text
                        ) VALUES (?, ?, 'system', ?, ?, ?)
                        """,
                    arguments: [revID, idx, segStart, segStart + 2_500, text]
                )
            }
            return callID
        }
    }

    func testLocalScreenVocabularyExtractorMatchesPhoneticTermsAndBlocksPrivateAppsAndOCRTypos() async throws {
        let store = try TempDB()
        defer { store.cleanup() }

        let callID = try await seedReadyCall(
            in: store.database,
            key: "call-186-fixture",
            startTs: 100_000,
            endTs: 200_000,
            segments: [
                "Мы обсуждали спутник аи и интеграцию с хайперфреймс в тайлскейле.",
                "Анютка и СекретныйКонтакт сегодня не на звонке.",
            ]
        )

        // Seed screen captures during the call:
        // 1) Zoom slides with SPUTNIK AI (3 frames), SputnikAi (1 AX frame), plus 1 noisy OCR "Sputnik Al"
        // 2) Editor window with HyperFrames & Tailscale
        // 3) Private Telegram ("ru.keepcoder.Telegram") and Apple Mail ("com.apple.mail") and 1Password ("com.1password.1password")
        // 4) Gmail tab in Safari ("https://mail.google.com/mail/u/0/#inbox")
        try await store.database.pool.write { conn in
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (1, 'us.zoom.xos', 'zoom.us')")
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (2, 'ru.keepcoder.Telegram', 'Telegram')")
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (3, 'com.apple.mail', 'Mail')")
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (4, 'com.1password.1password', '1Password')")
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (5, 'com.apple.Safari', 'Safari')")

            // Zoom frames (101..103)
            for (i, ts) in [110_000, 120_000, 130_000].enumerated() {
                let capID = Int64(101 + i)
                try conn.execute(
                    sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (?, ?, 1, 'Zoom Meeting', 'main')",
                    arguments: [capID, ts]
                )
                try conn.execute(
                    sql: "INSERT INTO text_blocks (captureId, source, text) VALUES (?, 'ocr', 'SPUTNIK AI HyperFrames')",
                    arguments: [capID]
                )
            }
            // Noisy single-frame OCR typo "Sputnik Al" + AX "SputnikAi Tailscale"
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (104, 140000, 1, 'SputnikAi Tailscale', 'main')"
            )
            try conn.execute(
                sql: "INSERT INTO text_blocks (captureId, source, text) VALUES (104, 'ocr', 'Sputnik Al v2 Development')"
            )

            // Private Telegram, Mail, 1Password, and Gmail browser tab (MUST BE BLOCKED)
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (105, 145000, 2, 'SekretnyKontaktChat', 'main')"
            )
            try conn.execute(
                sql: "INSERT INTO text_blocks (captureId, source, text) VALUES (105, 'ax', 'СекретныйКонтакт SekretniyKontakt')"
            )
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (106, 150000, 3, 'All Mailboxes', 'main')"
            )
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (107, 155000, 4, 'VaultPassToken', 'main')"
            )
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, browserUrl, monitorId) VALUES (108, 160000, 5, 'InboxPrivateTerm', 'https://mail.google.com/mail/u/0/', 'main')"
            )
        }

        let service = CallVocabularyService(database: store.database)
        let saved = await service.processFinalizedCall(callID: callID, nowMs: 210_000, triggerAIPassIfAuthorized: false)

        let byWrong = Dictionary(uniqueKeysWithValues: saved.map { ($0.wrongPhrase.lowercased(), $0.canonicalTerm) })
        XCTAssertEqual(byWrong["спутник аи"], "Sputnik AI", "SPUTNIK AI / SputnikAi must win over OCR typo 'Sputnik Al'")
        XCTAssertEqual(byWrong["хайперфреймс"], "HyperFrames")
        XCTAssertFalse(saved.contains { $0.canonicalTerm.contains("Al") }, "OCR typo 'Sputnik Al' must never leak")
        XCTAssertFalse(saved.contains { $0.canonicalTerm.contains("Sekret") || $0.canonicalTerm.contains("Vault") || $0.canonicalTerm.contains("Inbox") })

        // Verify live read-time projection through CallEvidenceQueryService turns
        let queryService = CallEvidenceQueryService(database: store.database)
        let turns = try await queryService.transcriptTurns(callID: callID, selector: .preferred, limit: 20, offset: 0)
        let combinedText = turns.turns.map { $0.text }.joined(separator: " ")
        XCTAssertTrue(combinedText.contains("Sputnik AI"), combinedText)
        XCTAssertTrue(combinedText.contains("HyperFrames"), combinedText)
        XCTAssertTrue(combinedText.contains("Tailscale"), combinedText)

        // Verify Per-Call isolation vs 2-call Global Quorum & 1-click Disable
        let secondCallID = try await seedReadyCall(
            in: store.database,
            key: "call-187-fixture",
            startTs: 300_000,
            endTs: 350_000,
            segments: ["На втором звонке снова обсуждали хайперфреймс без открытых слайдов."]
        )
        let beforeQuorum = try await queryService.transcriptTurns(callID: secondCallID, selector: .preferred, limit: 20, offset: 0)
        XCTAssertTrue(
            beforeQuorum.turns[0].text.contains("хайперфреймс"),
            "A single-call rule must stay isolated to call 1 until pinned or seen in >= 2 calls"
        )

        // Pinning the rule on call 1 promotes it globally; disabling unpins it immediately.
        let hyperRule = try XCTUnwrap(saved.first { $0.canonicalTerm == "HyperFrames" })
        let ruleID = try XCTUnwrap(hyperRule.id)
        _ = try await service.setRulePromotedGlobal(ruleID: ruleID, promoted: true)

        let afterPin = try await queryService.transcriptTurns(callID: secondCallID, selector: .preferred, limit: 20, offset: 0)
        XCTAssertTrue(afterPin.turns[0].text.contains("HyperFrames"), afterPin.turns[0].text)

        _ = try await service.setRuleEnabled(ruleID: ruleID, enabled: false)
        let afterDisable = try await queryService.transcriptTurns(callID: callID, selector: .preferred, limit: 20, offset: 0)
        XCTAssertTrue(afterDisable.turns[0].text.contains("хайперфреймс"), afterDisable.turns[0].text)
    }

    func testDogfoodRegressionNeverCorruptsRussianGreetingsCitiesNamesOrPrepositionBigrams() {
        let noisyScreenObservations: [CallScreenObservation] = [
            .init(captureID: 1, source: .authoritative, text: "Private Reading BETTER PRACTICE FAMILY"),
            .init(captureID: 2, source: .authoritative, text: "Nikita Maxim Italy Company Products Stream"),
            .init(captureID: 3, source: .authoritative, text: "Grok Bot Antigravity Gemini"),
        ]
        let inventory = CallScreenTermExtractor.extractInventory(from: noisyScreenObservations)
        let canonicalSet = Set(inventory.map(\.canonical))
        XCTAssertEqual(canonicalSet, ["Antigravity", "Gemini", "Grok", "Grok Bot"])

        let segments = [
            "Привет, Никита и Максим! Мы вчера были в Питере, смотрели рейтинг компании и продукт с тремя модулями.",
            "Это Алый цвет практики, а не грох бота в гимини и антигравите.",
        ]
        let proposals = LocalScreenPhoneticMatcher.match(screenTerms: inventory, transcriptSegments: segments)
        let map = Dictionary(uniqueKeysWithValues: proposals.map { ($0.wrongPhrase.lowercased(), $0.canonicalTerm) })
        XCTAssertEqual(map["грох бота"], "Grok Bot")
        XCTAssertEqual(map["гимини"], "Gemini")
        XCTAssertEqual(map["антигравите"], "Antigravity")
        XCTAssertEqual(proposals.count, 3, "Zero false positives allowed on ordinary Russian speech: got \(proposals)")
    }

    func testVocabularySafetyValidatorRejectsShortAndCommonWordsAndCascadesOnCallDelete() async throws {
        let screenTerms: [CallScreenTermCandidate] = [
            .init(canonical: "RAG", captureCount: 4, authoritativeCount: 2),
            .init(canonical: "Sputnik AI", captureCount: 5, authoritativeCount: 2),
            .init(canonical: "Code", captureCount: 5, authoritativeCount: 2),
            .init(canonical: "M&A", captureCount: 3, authoritativeCount: 1),
        ]
        let transcript = "Мы сделали первый шаг, проверили спутник, код и модуль Amnime на встрече."

        // 1. Short word ("шаг" -> "RAG", "код" -> "Code") MUST be rejected (anti-Handy guarantee)
        XCTAssertFalse(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "шаг",
            canonicalTerm: "RAG",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))
        XCTAssertFalse(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "код",
            canonicalTerm: "Code",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))

        // 2. Common dictionary Russian word ("спутник" alone -> "Sputnik AI") MUST be rejected
        XCTAssertFalse(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "спутник",
            canonicalTerm: "Sputnik AI",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))

        // 3. Hallucination absent from transcript or absent from screen inventory MUST be rejected
        XCTAssertFalse(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "несуществующийтермин",
            canonicalTerm: "Sputnik AI",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))
        XCTAssertFalse(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "модуль Amnime",
            canonicalTerm: "модуль HallucinatedTerm",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))

        // 4. Context-anchored phrase ("модуль Amnime" -> "модуль M&A") with "M&A" on screen PASSES
        XCTAssertTrue(CallVocabularySafetyValidator.isValid(
            wrongPhrase: "модуль Amnime",
            canonicalTerm: "модуль M&A",
            screenTerms: screenTerms,
            transcriptText: transcript
        ))

        // 5. Deleting a Call cascades and removes its `call_vocabulary_rules` rows completely
        let store = try TempDB()
        defer { store.cleanup() }
        let callID = try await seedReadyCall(
            in: store.database,
            key: "cascade-check",
            startTs: 10_000,
            endTs: 20_000,
            segments: ["Это модуль Amnime, остальные пять модулей всегда нужны."]
        )
        try await store.database.pool.write { conn in
            var row = CallVocabularyRuleRow(
                id: nil,
                callId: callID,
                mediaGeneration: 0,
                wrongPhrase: "модуль Amnime",
                canonicalTerm: "модуль M&A",
                source: .aiAssisted,
                confidence: 0.9,
                screenFrames: 3,
                enabled: true,
                promotedGlobal: true,
                providerId: "claudeCode",
                modelId: "claude-sonnet-5",
                createdAtMs: 21_000
            )
            try row.insert(conn)
        }
        let beforeDelete = try await store.database.pool.read { conn in
            try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM call_vocabulary_rules WHERE callId = ?", arguments: [callID]) ?? 0
        }
        XCTAssertEqual(beforeDelete, 1)

        try await store.database.pool.write { conn in
            try conn.execute(sql: "DELETE FROM calls WHERE id = ?", arguments: [callID])
        }
        let afterDelete = try await store.database.pool.read { conn in
            try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM call_vocabulary_rules") ?? 0
        }
        XCTAssertEqual(afterDelete, 0, "ON DELETE CASCADE must leave zero orphaned vocabulary rows")
    }

    func testCallVocabularyAIConsumerStaysFailClosedWithoutExplicitConsent() async throws {
        // 1. Existing provider-egress-v2 grant with ["ask"] must NOT authorize `.callVocabulary`
        let askOnlyGrant = ScopedAIConsentGrant(
            providerID: AIProvider.claudeCode.rawValue,
            recipientDisclosure: "Anthropic, via your Claude Code login",
            consumers: [.ask],
            policyRevision: ScopedAIConsentGrant.currentPolicyRevision
        )
        var settings = AIProviderSettings()
        settings.active = AIProvider.claudeCode.rawValue
        settings.activeModelID = "claude-sonnet-5"
        settings.cloudConsent[AIProvider.claudeCode.rawValue] = true
        settings.consentGrants[AIProvider.claudeCode.rawValue] = askOnlyGrant
        XCTAssertFalse(
            settings.isAuthorized(providerID: AIProvider.claudeCode.rawValue, consumer: .callVocabulary),
            "Existing ['ask'] consent grant must remain fail-closed for background .callVocabulary"
        )
        XCTAssertFalse(ScopedAIConsentGrant.legacyConsumers.contains(.callVocabulary))
        XCTAssertTrue(AIConsumer.callVocabulary.isAutomatic)

        // 2. CallVocabularyService sends 0 requests when unauthorized, and applies validated JSON once authorized
        let store = try TempDB()
        defer { store.cleanup() }
        let callID = try await seedReadyCall(
            in: store.database,
            key: "ai-consent-call",
            startTs: 50_000,
            endTs: 90_000,
            segments: ["Мы только одним из них пользуемся редко. Это модуль Amnime."]
        )
        try await store.database.pool.write { conn in
            try conn.execute(sql: "INSERT INTO apps (id, bundleId, name) VALUES (1, 'us.zoom.xos', 'zoom.us')")
            try conn.execute(
                sql: "INSERT INTO screen_captures (id, ts, appId, windowTitle, monitorId) VALUES (201, 60000, 1, 'Sputnik AI Modules: M&A', 'main')"
            )
        }

        let spyRouter = SpyLLMRouter()
        spyRouter.cannedResponse = """
        [
          {"wrong": "модуль Amnime", "right": "модуль M&A"},
          {"wrong": "редко", "right": "M&A"}
        ]
        """

        let unauthorizedService = CallVocabularyService(
            database: store.database,
            routerProvider: { spyRouter },
            authorizedSelectionProvider: { nil }
        )
        _ = await unauthorizedService.processFinalizedCall(callID: callID, nowMs: 95_000, triggerAIPassIfAuthorized: true)
        await unauthorizedService.runAuthorizedAIPass(callID: callID, nowMs: 95_000)
        XCTAssertEqual(spyRouter.requests.count, 0, "Zero bytes may enter LLMRouter without .callVocabulary consent")

        let authorizedSnapshot = ProviderSelectionSnapshot(
            providerID: AIProvider.claudeCode.rawValue,
            modelID: "claude-sonnet-5",
            selectionRevision: SelectionRevision(rawValue: 1),
            authorizationEpoch: AuthorizationEpoch(rawValue: 1)
        )
        let authorizedService = CallVocabularyService(
            database: store.database,
            routerProvider: { spyRouter },
            authorizedSelectionProvider: { authorizedSnapshot }
        )
        await authorizedService.runAuthorizedAIPass(callID: callID, nowMs: 96_000)
        XCTAssertEqual(spyRouter.requests.count, 1)
        XCTAssertEqual(spyRouter.requests[0].consumer, .callVocabulary)

        // Only "модуль Amnime -> модуль M&A" passes safety validation; single short/common "редко -> M&A" is rejected!
        let queryService = CallEvidenceQueryService(database: store.database)
        let vocab = try await queryService.effectiveVocabulary(callID: callID)
        XCTAssertEqual(vocab.map["модуль Amnime"], "модуль M&A")
        XCTAssertNil(vocab.map["редко"])
        let turns = try await queryService.transcriptTurns(callID: callID, selector: .preferred, limit: 10, offset: 0)
        XCTAssertTrue(turns.turns[0].text.contains("Это модуль M&A."), turns.turns[0].text)

        // 3. Single Truth check: Call AI Notes / Ask retrieval must see the exact same normalized terms
        let askRetrieval = AskDatabaseRetrieval(search: EmptyAskSearch(), db: store.database)
        let askEvidence = try await askRetrieval.retrieve(
            question: "какой модуль редко используем",
            scope: .forCall(id: callID, title: nil),
            limit: 5
        )
        XCTAssertEqual(askEvidence.count, 1)
        XCTAssertTrue(askEvidence[0].text.contains("модуль M&A"), askEvidence[0].text)
        XCTAssertFalse(askEvidence[0].text.contains("Amnime"), askEvidence[0].text)
    }

    func testRedactionAndTombstoneCallsPurgeAndExcludeStaleVocabularyRules() async throws {
        let store = try TempDB()
        defer { store.cleanup() }

        let call1 = try await seedReadyCall(
            in: store.database,
            key: "redact-call-1",
            startTs: 10_000,
            endTs: 50_000,
            segments: ["Секретный кодовый термин хайперфреймс обсуждали в первой половине."]
        )
        let call2 = try await seedReadyCall(
            in: store.database,
            key: "redact-call-2",
            startTs: 60_000,
            endTs: 90_000,
            segments: ["Во втором звонке тоже упомянули хайперфреймс."]
        )

        try await store.database.pool.write { conn in
            var rule = CallVocabularyRuleRow(
                id: nil,
                callId: call1,
                mediaGeneration: 0,
                wrongPhrase: "хайперфреймс",
                canonicalTerm: "HyperFrames",
                source: .screenPhonetic,
                confidence: 0.95,
                screenFrames: 4,
                enabled: true,
                promotedGlobal: true,
                providerId: nil,
                modelId: nil,
                createdAtMs: 51_000
            )
            try rule.insert(conn)
        }

        // Before redaction, pinned rule applies to call 2 as well
        let queryService = CallEvidenceQueryService(database: store.database)
        let before = try await queryService.effectiveVocabulary(callID: call2)
        XCTAssertEqual(before.map["хайперфреймс"], "HyperFrames")

        // Simulate privacy redaction (mediaGeneration bumps 0 -> 1 or beginRedaction deletes rules):
        // Even if a stale row existed from generation 0 or erase_pending tombstone, loadEffectiveVocabulary excludes it,
        // and beginRedaction physically deletes call_vocabulary_rules for that call.
        try await store.database.pool.write { conn in
            try conn.execute(
                sql: "UPDATE calls SET preferredRevisionId = NULL, mediaGeneration = 1, degradationReason = 'redaction_pending' WHERE id = ?",
                arguments: [call1]
            )
        }
        let staleExcluded = try await queryService.effectiveVocabulary(callID: call1)
        XCTAssertTrue(staleExcluded.callRules.isEmpty)
        XCTAssertNil(staleExcluded.map["хайперфреймс"])
        let globalAfterGenerationBump = try await queryService.effectiveVocabulary(callID: call2)
        XCTAssertNil(globalAfterGenerationBump.map["хайперфреймс"], "Stale generation / tombstoned call must never leak into global quorum")

        // Physical purge in initial privacy transaction (`beginEraseCall` before `finalizeEraseCall`)
        let repository = CallRepository(database: store.database)
        _ = try await repository.beginEraseCall(callID: call1, nowMs: 55_000)
        let remainingRows = try await store.database.pool.read { conn in
            try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM call_vocabulary_rules WHERE callId = ?", arguments: [call1]) ?? 0
        }
        XCTAssertEqual(remainingRows, 0, "beginEraseCall must physically delete call_vocabulary_rules in the initial privacy transaction")

        // Also verify Slack/Discord web hosts and file:// URLs are denied by CallScreenPrivacyFilter
        XCTAssertFalse(CallScreenPrivacyFilter.isAllowedCapture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            browserURL: "https://app.slack.com/client/T123/C456",
            callSourceAppBundleID: "us.zoom.xos",
            ignoredBundleIDs: []
        ))
        XCTAssertFalse(CallScreenPrivacyFilter.isAllowedCapture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            browserURL: "https://discord.com/channels/@me",
            callSourceAppBundleID: "us.zoom.xos",
            ignoredBundleIDs: []
        ))
        XCTAssertFalse(CallScreenPrivacyFilter.isAllowedCapture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            browserURL: "file:///Users/test/Desktop/secret.pdf",
            callSourceAppBundleID: "us.zoom.xos",
            ignoredBundleIDs: []
        ))
    }
}
