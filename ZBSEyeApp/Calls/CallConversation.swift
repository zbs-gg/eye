import Foundation

enum CallConversationSource: String, Codable, CaseIterable, Sendable {
    case combined, system, microphone

    var label: String {
        switch self {
        case .combined: String(localized: "Both sources")
        case .system: String(localized: "System audio")
        case .microphone: String(localized: "Microphone")
        }
    }

    func includes(_ source: CallAudioSource) -> Bool {
        self == .combined || (self == .system && source == .system)
            || (self == .microphone && source == .me)
    }
}

/// A reversible view of immutable evidence. Times are always relative to the original Call.
struct CallConversationSelection: Codable, Equatable, Sendable {
    var startSeconds: Double = 0
    var endSeconds: Double? = nil
    var source: CallConversationSource = .combined
    var hideDuplicates = true

    static func parseClock(_ text: String) -> Double? {
        let pieces = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 3 else { return nil }
        var result = 0.0
        for (index, piece) in pieces.enumerated() {
            guard let value = Double(piece), value.isFinite, value >= 0,
                  index == 0 || value < 60 else { return nil }
            result = result * 60 + value
        }
        return result.isFinite ? result : nil
    }

    func clamped(to duration: Double) -> Self {
        let duration = duration.isFinite ? max(0, duration) : 0
        var copy = self
        copy.startSeconds = startSeconds.isFinite ? min(max(0, startSeconds), max(0, duration - 0.5)) : 0
        copy.endSeconds = min(duration, max(copy.startSeconds + 0.5,
            endSeconds.flatMap { $0.isFinite ? $0 : nil } ?? duration))
        return copy
    }
}

struct CallConversationTurn: Identifiable, Equatable, Sendable {
    let id: Int64
    let segments: [CallTranscriptSegmentRow]
    let speakerKey: String?
    let speakerLabel: String
    let speakerIndex: Int?
    let startSeconds: Double
    let endSeconds: Double
    let text: String
}

struct CallConversationParticipant: Identifiable, Equatable, Sendable {
    var id: String { speaker.clusterKey }
    let speaker: CallEvidenceSpeaker
    let label: String
    let index: Int
    let sampleSource: CallAudioSource
    let sampleStartSeconds: Double
    let sampleEndSeconds: Double
}

struct CallConversationSnapshot: Sendable {
    let turns: [CallConversationTurn]
    let participants: [CallConversationParticipant]
    let hiddenDuplicates: Int
    let callStartMs: Int64

    static let empty = Self(turns: [], participants: [], hiddenDuplicates: 0, callStartMs: 0)

    static func make(
        segments: [CallTranscriptSegmentRow], speakers: [CallEvidenceSpeaker],
        callStartMs: Int64, duration: Double, selection: CallConversationSelection,
        selfDisplayName: String? = nil
    ) -> Self {
        let trimmedSelfName = selfDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSelfName = (trimmedSelfName?.isEmpty == false) ? trimmedSelfName : nil
        let selection = selection.clamped(to: duration)
        let lower = callStartMs + Int64(selection.startSeconds * 1_000)
        let upper = callStartMs + Int64((selection.endSeconds ?? duration) * 1_000)
        let eligible = segments.filter {
            selection.source.includes($0.source) && $0.endMs > lower && $0.startMs < upper
        }.sorted { ($0.startMs, $0.ordinal) < ($1.startMs, $1.ordinal) }
        let system = eligible.filter { $0.source == .system }
        var hidden = 0
        let visible = eligible.filter { segment in
            guard selection.hideDuplicates, segment.source == .me,
                  isDuplicate(segment, of: system) else { return true }
            hidden += 1
            return false
        }
        let assigned = visible.map { ($0, speaker(for: $0, among: speakers)) }
        var keys: [String] = []
        for (_, speaker) in assigned {
            if let key = speaker?.clusterKey, !keys.contains(key) { keys.append(key) }
        }
        let meClusterKeys = keys.filter { $0.hasPrefix("me:") }
        var anonymousRemoteOrdinal = 0
        let participants = keys.enumerated().compactMap { index, key -> CallConversationParticipant? in
            guard let speaker = speakers.first(where: { $0.clusterKey == key }),
                  let sample = speaker.intervals.filter({
                      selection.source.includes($0.source) && $0.endMs > lower && $0.startMs < upper
                  }).max(by: { $0.endMs - $0.startMs < $1.endMs - $1.startMs }) else { return nil }
            let start = max(lower, sample.startMs)
            let resolvedLabel: String
            if speaker.namingProvenance != .anonymous {
                resolvedLabel = speaker.label
            } else if key.hasPrefix("me:"), meClusterKeys.first == key, let resolvedSelfName {
                resolvedLabel = resolvedSelfName
            } else {
                anonymousRemoteOrdinal += 1
                resolvedLabel = String(localized: "Speaker \(anonymousRemoteOrdinal)")
            }
            return .init(
                speaker: speaker,
                label: resolvedLabel,
                index: index, sampleSource: sample.source, sampleStartSeconds: Double(start - callStartMs) / 1_000,
                sampleEndSeconds: Double(min(upper, min(sample.endMs, start + 8_000)) - callStartMs) / 1_000
            )
        }
        var groups: [[CallTranscriptSegmentRow]] = []
        var groupKeys: [String?] = []
        for (segment, speaker) in assigned {
            let groupingKey = speaker?.clusterKey ?? (speakers.isEmpty ? "source:\(segment.source.rawValue)" : nil)
            if let last = groups.last, let tail = last.last,
               groupKeys.last! == groupingKey, tail.source == segment.source,
               segment.startMs - tail.endMs <= 1_800,
               segment.endMs - last[0].startMs <= 45_000 {
                groups[groups.count - 1].append(segment)
            } else {
                groups.append([segment]); groupKeys.append(groupingKey)
            }
        }
        let turns = groups.enumerated().map { index, group in
            let first = group[0]
            let key = groupKeys[index]
            let participant = participants.first { $0.id == key }
            let fallbackLabel: String
            let fallbackIndex: Int?
            if let participant {
                fallbackLabel = participant.label
                fallbackIndex = participant.index
            } else if first.source == .me {
                fallbackLabel = resolvedSelfName ?? String(localized: "Me")
                fallbackIndex = 0
            } else if speakers.isEmpty {
                fallbackLabel = String(localized: "Speaker 1")
                fallbackIndex = 1
            } else {
                fallbackLabel = String(localized: "Speaker")
                fallbackIndex = nil
            }
            return CallConversationTurn(
                id: first.id ?? Int64(first.ordinal), segments: group,
                speakerKey: participant != nil ? key : nil,
                speakerLabel: fallbackLabel,
                speakerIndex: fallbackIndex,
                startSeconds: max(selection.startSeconds, Double(first.startMs - callStartMs) / 1_000),
                endSeconds: min(selection.endSeconds ?? duration,
                    Double((group.map(\.endMs).max() ?? first.endMs) - callStartMs) / 1_000),
                text: group.map(\.text).joined(separator: " ")
            )
        }
        return Self(turns: turns, participants: participants, hiddenDuplicates: hidden, callStartMs: callStartMs)
    }

    static func speaker(for segment: CallTranscriptSegmentRow, among speakers: [CallEvidenceSpeaker]) -> CallEvidenceSpeaker? {
        let ranked = speakers.map { speaker in
            (speaker, speaker.intervals.reduce(Int64(0)) { total, interval in
                guard interval.source == segment.source else { return total }
                return total + max(0, min(segment.endMs, interval.endMs) - max(segment.startMs, interval.startMs))
            })
        }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first, ranked.count == 1 || best.1 > ranked[1].1 else { return nil }
        return best.0
    }

    /// Conservative: never suppress short interjections or text on only one source.
    static func isDuplicate(_ segment: CallTranscriptSegmentRow, of system: [CallTranscriptSegmentRow]) -> Bool {
        let words = tokens(segment.text)
        guard words.count >= 5 else { return false }
        let candidates = system.filter {
            $0.startMs < segment.endMs + 700 && $0.endMs > segment.startMs - 700
        }
        guard !candidates.isEmpty else { return false }
        let other = tokens(candidates.map(\.text).joined(separator: " "))
        guard other.count >= 5 else { return false }
        let set = Set(other)
        return Double(words.filter(set.contains).count) / Double(words.count) >= 0.9
            && candidates.contains { min($0.endMs, segment.endMs) > max($0.startMs, segment.startMs) }
    }

    static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    func matching(_ query: String) -> [CallConversationTurn] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? turns : turns.filter { $0.text.localizedStandardContains(query) || $0.speakerLabel.localizedStandardContains(query) }
    }

    func transcript(title: String, range: ClosedRange<Double>) -> String {
        let selected = turns.filter { $0.endSeconds > range.lowerBound && $0.startSeconds < range.upperBound }
        let header = "\(title)\n\(String(localized: "Automatic transcript · verify exact quotations with audio"))\n"
            + "\(String(localized: "Original recording range")): \(Self.clock(range.lowerBound))–\(Self.clock(range.upperBound))\n"
            + "\(String(localized: "Timestamps below start at the exported audio. Boundary passages may be partial."))\n\n"
        return header + selected.map { turn in
            let passages = turn.segments.filter {
                Double($0.endMs - callStartMs) / 1_000 > range.lowerBound
                    && Double($0.startMs - callStartMs) / 1_000 < range.upperBound
            }
            let text = passages.map(\.text).joined(separator: " ")
            return "[\(Self.clock(max(0, turn.startSeconds - range.lowerBound)))] \(turn.speakerLabel)\n\(text)"
        }.joined(separator: "\n\n") + "\n"
    }

    func markdown(
        title: String,
        startedAtMs: Int64? = nil,
        range: ClosedRange<Double>,
        aiNotes: String? = nil
    ) -> String {
        let selected = turns.filter { $0.endSeconds > range.lowerBound && $0.startSeconds < range.upperBound }
        var metadataLines: [String] = []
        if let startedAtMs {
            let formattedDate = Date(timeIntervalSince1970: Double(startedAtMs) / 1_000)
                .formatted(date: .abbreviated, time: .shortened)
            metadataLines.append("- **Date:** \(formattedDate)")
        }
        let durationSeconds = max(0, range.upperBound - range.lowerBound)
        if durationSeconds > 0 {
            metadataLines.append("- **Duration:** \(Self.shortClock(durationSeconds))")
        }
        var speakerNames: [String] = []
        for turn in selected where !speakerNames.contains(turn.speakerLabel) {
            speakerNames.append(turn.speakerLabel)
        }
        if !speakerNames.isEmpty {
            metadataLines.append("- **Speakers:** \(speakerNames.joined(separator: ", "))")
        }

        var parts: [String] = ["# \(title)"]
        if !metadataLines.isEmpty {
            parts.append(metadataLines.joined(separator: "\n"))
        }
        if let notes = aiNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            parts.append("## Notes\n\n\(notes)")
        }
        let body: String = selected.map { turn -> String in
            let passages = turn.segments.filter {
                Double($0.endMs - callStartMs) / 1_000 > range.lowerBound
                    && Double($0.startMs - callStartMs) / 1_000 < range.upperBound
            }
            let text = (passages.isEmpty ? turn.segments : passages).map(\.text).joined(separator: " ")
            let stamp = Self.shortClock(max(0, turn.startSeconds - range.lowerBound))
            return "**\(turn.speakerLabel)** `\(stamp)`\n\(text)"
        }.joined(separator: "\n\n")
        if !body.isEmpty {
            parts.append("---\n\n\(body)")
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    static func clock(_ seconds: Double) -> String {
        let value = seconds.isFinite ? max(0, Int(seconds)) : 0
        return String(format: "%02d:%02d:%02d", value / 3_600, (value / 60) % 60, value % 60)
    }

    static func shortClock(_ seconds: Double) -> String {
        let value = seconds.isFinite ? max(0, Int(seconds)) : 0
        let hours = value / 3_600
        let minutes = (value / 60) % 60
        let secs = value % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// A suggestion only. Long-lived voices can help identify waiting/media before a meeting;
    /// overlapping unrelated audio and short calls cannot be reliably classified this way.
    static func suggestedRange(speakers: [CallEvidenceSpeaker], callStartMs: Int64, duration: Double,
                               source: CallConversationSource) -> ClosedRange<Double>? {
        guard duration > 180 else { return nil }
        let groups = speakers.map { speaker in
            speaker.intervals.filter { source.includes($0.source) }
        }.filter { intervals in
            let spoken = intervals.reduce(0.0) { $0 + Double($1.endMs - $1.startMs) / 1_000 }
            let latest = Double((intervals.map(\.endMs).max() ?? callStartMs) - callStartMs) / 1_000
            return spoken >= 60 && latest >= duration * 0.55
        }
        guard groups.count >= 2 else { return nil }
        let intervals = groups.flatMap { $0 }
        let start = max(0, Double((intervals.map(\.startMs).min() ?? callStartMs) - callStartMs) / 1_000 - 2)
        let end = min(duration, Double((intervals.map(\.endMs).max() ?? callStartMs) - callStartMs) / 1_000 + 2)
        guard start >= 30, end - start >= 60 else { return nil }
        return start...end
    }
}
