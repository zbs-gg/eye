import XCTest

@MainActor
final class TimelineSearchSessionTests: XCTestCase {
    private enum Failure: Error { case unavailable }

    func testEmptyResultStaysOpenAndPreservesSubmittedQuery() async {
        let session = TimelineSearchSession()
        await session.run(query: "  planning  ") { _ in [] }
        XCTAssertEqual(session.phase, .empty)
        XCTAssertEqual(session.submittedQuery, "planning")
        XCTAssertTrue(session.isPresented)
        XCTAssertFalse(session.isSearching)
    }

    func testFailureIsDistinctFromEmptyAndCanBeRetried() async {
        let session = TimelineSearchSession()
        await session.run(query: "planning") { _ in throw Failure.unavailable }
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.isPresented)
        await session.run(query: session.submittedQuery) { _ in [Self.hit] }
        XCTAssertEqual(session.phase, .results)
        XCTAssertEqual(session.results.map(\.id), [7])
    }

    func testDismissedSearchCannotReappearAfterItsReplyArrives() async {
        let session = TimelineSearchSession()
        let pending = PendingSearch()
        let task = Task { await session.run(query: "old", search: pending.run) }
        await pending.waitUntilStarted()
        XCTAssertEqual(session.phase, .searching)
        session.dismiss()
        pending.finish([Self.hit])
        let accepted = await task.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.results.isEmpty)
        XCTAssertEqual(session.submittedQuery, "")
    }

    func testNewerEmptyQueryResultWinsOverAnOlderSuccessfulSearch() async {
        let session = TimelineSearchSession()
        let pending = PendingSearch()
        let old = Task { await session.run(query: "old", search: pending.run) }
        await pending.waitUntilStarted()
        await session.run(query: "new") { _ in [] }
        pending.finish([Self.hit])
        let accepted = await old.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(session.phase, .empty)
        XCTAssertEqual(session.submittedQuery, "new")
        XCTAssertTrue(session.results.isEmpty)
    }

    func testWhitespaceDismissesAnInFlightSearch() async {
        let session = TimelineSearchSession()
        let pending = PendingSearch()
        let old = Task { await session.run(query: "old", search: pending.run) }
        await pending.waitUntilStarted()
        await session.run(query: " \n ") { _ in XCTFail("Empty query must not execute"); return [] }
        pending.finish([Self.hit])
        _ = await old.value
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.results.isEmpty)
    }

    private static var hit: SearchResult {
        SearchResult(id: 7, kind: .screen, ts: Date(), bundleId: nil,
                     appName: nil, windowTitle: nil, browserURL: nil,
                     snippet: "Planning", relativePath: nil)
    }
}

@MainActor
private final class PendingSearch {
    private var reply: CheckedContinuation<[SearchResult], Never>?
    private var start: CheckedContinuation<Void, Never>?

    func run(_ query: String) async -> [SearchResult] {
        await withCheckedContinuation { continuation in
            reply = continuation
            start?.resume()
            start = nil
        }
    }

    func waitUntilStarted() async {
        if reply != nil { return }
        await withCheckedContinuation { start = $0 }
    }

    func finish(_ results: [SearchResult]) {
        reply?.resume(returning: results)
        reply = nil
    }
}
