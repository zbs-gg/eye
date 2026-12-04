import Foundation
import Observation

/// Search presentation survives empty/error responses and rejects late results
/// after dismissal or a newer request. Shared with the unhosted test target.
@MainActor
@Observable
final class TimelineSearchSession {
    enum Phase: Equatable {
        case idle, searching, results, empty, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var submittedQuery = ""
    private(set) var results: [SearchResult] = []
    @ObservationIgnored private var generation = 0

    var isPresented: Bool { phase != .idle }
    var isSearching: Bool { phase == .searching }

    /// Returns true only when this request still owns the visible result.
    @discardableResult
    func run(
        query: String,
        search: (String) async throws -> [SearchResult]
    ) async -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { dismiss(); return false }
        generation &+= 1
        let expected = generation
        submittedQuery = query
        results = []
        phase = .searching
        do {
            let found = try await search(query)
            guard expected == generation else { return false }
            guard !Task.isCancelled else { dismiss(); return false }
            results = found
            phase = found.isEmpty ? .empty : .results
        } catch {
            guard expected == generation else { return false }
            guard !Task.isCancelled, !(error is CancellationError) else {
                dismiss()
                return false
            }
            phase = .failed
        }
        return true
    }

    func dismiss() {
        generation &+= 1
        results = []
        submittedQuery = ""
        phase = .idle
    }
}
