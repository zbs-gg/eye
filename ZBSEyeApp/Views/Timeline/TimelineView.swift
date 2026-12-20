import SwiftUI
import AppKit

struct TimelineView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let store = env.timelineStore {
                TimelineBody(store: store)
                    .environment(env)
                    .background {
                        WindowVisibilityObserver { visible in
                            store.setPresentationActive(visible)
                        }
                    }
                    .onDisappear { store.setPresentationActive(false) }
                    .task {
                        // The store outlives mode switches. Reloading would move a returning
                        // user to the newest frame and destroy cursor/zoom/search context.
                        if store.bounds.oldest == nil, store.bounds.newest == nil {
                            await store.load()
                        } else {
                            await store.refresh()
                        }
                        store.startLive()
                        if let target = env.workspace.consumeTimelineReturnTarget() {
                            await store.select(target)
                        } else if let moment = env.workspace.consumeTimelineMomentTarget() {
                            await store.seek(to: moment)
                        }
                    }
            } else if env.isColdSpoolWaitingForPrimaryStorage {
                OfflineSpoolUnavailableView()
            } else if let err = env.dataError {
                ContentUnavailableView {
                    Label("History couldn’t be opened", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Open diagnostics to check storage and access to your history.")
                } actions: {
                    Button(env.reconnectStorageActionLabel) {
                        Task { await env.reconnectStorageNow(allowInteractiveMount: true) }
                    }
                    Button("Open diagnostics") { env.showSelfRepair = true }
                    DisclosureGroup("Error details") { Text(err).textSelection(.enabled) }
                }
            } else {
                ProgressView("Initializing…")
            }
        }
    }
}

private struct TimelineBody: View {
    @Bindable var store: TimelineStore
    @Environment(AppEnvironment.self) private var env
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var seekTask: Task<Void, Never>?
    @State private var jumpDate = Date()
    @FocusState private var searchFocused: Bool
    /// The right panel follows the exact frame visible on screen, not the free-running cursor.
    @State private var sceneDetailState = TimelineSceneDetailState()
    /// Keep disclosure state scoped to one visible frame so scrubbing never exposes another frame's text.
    @State private var extractedTextExpandedFrameID: Int64?
    @State private var reviewPresented = false

    private var showResults: Bool { store.searchSession.isPresented }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let warning = store.coverageDisclosure.userFacingWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.08))
            }
            Divider()
            // The scrubber is always the backdrop; search drops in as a Spotlight overlay on top (not a mode-switch).
            ZStack(alignment: .top) {
                scrubber
                if showResults {
                    // The dimmer is in the flow (not an overlay window) → no .ignoresSafeArea; a tap outside the list closes it.
                    Rectangle().fill(.black.opacity(0.12))
                        .onTapGesture { store.clearSearch() }
                    resultsOverlay
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .none : .easeInOut(duration: 0.18), value: showResults)
        }
        .background { shortcuts }
        .sheet(isPresented: Binding(
            get: { store.selectedCallID != nil },
            set: { if !$0 { store.closeCall() } }
        )) {
            if let callID = store.selectedCallID {
                CallDetailView(callID: callID)
                    .id(callID)
                    .environment(env)
                    .frame(minWidth: 560, minHeight: 520)
            }
        }
        .onChange(of: store.cursor) { _, day in
            if reviewPresented {
                env.automations?.selectedDay = Calendar.current.startOfDay(for: day)
            }
        }
        .onChange(of: env.calls.isActive, initial: true) { _, callIsActive in
            if callIsActive { store.audioPlayer.stop() }
        }
    }

    /// Hotkeys: Space (player), ←/→ (step by frames), Cmd+F (search), Esc (close search).
    /// Invisible buttons — the standard way to attach shortcuts to a view. Space/arrows are disabled
    /// while focus is in the search field (otherwise typing is impossible).
    @ViewBuilder private var shortcuts: some View {
        Group {
            if !searchFocused {
                Button("") { store.togglePlay() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("") { Task { await store.stepBackward() } }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { Task { await store.stepForward() } }
                    .keyboardShortcut(.rightArrow, modifiers: [])
            }
            Button("") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
            if showResults {
                Button("") { store.clearSearch(); searchFocused = false }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    // MARK: header (search + recording)

    private var header: some View {
        HStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search across screen, audio, and calls…", text: $store.searchQuery)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { searchFocused = true; Task { await store.runSearch() } }  // focus stays → type-to-refine
                if !store.searchQuery.isEmpty {
                    Button { store.clearSearch() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // Semantics not ready (downloading ~300MB / no network) — we honestly say search is FTS-only for now.
                switch EmbeddingStatusStore.shared.status {
                case .loading:
                    Label("semantics downloading", systemImage: "arrow.down.circle")
                        .font(.caption2).foregroundStyle(.secondary)
                        .help("The multilingual-e5 model is downloading (~300 MB, once). For now — search by exact words.")
                case .failed:
                    Label("word search", systemImage: "wifi.slash")
                        .font(.caption2).foregroundStyle(.orange)
                        .help("The semantic model didn't load (no network?). Search works by exact words; we'll retry automatically.")
                case .idle, .ready:
                    EmptyView()
                }
            }
            .padding(8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .animation(reduceMotion ? .none : .snappy(duration: 0.15), value: store.searchQuery.isEmpty)

            Menu {
                Button("This moment") {
                    openAsk(scope: store.selectedMomentAskScope)
                }
                Button("This day") {
                    openAsk(scope: store.selectedDayAskScope)
                }
                Button("Visible range") {
                    openAsk(scope: store.visibleRangeAskScope)
                }
            } label: {
                Label("Ask", systemImage: "questionmark.bubble")
            }
            .disabled(!store.hasData)

            Button {
                reviewPresented.toggle()
                if reviewPresented {
                    env.automations?.selectedDay = Calendar.current.startOfDay(for: store.cursor)
                }
            } label: {
                Label("Review", systemImage: "sparkles.rectangle.stack")
            }
            .disabled(!store.hasData || env.automations == nil)

            HStack(spacing: 4) {
                Text("\(env.recording.screenFrameCount)")
                    .font(.system(.body, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: env.recording.screenFrameCount)
                Text("moments")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .help("Moments captured this session")
        }
        .padding(16)
    }

    private func openAsk(scope: AskScope) {
        env.workspace.openAsk(scope: scope)
    }

    // MARK: search results (Spotlight overlay)

    private var resultsOverlay: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if store.isSearching { ProgressView().controlSize(.small) }
                Text(searchStatusTitle)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { store.clearSearch() } label: { Label("Close search", systemImage: "xmark").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            if store.searchSession.phase == .empty || store.searchSession.phase == .failed {
                Divider()
                TimelineSearchFeedbackView(
                    phase: store.searchSession.phase,
                    query: store.searchSession.submittedQuery,
                    onRetry: { Task { await store.runSearch() } },
                    onEdit: { searchFocused = true }
                )
            }
            if !store.results.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(store.results, id: \.uniqueKey) { r in resultRow(r) }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 380)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private var searchStatusTitle: String {
        switch store.searchSession.phase {
        case .idle, .searching: String(localized: "Searching…")
        case .empty, .failed: String(localized: "Search")
        case .results: String(localized: "\(store.results.count) results")
        }
    }

    private func resultRow(_ r: SearchResult) -> some View {
        Button { Task { await store.select(r) } } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: resultIcon(r.kind))
                    Text(r.appName ?? r.bundleId ?? "—").font(.subheadline.weight(.medium))
                    if let w = r.windowTitle { Text("· \(w)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer()
                    Text(r.ts.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(r.snippet).font(.callout).foregroundStyle(.primary).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private func resultIcon(_ kind: SearchKind) -> String {
        switch kind {
        case .screen: "macwindow"
        case .audio: "waveform"
        case .call: "phone.fill"
        }
    }

    // MARK: scrubber

    private var scrubber: some View {
        VStack(spacing: 0) {
            if !store.hasData {
                ContentUnavailableView {
                    Label("History is empty", systemImage: "clock.badge.questionmark")
                } description: {
                    Text("Choose Record Timeline and work in your apps. Your screen history will appear here.")
                }
            } else {
                HSplitView {
                    VStack(spacing: 0) {
                        FramePreview(
                            frame: store.previewVisual,
                            image: store.previewImage,
                            hasMoment: store.current != nil,
                            isLoading: store.isVisualLoading,
                            carriesEarlierFrame: store.previewCarriesEarlierFrame,
                            reduceMotion: reduceMotion
                        )
                        if !store.visualFrames.isEmpty {
                            Divider()
                            VisualFilmstrip(
                                frames: store.visualFrames,
                                selectedID: store.selectedVisualID,
                                imageLoader: store.imageLoader,
                                reduceMotion: reduceMotion
                            ) { frame in
                                Task { await store.selectVisual(frame) }
                            }
                            .frame(height: 108)
                        }
                    }
                        .frame(minWidth: 320)
                    Group {
                        if reviewPresented, let reviewStore = env.automations {
                            ReviewPanel(
                                store: reviewStore,
                                timelineDay: store.cursor,
                                onClose: { reviewPresented = false }
                            )
                        } else {
                            detailPanel
                        }
                    }
                    .frame(minWidth: 300, idealWidth: 360)
                }
                controls
            }
        }
    }

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let a = store.audioDetail {
                    audioCard(a)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .move(edge: .top))
                        ))
                    Divider()
                }
                if let c = store.current {
                    Group {
                        Text(c.appName ?? c.bundleId ?? "—").font(.headline)
                        if let w = c.windowTitle { Text(w).font(.subheadline).foregroundStyle(.secondary) }
                        if let u = c.browserURL { Text(u).font(.caption).foregroundStyle(.blue).lineLimit(2) }
                        HStack {
                            Text(c.ts.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                            // Plain-language capture quality + a colored dot; the raw AX/OCR detail
                            // (dev jargon) lives only in the tooltip now, not in the label.
                            if let q = c.axQuality {
                                let plain = Self.plainQuality(q)
                                QualityDot(label: plain.label, color: plain.color, detail: Self.rawQualityDetail(c))
                            }
                        }
                        Divider()
                        let card = sceneDetailState.card(for: c)
                        SceneSummaryCard(
                            card: card,
                            onJump: card.jumpToStart.map { start in
                                { Task { await store.seek(to: start) } }
                            }
                        )
                        DisclosureGroup(isExpanded: Binding(
                            get: { extractedTextExpandedFrameID == c.id },
                            set: { extractedTextExpandedFrameID = $0 ? c.id : nil }
                        )) {
                            Text(c.text.isEmpty ? "(no text extracted)" : c.text)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        } label: {
                            Label("Extracted text", systemImage: "text.viewfinder")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Extracted text")
                        }
                    }
                    .transition(.opacity)
                } else {
                    Text("No moment captured here").foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .padding(14)
            .animation(reduceMotion ? .none : .smooth(duration: 0.2), value: store.current?.id)
            .animation(reduceMotion ? .none : .smooth(duration: 0.2), value: store.audioDetail?.id)
        }
        .task(id: TimelineSceneLoadKey(
            frameID: store.current?.id,
            sceneStoreReady: env.sceneStore != nil
        )) {
            guard let frame = store.current else {
                sceneDetailState.clear()
                extractedTextExpandedFrameID = nil
                return
            }
            guard sceneDetailState.beginLoading(for: frame) else { return }
            // Avoid querying every transient playback frame. The one-moment card stays visible meanwhile.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let scene = await env.sceneStore?.scene(for: frame)
            guard !Task.isCancelled else { return }
            sceneDetailState.finishLoading(scene, forFrameID: frame.id)
        }
    }

    /// Audio segment panel: transcript + m4a playback (opens on a click on an audio hit).
    private func audioCard(_ a: AudioDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "waveform").foregroundStyle(.tint)
                Text(a.channel == "system" ? "System audio" : "Microphone").font(.headline)
                Text("· \(Int(a.durationSec))s").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { store.closeAudio() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
            }
            Text(a.ts.formatted(date: .abbreviated, time: .standard))
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button {
                    if let url = store.imageURL(a.relativePath) { store.audioPlayer.toggle(url: url) }
                } label: {
                    Image(systemName: playIcon(a)).font(.title3)
                }
                .buttonStyle(.borderless)
                .disabled(env.calls.isActive)
                .animation(reduceMotion ? .none : .snappy(duration: 0.15), value: playIcon(a))
                ProgressView(value: isCurrent(a) ? store.audioPlayer.progress : 0)
                    .progressViewStyle(.linear)
                    .animation(reduceMotion ? .none : .linear(duration: 0.1), value: store.audioPlayer.progress)
            }
            if let t = a.transcript, !t.isEmpty {
                Text(t).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("(no transcript — found by time)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func isCurrent(_ a: AudioDetail) -> Bool {
        store.imageURL(a.relativePath) == store.audioPlayer.currentURL
    }
    private func playIcon(_ a: AudioDetail) -> String {
        isCurrent(a) && store.audioPlayer.isPlaying ? "pause.circle.fill" : "play.circle.fill"
    }

    private func scheduleSeek(toEpoch v: Double) {
        store.beginManualScrub()                        // live-tail releases before the debounce
        store.cursor = Date(timeIntervalSince1970: v)   // the cursor follows instantly
        seekTask?.cancel()
        seekTask = Task {
            try? await Task.sleep(for: .milliseconds(70))
            if Task.isCancelled { return }
            await store.seek(to: Date(timeIntervalSince1970: v))
        }
    }

    // MARK: transport + time axis

    private var controls: some View {
        VStack(spacing: 8) {
            if !store.callSpans.isEmpty {
                CallSpanStrip(
                    spans: store.callSpans,
                    start: store.rangeStart,
                    end: store.rangeEnd,
                    onOpen: store.openCall
                )
                .frame(height: 16)
            }

            DensityStrip(buckets: store.density, audioBuckets: store.audioDensity,
                         start: store.rangeStart, end: store.rangeEnd,
                         cursor: store.cursor, playing: store.isPlaying,
                         reduceMotion: reduceMotion,
                         onSeek: { scheduleSeek(toEpoch: $0.timeIntervalSince1970) })
                .frame(height: 46)

            // Legend for the two-track density strip (accent = screen activity, orange = audio).
            HStack(spacing: 14) {
                LegendSwatch(color: .accentColor, label: "screen")
                if !store.audioDensity.isEmpty {
                    LegendSwatch(color: .orange, label: "audio")
                }
                if !store.callSpans.isEmpty {
                    LegendSwatch(color: .purple, label: "calls · markers are bookmarks")
                }
                Spacer()
            }
            .padding(.horizontal, 2)

            if let lo = store.bounds.oldest?.timeIntervalSince1970,
               let hi = store.bounds.newest?.timeIntervalSince1970, hi > lo {
                Slider(value: Binding(
                    get: { min(max(store.cursor.timeIntervalSince1970, lo), hi) },
                    set: { scheduleSeek(toEpoch: $0) }
                ), in: lo...hi)
                .animation(reduceMotion ? .none : .smooth(duration: 0.15), value: store.cursor.timeIntervalSince1970)
            }

            HStack(spacing: 12) {
                transport
                Spacer(minLength: 8)
                Text(store.cursor.formatted(date: .abbreviated, time: .standard))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? .none : .snappy(duration: 0.2), value: store.cursor)
                Spacer(minLength: 8)
                // quick jumps: "last Tuesday 3pm" no longer needs slider fiddling
                Button("Today") { Task { await store.jumpToNewest() } }
                    .controlSize(.small)
                Button("Yesterday") {
                    let y = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
                    Task { await store.jump(to: y) }
                }
                .controlSize(.small)
                DatePicker("", selection: $jumpDate, displayedComponents: .date)
                    .labelsHidden().datePickerStyle(.compact).controlSize(.small)
                    .onChange(of: jumpDate) { _, d in Task { await store.jump(to: d) } }
                    .help("Go to a date")
                Picker("", selection: Binding(get: { store.zoom },
                                              set: { z in Task { await store.setZoom(z) } })) {
                    ForEach(TimelineStore.Zoom.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).fixedSize()
                .animation(reduceMotion ? .none : .smooth(duration: 0.25), value: store.zoom)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            TransportButton(systemImage: "backward.frame.fill",
                            help: "Previous moment",
                            reduceMotion: reduceMotion) {
                Task { await store.stepBackward() }
            }

            PlayPauseButton(isPlaying: store.isPlaying,
                            reduceMotion: reduceMotion) {
                store.togglePlay()
            }

            TransportButton(systemImage: "forward.frame.fill",
                            help: "Next moment",
                            reduceMotion: reduceMotion) {
                Task { await store.stepForward() }
            }

            Picker("", selection: Binding(get: { store.speed }, set: { store.setSpeed($0) })) {
                ForEach(TimelineStore.speeds, id: \.self) { s in Text("\(Int(s))×").tag(s) }
            }
            .pickerStyle(.segmented).fixedSize()
            .help("Playback speed")
        }
    }

    /// Plain-language capture quality for the detail panel — four calm states with a colored dot.
    /// The precise AX/OCR breakdown is preserved in the tooltip via `rawQualityDetail`.
    static func plainQuality(_ q: String) -> (label: LocalizedStringKey, color: Color) {
        switch q {
        case "fullUseful":                 return ("Text captured", .green)
        case "partialUseful", "titleOnly": return ("Partial text", .yellow)
        case "ocr":                        return ("Read via OCR", .orange)
        default:                           return ("No text", .red)   // timedOut, sickPID, none
        }
    }

    /// The raw AX/OCR jargon, kept for the tooltip only (quality + where the text came from).
    static func rawQualityDetail(_ c: FrameDetail) -> String {
        var parts: [String] = []
        if let q = c.axQuality { parts.append(qualityLabel(q)) }
        if let s = Self.sourcePill(c) { parts.append(s.text) }
        return parts.joined(separator: " · ")
    }

    static func qualityLabel(_ q: String) -> String {
        switch q {
        case "fullUseful": return "AX full"
        case "partialUseful": return "AX partial"
        case "titleOnly": return "title"
        case "ocr": return "OCR"
        case "timedOut": return "timeout"
        case "sickPID": return "AX unavailable"
        default: return "empty"
        }
    }

    /// The text source pill (AX / OCR / AX+OCR). nil — if there are no sources (a context-only frame).
    static func sourcePill(_ c: FrameDetail) -> (text: String, color: Color, icon: String)? {
        switch (c.hasAX, c.hasOCR) {
        case (true, true):  return ("AX+OCR", .teal, "rectangle.on.rectangle")
        case (true, false): return ("AX", .green, "macwindow")
        case (false, true): return ("OCR", .orange, "text.viewfinder")
        default:            return nil
        }
    }
}

/// One quiet call lane above the existing density graph. A call is one span; bookmark checkpoints are ticks.
/// Clicking anywhere on the span opens the existing compact Call Detail — no second workspace or live transcript.
private struct CallSpanStrip: View {
    let spans: [CallTimelineSpan]
    let start: Date
    let end: Date
    let onOpen: (CallTimelineSpan) -> Void

    var body: some View {
        GeometryReader { geo in
            let total = max(1, end.timeIntervalSince(start))
            ZStack(alignment: .leading) {
                ForEach(spans) { span in
                    let clippedStart = max(start, span.start)
                    let clippedEnd = min(end, span.end)
                    let x = clippedStart.timeIntervalSince(start) / total * geo.size.width
                    let width = max(4, clippedEnd.timeIntervalSince(clippedStart) / total * geo.size.width)
                    Button { onOpen(span) } label: {
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(color(span.status).opacity(0.78))
                                .frame(width: width, height: 10)
                            ForEach(span.bookmarks) { bookmark in
                                let marker = min(max(0, bookmark.acceptedAt.timeIntervalSince(clippedStart) / total * geo.size.width), width)
                                Rectangle()
                                    .fill(.white.opacity(0.95))
                                    .frame(width: 2, height: 12)
                                    .offset(x: marker)
                            }
                        }
                        .frame(width: width, height: 14, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .offset(x: x)
                    .help(String(localized: "Call · \(label(span.status)) · \(span.bookmarks.count) bookmarks"))
                    .accessibilityLabel(Text(String(localized: "Call from \(span.start.formatted(date: .abbreviated, time: .shortened))")))
                    .accessibilityValue(Text(String(localized: "\(label(span.status)), \(span.bookmarks.count) bookmarks")))
                }
            }
        }
        .accessibilityLabel("Calls and bookmark markers")
    }

    private func color(_ status: CallTimelineStatus) -> Color {
        switch status {
        case .processing: .blue
        case .retryable: .orange
        case .ready: .purple
        case .degraded: .yellow
        }
    }

    private func label(_ status: CallTimelineStatus) -> String {
        switch status {
        case .processing: String(localized: "processing")
        case .retryable: String(localized: "retry available")
        case .ready: String(localized: "ready")
        case .degraded: String(localized: "ready with gaps")
        }
    }
}

// MARK: - transport buttons with a hover micro-animation

/// A bordered transport button with a slight scale effect on hover.
private struct TransportButton: View {
    let systemImage: String
    let help: String
    let reduceMotion: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(.bordered)
        .help(help)
        .scaleEffect(hovered && !reduceMotion ? 1.06 : 1.0)
        .animation(reduceMotion ? .none : .snappy(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}

/// A Play/Pause button with an icon crossfade on state change.
private struct PlayPauseButton: View {
    let isPlaying: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .frame(width: 30, height: 22)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace.downUp.wholeSymbol))
        }
        .buttonStyle(.borderedProminent)
        .help(isPlaying ? "Pause" : "Play")
        .scaleEffect(hovered && !reduceMotion ? 1.05 : 1.0)
        .animation(reduceMotion ? .none : .snappy(duration: 0.15), value: isPlaying)
        .animation(reduceMotion ? .none : .snappy(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}

// MARK: - small labels

/// Plain-language capture-quality indicator: a colored dot + a calm label. The raw AX/OCR
/// jargon is only in the `.help` tooltip (item: no dev jargon in the user-facing label).
private struct QualityDot: View {
    let label: LocalizedStringKey
    let color: Color
    let detail: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .help(detail)
    }
}

/// One entry of the density-strip legend: a colored swatch + a label in the strip's own color.
private struct LegendSwatch: View {
    let color: Color
    let label: LocalizedStringKey

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

// MARK: - visual reel

private struct FramePreview: View {
    let frame: FrameVisualRef?
    let image: NSImage?
    let hasMoment: Bool
    let isLoading: Bool
    let carriesEarlierFrame: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.04)
            if let image, let frame {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .id(frame.id)
                    .transition(.opacity)

                if carriesEarlierFrame {
                    Label("Previous available screen", systemImage: "arrow.uturn.backward.circle")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(12)
                        .help("This moment has no usable image, so Eye shows the nearest earlier screen.")
                }
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading screen…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hasMoment {
                ContentUnavailableView(
                    "No earlier screen image",
                    systemImage: "photo",
                    description: Text("Text and activity context are still available for this moment."))
            } else {
                ContentUnavailableView("No moment", systemImage: "photo")
            }
        }
        .animation(reduceMotion ? .none : .easeInOut(duration: 0.15), value: frame?.id)
    }
}

private struct VisualFilmstrip: View {
    let frames: [FrameVisualRef]
    let selectedID: Int64?
    let imageLoader: VisualFrameImageLoader
    let reduceMotion: Bool
    let onSelect: (FrameVisualRef) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(frames) { frame in
                        VisualFilmstripItem(
                            frame: frame,
                            selected: frame.id == selectedID,
                            imageLoader: imageLoader,
                            reduceMotion: reduceMotion,
                            onSelect: { onSelect(frame) }
                        )
                        .id(frame.id)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .onChange(of: selectedID) { _, selectedID in
                guard let selectedID else { return }
                if reduceMotion {
                    proxy.scrollTo(selectedID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        proxy.scrollTo(selectedID, anchor: .center)
                    }
                }
            }
        }
        .background(.quaternary.opacity(0.18))
        .accessibilityLabel("Nearby screen moments")
    }
}

private struct VisualFilmstripItem: View {
    let frame: FrameVisualRef
    let selected: Bool
    let imageLoader: VisualFrameImageLoader
    let reduceMotion: Bool
    let onSelect: () -> Void
    @State private var image: NSImage?

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.black.opacity(0.08))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 132, height: 84)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                LinearGradient(
                    colors: [.clear, .black.opacity(0.62)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(frame.appLabel).lineLimit(1)
                    Text(frame.ts.formatted(date: .omitted, time: .standard))
                        .monospacedDigit()
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .padding(6)
            }
            .frame(width: 132, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        selected ? Color.accentColor : Color.white.opacity(0.1),
                        lineWidth: selected ? 3 : 1
                    )
            }
            .scaleEffect(selected && !reduceMotion ? 1.02 : 1)
            .animation(reduceMotion ? .none : .snappy(duration: 0.14), value: selected)
        }
        .buttonStyle(.plain)
        .help("\(frame.appLabel) · \(frame.ts.formatted(date: .abbreviated, time: .standard))")
        .accessibilityLabel("\(frame.appLabel), \(frame.ts.formatted(date: .abbreviated, time: .standard))")
        .accessibilityValue(selected ? "Selected" : "")
        .task(id: frame.id) {
            image = await imageLoader.image(
                relativePath: frame.relativePath,
                maxPixel: 360,
                priority: .prefetch
            )
        }
    }
}

// MARK: - density strip

private struct DensityStrip: View {
    let buckets: [DensityBucket]
    let audioBuckets: [DensityBucket]   // the second track (at the bottom): where in history there's speech
    let start: Date
    let end: Date
    let cursor: Date
    let playing: Bool
    let reduceMotion: Bool
    let onSeek: (Date) -> Void

    // The animated playhead position — updates together with the cursor, but smoothly.
    @State private var animatedCursorFraction: Double = 0

    private var cursorFraction: Double {
        let span = max(1, end.timeIntervalSince1970 - start.timeIntervalSince1970)
        return (cursor.timeIntervalSince1970 - start.timeIntervalSince1970) / span
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // Canvas for the bars — doesn't redraw the playhead on every cursor tick.
                Canvas { ctx, size in
                    let span = max(1, end.timeIntervalSince1970 - start.timeIntervalSince1970)
                    // top track — screen; the bottom 6pt — the audio strip
                    let audioH: CGFloat = audioBuckets.isEmpty ? 0 : 6
                    let screenH = size.height - audioH
                    let maxCount = max(1, buckets.map(\.count).max() ?? 1)
                    for b in buckets {
                        let x = (b.ts.timeIntervalSince1970 - start.timeIntervalSince1970) / span * size.width
                        guard x >= 0, x <= size.width else { continue }
                        let h = CGFloat(b.count) / CGFloat(maxCount) * screenH
                        let rect = CGRect(x: x, y: screenH - h, width: max(1.5, size.width / 240), height: h)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.accentColor.opacity(0.7)))
                    }
                    // audio: orange segments of speech presence (a binary strip, not height)
                    for b in audioBuckets {
                        let x = (b.ts.timeIntervalSince1970 - start.timeIntervalSince1970) / span * size.width
                        guard x >= 0, x <= size.width else { continue }
                        let rect = CGRect(x: x, y: screenH + 1, width: max(1.5, size.width / 240), height: audioH - 2)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.orange.opacity(0.75)))
                    }
                }

                // The playhead — a separate layer, animated via animatedCursorFraction.
                // During a manual scrub the animation doesn't engage (instant), only during auto-play.
                let cx = animatedCursorFraction * geo.size.width
                Rectangle()
                    .fill(playing ? Color.accentColor : Color.primary.opacity(0.6))
                    .frame(width: playing ? 2.5 : 1.5, height: geo.size.height)
                    .offset(x: max(0, cx - (playing ? 1.25 : 0.75)))
                    .animation(
                        (reduceMotion || !playing) ? .none : .linear(duration: 0.12),
                        value: animatedCursorFraction
                    )
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let frac = max(0, min(1, v.location.x / max(1, geo.size.width)))
                let span = end.timeIntervalSince1970 - start.timeIntervalSince1970
                onSeek(Date(timeIntervalSince1970: start.timeIntervalSince1970 + frac * span))
            })
            .onChange(of: cursor) { _, _ in
                // During playback — smooth playhead movement; during a manual scrub — instant.
                if playing && !reduceMotion {
                    withAnimation(.linear(duration: 0.12)) {
                        animatedCursorFraction = cursorFraction
                    }
                } else {
                    animatedCursorFraction = cursorFraction
                }
            }
            .onChange(of: start) { _, _ in animatedCursorFraction = cursorFraction }
            .onChange(of: end)   { _, _ in animatedCursorFraction = cursorFraction }
            .onAppear { animatedCursorFraction = cursorFraction }
        }
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
    }
}
