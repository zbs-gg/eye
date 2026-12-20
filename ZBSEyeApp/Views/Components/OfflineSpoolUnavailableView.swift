import SwiftUI

struct OfflineSpoolUnavailableView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        let volumeLabel = env.targetVolumeDisplayName ?? String(localized: "your external volume")
        let count = env.storageResilience.pendingSpoolTotal
        ContentUnavailableView {
            Label(
                "History volume offline — buffering locally",
                systemImage: "externaldrive.trianglebadge.exclamationmark"
            )
        } description: {
            Text(
                "New screen moments, audio, and calls are being saved safely on this Mac (\(count) buffered) and will merge automatically when \"\(volumeLabel)\" is connected."
            )
        } actions: {
            Button(env.reconnectStorageActionLabel) {
                Task { await env.reconnectStorageNow(allowInteractiveMount: true) }
            }
            .buttonStyle(.borderedProminent)
        }
    }
}
