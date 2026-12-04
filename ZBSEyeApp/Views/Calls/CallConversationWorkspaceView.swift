import SwiftUI

struct CallSpeakerAssignmentRequest: Sendable, Equatable {
    let turn: CallConversationTurn?
    let participant: CallConversationParticipant?
    let name: String
    let onlyThisTurn: Bool
}

struct CallConversationTranscriptView: View {
    let conversation: CallConversationSnapshot
    let knownSpeakers: [CallKnownSpeaker]
    let query: String
    let position: Double
    let playbackEnabled: Bool
    let speakerEditingEnabled: Bool
    let seek: (Double) -> Void
    let assignSpeaker: (CallSpeakerAssignmentRequest) -> Void
    let playSample: (CallConversationParticipant) -> Void

    @State private var activePopoverTurnID: Int64?
    @State private var hoveredTurnID: Int64?

    private var matches: [CallConversationTurn] { conversation.matching(query) }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            if matches.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "No transcript yet" : "No matching passages",
                    systemImage: query.isEmpty ? "text.bubble" : "magnifyingglass",
                    description: Text(
                        query.isEmpty
                            ? "You can listen to the recording while transcription finishes."
                            : "Try another word or clear search."
                    )
                )
                .padding(.vertical, 32)
            }
            ForEach(matches) { turn in
                turnView(turn)
                    .id(turn.id)
            }
        }
    }

    private func turnView(_ turn: CallConversationTurn) -> some View {
        let color = Self.color(turn.speakerIndex)
        let active = position >= turn.startSeconds && position < turn.endSeconds
        let participant = turn.speakerKey.flatMap { key in
            conversation.participants.first(where: { $0.id == key })
        }
        let isHovered = hoveredTurnID == turn.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(color.opacity(0.18))
                    .overlay(
                        Text(Self.initial(for: turn.speakerLabel))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(color)
                    )
                    .frame(width: 26, height: 26)

                Button {
                    activePopoverTurnID = turn.id
                } label: {
                    Text(turn.speakerLabel)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .disabled(!speakerEditingEnabled)
                .help("Rename or assign speaker")
                .popover(
                    isPresented: Binding(
                        get: { activePopoverTurnID == turn.id },
                        set: { shown in if !shown && activePopoverTurnID == turn.id { activePopoverTurnID = nil } }
                    ),
                    arrowEdge: .bottom
                ) {
                    CallSpeakerIdentityPopover(
                        currentLabel: turn.speakerLabel,
                        isAnonymous: participant?.speaker.namingProvenance == .anonymous || participant == nil,
                        canRenameWholeCluster: participant != nil || turn.segments.first?.source == .me,
                        canScopeSingleTurn: participant != nil,
                        participants: conversation.participants,
                        knownSpeakers: knownSpeakers,
                        onCommit: { name, onlyTurn in
                            activePopoverTurnID = nil
                            assignSpeaker(
                                CallSpeakerAssignmentRequest(
                                    turn: turn,
                                    participant: participant,
                                    name: name,
                                    onlyThisTurn: onlyTurn
                                )
                            )
                        },
                        onPlaySample: participant.map { target in
                            { playSample(target) }
                        }
                    )
                }

                Button(CallConversationSnapshot.shortClock(turn.startSeconds)) {
                    seek(turn.startSeconds)
                }
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
                .disabled(!playbackEnabled)
                .accessibilityLabel("Play at \(CallConversationSnapshot.shortClock(turn.startSeconds))")

                Spacer(minLength: 0)

                if speakerEditingEnabled && (isHovered || activePopoverTurnID == turn.id) {
                    Button {
                        activePopoverTurnID = turn.id
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("Rename speaker")
                }
            }

            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color.opacity(active ? 1.0 : 0.45))
                    .frame(width: active ? 3 : 2)
                Text(turn.text)
                    .font(.system(size: 15))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 12)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            active ? color.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .onHover { inside in
            if inside {
                hoveredTurnID = turn.id
            } else if hoveredTurnID == turn.id {
                hoveredTurnID = nil
            }
        }
    }

    static func initial(for label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    static func color(_ index: Int?) -> Color {
        guard let index else { return .secondary }
        let colors: [Color] = [.indigo, .orange, .teal, .pink, .blue, .purple]
        return colors[index % colors.count]
    }
}

struct CallSpeakerIdentityPopover: View {
    let currentLabel: String
    let isAnonymous: Bool
    let canRenameWholeCluster: Bool
    let canScopeSingleTurn: Bool
    let participants: [CallConversationParticipant]
    let knownSpeakers: [CallKnownSpeaker]
    let onCommit: (_ name: String, _ onlyThisTurn: Bool) -> Void
    let onPlaySample: (() -> Void)?

    @State private var draft = ""
    @State private var onlyThisTurn = false
    @FocusState private var fieldFocused: Bool

    private struct Candidate: Identifiable {
        let id: String
        let name: String
        let colorIndex: Int?
        let isVerifiedVoice: Bool
    }

    private var candidates: [Candidate] {
        var result: [Candidate] = []
        for participant in participants where participant.speaker.namingProvenance != .anonymous {
            let clean = participant.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  !result.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) else {
                continue
            }
            result.append(Candidate(
                id: clean.lowercased(),
                name: clean,
                colorIndex: participant.index,
                isVerifiedVoice: true
            ))
        }
        for speaker in knownSpeakers {
            let clean = speaker.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  !result.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) else {
                continue
            }
            let matchingParticipant = participants.first {
                $0.label.caseInsensitiveCompare(clean) == .orderedSame
            }
            result.append(Candidate(
                id: clean.lowercased(),
                name: clean,
                colorIndex: matchingParticipant?.index ?? result.count,
                isVerifiedVoice: speaker.hasVoiceprint || speaker.isSelf
            ))
        }
        let filter = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else { return result }
        return result.filter { $0.name.localizedStandardContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                TextField("Type name…", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($fieldFocused)
                    .onSubmit { submitDraft() }
                if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        submitDraft()
                    } label: {
                        Image(systemName: "return")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Save speaker name")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
            )

            if !candidates.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(candidates) { candidate in
                            let color = CallConversationTranscriptView.color(candidate.colorIndex)
                            let isCurrent = !isAnonymous
                                && candidate.name.caseInsensitiveCompare(currentLabel) == .orderedSame
                            Button {
                                onCommit(candidate.name, effectiveOnlyThisTurn)
                            } label: {
                                HStack(spacing: 10) {
                                    ZStack(alignment: .bottomTrailing) {
                                        Circle()
                                            .fill(color.opacity(0.18))
                                            .overlay(
                                                Text(CallConversationTranscriptView.initial(for: candidate.name))
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(color)
                                            )
                                            .frame(width: 28, height: 28)
                                        if candidate.isVerifiedVoice || isCurrent {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                                                .background(Circle().fill(.background))
                                        }
                                    }
                                    Text(candidate.name)
                                        .font(.callout.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            if canScopeSingleTurn && canRenameWholeCluster || onPlaySample != nil {
                Divider()
                HStack(spacing: 8) {
                    if canScopeSingleTurn && canRenameWholeCluster {
                        Toggle("Only this paragraph", isOn: $onlyThisTurn)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if let onPlaySample {
                        Button(action: onPlaySample) {
                            Image(systemName: "speaker.wave.2")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Play voice sample")
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 250)
        .onAppear {
            draft = isAnonymous ? "" : currentLabel
            onlyThisTurn = !canRenameWholeCluster
            fieldFocused = true
        }
    }

    private var effectiveOnlyThisTurn: Bool {
        canRenameWholeCluster ? onlyThisTurn : true
    }

    private func submitDraft() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCommit(trimmed, effectiveOnlyThisTurn)
    }
}

struct CallConversationTransportView: View {
    let conversation: CallConversationSnapshot
    let knownSpeakers: [CallKnownSpeaker]
    let range: ClosedRange<Double>
    let position: Double
    let isPlaying: Bool
    let isPreparing: Bool
    let rate: Float
    let enabled: Bool
    let canUndoSpeakerEdit: Bool
    let speakerEditingEnabled: Bool
    let toggle: () -> Void
    let seek: (Double) -> Void
    let setRate: (Float) -> Void
    let toggleSearch: () -> Void
    let undoSpeakerEdit: () -> Void
    let assignParticipant: (CallConversationParticipant, String) -> Void
    let playSample: (CallConversationParticipant) -> Void

    @State private var scrubPosition: Double?
    @State private var isScrubbing = false
    @State private var activeParticipantID: String?

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                HStack(spacing: 12) {
                    Button(action: toggleSearch) {
                        Image(systemName: "magnifyingglass")
                    }
                    .help("Search transcript")
                    .accessibilityLabel("Search transcript")

                    if canUndoSpeakerEdit {
                        Button(action: undoSpeakerEdit) {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .disabled(!speakerEditingEnabled)
                        .help("Undo last speaker change")
                        .accessibilityLabel("Undo last speaker change")
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                HStack(spacing: 18) {
                    Button { seek(max(range.lowerBound, position - 15)) } label: {
                        Image(systemName: "gobackward.15")
                    }
                    .help("Back 15 seconds")
                    .accessibilityLabel("Back 15 seconds")

                    Button(action: toggle) {
                        if isPreparing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.title3)
                        }
                    }
                    .frame(width: 28)
                    .accessibilityLabel(isPlaying ? "Pause" : "Play")

                    Button { seek(min(range.upperBound, max(range.lowerBound, position) + 15)) } label: {
                        Image(systemName: "goforward.15")
                    }
                    .help("Forward 15 seconds")
                    .accessibilityLabel("Forward 15 seconds")

                    Menu {
                        ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { value in
                            Button("\(value.formatted())×") { setRate(value) }
                        }
                    } label: {
                        Text("\(rate.formatted())×")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Playback speed")
                }
                .buttonStyle(.borderless)
                .disabled(!enabled)

                Spacer(minLength: 8)

                if !enabled {
                    Text("Recording in progress")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !conversation.participants.isEmpty {
                    speakerBubbles
                }
            }

            HStack(spacing: 10) {
                Text(CallConversationSnapshot.shortClock(scrubPosition ?? max(range.lowerBound, position)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)

                ZStack {
                    GeometryReader { geometry in
                        Canvas { context, size in
                            let bgRect = CGRect(x: 0, y: (size.height - 5) / 2, width: size.width, height: 5)
                            context.fill(
                                Path(roundedRect: bgRect, cornerRadius: 2.5),
                                with: .color(.secondary.opacity(0.15))
                            )
                            for turn in conversation.turns {
                                let a = max(range.lowerBound, turn.startSeconds)
                                let b = min(range.upperBound, turn.endSeconds)
                                guard b > a else { continue }
                                let duration = max(0.001, range.upperBound - range.lowerBound)
                                let rect = CGRect(
                                    x: (a - range.lowerBound) / duration * size.width,
                                    y: (size.height - 5) / 2,
                                    width: max(2, (b - a) / duration * size.width),
                                    height: 5
                                )
                                context.fill(
                                    Path(roundedRect: rect, cornerRadius: 2.5),
                                    with: .color(CallConversationTranscriptView.color(turn.speakerIndex).opacity(0.75))
                                )
                            }
                        }
                    }
                    .frame(height: 18)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                    Slider(
                        value: Binding(
                            get: { scrubPosition ?? min(range.upperBound, max(range.lowerBound, position)) },
                            set: {
                                scrubPosition = $0
                                if !isScrubbing { seek($0); scrubPosition = nil }
                            }
                        ),
                        in: range
                    ) { editing in
                        isScrubbing = editing
                        if !editing, let target = scrubPosition { seek(target); scrubPosition = nil }
                    }
                    .controlSize(.small)
                    .disabled(!enabled)
                    .accessibilityLabel("Recording position")
                }

                Text(CallConversationSnapshot.shortClock(range.upperBound))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var speakerBubbles: some View {
        HStack(spacing: 4) {
            ForEach(conversation.participants.prefix(6)) { participant in
                let color = CallConversationTranscriptView.color(participant.index)
                Button {
                    activeParticipantID = participant.id
                } label: {
                    Circle()
                        .fill(color.opacity(0.22))
                        .overlay(
                            Text(CallConversationTranscriptView.initial(for: participant.label))
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(color)
                        )
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(!speakerEditingEnabled)
                .help(participant.label)
                .popover(
                    isPresented: Binding(
                        get: { activeParticipantID == participant.id },
                        set: { shown in if !shown && activeParticipantID == participant.id { activeParticipantID = nil } }
                    ),
                    arrowEdge: .top
                ) {
                    CallSpeakerIdentityPopover(
                        currentLabel: participant.label,
                        isAnonymous: participant.speaker.namingProvenance == .anonymous,
                        canRenameWholeCluster: true,
                        canScopeSingleTurn: false,
                        participants: conversation.participants,
                        knownSpeakers: knownSpeakers,
                        onCommit: { name, _ in
                            activeParticipantID = nil
                            assignParticipant(participant, name)
                        },
                        onPlaySample: { playSample(participant) }
                    )
                }
            }
        }
    }
}
