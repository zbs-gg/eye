import AppKit
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private enum CallDocumentTab: String, CaseIterable {
    case aiNotes
    case transcript
}

struct CallDetailView: View {
    @Environment(AppEnvironment.self) private var env
    let callID: Int64

    @State private var evidence: CallEvidencePage?
    @State private var contextTitle: String?
    @State private var sourceAppName: String?
    @State private var segments: [CallTranscriptSegmentRow] = []
    @State private var hasMoreSegments = false
    @State private var loadingMore = false
    @State private var errorMessage: String?
    @State private var actionErrorMessage: String?
    @State private var retryGeneration: UInt64 = 0
    @State private var speakerRevision: CallEvidenceSpeakerRevision?
    @State private var speakerStatus: CallSpeakerEvidenceStatus = .unavailable
    @State private var knownSpeakers: [CallKnownSpeaker] = []
    @State private var selfDisplayName: String?
    @State private var reprocessInProgress = false
    @State private var reprocessSourceRevisionID: Int64?

    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFieldFocused: Bool

    @State private var selectedTab: CallDocumentTab = .transcript
    @State private var searchExpanded = false
    @State private var conversationQuery = ""
    @FocusState private var searchFieldFocused: Bool

    @State private var copiedFeedback = false
    @State private var savedMarkdownURL: URL?

    @State private var videoExpanded = false
    @State private var videoPlayer: AVQueuePlayer?
    @State private var loadedVideoSegmentIDs: [Int64] = []

    @State private var conversation = CallConversationSnapshot.empty
    @State private var conversationSelection = CallConversationSelection()
    @State private var conversationBuildGeneration = 0
    @State private var conversationBuildTask: Task<Void, Never>?
    @State private var loadedSelectionGeneration: Int?
    @State private var savingSelection = false

    @State private var exportInProgress = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportURL: URL?
    @State private var exportPanel: NSOpenPanel?

    @State private var showTrimSheet = false
    @State private var showExportRangeSheet = false
    @State private var exportRangeStartSeconds: Double = 0
    @State private var exportRangeEndSeconds: Double = 0
    @State private var exportRangeInitialized = false
    @State private var trimStartSeconds: Double = 0
    @State private var trimEndSeconds: Double = 0
    @State private var trimInitialized = false
    @State private var trimInProgress = false
    @State private var showTrimConfirmation = false
    @State private var showDeleteCallConfirmation = false
    @State private var deleteCallInProgress = false
    @State private var callMediaBytes: Int64 = 0

    @State private var playback = CallPlaybackStore()
    @State private var waveform = CallWaveformStore()
    @State private var waveformLoaded = false

    @State private var callAskStore: AskStore?
    @State private var askDrawerOpen = false
    @FocusState private var floatingAskFocused: Bool

    @State private var vocabularySnapshot = CallEffectiveVocabularySnapshot(map: [:], callRules: [])
    @State private var showVocabularyPopover = false
    @State private var showRawWhisperText = false
    @State private var showVocabularyAIConsentAlert = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let evidence {
                        documentHeader(evidence)
                        pillToolbar(evidence)
                        if videoExpanded, let videoPlayer, !evidence.videoSegments.isEmpty {
                            videoPlayerCard
                        }
                        if searchExpanded {
                            searchBar
                        }
                        if let savedMarkdownURL {
                            savedBanner(url: savedMarkdownURL, title: "Markdown saved · Show in Finder") {
                                self.savedMarkdownURL = nil
                            }
                        }
                        if let exportURL {
                            savedBanner(url: exportURL, title: "Audio + Markdown saved · Show in Finder") {
                                self.exportURL = nil
                            }
                        }

                        switch selectedTab {
                        case .transcript:
                            transcriptCanvas(evidence)
                        case .aiNotes:
                            aiNotesWorkspace(evidence)
                        }
                    } else if let errorMessage {
                        ContentUnavailableView(
                            "Call unavailable",
                            systemImage: "exclamationmark.triangle",
                            description: Text(errorMessage)
                        )
                    } else {
                        ProgressView("Loading call…")
                            .frame(maxWidth: .infinity, minHeight: 240)
                    }
                }
                .padding(.horizontal, 36)
                .padding(.top, 28)
                .padding(.bottom, selectedTab == .transcript ? 96 : 36)
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity)
            }

            if evidence != nil, selectedTab == .transcript, !conversation.turns.isEmpty {
                floatingAskOverlay
                    .padding(.trailing, 24)
                    .padding(.bottom, 16)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if evidence != nil, recordingDuration > 0 {
                conversationTransport
            }
        }
        .navigationTitle(displayTitle)
        .task(id: CallDetailRefreshKey(
            callID: callID,
            modelState: env.speechModel.effectiveState,
            speakerModelState: env.speakerModel.snapshot.state,
            retryGeneration: retryGeneration
        )) {
            if callAskStore == nil {
                callAskStore = env.makeCallAskStore(callID: callID, title: contextTitle)
            }
            if env.speechModel.effectiveState == .ready,
               env.speakerModel.snapshot.state == .absent,
               !env.speakerModel.busy {
                env.speakerModel.install()
            }
            await monitor()
        }
        .onDisappear {
            playback.stop()
            conversationBuildTask?.cancel()
            exportTask?.cancel()
            exportPanel?.cancel(nil)
            videoPlayer?.pause()
        }
        .onChange(of: env.calls.isActive, initial: true) { _, callIsActive in
            guard callIsActive else { return }
            playback.stop()
            exportTask?.cancel()
            exportPanel?.cancel(nil)
            videoPlayer?.pause()
        }
        .onReceive(NotificationCenter.default.publisher(for: .callVocabularyDidUpdate)) { note in
            guard let updatedID = note.userInfo?["callID"] as? Int64,
                  updatedID == callID else { return }
            Task { await reloadVocabularyOnly() }
        }
        .alert("Allow post-call term polish?", isPresented: $showVocabularyAIConsentAlert) {
            Button("Allow") {
                guard let provider = env.ai.activeProvider else { return }
                _ = env.ai.setAutomaticConsumerConsent(.callVocabulary, enabled: true, for: provider)
                Task { await env.callVocabularyService?.scheduleAIPass(callID: callID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let recipient = env.ai.activeProvider
                .flatMap { env.ai.recipientDisclosure(for: $0) }
                ?? String(localized: "the active AI provider")
            Text("ZBS Eye will send only visible screen terms and short suspect phrases after a call to \(recipient). Raw screenshots, audio, and file paths are never sent.")
        }
        .sheet(isPresented: $showTrimSheet) {
            if let evidence {
                trimSheet(evidence)
            }
        }
        .sheet(isPresented: $showExportRangeSheet) {
            if let evidence {
                exportRangeSheet(evidence)
            }
        }
        .alert("Delete the selected Call range?", isPresented: $showTrimConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete recording range", role: .destructive) {
                if let evidence { Task { await trim(evidence: evidence) } }
            }
        } message: {
            Text("\(CallConversationSnapshot.shortClock(trimStartSeconds))–\(CallConversationSnapshot.shortClock(trimEndSeconds)) will be permanently removed from this call. This cannot be undone.")
        }
        .alert("Delete this call permanently?", isPresented: $showDeleteCallConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete call", role: .destructive) {
                Task { await deleteEntireCall() }
            }
        } message: {
            if callMediaBytes > 0 {
                let formatted = ByteCountFormatter.string(fromByteCount: callMediaBytes, countStyle: .file)
                Text("This permanently deletes the audio, video, and transcript for this call (\(formatted)). This cannot be undone.")
            } else {
                Text("This permanently deletes the recording and transcript for this call. This cannot be undone.")
            }
        }
    }

    // MARK: - Header & Krisp Pill Toolbar

    private func documentHeader(_ evidence: CallEvidencePage) -> some View {
        let presentation = CallPresentationState.resolve(
            evidence: evidence,
            modelState: env.speechModel.effectiveState
        )
        return VStack(alignment: .leading, spacing: 8) {
            if editingTitle {
                HStack(spacing: 8) {
                    TextField("Call title", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 24, weight: .bold))
                        .focused($titleFieldFocused)
                        .onSubmit { commitTitleEdit() }
                    Button("Save") { commitTitleEdit() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Cancel") { editingTitle = false }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
                .padding(.vertical, 2)
            } else {
                Button {
                    titleDraft = contextTitle ?? displayTitle
                    editingTitle = true
                    titleFieldFocused = true
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(displayTitle)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to rename call")
            }

            HStack(spacing: 10) {
                Text(date(evidence.call.startTs))
                Text("·")
                Text(duration(evidence.call))
                if let app = sourceAppName, !app.isEmpty {
                    Text("·")
                    Label(app, systemImage: "folder")
                        .labelStyle(.titleAndIcon)
                }
                if speakerStatus == .processing {
                    Text("·")
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("Identifying speakers…")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if presentation.kind != .ready {
                HStack(spacing: 10) {
                    Label(presentation.title, systemImage: icon(for: presentation.kind))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(color(for: presentation.kind))
                    if presentation.canInstallModel {
                        Button("Install Whisper") { env.speechModel.install() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(env.speechModel.busy)
                    }
                    if presentation.canRetry {
                        Button("Retry transcription") {
                            Task {
                                actionErrorMessage = await env.retryCallTranscription(callID: callID)
                                retryGeneration &+= 1
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if env.speechModel.busy {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.top, 2)
            }

            if let actionErrorMessage {
                Label(actionErrorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let playbackError = playback.errorMessage {
                Label(playbackError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func pillToolbar(_ evidence: CallEvidencePage) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                tabPill(.aiNotes, title: "AI Notes", icon: "sparkles")
                tabPill(.transcript, title: "Transcript", icon: "waveform")
            }
            .padding(3)
            .background(.quaternary.opacity(0.55), in: Capsule())

            Spacer(minLength: 12)

            HStack(spacing: 12) {
                if !evidence.videoSegments.isEmpty && videoPlayer != nil {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            videoExpanded.toggle()
                        }
                        if !videoExpanded {
                            videoPlayer?.pause()
                        } else {
                            playback.stop()
                        }
                    } label: {
                        Image(systemName: videoExpanded ? "video.fill" : "video")
                            .foregroundStyle(videoExpanded ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(videoExpanded ? "Hide video" : "Show video")
                }

                Button {
                    toggleSearchBar()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(searchExpanded || !conversationQuery.isEmpty ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Search in transcript")

                if !vocabularySnapshot.callRules.isEmpty {
                    let activeRuleCount = showRawWhisperText
                        ? 0
                        : vocabularySnapshot.callRules.filter(\.enabled).count
                    Button {
                        showVocabularyPopover.toggle()
                    } label: {
                        Text("Terms (\(activeRuleCount))")
                            .font(.callout)
                            .foregroundStyle(activeRuleCount > 0 ? .primary : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Auto-corrected terms from this call")
                    .popover(isPresented: $showVocabularyPopover, arrowEdge: .bottom) {
                        vocabularyPopoverContent
                    }
                }

                Button {
                    copyMarkdownToPasteboard()
                } label: {
                    Label(
                        copiedFeedback ? "Copied" : "Copy",
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
                    )
                    .font(.callout)
                }
                .buttonStyle(.borderless)
                .disabled(loadingMore || hasMoreSegments || conversation.turns.isEmpty)
                .help("Copy clean Markdown transcript")

                Button {
                    exportMarkdownFile()
                } label: {
                    Label("Export .md", systemImage: "arrow.down.doc")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(loadingMore || hasMoreSegments || conversation.turns.isEmpty)
                .help("Save transcript as a Markdown (.md) file")

                moreActionsMenu(evidence)
                    .popover(
                        isPresented: Binding(
                            get: { showVocabularyPopover && vocabularySnapshot.callRules.isEmpty },
                            set: { if !$0 { showVocabularyPopover = false } }
                        ),
                        arrowEdge: .bottom
                    ) {
                        vocabularyPopoverContent
                    }
            }
        }
    }

    private func tabPill(_ tab: CallDocumentTab, title: LocalizedStringKey, icon: String) -> some View {
        let selected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            Label(title, systemImage: icon)
                .font(.callout.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    selected ? AnyShapeStyle(.background) : AnyShapeStyle(.clear),
                    in: Capsule()
                )
                .shadow(color: .black.opacity(selected ? 0.08 : 0), radius: 2, y: 1)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func moreActionsMenu(_ evidence: CallEvidencePage) -> some View {
        Menu {
            Button {
                let total = max(1, recordingDuration)
                if !exportRangeInitialized || exportRangeEndSeconds <= exportRangeStartSeconds || exportRangeEndSeconds > total {
                    exportRangeStartSeconds = 0
                    exportRangeEndSeconds = total
                    exportRangeInitialized = true
                }
                showExportRangeSheet = true
            } label: {
                Label("Export range (.md)…", systemImage: "selection.pin.in.out")
            }
            .disabled(loadingMore || hasMoreSegments || conversation.turns.isEmpty || evidence.call.endTs == nil)

            Button {
                exportConversationBundle()
            } label: {
                Label(
                    exportInProgress ? "Exporting audio…" : "Save Audio (.wav) + Markdown…",
                    systemImage: "waveform.and.magnifyingglass"
                )
            }
            .disabled(loadingMore || hasMoreSegments || exportInProgress || !canPlayConversation)

            Button {
                env.workspace.returnToTimeline(moment: dateFromMs(evidence.call.startTs))
            } label: {
                Label("Open moment in Timeline", systemImage: "clock.arrow.circlepath")
            }

            Divider()

            Menu("Audio track") {
                ForEach(CallConversationSource.allCases, id: \.self) { source in
                    Button {
                        var selection = conversationSelection
                        selection.source = source
                        applyConversationSelection(selection)
                    } label: {
                        if conversationSelection.source == source {
                            Label(source.label, systemImage: "checkmark")
                        } else {
                            Text(source.label)
                        }
                    }
                }
            }
            .disabled(savingSelection || reprocessInProgress || evidence.call.endTs == nil)

            Toggle(
                "Hide repeated cross-track echo",
                isOn: Binding(
                    get: { conversationSelection.hideDuplicates },
                    set: {
                        var selection = conversationSelection
                        selection.hideDuplicates = $0
                        applyConversationSelection(selection)
                    }
                )
            )
            .disabled(savingSelection)

            Button {
                showVocabularyPopover = true
            } label: {
                Label("Call terms…", systemImage: "character.book.closed")
            }

            if let provider = env.ai.activeProvider {
                let hasConsent = env.ai.hasConsent(provider, for: .callVocabulary)
                Button {
                    if hasConsent {
                        Task { await env.callVocabularyService?.scheduleAIPass(callID: callID) }
                    } else {
                        showVocabularyAIConsentAlert = true
                    }
                } label: {
                    Label(
                        hasConsent ? "Re-run AI term polish" : "Enable auto AI term polish…",
                        systemImage: "sparkles"
                    )
                }
                .disabled(evidence.call.endTs == nil)
            }

            Divider()

            Button {
                playback.stop()
                Task { await reprocessTranscript() }
            } label: {
                Label(
                    reprocessInProgress ? "Transcribing…" : "Retranscribe call",
                    systemImage: "arrow.clockwise"
                )
            }
            .disabled(
                reprocessInProgress || savingSelection || env.calls.isActive
                    || env.speechModel.effectiveState != .ready || evidence.call.state != .ready
            )

            if speakerStatus == .degraded {
                Button {
                    Task {
                        actionErrorMessage = await env.retryCallSpeakerProcessing(callID: callID)
                        retryGeneration &+= 1
                    }
                } label: {
                    Label("Retry speaker separation", systemImage: "person.2.wave.2")
                }
            } else if env.speakerModel.snapshot.state == .absent || env.speakerModel.snapshot.state == .failed {
                Button {
                    env.speakerModel.install()
                } label: {
                    Label("Download speaker diarization model", systemImage: "arrow.down.circle")
                }
                .disabled(env.speakerModel.busy)
            }

            if evidence.call.endTs != nil {
                Divider()
                Button(role: .destructive) {
                    showTrimSheet = true
                } label: {
                    Label("Trim or delete range…", systemImage: "scissors")
                }
                Button(role: .destructive) {
                    Task {
                        if let svc = env.callEvidenceQueryService {
                            callMediaBytes = (try? await svc.mediaBytes(callID: callID)) ?? 0
                        }
                        showDeleteCallConfirmation = true
                    }
                } label: {
                    Label("Delete call…", systemImage: "trash")
                }
                .disabled(deleteCallInProgress || (env.calls.isActive && env.calls.snapshot.callID == callID))
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More options")
    }

    private var videoPlayerCard: some View {
        Group {
            if let videoPlayer {
                CallVideoPlayerView(player: videoPlayer, playbackAllowed: !env.calls.isActive)
                    .onReceive(videoPlayer.publisher(for: \.rate)) { rate in
                        if rate > 0 { playback.stop() }
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .allowsHitTesting(!env.calls.isActive)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find in transcript…", text: $conversationQuery)
                .textFieldStyle(.plain)
                .focused($searchFieldFocused)
            if !conversationQuery.isEmpty {
                Text("\(conversation.matching(conversationQuery).count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    conversationQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            Button {
                conversationQuery = ""
                searchExpanded = false
            } label: {
                Text("Done")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func savedBanner(url: URL, title: LocalizedStringKey, onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Label(title, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
            }
            .buttonStyle(.borderless)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Transcript Canvas

    private func transcriptCanvas(_ evidence: CallEvidencePage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if loadingMore || hasMoreSegments {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading full transcript…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            CallConversationTranscriptView(
                conversation: conversation,
                knownSpeakers: knownSpeakers,
                query: conversationQuery,
                position: playback.positionSeconds,
                playbackEnabled: canPlayConversation,
                speakerEditingEnabled: !reprocessInProgress && evidence.call.state == .ready,
                seek: { seekConversation($0, play: true) },
                assignSpeaker: handleSpeakerAssignment,
                playSample: playParticipantSample
            )
            .disabled(reprocessInProgress)
        }
    }

    // MARK: - AI Notes & Inline Ask ("Ask anything...")

    @ViewBuilder
    private func aiNotesWorkspace(_ evidence: CallEvidencePage) -> some View {
        if let store = callAskStore {
            CallQAPanel(
                store: store,
                callStartMs: evidence.call.startTs,
                fullPage: true,
                onClose: nil,
                onSeekToTimestamp: { seconds in
                    selectedTab = .transcript
                    seekConversation(seconds, play: true)
                }
            )
        } else {
            ContentUnavailableView("AI assistant is initializing…", systemImage: "sparkles")
        }
    }

    @ViewBuilder
    private var floatingAskOverlay: some View {
        if let store = callAskStore {
            if askDrawerOpen {
                CallQAPanel(
                    store: store,
                    callStartMs: evidence?.call.startTs ?? 0,
                    fullPage: false,
                    onClose: { askDrawerOpen = false },
                    onSeekToTimestamp: { seconds in
                        seekConversation(seconds, play: true)
                    }
                )
                .frame(width: 400)
                .frame(maxHeight: 430)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
            } else {
                @Bindable var bindableStore = store
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("Ask anything…", text: $bindableStore.input)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($floatingAskFocused)
                        .onSubmit {
                            guard store.canSend else { return }
                            askDrawerOpen = true
                            store.send()
                        }
                    if !store.messages.isEmpty || !bindableStore.input.isEmpty {
                        Button {
                            if store.canSend {
                                askDrawerOpen = true
                                store.send()
                            } else {
                                askDrawerOpen = true
                            }
                        } label: {
                            Image(systemName: store.canSend ? "arrow.up.circle.fill" : "bubble.left.and.bubble.right")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(width: 260)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(.separator.opacity(0.7), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                .onTapGesture {
                    if !store.messages.isEmpty {
                        askDrawerOpen = true
                    } else {
                        floatingAskFocused = true
                    }
                }
            }
        }
    }

    // MARK: - Transport & Trim Sheet

    private var conversationTransport: some View {
        CallConversationTransportView(
            conversation: conversation,
            knownSpeakers: knownSpeakers,
            range: conversationRange,
            position: playback.positionSeconds,
            isPlaying: playback.isPlaying,
            isPreparing: playback.isPreparing,
            rate: playback.rate,
            enabled: canPlayConversation,
            canUndoSpeakerEdit: speakerRevision?.canUndoCorrection == true,
            speakerEditingEnabled: !reprocessInProgress && evidence?.call.state == .ready,
            toggle: toggleConversation,
            seek: { seekConversation($0, play: false) },
            setRate: playback.setRate,
            toggleSearch: toggleSearchBar,
            undoSpeakerEdit: { Task { await undoSpeakerCorrection() } },
            assignParticipant: { participant, name in
                Task { await assignClusterSpeaker(clusterKey: participant.id, name: name) }
            },
            playSample: playParticipantSample
        )
    }

    private func trimSheet(_ evidence: CallEvidencePage) -> some View {
        let total = max(1, recordingDuration)
        let microphoneAvailable = sourceAvailable(.me, in: evidence)
        let systemAvailable = sourceAvailable(.system, in: evidence)
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Trim or delete recording range")
                    .font(.headline)
                Spacer()
                Button("Close") { showTrimSheet = false }
                    .buttonStyle(.borderless)
            }
            Text("Drag across the waveform to permanently delete an unwanted part of this call.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if waveform.loading {
                ProgressView("Loading waveform…")
                    .frame(maxWidth: .infinity, minHeight: 96)
            } else {
                CallRangeWaveformView(
                    totalSeconds: total,
                    microphone: waveform.snapshot.microphone,
                    system: waveform.snapshot.system,
                    startSeconds: $trimStartSeconds,
                    endSeconds: $trimEndSeconds
                )
            }

            HStack(spacing: 10) {
                Button("Last minute") { selectTail(seconds: 60, total: total) }
                if total > 300 {
                    Button("Last 5 minutes") { selectTail(seconds: 300, total: total) }
                }
                Spacer()
                if trimEndSeconds - trimStartSeconds >= 0.5,
                   let service = env.callEvidenceQueryService,
                   let mediaRoot = env.storage?.mediaDirectory {
                    if playback.isPlaying {
                        Button("Stop preview") { playback.stop() }
                    } else if systemAvailable {
                        Button("Preview") {
                            playback.playRange(
                                callID: callID,
                                source: .system,
                                startSeconds: trimStartSeconds,
                                endSeconds: trimEndSeconds,
                                service: service,
                                mediaRoot: mediaRoot
                            )
                        }
                    } else if microphoneAvailable {
                        Button("Preview") {
                            playback.playRange(
                                callID: callID,
                                source: .me,
                                startSeconds: trimStartSeconds,
                                endSeconds: trimEndSeconds,
                                service: service,
                                mediaRoot: mediaRoot
                            )
                        }
                    }
                }
                Button("Delete range…", role: .destructive) {
                    playback.stop()
                    showTrimConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimInProgress || trimEndSeconds - trimStartSeconds < 0.5)
            }
        }
        .padding(24)
        .frame(width: 620)
        .task {
            if !trimInitialized {
                trimStartSeconds = 0
                trimEndSeconds = 0
                trimInitialized = true
            }
            guard !waveformLoaded,
                  let service = env.callEvidenceQueryService,
                  let root = env.storage?.mediaDirectory else { return }
            waveformLoaded = true
            await waveform.load(
                callID: callID,
                durationSeconds: total,
                service: service,
                mediaRoot: root
            )
        }
    }

    private func exportRangeSheet(_ evidence: CallEvidencePage) -> some View {
        let total = max(1, recordingDuration)
        let microphoneAvailable = sourceAvailable(.me, in: evidence)
        let systemAvailable = sourceAvailable(.system, in: evidence)
        let clampedStart = min(max(0, exportRangeStartSeconds), total)
        let clampedEnd = min(max(clampedStart, exportRangeEndSeconds), total)
        let range = clampedStart...clampedEnd
        let matchingTurns = conversation.turns.filter {
            $0.endSeconds > range.lowerBound && $0.startSeconds < range.upperBound
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Export Markdown range")
                    .font(.headline)
                Spacer()
                Button("Close") {
                    playback.stop()
                    showExportRangeSheet = false
                }
                .buttonStyle(.borderless)
            }
            Text("Drag across the waveform to copy or export only the relevant part of this call. The original recording is kept intact.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if waveform.loading {
                ProgressView("Loading waveform…")
                    .frame(maxWidth: .infinity, minHeight: 96)
            } else {
                CallRangeWaveformView(
                    totalSeconds: total,
                    microphone: waveform.snapshot.microphone,
                    system: waveform.snapshot.system,
                    startSeconds: $exportRangeStartSeconds,
                    endSeconds: $exportRangeEndSeconds
                )
            }

            HStack(spacing: 8) {
                Text("\(CallConversationSnapshot.shortClock(clampedStart))–\(CallConversationSnapshot.shortClock(clampedEnd))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(matchingTurns.count == 1 ? "1 turn" : "\(matchingTurns.count) turns")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Full call") {
                    playback.stop()
                    exportRangeStartSeconds = 0
                    exportRangeEndSeconds = total
                }
                .controlSize(.small)
                if total > 300 {
                    Button("Last 5 min") {
                        playback.stop()
                        exportRangeStartSeconds = max(0, total - 300)
                        exportRangeEndSeconds = total
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                if clampedEnd - clampedStart >= 0.5,
                   let service = env.callEvidenceQueryService,
                   let mediaRoot = env.storage?.mediaDirectory {
                    if playback.isPlaying {
                        Button("Stop preview") { playback.stop() }
                    } else if systemAvailable {
                        Button("Preview") {
                            playback.playRange(
                                callID: callID,
                                source: .system,
                                startSeconds: clampedStart,
                                endSeconds: clampedEnd,
                                service: service,
                                mediaRoot: mediaRoot
                            )
                        }
                    } else if microphoneAvailable {
                        Button("Preview") {
                            playback.playRange(
                                callID: callID,
                                source: .me,
                                startSeconds: clampedStart,
                                endSeconds: clampedEnd,
                                service: service,
                                mediaRoot: mediaRoot
                            )
                        }
                    }
                }
                Spacer()
                Button("Copy .md") {
                    playback.stop()
                    let md = conversation.markdown(
                        title: displayTitle,
                        startedAtMs: evidence.call.startTs,
                        range: range
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(md, forType: .string)
                    copiedFeedback = true
                    showExportRangeSheet = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1_500))
                        copiedFeedback = false
                    }
                }
                .disabled(clampedEnd - clampedStart < 0.5 || matchingTurns.isEmpty)

                Button("Export .md…") {
                    playback.stop()
                    let md = conversation.markdown(
                        title: displayTitle,
                        startedAtMs: evidence.call.startTs,
                        range: range
                    )
                    showExportRangeSheet = false
                    presentMarkdownSavePanel(md, evidence: evidence)
                }
                .buttonStyle(.borderedProminent)
                .disabled(clampedEnd - clampedStart < 0.5 || matchingTurns.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 620)
        .task {
            if !exportRangeInitialized || exportRangeEndSeconds <= exportRangeStartSeconds {
                exportRangeStartSeconds = 0
                exportRangeEndSeconds = total
                exportRangeInitialized = true
            }
            guard !waveformLoaded,
                  let service = env.callEvidenceQueryService,
                  let root = env.storage?.mediaDirectory else { return }
            waveformLoaded = true
            await waveform.load(
                callID: callID,
                durationSeconds: total,
                service: service,
                mediaRoot: root
            )
        }
    }

    // MARK: - Actions & Data Loading

    private var displayTitle: String {
        if let title = contextTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let evidence {
            let stamp = date(evidence.call.startTs)
            if let app = sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                return "\(app) · \(stamp)"
            }
            return String(localized: "Call · \(stamp)")
        }
        return String(localized: "Call")
    }

    private func toggleSearchBar() {
        searchExpanded.toggle()
        if searchExpanded {
            searchFieldFocused = true
        } else {
            conversationQuery = ""
        }
    }

    private func commitTitleEdit() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard let repository = env.callRepository else { return }
        Task {
            do {
                try await repository.renameCall(
                    callID: callID,
                    title: trimmed.isEmpty ? nil : trimmed,
                    nowMs: nowMs()
                )
                contextTitle = trimmed.isEmpty ? nil : trimmed
                await env.callsLibrary?.reload()
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func currentMarkdownString() -> String {
        let latestAssistantNote = callAskStore?.messages.last(where: { $0.role == .assistant })?.text
        return conversation.markdown(
            title: displayTitle,
            startedAtMs: evidence?.call.startTs,
            range: conversationRange,
            aiNotes: latestAssistantNote
        )
    }

    private func copyMarkdownToPasteboard() {
        let md = currentMarkdownString()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_500))
            copiedFeedback = false
        }
    }

    private func exportMarkdownFile() {
        guard let evidence else { return }
        presentMarkdownSavePanel(currentMarkdownString(), evidence: evidence)
    }

    private func presentMarkdownSavePanel(_ markdown: String, evidence: CallEvidencePage) {
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        if let mdType = UTType(filenameExtension: "md") {
            savePanel.allowedContentTypes = [mdType, .plainText]
        }
        savePanel.nameFieldStringValue = CallConversationExport.suggestedMarkdownFilename(
            title: displayTitle,
            startTs: evidence.call.startTs
        )
        savePanel.prompt = String(localized: "Export .md")
        savePanel.begin { response in
            guard response == .OK, let destination = savePanel.url else { return }
            do {
                try CallConversationExport.saveMarkdown(markdown, to: destination)
                savedMarkdownURL = destination
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func exportConversationBundle() {
        guard !loadingMore, !hasMoreSegments,
              let evidence,
              let service = env.callEvidenceQueryService,
              let root = env.storage?.mediaDirectory else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Save Audio + Markdown")
        exportPanel = panel
        panel.begin { response in
            exportPanel = nil
            guard response == .OK, canPlayConversation, let destination = panel.url else { return }
            exportInProgress = true
            exportURL = nil
            let snapshot = conversation
            let range = conversationRange
            let source = conversationSelection.source
            let title = displayTitle
            exportTask = Task {
                defer { exportInProgress = false; exportTask = nil }
                do {
                    exportURL = try await CallConversationExport.save(
                        callID: callID,
                        expectedGeneration: evidence.call.mediaGeneration,
                        title: title,
                        conversation: snapshot,
                        range: range,
                        source: source,
                        destination: destination,
                        mediaRoot: root,
                        service: service
                    )
                } catch {
                    if !(error is CancellationError) {
                        actionErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func handleSpeakerAssignment(_ request: CallSpeakerAssignmentRequest) {
        let trimmed = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if request.onlyThisTurn, let turn = request.turn, let first = turn.segments.first {
            let interval = CallEvidenceSpeakerInterval(
                source: first.source,
                startMs: turn.segments.map(\.startMs).min() ?? first.startMs,
                endMs: turn.segments.map(\.endMs).max() ?? first.endMs
            )
            if let existing = conversation.participants.first(where: {
                $0.label.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                Task { await reassign(interval, target: .existingCluster(clusterKey: existing.id)) }
            } else {
                Task { await reassign(interval, target: .newNamedSpeaker(trimmed)) }
            }
            return
        }

        if let participant = request.participant {
            Task { await assignClusterSpeaker(clusterKey: participant.id, name: trimmed) }
        } else if request.turn?.segments.first?.source == .me {
            Task { await saveSelfName(trimmed) }
        }
    }

    private func assignClusterSpeaker(clusterKey: String, name: String) async {
        guard let repository = env.callRepository else { return }
        do {
            try await repository.assignSpeakerNameInCall(
                callID: callID,
                clusterKey: clusterKey,
                displayName: name,
                nowMs: nowMs()
            )
            await refresh(resetSegments: false)
            await env.callsLibrary?.reload()
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    private func saveSelfName(_ name: String) async {
        guard let repository = env.callRepository else { return }
        do {
            try await repository.saveSelfSpeakerName(name, nowMs: nowMs())
            await refresh(resetSegments: false)
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    private func playParticipantSample(_ participant: CallConversationParticipant) {
        guard canPlayConversation,
              let service = env.callEvidenceQueryService,
              let root = env.storage?.mediaDirectory else { return }
        videoPlayer?.pause()
        playback.play(
            callID: callID,
            source: participant.sampleSource == .me ? .microphone : .system,
            startSeconds: participant.sampleStartSeconds,
            endSeconds: participant.sampleEndSeconds,
            service: service,
            mediaRoot: root
        )
    }

    private func monitor() async {
        while !Task.isCancelled {
            await refresh(resetSegments: false)
            guard let evidence else { return }
            if reprocessInProgress, let repository = env.callRepository {
                let stillActive = await repository.finalTranscriptReprocessIsActive(callID: callID)
                if !stillActive, evidence.preferredRevision?.id == reprocessSourceRevisionID {
                    actionErrorMessage = String(localized: "Eye couldn’t reprocess this transcript. Existing edits were kept.")
                }
                reprocessInProgress = stillActive
                if !stillActive { reprocessSourceRevisionID = nil }
            }
            let presentation = CallPresentationState.resolve(
                evidence: evidence,
                modelState: env.speechModel.effectiveState
            )
            let waitingForSpeakers = env.speakerModel.snapshot.state == .ready
                && evidence.call.state != .recording
                && [.unavailable, .processing].contains(speakerStatus)
            guard waitingForSpeakers
                    || reprocessInProgress
                    || [.finalizing, .transcribing, .provisional].contains(presentation.kind) else {
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func refresh(resetSegments: Bool) async {
        guard let service = env.callEvidenceQueryService else { return }
        do {
            guard let page = try await service.call(id: callID, segmentLimit: 200) else {
                errorMessage = String(localized: "This call no longer exists.")
                return
            }
            try Task.checkCancellation()
            let revisionChanged = evidence?.preferredRevision?.id != page.preferredRevision?.id
            let generationChanged = evidence?.call.mediaGeneration != page.call.mediaGeneration
            if generationChanged {
                playback.stop()
                exportTask?.cancel()
            }
            if generationChanged || revisionChanged {
                segments = []
                conversation = .empty
                hasMoreSegments = true
            }
            evidence = page
            if !reprocessInProgress, let repository = env.callRepository,
               await repository.finalTranscriptReprocessIsActive(callID: callID) {
                reprocessSourceRevisionID = page.preferredRevision?.id
                reprocessInProgress = true
            }
            rebuildVideoPlayerIfNeeded(page)
            if loadedSelectionGeneration != page.call.mediaGeneration {
                conversationSelection = try await service.conversationSelection(callID: callID)
                loadedSelectionGeneration = page.call.mediaGeneration
            }
            if let envelope = try await service.envelope(callID: callID, includeAllSpeakerIntervals: true) {
                contextTitle = envelope.context?.title
                sourceAppName = envelope.context?.sourceApp
                speakerRevision = envelope.preferredSpeakerRevision
                speakerStatus = envelope.speakerStatus
            }
            if let directory = try? await service.knownSpeakers() {
                knownSpeakers = directory.speakers
                selfDisplayName = directory.selfName ?? AppEnvironment.defaultMacOwnerFirstName()
            }
            if let vocab = try? await service.effectiveVocabulary(callID: callID) {
                vocabularySnapshot = vocab
            }
            if resetSegments || revisionChanged || segments.isEmpty || hasMoreSegments {
                loadingMore = true
                defer { loadingMore = false }
                var loaded = page.segments
                var more = page.hasMoreSegments
                hasMoreSegments = more
                while more {
                    try Task.checkCancellation()
                    guard let next = try await service.call(
                        id: callID,
                        segmentOffset: loaded.count,
                        segmentLimit: 200
                    ),
                    next.preferredRevision?.id == page.preferredRevision?.id,
                    next.call.mediaGeneration == page.call.mediaGeneration else {
                        throw CallConversationAudioError.changedRecording
                    }
                    guard !next.segments.isEmpty else {
                        throw CallConversationAudioError.changedRecording
                    }
                    loaded.append(contentsOf: next.segments)
                    more = next.hasMoreSegments
                }
                segments = loaded
                hasMoreSegments = false
            }
            try Task.checkCancellation()
            rebuildConversation()
            errorMessage = nil
        } catch {
            if !(error is CancellationError) {
                if evidence == nil { errorMessage = error.localizedDescription }
                else { actionErrorMessage = error.localizedDescription }
            }
        }
    }

    private func rebuildVideoPlayerIfNeeded(_ page: CallEvidencePage) {
        let ids = page.videoSegments.compactMap(\.id)
        guard ids != loadedVideoSegmentIDs else { return }
        loadedVideoSegmentIDs = ids
        videoPlayer?.pause()
        guard let mediaRoot = env.storage?.mediaDirectory else {
            videoPlayer = nil
            return
        }
        let root = mediaRoot.standardizedFileURL
        let items = page.videoSegments.compactMap { segment -> AVPlayerItem? in
            let url = root.appendingPathComponent(segment.relativePath).standardizedFileURL
            guard url.path.hasPrefix(root.path + "/") else { return nil }
            return AVPlayerItem(url: url)
        }
        videoPlayer = items.isEmpty ? nil : AVQueuePlayer(items: items)
    }

    private func reassign(
        _ interval: CallEvidenceSpeakerInterval,
        target: CallSpeakerCorrectionTarget
    ) async {
        guard let repository = env.callRepository else { return }
        do {
            _ = try await repository.reassignSpeakerInterval(
                callID: callID,
                selection: .init(source: interval.source, startMs: interval.startMs, endMs: interval.endMs),
                target: target,
                nowMs: nowMs()
            )
            await refresh(resetSegments: false)
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    private func undoSpeakerCorrection() async {
        guard let repository = env.callRepository else { return }
        do {
            _ = try await repository.undoSpeakerCorrection(callID: callID, nowMs: nowMs())
            await refresh(resetSegments: false)
            await env.callsLibrary?.reload()
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    private func reprocessTranscript() async {
        reprocessSourceRevisionID = evidence?.preferredRevision?.id
        reprocessInProgress = true
        actionErrorMessage = await env.reprocessCallTranscript(callID: callID)
        if actionErrorMessage != nil {
            reprocessInProgress = false
            reprocessSourceRevisionID = nil
        }
        retryGeneration &+= 1
    }

    private func deleteEntireCall() async {
        deleteCallInProgress = true
        playback.stop()
        videoPlayer?.pause()
        defer { deleteCallInProgress = false }
        do {
            _ = try await env.deleteCall(callID: callID)
            env.callsLibrary?.closeDetail()
        } catch {
            actionErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func trim(evidence: CallEvidencePage) async {
        guard let service = env.callEvidenceDeletionService else { return }
        trimInProgress = true
        defer { trimInProgress = false }
        do {
            let from = evidence.call.startTs + Int64(trimStartSeconds * 1_000)
            let to = evidence.call.startTs + Int64(trimEndSeconds * 1_000)
            _ = try await service.redact(callID: callID, fromMs: from, toMs: to, nowMs: nowMs())
            trimInitialized = false
            waveformLoaded = false
            waveform = CallWaveformStore()
            showTrimSheet = false
            retryGeneration &+= 1
            await refresh(resetSegments: true)
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    private var recordingDuration: Double {
        guard let evidence else { return 0 }
        return max(0, Double((evidence.call.endTs ?? evidence.call.startTs) - evidence.call.startTs) / 1_000)
    }

    private var conversationRange: ClosedRange<Double> {
        let bounded = conversationSelection.clamped(to: recordingDuration)
        return bounded.startSeconds...max(bounded.startSeconds, bounded.endSeconds ?? recordingDuration)
    }

    private var canPlayConversation: Bool {
        !env.calls.isActive && evidence?.call.endTs != nil && recordingDuration > 0
    }

    private func applyConversationSelection(_ selection: CallConversationSelection) {
        guard !savingSelection, let evidence, let repository = env.callRepository else { return }
        playback.stop()
        savingSelection = true
        Task {
            defer { savingSelection = false }
            do {
                let bounded = selection.clamped(to: recordingDuration)
                try await repository.saveConversationSelection(
                    callID: callID,
                    mediaGeneration: evidence.call.mediaGeneration,
                    selection: bounded
                )
                conversationSelection = bounded
                rebuildConversation()
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func rebuildConversation() {
        guard let evidence else { return }
        let segmentsSnapshot = segments
        let speakersSnapshot = speakerRevision?.speakers ?? []
        let callStartMs = evidence.call.startTs
        let durationSnapshot = recordingDuration
        let selectionSnapshot = conversationSelection
        let selfNameSnapshot = selfDisplayName
        let vocabSnapshot: [String: String] = showRawWhisperText ? [:] : vocabularySnapshot.map
        let rawModeSnapshot = showRawWhisperText
        conversationBuildGeneration &+= 1
        let generation = conversationBuildGeneration
        conversationBuildTask?.cancel()
        conversationBuildTask = Task {
            let built = await Task.detached(priority: .userInitiated) {
                CallConversationSnapshot.make(
                    segments: segmentsSnapshot,
                    speakers: speakersSnapshot,
                    callStartMs: callStartMs,
                    duration: durationSnapshot,
                    selection: selectionSnapshot,
                    selfDisplayName: selfNameSnapshot,
                    customExactVocabulary: vocabSnapshot,
                    bypassNormalization: rawModeSnapshot
                )
            }.value
            guard !Task.isCancelled, conversationBuildGeneration == generation else { return }
            conversation = built
        }
    }

    private func reloadVocabularyOnly() async {
        guard let service = env.callEvidenceQueryService,
              let vocab = try? await service.effectiveVocabulary(callID: callID) else { return }
        vocabularySnapshot = vocab
        rebuildConversation()
    }

    private var vocabularyPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Call terms")
                    .font(.headline)
                Spacer()
                Toggle("Raw Whisper", isOn: Binding(
                    get: { showRawWhisperText },
                    set: { newValue in
                        showRawWhisperText = newValue
                        rebuildConversation()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
            }

            if vocabularySnapshot.callRules.isEmpty {
                Text("No call-specific term replacements yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(vocabularySnapshot.callRules) { rule in
                            HStack(spacing: 8) {
                                Toggle("", isOn: Binding(
                                    get: { rule.enabled },
                                    set: { enabled in
                                        guard let ruleID = rule.id else { return }
                                        Task {
                                            _ = try? await env.callVocabularyService?.setRuleEnabled(
                                                ruleID: ruleID,
                                                enabled: enabled
                                            )
                                            await reloadVocabularyOnly()
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .controlSize(.small)

                                Text("\(rule.wrongPhrase) → \(rule.canonicalTerm)")
                                    .font(.callout)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Text(rule.source == .aiAssisted ? "AI" : "Screen")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                Button {
                                    guard let ruleID = rule.id else { return }
                                    Task {
                                        _ = try? await env.callVocabularyService?.setRulePromotedGlobal(
                                            ruleID: ruleID,
                                            promoted: !rule.promotedGlobal
                                        )
                                        await reloadVocabularyOnly()
                                    }
                                } label: {
                                    Image(systemName: rule.promotedGlobal ? "pin.fill" : "pin")
                                        .font(.caption)
                                        .foregroundStyle(rule.promotedGlobal ? Color.accentColor : .secondary)
                                }
                                .buttonStyle(.borderless)
                                .help(rule.promotedGlobal ? "Pinned for all calls" : "Use in all calls")
                            }
                        }
                    }
                }
                .frame(maxHeight: 210)
            }

            if let provider = env.ai.activeProvider {
                Divider()
                let hasConsent = env.ai.hasConsent(provider, for: .callVocabulary)
                Toggle("Auto-polish terms after calls (\(provider.displayName))", isOn: Binding(
                    get: { hasConsent },
                    set: { enabled in
                        if enabled {
                            if provider.isCloud {
                                showVocabularyPopover = false
                                showVocabularyAIConsentAlert = true
                            } else {
                                _ = env.ai.setAutomaticConsumerConsent(.callVocabulary, enabled: true, for: provider)
                                Task { await env.callVocabularyService?.scheduleAIPass(callID: callID) }
                            }
                        } else {
                            _ = env.ai.setAutomaticConsumerConsent(.callVocabulary, enabled: false, for: provider)
                        }
                    }
                ))
                .controlSize(.small)
                .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 350)
    }

    private func toggleConversation() {
        guard canPlayConversation,
              let service = env.callEvidenceQueryService,
              let root = env.storage?.mediaDirectory else { return }
        videoPlayer?.pause()
        playback.toggleConversation(
            callID: callID,
            source: conversationSelection.source,
            range: conversationRange,
            service: service,
            mediaRoot: root
        )
    }

    private func seekConversation(_ seconds: Double, play: Bool) {
        guard canPlayConversation,
              let service = env.callEvidenceQueryService,
              let root = env.storage?.mediaDirectory else { return }
        videoPlayer?.pause()
        playback.seek(
            to: seconds,
            callID: callID,
            source: conversationSelection.source,
            range: conversationRange,
            service: service,
            mediaRoot: root,
            startPlaying: play
        )
    }

    private func sourceAvailable(_ source: CallAudioSource, in evidence: CallEvidencePage) -> Bool {
        evidence.sourceSpans.contains { $0.source == source && $0.availability == .available }
    }

    private func selectTail(seconds: Double, total: Double) {
        playback.stop()
        trimStartSeconds = max(0, total - min(seconds, total))
        trimEndSeconds = total
    }

    private func nowMs() -> Int64 { msFromDate(Date()) }

    private func date(_ milliseconds: Int64) -> String {
        dateFromMs(milliseconds).formatted(date: .abbreviated, time: .shortened)
    }

    private func duration(_ call: CallRow) -> String {
        let end = call.endTs ?? msFromDate(Date())
        let totalSeconds = max(0, end - call.startTs) / 1_000
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(seconds)s" }
        return "\(seconds)s"
    }

    private func icon(for kind: CallPresentationKind) -> String {
        switch kind {
        case .recording: "record.circle.fill"
        case .finalizing, .transcribing, .provisional: "waveform"
        case .modelRequired: "arrow.down.circle"
        case .ready: "checkmark.circle.fill"
        case .degraded: "exclamationmark.circle"
        case .failed: "arrow.clockwise.circle"
        }
    }

    private func color(for kind: CallPresentationKind) -> Color {
        switch kind {
        case .recording: .red
        case .ready: .green
        case .degraded, .failed, .modelRequired: .orange
        case .finalizing, .transcribing, .provisional: .secondary
        }
    }
}

private struct CallQAPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AskStore
    let callStartMs: Int64
    let fullPage: Bool
    let onClose: (() -> Void)?
    let onSeekToTimestamp: (Double) -> Void

    private static let quickPrompts = [
        "Сделай структурированное саммари разговора и список задач (action items)",
        "О чём договорились и кто за что отвечает?",
        "Какие ключевые решения, цифры или дедлайны обсуждали?",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label("Ask this call", systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
                Spacer()
                AskModelControl()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if store.messages.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Ask questions or generate notes from this call's speaker-attributed transcript.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(Self.quickPrompts, id: \.self) { prompt in
                        Button {
                            store.input = prompt
                            store.send()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                Text(prompt)
                                    .font(.callout)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(store.messages) { msg in
                                messageView(msg)
                                    .id(msg.id)
                            }
                            if store.busy {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Analyzing conversation…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .id("call-ask-busy")
                            }
                        }
                        .padding(14)
                    }
                    .frame(maxHeight: fullPage ? .infinity : 270)
                    .onChange(of: store.messages.count) {
                        if let last = store.messages.last {
                            withAnimation(reduceMotion ? nil : .default) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("Ask anything about this call…", text: $store.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...3)
                    .onSubmit { store.send() }
                    .disabled(store.busy)
                if !store.messages.isEmpty {
                    Button {
                        store.clear()
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Clear Q&A")
                }
                Button {
                    store.send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .disabled(!store.canSend)
                .help("Send question")
            }
            .padding(12)
        }
        .background(
            fullPage
                ? AnyShapeStyle(.quaternary.opacity(0.25))
                : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    @ViewBuilder
    private func messageView(_ message: AskStore.Message) -> some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 24)
                Text(message.text)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                Text(message.text)
                    .font(.callout)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !message.sources.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(message.sources.enumerated()), id: \.element.uniqueKey) { index, source in
                                let offsetSec = max(0, source.ts.timeIntervalSince1970 - Double(callStartMs) / 1_000)
                                Button {
                                    onSeekToTimestamp(offsetSec)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 8))
                                        Text("[\(index + 1)] \(CallConversationSnapshot.shortClock(offsetSec))")
                                            .font(.caption2.monospacedDigit())
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.quaternary.opacity(0.6), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("Jump to this moment in audio")
                            }
                        }
                    }
                }
            }
        }
    }
}
