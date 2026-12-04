import SwiftUI

/// The result stays visible until the person edits, retries, or closes it.
struct TimelineSearchFeedbackView: View {
    let phase: TimelineSearchSession.Phase
    let query: String
    let onRetry: () -> Void
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if phase == .failed {
                Label("Search couldn’t finish", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text("Try again. If the problem continues, open Settings and check Repair & Diagnostics.")
                    .foregroundStyle(.primary)
                Button("Try again", action: onRetry)
            } else {
                Label("No matches", systemImage: "magnifyingglass")
                    .font(.headline)
                Text("No recorded moments match “\(query)”. Try fewer words or another phrase.")
                    .foregroundStyle(.primary)
                Button("Edit search", action: onEdit)
            }
        }
        .font(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}
