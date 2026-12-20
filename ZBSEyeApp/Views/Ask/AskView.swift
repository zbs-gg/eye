import AppKit
import SwiftUI

/// "Ask your memory": local retrieval always returns the closest recorded moments.
/// An explicitly selected subscription or API provider may add a generated
/// synthesis from the approved text excerpts.
struct AskView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let store = env.ask {
                AskBody(store: store)
            } else if env.isColdSpoolWaitingForPrimaryStorage {
                OfflineSpoolUnavailableView()
            } else if let err = env.dataError {
                ContentUnavailableView("Memory unavailable",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(err))
            } else {
                ContentUnavailableView("Initializing…", systemImage: "questionmark.bubble")
            }
        }
        .navigationTitle("Ask")
    }
}

private struct AskBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AskStore
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        VStack(spacing: 0) {
            scopeBar
            Divider()
            if store.messages.isEmpty {
                emptyState
            } else {
                conversation
            }
            Divider()
            inputBar
        }
    }

    private var scopeBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar.badge.clock")
                .foregroundStyle(.secondary)
            Text("Asking about")
                .font(.callout)
                .foregroundStyle(.secondary)
            Menu {
                Button("Today") {
                    env.workspace.setAskScope(.day(Date()))
                }
                Button("All history") {
                    env.workspace.setAskScope(.all)
                }
            } label: {
                Text(store.currentScope.displayLabel)
                    .font(.callout.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            Spacer()
            AskModelControl()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(store.messages) { m in
                        MessageRow(message: m).id(m.id)
                    }
                    if store.busy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Searching your history…").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("busy")
                    }
                }
                .padding(16)
            }
            .onChange(of: store.messages.count) {
                if let last = store.messages.last {
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var emptyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Ask your memory", systemImage: "text.magnifyingglass").font(.headline)
                        Text("Ask in plain language. Eye searches your screen and conversation history, gives the closest answer it can support, and links every source to the exact moment.")
                            .font(.callout).foregroundStyle(.secondary)
                        Text(store.executionDisclosure)
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(examples, id: \.self) { ex in
                            Button { store.input = ex; store.send() } label: {
                                Label(ex, systemImage: "text.magnifyingglass").font(.callout)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Reuse the cached progress snapshot to size the examples; throttled so opening Ask doesn't run a
        // full history scan on every appear (Pro perf #5).
        .task { await env.progress?.refreshThrottled() }
    }

    /// Example prompts adapt to available history: little/no history (a fresh install, < ~1 day of
    /// memory) gets the "day one" prompts; ample history (a day or more) gets the week-scale ones.
    private var examples: [String] {
        let ageDays = env.progress?.snapshot.memoryAgeDays ?? 0
        return ageDays < 1 ? Self.dayOneExamples : Self.weekExamples
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("Ask about your history…", text: $store.input, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .onSubmit { store.send() }
                .disabled(store.busy)
            if !store.messages.isEmpty {
                Button { store.clear() } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Clear conversation")
                    .accessibilityLabel("Clear conversation")
            }
            Button { store.send() } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .disabled(!store.canSend)
            .accessibilityLabel("Send question")
            .help("Send question")
        }
        .padding(12)
    }

    /// Week-scale prompts once there's more than a day of history.
    static let weekExamples = [
        "What did I read about Swift concurrency this week?",
        "What was the last call about?",
        "What address did someone send me yesterday?",
    ]

    /// Day-one prompts for a fresh install with only a few hours of memory.
    static let dayOneExamples = [
        "What was I just doing?",
        "Summarize the last hour",
        "What did I read today?",
    ]
}

struct AskModelControl: View {
    private struct PendingActivation {
        let provider: AIProvider
        let intent: ActivationIntent
    }

    @Environment(AppEnvironment.self) private var env
    @State private var pendingActivation: PendingActivation?

    var body: some View {
        Menu {
            if env.ai.activeProvider != nil {
                Button {
                    env.ai.deactivate()
                } label: {
                    Label("No model", systemImage: "pause.circle")
                }
                Divider()
            }

            Section("Codex subscription") {
                codexChoices
            }
            Section("Claude Code subscription") {
                claudeCodeChoices
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: statusIcon)
                Text(statusLabel)
                    .lineLimit(1)
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(statusColor)
        }
        .menuStyle(.borderlessButton)
        .help("Change the model used for generated answers")
        .task {
            // Subscription discovery is prompt-free. It checks the signed CLI,
            // account state, and live model catalog; it never sends history.
            await env.ai.probeCodex()
            await env.ai.probeClaudeCode()
        }
        .alert(
            "Allow this subscription to answer from Eye?",
            isPresented: Binding(
                get: { pendingActivation != nil },
                set: { if !$0 { pendingActivation = nil } }
            ),
            presenting: pendingActivation
        ) { pending in
            Button("Cancel", role: .cancel) { pendingActivation = nil }
            Button("Allow and use") {
                _ = env.ai.commitActivation(
                    pending.intent,
                    grantCloudConsent: true,
                    consumers: [.ask]
                )
                pendingActivation = nil
            }
        } message: { pending in
            Text(consentMessage(for: pending.provider))
        }
    }

    @ViewBuilder
    private var codexChoices: some View {
        switch env.ai.codexConnection {
        case .authenticated:
            modelChoices(for: .codex)
        case .ready:
            Button("Sign in to Codex…") { startCodexLogin() }
        case .loginPending:
            Button("Complete Codex sign-in") {
                Task { await env.ai.completeCodexLogin() }
            }
            Button("Cancel sign-in", role: .destructive) {
                Task { await env.ai.cancelCodexLogin() }
            }
        case .checking:
            Label("Checking Codex…", systemImage: "progress.indicator")
        case .missing:
            Text("Codex is not installed")
            Button("Check again") { Task { await env.ai.probeCodex(force: true) } }
        case .untrusted:
            Text("Installed Codex is not supported")
            Button("Check again") { Task { await env.ai.probeCodex(force: true) } }
        case .error(let message):
            Text(message)
            Button("Retry Codex") { Task { await env.ai.probeCodex(force: true) } }
        case .unknown:
            Button("Check Codex") { Task { await env.ai.probeCodex() } }
        }
    }

    @ViewBuilder
    private var claudeCodeChoices: some View {
        switch env.ai.claudeCode {
        case .found:
            modelChoices(for: .claudeCode)
        case .checking:
            Label("Checking Claude Code…", systemImage: "progress.indicator")
        case .notFound:
            Text("Claude Code is not installed")
            Button("Check again") { Task { await env.ai.probeClaudeCode(force: true) } }
        case .unavailable(let message):
            Text(message)
            Button("Retry Claude Code") {
                Task { await env.ai.probeClaudeCode(force: true) }
            }
        case .unknown:
            Button("Check Claude Code") { Task { await env.ai.probeClaudeCode() } }
        }
    }

    @ViewBuilder
    private func modelChoices(for provider: AIProvider) -> some View {
        let models = env.ai.availableModels(for: provider)
        if models.isEmpty {
            Text("No models available")
            Button("Refresh") { Task { await env.ai.connect(provider) } }
        } else {
            ForEach(models, id: \.self) { model in
                Button {
                    select(model, from: provider)
                } label: {
                    if env.ai.activeProvider == provider,
                       env.ai.activeModelID == model {
                        Label(
                            AISetupPresentation.modelShortName(model, provider: provider),
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(AISetupPresentation.modelShortName(model, provider: provider))
                    }
                }
            }
        }
    }

    private func select(_ model: String, from provider: AIProvider) {
        env.ai.setModel(model, for: provider)
        guard let intent = env.ai.activationIntent(for: provider, modelID: model) else {
            Task { await env.ai.connect(provider) }
            return
        }
        if env.ai.hasConsent(provider, for: .ask) {
            _ = env.ai.commitActivation(intent, consumers: [.ask])
        } else {
            pendingActivation = PendingActivation(provider: provider, intent: intent)
        }
    }

    private func startCodexLogin() {
        Task {
            guard let challenge = await env.ai.startCodexLogin() else { return }
            NSWorkspace.shared.open(challenge.authorizationURL)
        }
    }

    private func consentMessage(for provider: AIProvider) -> String {
        let recipient = env.ai.recipientDisclosure(for: provider) ?? provider.displayName
        return String(localized: "Eye will send only the relevant text excerpts for your Ask question to \(recipient). Raw images, audio, and file paths are not sent.")
    }

    private var statusLabel: String {
        guard let provider = env.ai.activeProvider,
              let model = env.ai.activeModelID,
              provider.isCloud else {
            return String(localized: "Not connected")
        }
        guard env.ai.activeConfig(for: .ask) != nil else {
            return String(localized: "\(provider.displayName) unavailable")
        }
        return "\(provider.displayName) · \(AISetupPresentation.modelShortName(model, provider: provider))"
    }

    private var statusIcon: String {
        guard env.ai.activeProvider != nil else { return "bolt.slash" }
        return env.ai.activeConfig(for: .ask) == nil
            ? "exclamationmark.triangle.fill"
            : "checkmark.circle.fill"
    }

    private var statusColor: Color {
        guard env.ai.activeProvider != nil else { return .secondary }
        return env.ai.activeConfig(for: .ask) == nil ? .orange : .green
    }
}

private struct MessageRow: View {
    let message: AskStore.Message

    var body: some View {
        switch message.role {
        case .user:
            HStack(alignment: .bottom) {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    if let scope = message.scope {
                        Text(scope.displayLabel)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                Text(message.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let provenance = message.provenance {
                    Label(provenanceLabel(provenance), systemImage: provenance.executedLocally ? "desktopcomputer" : "cloud")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if message.truncated {
                    Text("Answer cut off by the length limit — rephrase it shorter for the full one.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if message.contextTruncated {
                    Text("Only the highest-ranked fragments fit the selected model's context window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let warning = message.coverage.userFacingWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if !message.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sources").font(.caption).foregroundStyle(.secondary)
                        ForEach(Array(message.sources.enumerated()), id: \.element.uniqueKey) { i, s in
                            SourceChip(index: i + 1, result: s)
                        }
                    }
                }
            }
            .padding(.trailing, 40)
        }
    }

    private func provenanceLabel(_ provenance: AIExecutionProvenance) -> String {
        let provider = AIProvider(rawValue: provenance.providerID)?.displayName
            ?? provenance.providerID
        if provenance.executedLocally {
            return String(localized: "Answered on this Mac")
        }
        if let upstream = provenance.brokerUpstream {
            return String(localized: "Answered via \(provider) → \(upstream)")
        }
        return String(localized: "Answered via \(provider)")
    }
}

private struct SourceChip: View {
    @Environment(AppEnvironment.self) private var env
    let index: Int
    let result: SearchResult

    var body: some View {
        // Clicking a citation → the exact frame in the timeline ("don't take my word for it — here's the proof"). That's what sets
        // "memory you trust" apart from a RAG demo, and it hedges against a weak local LLM.
        Button {
            env.workspace.returnToTimeline(source: result)
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Text("[\(index)]").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    Text(result.snippet).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.forward.square").font(.caption2).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this moment in the timeline")
    }

    private var label: String {
        let when = result.ts.formatted(date: .abbreviated, time: .shortened)
        let who = result.appName ?? result.bundleId ?? {
            switch result.kind {
            case .screen: "Screen"
            case .audio: "Audio"
            case .call: "Call"
            }
        }()
        return "\(when) · \(who)"
    }
}
