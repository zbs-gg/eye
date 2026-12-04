import Foundation

/// No provider or network access. Publish the directory only once both files and the
/// generation check succeed; cancellation removes the private staging directory.
enum CallConversationExport {
    static func save(callID: Int64, expectedGeneration: Int, title: String,
                     conversation: CallConversationSnapshot, range: ClosedRange<Double>,
                     source: CallConversationSource, destination: URL, mediaRoot: URL,
                     service: CallEvidenceQueryService) async throws -> URL {
        let snapshot = try await service.conversationAudio(callID: callID)
        guard snapshot.mediaGeneration == expectedGeneration else { throw CallConversationAudioError.changedRecording }
        let reader = CallConversationAudioReader(snapshot: snapshot, root: try SecureCallSpoolRoot(root: mediaRoot))
        let staging = destination.appendingPathComponent(".eye-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let transcript = conversation.transcript(title: title, range: range)
        let markdown = conversation.markdown(title: title, startedAtMs: conversation.callStartMs, range: range)
        let writer = Task.detached(priority: .utility) {
            try reader.writeWAV(to: staging.appendingPathComponent("Audio.wav"), range: range, source: source)
            try Task.checkCancellation()
            try transcript.write(to: staging.appendingPathComponent("Transcript.txt"), atomically: true, encoding: .utf8)
            try markdown.write(to: staging.appendingPathComponent("Transcript.md"), atomically: true, encoding: .utf8)
        }
        try await withTaskCancellationHandler {
            try await writer.value
            try Task.checkCancellation()
        } onCancel: { writer.cancel() }
        let current = try await service.conversationAudio(callID: callID)
        guard current.mediaGeneration == expectedGeneration else { throw CallConversationAudioError.changedRecording }
        try Task.checkCancellation()
        let suffix = UUID().uuidString.prefix(6)
        let folder = destination.appendingPathComponent("Eye Call \(callID) — \(suffix)", isDirectory: true)
        try FileManager.default.moveItem(at: staging, to: folder)
        return folder
    }

    static func saveMarkdown(_ markdown: String, to destinationFileURL: URL) throws {
        try markdown.write(to: destinationFileURL, atomically: true, encoding: .utf8)
    }

    static func suggestedMarkdownFilename(title: String, startTs: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let datePrefix = formatter.string(from: Date(timeIntervalSince1970: Double(startTs) / 1_000))
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.newlines).union(.controlCharacters)
        let cleaned = title
            .components(separatedBy: invalid)
            .joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let safeTitle = cleaned.isEmpty ? "Call" : String(cleaned.prefix(80))
        return "\(datePrefix) \(safeTitle).md"
    }
}
