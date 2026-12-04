import Foundation
import XCTest

@MainActor
final class AskStoreTests: XCTestCase {
    func testOpeningAndReadingReadinessNeverGenerates() async {
        let execution = context(provider: .ollama, model: "local", local: true)
        let readiness = MutableAskReadiness(execution)
        let service = ImmediateAskAnswering(result: .success(answer(execution: execution)))
        let store = AskStore(service: service, readiness: readiness)

        XCTAssertTrue(store.llmReady)
        XCTAssertTrue(store.messages.isEmpty)
        let calls = await service.callCount()
        XCTAssertEqual(calls, 0)
    }

    func testLocalAndCloudMessagesExposeTruthfulProvenanceAndDisclosure() async throws {
        let cases: [(AskExecutionContext, String, Bool)] = [
            (
                context(provider: .ollama, model: "qwen-local", local: true),
                "on this Mac",
                true
            ),
            (
                context(
                    provider: .openrouter,
                    model: "anthropic/claude-haiku",
                    local: false,
                    recipient: AIProvider.openrouter.egressDestination
                ),
                "OpenRouter",
                false
            ),
        ]

        for (execution, disclosureMarker, expectedLocal) in cases {
            let readiness = MutableAskReadiness(execution)
            let expectedAnswer = answer(execution: execution)
            let service = ImmediateAskAnswering(result: .success(expectedAnswer))
            let store = AskStore(service: service, readiness: readiness)
            store.input = "Question"
            store.send()
            await waitUntilIdle(store)

            let assistant = try XCTUnwrap(store.messages.last)
            XCTAssertEqual(assistant.role, .assistant)
            XCTAssertEqual(assistant.provenance?.executedLocally, expectedLocal)
            XCTAssertEqual(assistant.provenance?.providerID, execution.selection.providerID)
            XCTAssertTrue(store.executionDisclosure.contains(disclosureMarker))
            if expectedLocal {
                XCTAssertFalse(store.executionDisclosure.lowercased().contains("cloud"))
            } else {
                XCTAssertFalse(store.executionDisclosure.contains("stays on this Mac"))
            }
        }
    }

    func testUnavailableSelectionStillRunsLocalSearchAndReturnsSources() async {
        let readiness = MutableAskReadiness(nil)
        let execution = context(provider: .ollama, model: "local", local: true)
        let localAnswer = AskService.Answer(
            text: "Closest local match [1]",
            truncated: false,
            sources: [searchResult(id: 41, appName: "ChatGPT")],
            provenance: nil
        )
        let service = ImmediateAskAnswering(
            result: .success(answer(execution: execution)),
            searchResult: .success(localAnswer)
        )
        let workspace = WorkspaceStore(
            now: Date(timeIntervalSince1970: 1_000),
            calendar: Calendar(identifier: .gregorian),
            initialScope: .moment(Date(timeIntervalSince1970: 900))
        )
        let originalScope = workspace.captureAskScope()
        let store = AskStore(
            service: service,
            readiness: readiness,
            workspace: workspace
        )

        XCTAssertFalse(store.llmReady)
        store.input = "Question"
        store.send()
        await waitUntilIdle(store)

        let calls = await service.callCount()
        XCTAssertEqual(calls, 0)
        let searchCalls = await service.searchCallCount()
        XCTAssertEqual(searchCalls, 1)
        XCTAssertEqual(store.messages.map(\.text), ["Question", "Closest local match [1]"])
        XCTAssertEqual(store.messages.last?.sources.compactMap(\.appName), ["ChatGPT"])
        XCTAssertTrue(store.input.isEmpty)
        XCTAssertEqual(workspace.captureAskScope(), originalScope)
        XCTAssertFalse(store.busy)
    }

    func testProviderFailureFallsBackToLocalSearchWithoutShowingProviderError() async {
        let execution = context(provider: .lmstudio, model: "local", local: true)
        let service = ImmediateAskAnswering(
            result: .failure(.selectionUnavailable),
            searchResult: .success(AskService.Answer(
                text: "Closest local match [1]",
                truncated: false,
                sources: [searchResult(id: 42, appName: "Claude")],
                provenance: nil
            ))
        )
        let store = AskStore(
            service: service,
            readiness: MutableAskReadiness(execution)
        )

        store.input = "Where did I discuss the UX audit?"
        store.send()
        await waitUntilIdle(store)

        let generatedCalls = await service.callCount()
        let localSearchCalls = await service.searchCallCount()
        XCTAssertEqual(generatedCalls, 1)
        XCTAssertEqual(localSearchCalls, 1)
        XCTAssertEqual(store.messages.last?.text, "Closest local match [1]")
        XCTAssertFalse(store.messages.last?.text.contains("⚠️") == true)
        XCTAssertNil(store.messages.last?.provenance)
    }

    func testCloudSelectionEasterEggDoesNotClaimZeroEgress() async {
        let execution = context(
            provider: .openrouter,
            model: "cloud",
            local: false,
            recipient: AIProvider.openrouter.egressDestination
        )
        let service = ImmediateAskAnswering(result: .success(answer(execution: execution)))
        let store = AskStore(
            service: service,
            readiness: MutableAskReadiness(execution)
        )
        store.input = "who are you"
        store.send()

        let message = store.messages.last?.text.lowercased() ?? ""
        XCTAssertFalse(message.contains("no cloud"))
        XCTAssertFalse(message.contains("zero outbound"))
        XCTAssertTrue(message.contains("explicit consent"))
        let calls = await service.callCount()
        XCTAssertEqual(calls, 0)
    }

    func testNoHitAnswerWithoutGenerationProvenanceStillPaintsHonestly() async {
        let execution = context(provider: .ollama, model: "local", local: true)
        let noHits = AskService.Answer(
            text: "Nothing matched.",
            truncated: false,
            sources: [],
            provenance: nil
        )
        let store = AskStore(
            service: ImmediateAskAnswering(result: .success(noHits)),
            readiness: MutableAskReadiness(execution)
        )
        store.input = "Question"
        store.send()
        await waitUntilIdle(store)

        XCTAssertEqual(store.messages.last?.text, "Nothing matched.")
        XCTAssertNil(store.messages.last?.provenance)
    }

    func testClearCancelsIdentityAndLateResultCannotRepaintConversation() async throws {
        let execution = context(provider: .ollama, model: "local", local: true)
        let readiness = MutableAskReadiness(execution)
        let service = DeferredAskAnswering()
        let store = AskStore(service: service, readiness: readiness)
        store.input = "Old question"
        store.send()

        let requestID = try await waitForRequest(service, count: 1).lastUnwrapped
        store.clear()
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertFalse(store.busy)

        await service.complete(requestID, with: .success(answer(execution: execution)))
        await Task.yield()
        XCTAssertTrue(store.messages.isEmpty)
    }

    func testSelectionSwitchDuringGenerationDiscardsOldResult() async throws {
        let old = context(provider: .ollama, model: "old", local: true)
        let new = context(
            provider: .openrouter,
            model: "new",
            local: false,
            recipient: AIProvider.openrouter.egressDestination,
            revision: 8,
            epoch: 12
        )
        let readiness = MutableAskReadiness(old)
        let service = DeferredAskAnswering()
        let store = AskStore(service: service, readiness: readiness)
        store.input = "Question"
        store.send()

        let requestID = try await waitForRequest(service, count: 1).lastUnwrapped
        readiness.execution = new
        await service.complete(requestID, with: .success(answer(execution: old)))
        await waitUntilIdle(store)

        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.only?.role, .user)
        XCTAssertNil(store.messages.first(where: { $0.role == .assistant }))
    }

    func testScopeIsFrozenForSendAndRetryUsesCurrentVisibleScope() async throws {
        let execution = context(provider: .ollama, model: "local", local: true)
        let readiness = MutableAskReadiness(execution)
        let service = DeferredAskAnswering()
        let workspace = WorkspaceStore(
            now: Date(timeIntervalSince1970: 1_000),
            calendar: Calendar(identifier: .gregorian),
            initialScope: .range(
                from: Date(timeIntervalSince1970: 100),
                to: Date(timeIntervalSince1970: 200)
            )
        )
        let store = AskStore(
            service: service,
            readiness: readiness,
            workspace: workspace
        )
        let originalScope = workspace.captureAskScope()
        store.input = "Question"
        store.send()

        let firstID = try await waitForRequest(service, count: 1).lastUnwrapped
        let firstScope = await service.scope(for: firstID)
        XCTAssertEqual(firstScope, originalScope)

        workspace.setAskScope(.moment(Date(timeIntervalSince1970: 900)))
        let visibleScope = workspace.captureAskScope()
        await service.complete(firstID, with: .success(answer(execution: execution)))
        await waitUntilIdle(store)

        XCTAssertEqual(store.messages.last?.scope, originalScope)
        XCTAssertEqual(workspace.captureAskScope(), visibleScope)

        store.retryLastQuestion()
        let secondID = try await waitForRequest(service, count: 2).lastUnwrapped
        let retryScope = await service.scope(for: secondID)
        XCTAssertEqual(retryScope, visibleScope)
        await service.complete(secondID, with: .success(answer(execution: execution)))
        await waitUntilIdle(store)
        XCTAssertEqual(store.messages.last?.scope, visibleScope)
    }

    func testNewRequestAfterClearWinsEvenWhenOldCompletionArrivesLast() async throws {
        let execution = context(provider: .ollama, model: "local", local: true)
        let readiness = MutableAskReadiness(execution)
        let service = DeferredAskAnswering()
        let store = AskStore(service: service, readiness: readiness)

        store.input = "Old"
        store.send()
        let oldID = try await waitForRequest(service, count: 1).lastUnwrapped
        store.clear()

        store.input = "New"
        store.send()
        let ids = try await waitForRequest(service, count: 2)
        let newID = try XCTUnwrap(ids.last)
        await service.complete(newID, with: .success(answer(
            text: "New answer [1]",
            execution: execution
        )))
        await waitUntilIdle(store)
        await service.complete(oldID, with: .success(answer(
            text: "Old answer [1]",
            execution: execution
        )))
        await Task.yield()

        XCTAssertEqual(store.messages.map(\.text), ["New", "New answer [1]"])
        XCTAssertFalse(store.messages.contains(where: { $0.text.contains("Old answer") }))
    }

    func testRevokedSelectionErrorDoesNotClaimLocalOrPaintWrongProvenance() async {
        let execution = context(
            provider: .openrouter,
            model: "cloud",
            local: false,
            recipient: AIProvider.openrouter.egressDestination
        )
        let readiness = MutableAskReadiness(execution)
        let service = ImmediateAskAnswering(result: .failure(.selectionUnavailable))
        let store = AskStore(service: service, readiness: readiness)
        store.input = "Question"
        store.send()
        await waitUntilIdle(store)

        XCTAssertEqual(store.messages.last?.role, .assistant)
        XCTAssertNil(store.messages.last?.provenance)
        XCTAssertTrue(store.messages.last?.text.contains("⚠️") == true)
        XCTAssertFalse(store.executionDisclosure.contains("stays on this Mac"))
    }

    // MARK: helpers

    private func context(
        provider: AIProvider,
        model: String,
        local: Bool,
        recipient: String? = nil,
        revision: UInt64 = 7,
        epoch: UInt64 = 11
    ) -> AskExecutionContext {
        AskExecutionContext(
            selection: ProviderSelectionSnapshot(
                providerID: provider.rawValue,
                modelID: model,
                selectionRevision: SelectionRevision(rawValue: revision),
                authorizationEpoch: AuthorizationEpoch(rawValue: epoch)
            ),
            contextTokenCeiling: 4_096,
            executedLocally: local,
            recipientDisclosure: recipient
        )
    }

    private func answer(
        text: String = "Answer [1]",
        execution: AskExecutionContext
    ) -> AskService.Answer {
        AskService.Answer(
            text: text,
            truncated: false,
            sources: [],
            provenance: AIExecutionProvenance(
                providerID: execution.selection.providerID,
                modelID: execution.selection.modelID,
                executedLocally: execution.executedLocally,
                generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                brokerUpstream: execution.executedLocally ? nil : "Synthetic upstream"
            )
        )
    }

    private func searchResult(id: Int64, appName: String) -> SearchResult {
        SearchResult(
            id: id,
            kind: .screen,
            ts: Date(timeIntervalSince1970: 1_800_000_000),
            bundleId: "test.\(appName.lowercased())",
            appName: appName,
            windowTitle: "UX audit",
            browserURL: nil,
            snippet: "UX audit discussion",
            relativePath: nil
        )
    }

    private func waitUntilIdle(_ store: AskStore) async {
        for _ in 0..<2_000 {
            if !store.busy { return }
            await Task.yield()
        }
        XCTFail("AskStore did not become idle")
    }

    private func waitForRequest(
        _ service: DeferredAskAnswering,
        count: Int
    ) async throws -> [UUID] {
        for _ in 0..<2_000 {
            let ids = await service.requestIDs()
            if ids.count >= count { return ids }
            await Task.yield()
        }
        throw AskStoreTestError.timedOut
    }
}

@MainActor
private final class MutableAskReadiness: AskReadinessProviding {
    var execution: AskExecutionContext?

    init(_ execution: AskExecutionContext?) {
        self.execution = execution
    }

    func currentAskExecutionContext() -> AskExecutionContext? { execution }
}

private actor ImmediateAskAnswering: AskAnswering {
    private let result: Result<AskService.Answer, AskServiceError>
    private let localSearchResult: Result<AskService.Answer, AskServiceError>
    private var count = 0
    private var searchCount = 0

    init(
        result: Result<AskService.Answer, AskServiceError>,
        searchResult: Result<AskService.Answer, AskServiceError>? = nil
    ) {
        self.result = result
        localSearchResult = searchResult ?? result
    }

    func answer(
        question: String,
        execution: AskExecutionContext,
        requestID: UUID,
        limits: AskGenerationLimits
    ) async throws -> AskService.Answer {
        count += 1
        return try result.get()
    }

    func answer(
        question: String,
        scope: AskScopeSnapshot,
        execution: AskExecutionContext,
        requestID: UUID,
        limits: AskGenerationLimits
    ) async throws -> AskService.Answer {
        count += 1
        return try result.get()
    }

    func callCount() -> Int { count }

    func search(
        question: String,
        scope: AskScopeSnapshot,
        requestID: UUID,
        limits: AskGenerationLimits
    ) async throws -> AskService.Answer {
        searchCount += 1
        return try localSearchResult.get()
    }

    func searchCallCount() -> Int { searchCount }
}

private actor DeferredAskAnswering: AskAnswering {
    private var continuations: [
        UUID: CheckedContinuation<AskService.Answer, any Error>
    ] = [:]
    private var order: [UUID] = []
    private var scopes: [UUID: AskScopeSnapshot] = [:]

    func answer(
        question: String,
        execution: AskExecutionContext,
        requestID: UUID,
        limits: AskGenerationLimits
    ) async throws -> AskService.Answer {
        try await waitForCompletion(requestID: requestID, scope: .allHistory)
    }

    func answer(
        question: String,
        scope: AskScopeSnapshot,
        execution: AskExecutionContext,
        requestID: UUID,
        limits: AskGenerationLimits
    ) async throws -> AskService.Answer {
        try await waitForCompletion(requestID: requestID, scope: scope)
    }

    private func waitForCompletion(
        requestID: UUID,
        scope: AskScopeSnapshot
    ) async throws -> AskService.Answer {
        order.append(requestID)
        scopes[requestID] = scope
        return try await withCheckedThrowingContinuation { continuation in
            continuations[requestID] = continuation
        }
    }

    func requestIDs() -> [UUID] { order }
    func scope(for requestID: UUID) -> AskScopeSnapshot? { scopes[requestID] }

    func complete(
        _ requestID: UUID,
        with result: Result<AskService.Answer, AskServiceError>
    ) {
        continuations.removeValue(forKey: requestID)?.resume(with: result.mapError { $0 })
    }
}

private enum AskStoreTestError: Error {
    case timedOut
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private extension Array where Element == UUID {
    var lastUnwrapped: UUID {
        get throws {
            guard let last else { throw AskStoreTestError.timedOut }
            return last
        }
    }
}
