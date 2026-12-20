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

/// Who a projected turn belongs to. `uncertain` is an honest "we could not tell", never a guess.
enum CallSpeakerKind: String, Codable, Sendable {
    case owner, remote, uncertain
}

/// Which track carries a copy of the other. Decided once per Call from evidence, never per turn.
enum CallEchoDirection: Sendable, Equatable {
    /// The system track contains the owner's microphone (local relay such as a virtual-mic app).
    case systemCopiesMic
    /// The microphone hears remote audio (speakers without headphones). Legacy default.
    case micCopiesSystem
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
    var speakerKind: CallSpeakerKind = .uncertain
    /// Stable for the whole Call: `owner` for the owner, the canonical cluster key otherwise.
    var speakerId: String? = nil
}

struct CallConversationParticipant: Identifiable, Equatable, Sendable {
    var id: String { speaker.clusterKey }
    let speaker: CallEvidenceSpeaker
    let label: String
    let index: Int
    let sampleSource: CallAudioSource
    let sampleStartSeconds: Double
    let sampleEndSeconds: Double
    var kind: CallSpeakerKind = .remote
}

/// One deterministic labeling of diarized clusters for the whole Call. UI, Markdown, MCP turns and
/// `get_call` all read labels from here, so the same voice never has two names. Pure and read-time:
/// nothing is written to the database, and every rule depends only on full-Call evidence, so labels
/// do not shift with the selected range, source filter, duplicate filter, or renames.
struct CallSpeakerDirectory: Sendable {
    struct Entry: Sendable, Equatable {
        let canonicalKey: String
        let label: String
        let kind: CallSpeakerKind
    }

    /// A remote cluster this small is too thin to trust as a separate person.
    static let fragmentMaximumMs: Int64 = 60_000
    static let fragmentMaximumShare = 0.03
    /// A system cluster mostly overlapping the owner's microphone is the owner's own voice.
    static let echoClusterMinimumShare = 0.7
    /// Minimum share of microphone speech repeated on the system track before echo folding.
    static let echoDirectionMinimumShare = 0.5

    static var unknownVoiceLabel: String { String(localized: "Unknown voice") }

    let entries: [String: Entry]
    let ownerKey: String?
    let ownerLabel: String
    let direction: CallEchoDirection?
    let micUnion: [(Int64, Int64)]

    init(speakers: [CallEvidenceSpeaker], selfDisplayName: String?) {
        func duration(_ speaker: CallEvidenceSpeaker) -> Int64 {
            speaker.intervals.reduce(0) { $0 + max(0, $1.endMs - $1.startMs) }
        }
        func isMicrophone(_ speaker: CallEvidenceSpeaker) -> Bool {
            speaker.clusterKey.hasPrefix("me:")
                || (!speaker.intervals.isEmpty && speaker.intervals.allSatisfy { $0.source == .me })
        }
        let mic = speakers.filter(isMicrophone)
        let remote = speakers.filter { !isMicrophone($0) }
        let micUnion = Self.union(mic.flatMap(\.intervals).filter { $0.source == .me }.map { ($0.startMs, $0.endMs) })
        let systemUnion = Self.union(remote.flatMap(\.intervals).filter { $0.source == .system }.map { ($0.startMs, $0.endMs) })
        let micLength = Self.length(micUnion)
        let systemLength = Self.length(systemUnion)
        let shared = Self.overlap(micUnion, systemUnion)
        let micShare = micLength > 0 ? Double(shared) / Double(micLength) : 0
        let systemShare = systemLength > 0 ? Double(shared) / Double(systemLength) : 0
        let direction: CallEchoDirection?
        // Only a strong containment decides direction. In an ordinary headphone call the shared
        // time is just crosstalk, so neither share reaches the threshold and nothing is folded.
        if micShare >= Self.echoDirectionMinimumShare, micShare > systemShare {
            direction = .systemCopiesMic
        } else if systemShare >= Self.echoDirectionMinimumShare {
            direction = .micCopiesSystem
        } else {
            direction = nil
        }

        let byDurationDescending: (CallEvidenceSpeaker, CallEvidenceSpeaker) -> Bool = {
            let (a, b) = (duration($0), duration($1))
            return a != b ? a > b : $0.clusterKey < $1.clusterKey
        }
        let owner = mic.sorted(by: byDurationDescending).first
        let micByDuration = mic.sorted(by: byDurationDescending)
        let ownerLabel: String
        if let owner, owner.namingProvenance != .anonymous {
            ownerLabel = owner.label
        } else if let named = micByDuration.first(where: { $0.namingProvenance == .currentCall }) {
            ownerLabel = named.label
        } else if let selfDisplayName {
            ownerLabel = selfDisplayName
        } else if let named = micByDuration.first(where: { $0.namingProvenance != .anonymous }) {
            // No profile name: an explicit name on a microphone cluster is the owner's best name.
            ownerLabel = named.label
        } else {
            ownerLabel = String(localized: "Me")
        }

        var entries: [String: Entry] = [:]
        for cluster in mic {
            if let owner, cluster.clusterKey != owner.clusterKey, cluster.namingProvenance == .manual,
               cluster.label.caseInsensitiveCompare(ownerLabel) != .orderedSame {
                // A deliberately named second voice on the same microphone (shared room mic).
                entries[cluster.clusterKey] = Entry(canonicalKey: cluster.clusterKey, label: cluster.label, kind: .remote)
            } else {
                entries[cluster.clusterKey] = Entry(
                    canonicalKey: owner?.clusterKey ?? cluster.clusterKey, label: ownerLabel, kind: .owner
                )
            }
        }

        let echoAllowed = direction == .systemCopiesMic
        var echoKeys = Set<String>()
        if echoAllowed {
            for cluster in remote {
                let length = duration(cluster)
                guard length > 0 else { continue }
                let own = Self.union(cluster.intervals.map { ($0.startMs, $0.endMs) })
                if Double(Self.overlap(own, micUnion)) / Double(length) >= Self.echoClusterMinimumShare {
                    echoKeys.insert(cluster.clusterKey)
                }
            }
        }
        let people = remote.filter { !echoKeys.contains($0.clusterKey) }
        let remoteTotal = people.reduce(Int64(0)) { $0 + duration($1) }
        let isFragment: (CallEvidenceSpeaker) -> Bool = {
            let length = duration($0)
            return length < Self.fragmentMaximumMs && Double(length) < Self.fragmentMaximumShare * Double(remoteTotal)
        }
        let numbered = people.filter { !isFragment($0) }.sorted {
            let a = $0.intervals.map(\.startMs).min() ?? .max
            let b = $1.intervals.map(\.startMs).min() ?? .max
            return a != b ? a < b : $0.clusterKey < $1.clusterKey
        }
        for (index, cluster) in numbered.enumerated() {
            let label = cluster.namingProvenance != .anonymous
                ? cluster.label : String(localized: "Speaker \(index + 1)")
            entries[cluster.clusterKey] = Entry(canonicalKey: cluster.clusterKey, label: label, kind: .remote)
        }
        for cluster in people where isFragment(cluster) {
            let named = cluster.namingProvenance != .anonymous
            entries[cluster.clusterKey] = Entry(
                canonicalKey: cluster.clusterKey,
                label: named ? cluster.label : Self.unknownVoiceLabel,
                kind: named ? .remote : .uncertain
            )
        }
        for cluster in remote where echoKeys.contains(cluster.clusterKey) {
            if cluster.namingProvenance != .anonymous {
                entries[cluster.clusterKey] = Entry(canonicalKey: cluster.clusterKey, label: cluster.label, kind: .remote)
            } else if let owner {
                entries[cluster.clusterKey] = Entry(canonicalKey: owner.clusterKey, label: ownerLabel, kind: .owner)
            }
        }

        self.entries = entries
        self.ownerKey = owner?.clusterKey
        self.ownerLabel = ownerLabel
        self.direction = direction
        self.micUnion = micUnion
    }

    func entry(for clusterKey: String) -> Entry? { entries[clusterKey] }

    static func union(_ ranges: [(Int64, Int64)]) -> [(Int64, Int64)] {
        var merged: [(Int64, Int64)] = []
        for range in ranges.filter({ $0.1 > $0.0 }).sorted(by: { $0.0 < $1.0 }) {
            if let last = merged.last, range.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, range.1)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    static func length(_ ranges: [(Int64, Int64)]) -> Int64 {
        ranges.reduce(0) { $0 + ($1.1 - $1.0) }
    }

    /// Both inputs must already be merged and sorted (see `union`).
    static func overlap(_ a: [(Int64, Int64)], _ b: [(Int64, Int64)]) -> Int64 {
        var i = 0, j = 0, total: Int64 = 0
        while i < a.count, j < b.count {
            total += max(0, min(a[i].1, b[j].1) - max(a[i].0, b[j].0))
            if a[i].1 < b[j].1 { i += 1 } else { j += 1 }
        }
        return total
    }

    /// O(log n) overlap test against a merged, sorted interval array (see `union`).
    static func overlaps(_ range: (Int64, Int64), with sortedMerged: [(Int64, Int64)]) -> Bool {
        guard range.1 > range.0, !sortedMerged.isEmpty else { return false }
        var low = 0, high = sortedMerged.count
        while low < high {
            let mid = (low + high) / 2
            if sortedMerged[mid].1 <= range.0 { low = mid + 1 } else { high = mid }
        }
        return low < sortedMerged.count && sortedMerged[low].0 < range.1
    }
}

/// Pre-indexed speaker intervals for O(log N + k) per-segment lookup on multi-hour Calls.
struct CallSpeakerIntervalIndex: Sendable {
    private struct Entry: Sendable {
        let startMs: Int64
        let endMs: Int64
        let speakerIndex: Int
    }

    private let bySource: [CallAudioSource: [Entry]]
    private let longest: [CallAudioSource: Int64]

    init(_ speakers: [CallEvidenceSpeaker]) {
        var buckets: [CallAudioSource: [Entry]] = [:]
        var maxLen: [CallAudioSource: Int64] = [:]
        for (speakerIndex, speaker) in speakers.enumerated() {
            for interval in speaker.intervals where interval.endMs > interval.startMs {
                let dur = interval.endMs - interval.startMs
                if dur > (maxLen[interval.source] ?? 0) {
                    maxLen[interval.source] = dur
                }
                buckets[interval.source, default: []].append(
                    Entry(startMs: interval.startMs, endMs: interval.endMs, speakerIndex: speakerIndex)
                )
            }
        }
        for source in buckets.keys {
            buckets[source]?.sort { $0.startMs < $1.startMs }
        }
        self.bySource = buckets
        self.longest = maxLen
    }

    /// Returns the speaker index with the strictly greatest overlap for `segment`, or `nil` on no overlap or tie.
    func best(for segment: CallTranscriptSegmentRow) -> Int? {
        guard segment.endMs > segment.startMs,
              let entries = bySource[segment.source], !entries.isEmpty else {
            return nil
        }
        let maxLen = longest[segment.source] ?? 0
        let searchFrom = segment.startMs > Int64.min + maxLen ? segment.startMs - maxLen : Int64.min
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].startMs < searchFrom { low = mid + 1 } else { high = mid }
        }
        var overlapBySpeaker: [Int: Int64] = [:]
        var index = low
        while index < entries.count, entries[index].startMs < segment.endMs {
            let entry = entries[index]
            if entry.endMs > segment.startMs {
                let delta = min(segment.endMs, entry.endMs) - max(segment.startMs, entry.startMs)
                if delta > 0 {
                    overlapBySpeaker[entry.speakerIndex, default: 0] += delta
                }
            }
            index += 1
        }
        var bestSpeaker: Int?
        var bestOverlap: Int64 = 0
        var tied = false
        for (speakerIndex, total) in overlapBySpeaker {
            if total > bestOverlap {
                bestOverlap = total
                bestSpeaker = speakerIndex
                tied = false
            } else if total == bestOverlap {
                tied = true
            }
        }
        guard bestOverlap > 0, !tied else { return nil }
        return bestSpeaker
    }
}

struct CallConversationSnapshot: Sendable {
    let turns: [CallConversationTurn]
    let participants: [CallConversationParticipant]
    let hiddenDuplicates: Int
    let callStartMs: Int64
    let customExactVocabulary: [String: String]?
    let bypassNormalization: Bool

    static let empty = Self(
        turns: [],
        participants: [],
        hiddenDuplicates: 0,
        callStartMs: 0,
        customExactVocabulary: nil,
        bypassNormalization: false
    )

    static func make(
        segments: [CallTranscriptSegmentRow], speakers: [CallEvidenceSpeaker],
        callStartMs: Int64, duration: Double, selection: CallConversationSelection,
        selfDisplayName: String? = nil,
        customExactVocabulary: [String: String]? = nil,
        bypassNormalization: Bool = false
    ) -> Self {
        let effectiveVocabulary = bypassNormalization
            ? nil
            : (customExactVocabulary ?? CallTranscriptNormalizer.activeCustomVocabulary())
        let compiledCustomRules = bypassNormalization
            ? []
            : CallTranscriptNormalizer.compiledCustomRules(for: effectiveVocabulary)
        let trimmedSelfName = selfDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSelfName = (trimmedSelfName?.isEmpty == false) ? trimmedSelfName : nil
        let directory = CallSpeakerDirectory(speakers: speakers, selfDisplayName: resolvedSelfName)
        let selection = selection.clamped(to: duration)
        let lower = callStartMs + Int64(selection.startSeconds * 1_000)
        let upper = callStartMs + Int64((selection.endSeconds ?? duration) * 1_000)
        let ordered = segments
            .filter { !CallTranscriptNormalizer.isStandaloneHistoricalPhantom($0.text) }
            .sorted { ($0.startMs, $0.ordinal) < ($1.startMs, $1.ordinal) }
        let eligible = ordered.filter {
            selection.source.includes($0.source)
                && $0.endMs > lower
                && $0.startMs < upper
        }
        // Echo copies are only hidden when both tracks are shown; a single-source view stays raw.
        // Detection itself always runs: it also decides who the leftovers of an echo cluster are.
        let direction = speakers.isEmpty ? echoDirection(from: ordered) : directory.direction
        let detectedCopies = copyKeys(in: ordered, direction: direction)
        let copies: Set<SegmentKey> = selection.hideDuplicates && selection.source == .combined
            ? detectedCopies : []
        var hidden = 0
        let visible = eligible.filter { segment in
            guard copies.contains(SegmentKey(segment)) else { return true }
            hidden += 1
            return false
        }

        let intervalIndex = CallSpeakerIntervalIndex(speakers)
        struct Resolved { let key: String?; let label: String; let kind: CallSpeakerKind }
        func resolve(_ segment: CallTranscriptSegmentRow) -> Resolved {
            guard !speakers.isEmpty else {
                return segment.source == .me
                    ? Resolved(key: nil, label: directory.ownerLabel, kind: .owner)
                    : Resolved(key: nil, label: String(localized: "Speaker 1"), kind: .remote)
            }
            let raw = intervalIndex.best(for: segment).map { speakers[$0] }
            if segment.source == .me {
                if let raw, let entry = directory.entry(for: raw.clusterKey), entry.kind == .remote {
                    return Resolved(key: entry.canonicalKey, label: entry.label, kind: .remote)
                }
                // Everything on the owner's microphone is the owner unless deliberately named otherwise.
                return Resolved(key: directory.ownerKey, label: directory.ownerLabel, kind: .owner)
            }
            if let raw, let entry = directory.entry(for: raw.clusterKey) {
                // An echo cluster mixes the owner's relayed voice with remote interjections the
                // diarizer lumped in. Only a text-confirmed copy is the owner; the rest is unknown.
                if entry.kind == .owner, !detectedCopies.contains(SegmentKey(segment)) {
                    return Resolved(key: nil, label: CallSpeakerDirectory.unknownVoiceLabel, kind: .uncertain)
                }
                return Resolved(key: entry.canonicalKey, label: entry.label, kind: entry.kind)
            }
            return Resolved(key: nil, label: CallSpeakerDirectory.unknownVoiceLabel, kind: .uncertain)
        }
        let assigned = visible.map { ($0, resolve($0)) }
        var keys: [String] = []
        var seenKeys = Set<String>()
        for (_, resolved) in assigned {
            if let key = resolved.key, seenKeys.insert(key).inserted { keys.append(key) }
        }
        let speakerByKey = Dictionary(speakers.map { ($0.clusterKey, $0) }, uniquingKeysWith: { first, _ in first })
        let membersByCanonicalKey = Dictionary(grouping: speakers) {
            directory.entry(for: $0.clusterKey)?.canonicalKey ?? $0.clusterKey
        }
        let participants = keys.enumerated().compactMap { index, key -> CallConversationParticipant? in
            guard let speaker = speakerByKey[key] else { return nil }
            let entry = directory.entry(for: key)
            let kind = entry?.kind ?? .remote
            let members = membersByCanonicalKey[key] ?? []
            let candidates = (members.isEmpty ? [speaker] : members).flatMap(\.intervals).filter {
                selection.source.includes($0.source) && $0.endMs > lower && $0.startMs < upper
            }
            // A voice sample must be that voice alone: the owner's from the microphone only,
            // remote voices only from moments the owner is silent.
            let clean = kind == .owner
                ? candidates.filter { $0.source == .me }
                : candidates.filter { interval in
                    !CallSpeakerDirectory.overlaps((interval.startMs, interval.endMs), with: directory.micUnion)
                }
            let longest: (CallEvidenceSpeakerInterval, CallEvidenceSpeakerInterval) -> Bool = {
                $0.endMs - $0.startMs < $1.endMs - $1.startMs
            }
            guard let sample = clean.max(by: longest) ?? candidates.max(by: longest) else { return nil }
            let start = max(lower, sample.startMs)
            return .init(
                speaker: speaker,
                label: entry?.label ?? speaker.label,
                index: index, sampleSource: sample.source, sampleStartSeconds: Double(start - callStartMs) / 1_000,
                sampleEndSeconds: Double(min(upper, min(sample.endMs, start + 8_000)) - callStartMs) / 1_000,
                kind: kind
            )
        }
        let participantByID = Dictionary(participants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var groups: [[CallTranscriptSegmentRow]] = []
        var groupKeys: [String?] = []
        var groupResolved: [Resolved] = []
        for (segment, resolved) in assigned {
            let groupingKey = resolved.key ?? (speakers.isEmpty ? "source:\(segment.source.rawValue)" : nil)
            if let last = groups.last, let tail = last.last,
               groupKeys.last! == groupingKey, tail.source == segment.source,
               segment.startMs - tail.endMs <= 1_800,
               segment.endMs - last[0].startMs <= 45_000 {
                groups[groups.count - 1].append(segment)
            } else {
                groups.append([segment]); groupKeys.append(groupingKey); groupResolved.append(resolved)
            }
        }
        let turns = groups.enumerated().map { index, group in
            let first = group[0]
            let key = groupKeys[index]
            let resolved = groupResolved[index]
            let participant = key.flatMap { participantByID[$0] }
            let colorIndex: Int?
            if let participant {
                colorIndex = participant.index
            } else if resolved.kind == .owner {
                colorIndex = 0
            } else if speakers.isEmpty {
                colorIndex = 1
            } else {
                colorIndex = nil
            }
            let rawJoined = group.map(\.text).joined(separator: " ")
            return CallConversationTurn(
                id: first.id ?? Int64(first.ordinal), segments: group,
                speakerKey: participant != nil ? key : nil,
                speakerLabel: resolved.label,
                speakerIndex: colorIndex,
                startSeconds: max(selection.startSeconds, Double(first.startMs - callStartMs) / 1_000),
                endSeconds: min(selection.endSeconds ?? duration,
                    Double((group.map(\.endMs).max() ?? first.endMs) - callStartMs) / 1_000),
                text: bypassNormalization
                    ? rawJoined
                    : CallTranscriptNormalizer.normalize(rawJoined, compiledCustomRules: compiledCustomRules),
                speakerKind: resolved.kind,
                speakerId: resolved.kind == .owner ? "owner" : resolved.key
            )
        }
        return Self(
            turns: turns,
            participants: participants,
            hiddenDuplicates: hidden,
            callStartMs: callStartMs,
            customExactVocabulary: effectiveVocabulary,
            bypassNormalization: bypassNormalization
        )
    }

    struct SegmentKey: Hashable {
        let source: CallAudioSource
        let ordinal: Int
        let startMs: Int64
        init(_ segment: CallTranscriptSegmentRow) {
            source = segment.source; ordinal = segment.ordinal; startMs = segment.startMs
        }
    }

    static let echoWindowMs: Int64 = 1_500

    /// Without diarization, decide direction from text. Only a track that mostly repeats the other
    /// is a copy; weak evidence yields nil and the strict legacy rule.
    static func echoDirection(from ordered: [CallTranscriptSegmentRow]) -> CallEchoDirection? {
        let mic = ordered.filter { $0.source == .me }
        let system = ordered.filter { $0.source == .system }
        guard !mic.isEmpty, !system.isEmpty else { return nil }
        let micRepeated = Double(copies(of: mic, in: system).count) / Double(mic.count)
        let systemRepeated = Double(copies(of: system, in: mic).count) / Double(system.count)
        let threshold = CallSpeakerDirectory.echoDirectionMinimumShare
        // `micRepeated` high means the system track contains the microphone.
        if micRepeated >= threshold, micRepeated > systemRepeated { return .systemCopiesMic }
        if systemRepeated >= threshold { return .micCopiesSystem }
        return nil
    }

    /// The copy side never wins: its matching segments are hidden, the original stays. Without a
    /// proven direction only near-verbatim long microphone repeats are hidden (pre-0.9 behavior).
    static func copyKeys(in ordered: [CallTranscriptSegmentRow], direction: CallEchoDirection?) -> Set<SegmentKey> {
        let mic = ordered.filter { $0.source == .me }
        let system = ordered.filter { $0.source == .system }
        switch direction {
        case .systemCopiesMic: return copies(of: system, in: mic)
        case .micCopiesSystem: return copies(of: mic, in: system)
        case nil: return strictRepeats(of: mic, in: system)
        }
    }

    /// Conservative fallback: never suppress short interjections or text on only one source.
    /// `system` must be sorted by `startMs`.
    static func strictRepeats(
        of mic: [CallTranscriptSegmentRow], in system: [CallTranscriptSegmentRow]
    ) -> Set<SegmentKey> {
        guard !mic.isEmpty, !system.isEmpty else { return [] }
        let systemTokens = system.map { tokens($0.text) }
        let longestSystem = system.map { max(0, $0.endMs - $0.startMs) }.max() ?? 0
        var result = Set<SegmentKey>()
        for segment in mic {
            let words = tokens(segment.text)
            guard words.count >= 5 else { continue }
            let windowStart = segment.startMs - 700
            let windowEnd = segment.endMs + 700
            let searchFrom = windowStart > Int64.min + longestSystem ? windowStart - longestSystem : Int64.min
            var low = 0, high = system.count
            while low < high {
                let mid = (low + high) / 2
                if system[mid].startMs < searchFrom { low = mid + 1 } else { high = mid }
            }
            var otherCount = 0
            var otherSet = Set<String>()
            var hasOverlap = false
            var index = low
            while index < system.count, system[index].startMs < windowEnd {
                let candidate = system[index]
                if candidate.endMs > windowStart {
                    let candidateTokens = systemTokens[index]
                    otherCount += candidateTokens.count
                    otherSet.formUnion(candidateTokens)
                    if min(candidate.endMs, segment.endMs) > max(candidate.startMs, segment.startMs) {
                        hasOverlap = true
                    }
                }
                index += 1
            }
            guard otherCount >= 5, hasOverlap else { continue }
            if Double(words.filter(otherSet.contains).count) / Double(words.count) >= 0.9 {
                result.insert(SegmentKey(segment))
            }
        }
        return result
    }

    /// A subject segment is a copy when most of its words appear in time-near reference speech that
    /// actually overlaps it. Whisper splits the two tracks differently, so boundaries are padded and
    /// containment, not equality, is measured. Reference segments must be sorted by start.
    static func copies(
        of subject: [CallTranscriptSegmentRow], in reference: [CallTranscriptSegmentRow]
    ) -> Set<SegmentKey> {
        guard !subject.isEmpty, !reference.isEmpty else { return [] }
        let referenceTokens = reference.map { Set(tokens($0.text)) }
        let longestReference = reference.map { $0.endMs - $0.startMs }.max() ?? 0
        var result = Set<SegmentKey>()
        for segment in subject {
            let windowStart = segment.startMs - echoWindowMs
            let windowEnd = segment.endMs + echoWindowMs
            var low = 0, high = reference.count
            let searchFrom = windowStart - longestReference
            while low < high {
                let mid = (low + high) / 2
                if reference[mid].startMs < searchFrom { low = mid + 1 } else { high = mid }
            }
            var nearbyTokens = Set<String>()
            var nearbyRanges: [(Int64, Int64)] = []
            var index = low
            while index < reference.count, reference[index].startMs < windowEnd {
                if reference[index].endMs > windowStart {
                    nearbyTokens.formUnion(referenceTokens[index])
                    nearbyRanges.append((reference[index].startMs, reference[index].endMs))
                }
                index += 1
            }
            guard !nearbyRanges.isEmpty else { continue }
            let words = tokens(segment.text)
            guard !words.isEmpty else { continue }
            let containment = Double(words.filter(nearbyTokens.contains).count) / Double(words.count)
            let span = max(1, segment.endMs - segment.startMs)
            let timeOverlap = Double(CallSpeakerDirectory.overlap(
                [(segment.startMs, segment.endMs)], CallSpeakerDirectory.union(nearbyRanges)
            )) / Double(span)
            let isCopy = words.count >= 3
                ? containment >= 0.6 && timeOverlap >= 0.3
                : containment == 1 && timeOverlap >= 0.5
            if isCopy { result.insert(SegmentKey(segment)) }
        }
        return result
    }

    static func speaker(for segment: CallTranscriptSegmentRow, among speakers: [CallEvidenceSpeaker]) -> CallEvidenceSpeaker? {
        CallSpeakerIntervalIndex(speakers).best(for: segment).map { speakers[$0] }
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
        let compiledRules = CallTranscriptNormalizer.compiledCustomRules(for: customExactVocabulary)
        return header + selected.map { turn in
            let passages = turn.segments.filter {
                Double($0.endMs - callStartMs) / 1_000 > range.lowerBound
                    && Double($0.startMs - callStartMs) / 1_000 < range.upperBound
            }
            let text: String
            if passages.count == turn.segments.count {
                text = turn.text
            } else {
                let joined = passages.map(\.text).joined(separator: " ")
                text = bypassNormalization
                    ? joined
                    : CallTranscriptNormalizer.normalize(joined, compiledCustomRules: compiledRules)
            }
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
        let compiledRules = CallTranscriptNormalizer.compiledCustomRules(for: customExactVocabulary)
        let body: String = selected.map { turn -> String in
            let passages = turn.segments.filter {
                Double($0.endMs - callStartMs) / 1_000 > range.lowerBound
                    && Double($0.startMs - callStartMs) / 1_000 < range.upperBound
            }
            let effectivePassages = passages.isEmpty ? turn.segments : passages
            let text: String
            if effectivePassages.count == turn.segments.count {
                text = turn.text
            } else {
                let joined = effectivePassages.map(\.text).joined(separator: " ")
                text = bypassNormalization
                    ? joined
                    : CallTranscriptNormalizer.normalize(joined, compiledCustomRules: compiledRules)
            }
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
