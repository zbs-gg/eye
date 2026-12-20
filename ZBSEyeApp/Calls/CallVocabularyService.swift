import Foundation
import GRDB

enum CallVocabularySource: String, Codable, DatabaseValueConvertible, Sendable, Equatable {
    case screenPhonetic = "screen_phonetic"
    case aiAssisted = "ai_assisted"
    case userManual = "user_manual"
}

struct CallVocabularyRuleRow: Codable, FetchableRecord, MutablePersistableRecord, Sendable, Equatable, Identifiable {
    static let databaseTableName = "call_vocabulary_rules"

    var id: Int64?
    var callId: Int64
    var mediaGeneration: Int
    var wrongPhrase: String
    var canonicalTerm: String
    var source: CallVocabularySource
    var confidence: Double
    var screenFrames: Int
    var enabled: Bool
    var promotedGlobal: Bool
    var providerId: String?
    var modelId: String?
    var createdAtMs: Int64

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

struct CallScreenTermCandidate: Sendable, Equatable {
    let canonical: String
    let captureCount: Int
    let authoritativeCount: Int
}

struct CallScreenObservation: Sendable, Equatable {
    enum SourceKind: Sendable, Equatable {
        case authoritative
        case ocr
    }

    let captureID: Int64
    let source: SourceKind
    let text: String
}

struct CallVocabularyProposal: Sendable, Equatable {
    let wrongPhrase: String
    let canonicalTerm: String
    let source: CallVocabularySource
    let confidence: Double
    let screenFrames: Int
}

struct CallEffectiveVocabularySnapshot: Sendable, Equatable {
    let map: [String: String]
    let callRules: [CallVocabularyRuleRow]
}

// MARK: - Privacy Gate for Screen Sources

enum CallScreenPrivacyFilter {
    static let ignoredAppsDefaultsKey = "zbseye.privacy.ignoredApps"

    /// Password managers and credential stores are denied unconditionally, even if they somehow
    /// hosted audio.
    private static let unconditionalSecretBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.",
        "com.bitwarden.",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "org.keepassxc.",
        "com.lastpass.",
        "com.dashlane.",
    ]

    /// Personal messaging and email apps opened alongside a call must never leak contact names
    /// or inbox subjects into call vocabulary, unless that exact app is the call host itself.
    private static let personalCommsBundlePrefixes: [String] = [
        "ru.keepcoder.telegram",
        "com.tdesktop.",
        "org.telegram.",
        "com.apple.mail",
        "com.apple.mobilesms",
        "net.whatsapp.",
        "whatsapp.",
        "org.whispersystems.signal",
        "com.microsoft.outlook",
        "com.readdle.smartemail",
        "com.superhuman.",
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "com.viber.",
    ]

    private static let deniedPersonalCommsAppNames: Set<String> = [
        "telegram",
        "mail",
        "messages",
        "whatsapp",
        "signal",
        "1password",
        "bitwarden",
        "keychain access",
        "passwords",
    ]

    private static let deniedWebHosts: [String] = [
        "mail.google.com",
        "outlook.live.com",
        "outlook.office.com",
        "outlook.office365.com",
        "web.telegram.org",
        "web.whatsapp.com",
        "messages.google.com",
        "mail.yandex.",
        "e.mail.ru",
        "mail.proton.me",
        "app.slack.com",
        "discord.com",
    ]

    static func currentIgnoredBundleIDs(defaults: UserDefaults = .standard) -> Set<String> {
        let items = defaults.stringArray(forKey: ignoredAppsDefaultsKey) ?? []
        return Set(items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    static func isAllowedCapture(
        bundleID: String?,
        appName: String?,
        browserURL: String?,
        callSourceAppBundleID: String?,
        ignoredBundleIDs: Set<String>
    ) -> Bool {
        if SystemAppFilter.isSystem(bundleId: bundleID, appName: appName)
            || SystemAppFilter.isProtectedCaptureSurface(bundleId: bundleID, appName: appName) {
            return false
        }

        let normBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normHostApp = callSourceAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normName = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let normBundle, !normBundle.isEmpty {
            if ignoredBundleIDs.contains(normBundle) {
                return false
            }
            if unconditionalSecretBundlePrefixes.contains(where: { normBundle.hasPrefix($0) }) {
                return false
            }
            let isCallHost = (normHostApp != nil && normBundle == normHostApp)
            if !isCallHost,
               personalCommsBundlePrefixes.contains(where: { normBundle.hasPrefix($0) }) {
                return false
            }
        } else if let normName, deniedPersonalCommsAppNames.contains(normName) {
            return false
        }

        if let browserURL, !browserURL.isEmpty {
            let lowerURL = browserURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowerURL.hasPrefix("file:") {
                return false
            }
            let host = URL(string: browserURL)?.host?.lowercased() ?? lowerURL
            if deniedWebHosts.contains(where: { host == $0 || host.hasPrefix($0) || lowerURL.contains("://\($0)") }) {
                return false
            }
        }
        return true
    }
}

// MARK: - Screen Term Extractor & Anti-OCR Quorum

enum CallScreenTermExtractor {
    private static let genericUIStopwords: Set<String> = [
        "zoom", "meeting", "share", "screen", "mute", "unmute", "audio", "video",
        "settings", "window", "participants", "chat", "leave", "record", "recording",
        "safari", "chrome", "firefox", "arc", "brave", "finder", "system", "apple",
        "message", "messages", "input", "welcome", "back", "where", "should", "pick",
        "searching", "mailboxes", "results", "companion", "after", "improve", "transcript",
        "speaker", "assignment", "widget", "desktop", "computer", "this", "main",
        "general", "view", "edit", "file", "help", "history", "bookmarks", "tools",
        "close", "cancel", "continue", "submit", "allow", "today", "yesterday",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "june", "july", "august", "september",
        "october", "november", "december", "version", "request", "update", "download",
        "install", "account", "profile", "login", "logout", "search", "new", "tab",
        "page", "home", "dashboard", "notes", "summary", "review", "button", "menu",
    ]

    /// Curated single-word AI / developer product brands that use plain `TitleCase` without internal
    /// `CamelCase` (and are not ordinary Russian nouns like `кодекс` / `курсор` / `рендер`).
    /// Arbitrary plain `TitleCase` or long `ALLCAPS` English words on screen (`Private`, `Reading`,
    /// `Better`, `Practice`, `Family`, `Calendar`, `Company`, `Nikita`, `Maxim`, `Italy`, `Screenshot`)
    /// are excluded so ordinary Russian speech (`Привет`, `Питере`, `рейтинг`, `практика`, `Никита`)
    /// can NEVER false-match them.
    private static let curatedSingleWordTechBrands: Set<String> = [
        "antigravity", "gemini", "supabase", "tailscale", "cloudflare",
        "obsidian", "vercel", "figma", "krisp", "anthropic", "perplexity",
        "midjourney", "heygen", "elevenlabs", "langchain", "llamaindex",
        "livekit", "ollama", "vllm", "qdrant", "milvus", "weaviate",
        "pinecone", "fireworks", "groq", "grok", "mistral", "cohere",
        "windsurf", "raycast", "ghostty", "alacritty", "orbstack",
        "colima", "podman", "grafana", "prometheus", "sentry", "posthog",
        "datadog", "turso", "planetscale", "netlify", "flyio",
    ]

    private static let techSecondWordHeads: Set<String> = [
        "ai", "al", "code", "cloud", "studio", "pro", "max", "flash", "mini",
        "live", "eye", "lab", "labs", "os", "db", "ui", "cli", "sdk", "api",
        "mcp", "server", "agent", "agents", "bot", "hub", "sync", "desk",
    ]

    private static let symbolicTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_-])(?:M&A|B2B|B2C|C\+\+|[A-Za-z][A-Za-z0-9]*(?:\.(?:ru|ai|io|js|ts|dev|gg|app))|[A-Za-z][A-Za-z0-9]{1,20}-[A-Za-z][A-Za-z0-9-]{1,20})(?![\p{L}\p{N}_-])"#
    )

    private static let latinWordRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])([A-Za-z][A-Za-z0-9]{1,28})(?![\p{L}\p{N}])"#
    )

    private struct Tally {
        var surfaceCaptures: [String: Set<Int64>] = [:]
        var authoritativeCaptures: [String: Set<Int64>] = [:]
        var allCaptureIDs: Set<Int64> = []
        var allAuthoritativeIDs: Set<Int64> = []
    }

    static func extractInventory(from observations: [CallScreenObservation]) -> [CallScreenTermCandidate] {
        var groups: [String: Tally] = [:]

        func record(_ rawSurface: String, observation: CallScreenObservation) {
            let trimmed = rawSurface.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3, trimmed.count <= 36 else { return }
            let key = groupKey(for: trimmed)
            guard !key.isEmpty else { return }
            var tally = groups[key, default: Tally()]
            tally.surfaceCaptures[trimmed, default: []].insert(observation.captureID)
            tally.allCaptureIDs.insert(observation.captureID)
            if observation.source == .authoritative {
                tally.authoritativeCaptures[trimmed, default: []].insert(observation.captureID)
                tally.allAuthoritativeIDs.insert(observation.captureID)
            }
            groups[key] = tally
        }

        for obs in observations where !obs.text.isEmpty {
            let ns = obs.text as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            // 1. Symbolic/compound tokens (M&A, Claude.ru, svoboda-sputnik, B2B)
            if let symbolicTokenRegex {
                for match in symbolicTokenRegex.matches(in: obs.text, options: [], range: fullRange) {
                    let token = ns.substring(with: match.range)
                    if isMeaningfulSymbolicToken(token) {
                        record(token, observation: obs)
                    }
                }
            }

            // 2. Latin words and tech bigrams
            guard let latinWordRegex else { continue }
            let matches = latinWordRegex.matches(in: obs.text, options: [], range: fullRange)
            var prevWord: String?
            var prevEnd: Int = -1

            for match in matches {
                let word = ns.substring(with: match.range)
                if isMeaningfulSingleLatinTerm(word) {
                    record(word, observation: obs)
                }

                if let prev = prevWord, prevEnd >= 0, match.range.location > prevEnd {
                    let between = ns.substring(with: NSRange(location: prevEnd, length: match.range.location - prevEnd))
                    if between == " " || between == "  " {
                        if isMeaningfulBigram(first: prev, second: word) {
                            record("\(prev) \(word)", observation: obs)
                        }
                    }
                }
                prevWord = word
                prevEnd = match.range.location + match.range.length
            }
        }

        var results: [CallScreenTermCandidate] = []
        for (_, tally) in groups {
            guard let canonical = chooseCanonicalSurface(from: tally) else { continue }
            let totalCaptures = tally.allCaptureIDs.count
            let authCaptures = tally.allAuthoritativeIDs.count

            // Anti-OCR Quorum:
            // - Authoritative AX/window/browser/callContext requires >= 1 capture.
            // - Pure OCR requires >= 2 distinct captures (>= 3 for plain single-word TitleCase).
            if authCaptures == 0 {
                let minOCR = isPlainTitleCaseWord(canonical) ? 3 : 2
                guard totalCaptures >= minOCR else { continue }
            }

            results.append(CallScreenTermCandidate(
                canonical: canonical,
                captureCount: totalCaptures,
                authoritativeCount: authCaptures
            ))
        }

        return results.sorted {
            if $0.authoritativeCount != $1.authoritativeCount {
                return $0.authoritativeCount > $1.authoritativeCount
            }
            if $0.captureCount != $1.captureCount {
                return $0.captureCount > $1.captureCount
            }
            return $0.canonical < $1.canonical
        }
    }

    /// Groups optical OCR twins (`Sputnik AI`, `SPUTNIK AI`, `SputnikAi`, `Sputnik Al`) under one key
    /// so canonical voting eliminates `l/I` OCR typos.
    private static func groupKey(for surface: String) -> String {
        var cleaned = surface
        if cleaned.hasSuffix(" Al") {
            cleaned = String(cleaned.dropLast(2)) + "AI"
        }
        var out = ""
        out.reserveCapacity(cleaned.count)
        for scalar in cleaned.unicodeScalars {
            if scalar == " " { continue }
            let ch = Character(scalar)
            if ch == "0" {
                out.append("o")
            } else if ch == "1" {
                out.append("i")
            } else {
                out.append(contentsOf: String(ch).lowercased())
            }
        }
        return out
    }

    private static func chooseCanonicalSurface(from tally: Tally) -> String? {
        // Filter out OCR "* Al" suffix artifact unless zero AI variants exist AND authoritative >= 2.
        let hasAISuffix = tally.surfaceCaptures.keys.contains {
            let low = $0.lowercased()
            return low.hasSuffix(" ai") || ($0.hasSuffix("Ai") || $0.hasSuffix("AI"))
        }
        let candidates = tally.surfaceCaptures.keys.filter { surface in
            if surface.hasSuffix(" Al") {
                if hasAISuffix { return false }
                let auth = tally.authoritativeCaptures[surface]?.count ?? 0
                return auth >= 2
            }
            return true
        }
        guard !candidates.isEmpty else { return nil }

        // If we have an ALL-CAPS "WORD AI" (e.g. "SPUTNIK AI") and/or "WordAi", prefer readable "Word AI"
        // when the first word has >= 4 letters.
        let scored = candidates.map { surface -> (String, Int) in
            let auth = (tally.authoritativeCaptures[surface]?.count ?? 0) * 3
            let frames = tally.surfaceCaptures[surface]?.count ?? 0
            var styleBonus = 0
            if surface.contains(" ") {
                styleBonus += 2 // "Sputnik AI" / "Claude Code" preferred over "SputnikAi"
            }
            if hasInternalUppercase(surface) {
                styleBonus += 3 // CamelCase ("HyperFrames", "CyberED", "OpenCode")
            } else if surface == surface.uppercased(), surface.count > 5, !surface.hasSuffix(" AI") {
                styleBonus -= 2 // Prefer mixed case over long ALLCAPS
            }
            return (surface, auth + frames + styleBonus)
        }
        guard var winner = scored.max(by: { $0.1 < $1.1 })?.0 else { return nil }

        // Normalize "SPUTNIK AI" -> "Sputnik AI" when first word >= 5 letters
        let parts = winner.split(separator: " ")
        if parts.count == 2,
           parts[1] == "AI",
           parts[0].count >= 5,
           parts[0] == parts[0].uppercased(),
           parts[0].allSatisfy(\.isLetter) {
            let first = parts[0].prefix(1).uppercased() + parts[0].dropFirst().lowercased()
            winner = "\(first) AI"
        } else if !winner.contains(" "),
                  winner.hasSuffix("Ai"),
                  winner.count >= 6 {
            let base = String(winner.dropLast(2))
            if base.first?.isUppercase == true, base.dropFirst().allSatisfy(\.isLowercase) {
                // If bigram "Base AI" was also seen in this group, prefer "Base AI"
                let spaced = "\(base) AI"
                if candidates.contains(where: { $0.caseInsensitiveCompare(spaced) == .orderedSame }) {
                    winner = spaced
                }
            }
        }
        return winner
    }

    private static func isMeaningfulSymbolicToken(_ token: String) -> Bool {
        if token == "M&A" || token == "B2B" || token == "B2C" || token == "C++" {
            return true
        }
        let lower = token.lowercased()
        if lower.hasPrefix("http") || lower.hasPrefix("www.") { return false }
        let parts = lower.split(whereSeparator: { $0 == "-" || $0 == "." })
        guard parts.count >= 2 else { return false }
        if parts.allSatisfy({ genericUIStopwords.contains(String($0)) }) { return false }
        return token.count >= 4 && token.count <= 32
    }

    private static func isMeaningfulSingleLatinTerm(_ word: String) -> Bool {
        let lower = word.lowercased()
        guard !genericUIStopwords.contains(lower) else { return false }
        guard word.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return false }

        // 1. Mixed-case CamelCase / internal uppercase (CyberED, OpenCode, HyperFrames, SputnikAi, YouGile)
        if word.count >= 4, hasInternalUppercase(word) {
            return true
        }
        // 2. Short ALL-CAPS tech acronym (3..5 chars: MCP, RAG, SDK, API, LLM, SQL, CLI) — excludes
        //    6+ letter uppercase English headings ("BETTER", "FAMILY", "PRACTICE") unless curated brand.
        if word.count >= 3, word.count <= 5, word == word.uppercased(),
           word.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return true
        }
        // 3. Curated non-ambiguous AI/dev brand in TitleCase or ALLCAPS (Antigravity, Gemini, Supabase, Tailscale)
        if curatedSingleWordTechBrands.contains(lower),
           (isPlainTitleCaseWord(word) || word == word.uppercased()) {
            return true
        }
        return false
    }

    private static let isMeaningfulBigramHeadsOnly = true

    private static func isMeaningfulBigram(first: String, second: String) -> Bool {
        let low1 = first.lowercased()
        let low2 = second.lowercased()
        guard !genericUIStopwords.contains(low1) else { return false }
        guard first.count >= 3 else { return false }
        let firstCapitalized = first.first?.isUppercase == true
        let secondCapitalized = second.first?.isUppercase == true
        guard firstCapitalized && secondCapitalized else { return false }

        return techSecondWordHeads.contains(low2)
    }

    private static func hasInternalUppercase(_ word: String) -> Bool {
        guard word.count >= 3 else { return false }
        let chars = Array(word)
        var sawLower = false
        for i in 0..<chars.count {
            if chars[i].isLowercase { sawLower = true }
            if i > 0, chars[i].isUppercase, (sawLower || (i + 1 < chars.count && chars[i + 1].isLowercase)) {
                return true
            }
        }
        return false
    }

    private static func isPlainTitleCaseWord(_ word: String) -> Bool {
        guard let first = word.first, first.isUppercase else { return false }
        let rest = word.dropFirst()
        return !rest.isEmpty && rest.allSatisfy(\.isLowercase)
    }
}

// MARK: - Layer 1: Deterministic Local EN -> RU Phonetic Matcher

enum LocalScreenPhoneticMatcher {
    private static let knownSubwordPronunciations: [String: [String]] = [
        "ai": ["аи", "ай", "эйай"],
        "antigravity": ["антигравити", "антигравите"],
        "anti": ["анти"],
        "gravity": ["гравити", "гравите"],
        "tailscale": ["тейлскейл", "тайлскейл", "тэйлскейл"],
        "supabase": ["супабейз", "супабейс", "супабэйз"],
        "cloudflare": ["клаудфлейр", "клаудфлэр"],
        "elevenlabs": ["элевенлабс", "илевенлабс"],
        "midjourney": ["миджорни", "мидджорни"],
        "perplexity": ["перплексити", "перплексите"],
        "anthropic": ["антропик"],
        "heygen": ["хейджен", "хэйджен"],
        "windsurf": ["виндсерф", "виндсёрф"],
        "raycast": ["рейкаст", "рэйкаст"],
        "orbstack": ["орбстак", "орбстэк"],
        "hyper": ["хайпер", "гипер"],
        "frames": ["фреймс", "фреймз"],
        "frame": ["фрейм"],
        "cyber": ["сайбер", "кибер"],
        "ed": ["эд", "ед"],
        "open": ["опен", "оупен"],
        "code": ["код"],
        "claude": ["клод", "клауд"],
        "cloud": ["клауд"],
        "flare": ["флейр", "флэр"],
        "tail": ["тейл", "тайл", "тэйл"],
        "scale": ["скейл", "скэйл"],
        "supa": ["супа"],
        "base": ["бейз", "бейс", "бэйз"],
        "you": ["ю"],
        "gile": ["гайл", "джайл"],
        "gemini": ["гемини", "гимини", "джемини"],
        "grok": ["грок", "грох"],
        "groq": ["грок"],
        "sputnik": ["спутник"],
        "svoboda": ["свобода"],
        "deep": ["дип"],
        "seek": ["сик"],
        "chat": ["чат"],
        "gpt": ["гпт", "джипити"],
        "git": ["гит"],
        "hub": ["хаб"],
        "lab": ["лаб"],
        "labs": ["лабс"],
        "link": ["линк"],
        "linked": ["линкед"],
        "obsidian": ["обсидиан"],
        "vercel": ["версел", "версель"],
        "linear": ["линеар", "линиар"],
        "figma": ["фигма"],
        "notion": ["ноушен", "ноушн"],
        "stripe": ["страйп"],
        "studio": ["студио"],
        "flash": ["флэш", "флеш"],
        "live": ["лайв"],
        "pro": ["про"],
        "max": ["макс"],
        "mini": ["мини"],
        "eye": ["ай"],
        "zbs": ["збс"],
        "sync": ["синк"],
        "flow": ["флоу"],
        "desk": ["деск"],
        "bot": ["бот"],
        "ru": ["ру"],
        "js": ["джиэс", "жс"],
    ]

    private static let russianCaseEndings: [String] = [
        "ами", "ями", "ом", "ем", "ой", "ей", "ов", "ев", "ам", "ям", "ах", "ях",
        "а", "я", "у", "ю", "е", "и", "ы",
    ]

    private static let transcriptTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)?"#
    )

    static func match(
        screenTerms: [CallScreenTermCandidate],
        transcriptSegments: [String]
    ) -> [CallVocabularyProposal] {
        guard !screenTerms.isEmpty, !transcriptSegments.isEmpty else { return [] }
        let fullTranscript = transcriptSegments.joined(separator: "\n")

        // Build map from phonetic skeleton -> unique screen candidate.
        // If two different screen terms collide on the same skeleton, mark nil (ambiguous -> fail closed).
        var skeletonMap: [String: CallScreenTermCandidate?] = [:]
        for item in screenTerms {
            let skeletons = phoneticSkeletons(forScreenTerm: item.canonical)
            for skel in skeletons where skel.count >= 5 {
                if let existing = skeletonMap[skel] {
                    if let existingCandidate = existing,
                       existingCandidate.canonical.caseInsensitiveCompare(item.canonical) != .orderedSame {
                        skeletonMap[skel] = Optional<CallScreenTermCandidate>.none
                    }
                } else {
                    skeletonMap[skel] = item
                }
            }
        }

        var proposalsByLowerWrong: [String: CallVocabularyProposal] = [:]

        for line in transcriptSegments where !line.isEmpty {
            let tokens = extractWords(from: line)
            guard !tokens.isEmpty else { continue }

            for n in [3, 2, 1] {
                guard tokens.count >= n else { continue }
                for start in 0...(tokens.count - n) {
                    let slice = tokens[start..<(start + n)]
                    // At least one token must contain Cyrillic, every token must be >= 2 letters,
                    // and no token may be a Russian function word / preposition ("с", "и", "это", "то").
                    guard slice.contains(where: containsCyrillic),
                          slice.allSatisfy({ $0.filter(\.isLetter).count >= 2 }),
                          !slice.contains(where: { CallVocabularySafetyValidator.isFunctionWord($0.lowercased()) })
                    else { continue }
                    let phrase = slice.joined(separator: " ")
                    let lowerPhrase = phrase.lowercased()
                    if proposalsByLowerWrong[lowerPhrase] != nil { continue }

                    guard let matched = lookupCandidate(forPhraseTokens: Array(slice), in: skeletonMap),
                          slice.count <= max(1, splitSubwords(matched.canonical).count) else {
                        continue
                    }
                    guard CallVocabularySafetyValidator.isValid(
                        wrongPhrase: phrase,
                        canonicalTerm: matched.canonical,
                        screenTerms: screenTerms,
                        transcriptText: fullTranscript
                    ) else { continue }

                    proposalsByLowerWrong[lowerPhrase] = CallVocabularyProposal(
                        wrongPhrase: phrase,
                        canonicalTerm: matched.canonical,
                        source: .screenPhonetic,
                        confidence: matched.authoritativeCount > 0 ? 0.95 : 0.88,
                        screenFrames: matched.captureCount
                    )
                }
            }
        }

        return Array(proposalsByLowerWrong.values).sorted {
            if $0.screenFrames != $1.screenFrames {
                return $0.screenFrames > $1.screenFrames
            }
            return $0.wrongPhrase.count > $1.wrongPhrase.count
        }
    }

    private static func lookupCandidate(
        forPhraseTokens tokens: [String],
        in skeletonMap: [String: CallScreenTermCandidate?]
    ) -> CallScreenTermCandidate? {
        let joinedRaw = tokens.joined(separator: "")
        let directSkel = russianPhoneticSkeleton(joinedRaw)
        if let entry = skeletonMap[directSkel], let candidate = entry {
            return candidate
        }
        // Try stripping Russian case inflection on the final token when stem remains >= 5 skeleton chars.
        guard let last = tokens.last else { return nil }
        let lowerLast = last.lowercased()
        let prefixTokens = tokens.dropLast().joined(separator: "")
        for ending in russianCaseEndings where lowerLast.hasSuffix(ending) {
            let stem = String(lowerLast.dropLast(ending.count))
            guard stem.count >= 3 else { continue }
            let candidateSkel = russianPhoneticSkeleton(prefixTokens + stem)
            guard candidateSkel.count >= 5 else { continue }
            if let entry = skeletonMap[candidateSkel], let candidate = entry {
                return candidate
            }
        }
        return nil
    }

    static func phoneticSkeletons(forScreenTerm term: String) -> Set<String> {
        if term == "M&A" {
            return Set(["эмэндэй", "эмэндей", "мэндэй"].map(russianPhoneticSkeleton))
        }
        let subwords = splitSubwords(term)
        guard !subwords.isEmpty, subwords.count <= 4 else { return [] }

        var combinations: [String] = [""]
        for sub in subwords {
            let lower = sub.lowercased()
            let variants = knownSubwordPronunciations[lower] ?? [transliterateEnglishSubword(lower)]
            var next: [String] = []
            for prefix in combinations {
                for variant in variants where !variant.isEmpty {
                    if next.count < 16 {
                        next.append(prefix + variant)
                    }
                }
            }
            combinations = next
        }
        return Set(combinations.map(russianPhoneticSkeleton).filter { $0.count >= 5 })
    }

    private static func splitSubwords(_ term: String) -> [String] {
        var parts: [String] = []
        var current = ""
        let chars = Array(term)
        for i in 0..<chars.count {
            let ch = chars[i]
            if !ch.isLetter && !ch.isNumber {
                if !current.isEmpty { parts.append(current); current = "" }
                continue
            }
            if i > 0, ch.isUppercase,
               !current.isEmpty,
               (chars[i - 1].isLowercase || (i + 1 < chars.count && chars[i + 1].isLowercase && chars[i - 1].isUppercase)) {
                parts.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private static func transliterateEnglishSubword(_ word: String) -> String {
        guard !word.isEmpty else { return "" }
        let digraphs: [(String, String)] = [
            ("tion", "шн"), ("sion", "жн"), ("ph", "ф"), ("sh", "ш"),
            ("ch", "ч"), ("th", "т"), ("ck", "к"), ("qu", "кв"),
            ("ee", "и"), ("oo", "у"), ("ea", "и"), ("ai", "ей"),
            ("ay", "ей"), ("ey", "ей"), ("ou", "ау"), ("ow", "оу"),
        ]
        var working = word
        // Silent trailing 'e' in English words >= 4 chars (e.g. "code", "scale", "frame", "flare", "base")
        if working.count >= 4, working.hasSuffix("e"), !working.hasSuffix("ee"), !working.hasSuffix("le") {
            let beforeE = working.dropLast().last
            if let beforeE, !"aeiouy".contains(beforeE) {
                working.removeLast()
                // Magic-e long 'a' (scale -> скейл, frame -> фрейм, base -> бейс, flare -> флейр)
                if let lastA = working.lastIndex(of: "a"),
                   working.distance(from: lastA, to: working.endIndex) == 2 {
                    working.replaceSubrange(lastA...lastA, with: "ей")
                }
            }
        }
        for (src, dst) in digraphs {
            working = working.replacingOccurrences(of: src, with: dst)
        }
        let charMap: [Character: String] = [
            "a": "а", "b": "б", "c": "к", "d": "д", "e": "е", "f": "ф",
            "g": "г", "h": "х", "i": "и", "j": "дж", "k": "к", "l": "л",
            "m": "м", "n": "н", "o": "о", "p": "п", "q": "к", "r": "р",
            "s": "с", "t": "т", "u": "у", "v": "в", "w": "в", "x": "кс",
            "y": "и", "z": "з",
        ]
        var out = ""
        for ch in working {
            if let mapped = charMap[ch] {
                out.append(mapped)
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// Strict phonetic key preserving Russian consonant voicing (`б != п`, `в != ф`, `д != т`, `г != к`)
    /// so ordinary Russian words (`Привет`, `Питере`, `рейтинг`) never collide with English words.
    static func russianPhoneticSkeleton(_ text: String) -> String {
        let foldedMap: [Character: Character?] = [
            "э": "е", "ё": "е",
            "й": "и",
            "ъ": nil, "ь": nil, "-": nil, " ": nil, ".": nil,
        ]
        var chars: [Character] = []
        for ch in text.lowercased() {
            if let entry = foldedMap[ch] {
                if let mapped = entry, chars.last != mapped {
                    chars.append(mapped)
                }
            } else if ch.isLetter || ch.isNumber {
                if chars.last != ch {
                    chars.append(ch)
                }
            }
        }
        return String(chars)
    }

    private static func extractWords(from text: String) -> [String] {
        guard let transcriptTokenRegex else { return [] }
        let ns = text as NSString
        return transcriptTokenRegex
            .matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    private static func containsCyrillic(_ word: String) -> Bool {
        word.unicodeScalars.contains { $0.value >= 0x0400 && $0.value <= 0x04FF }
    }
}

// MARK: - Zero-Handy-Trauma Safety Validator (Shared by Layer 1 & Layer 2)

enum CallVocabularySafetyValidator {
    static let maximumRulesPerCall = 64
    static let maximumEffectiveRules = 200

    private static let forbiddenChars = CharacterSet.newlines
        .union(.controlCharacters)
        .union(CharacterSet(charactersIn: "*#_[]~`/<>@\\|"))

    /// Common Russian and English words/loanwords whose single-word forms (and Russian case inflections)
    /// must NEVER become the standalone left-hand side (`wrongPhrase`) of an auto-learned rule.
    private static let protectedSingleWordStems: Set<String> = [
        "спутник", "модул", "модуль", "проект", "систем", "система", "клиент", "сервер",
        "продукт", "модел", "модель", "процесс", "формат", "статус", "контекст", "контент",
        "сегмент", "команд", "команда", "компан", "компания", "партнер", "платформ", "платформа",
        "структур", "структура", "документ", "таблиц", "таблица", "каталог", "терминал",
        "браузер", "дизайн", "стратег", "стратегия", "аналитик", "аналитика", "маркетинг",
        "вариант", "результат", "проблем", "проблема", "решени", "решение", "вопрос", "задач",
        "задача", "функци", "функция", "метод", "скрипт", "пакет", "верси", "версия", "релиз",
        "плагин", "агент", "протокол", "токен", "кнопк", "кнопка", "экран", "запис", "запись",
        "звонок", "звонк", "встреч", "встреча", "сесси", "сессия", "бизнес", "продаж", "продажа",
        "оплат", "оплата", "договор", "тариф", "свобод", "свобода", "уровен", "уровень",
        "общени", "общение", "ответ", "истори", "история", "память", "памят", "поиск",
        "работ", "работа", "время", "деньг", "деньги", "человек", "людей", "групп", "группа",
        "project", "system", "client", "server", "product", "model", "process", "status",
        "context", "design", "window", "screen", "record", "search", "memory", "history",
    ]

    private static let russianFunctionWords: Set<String> = [
        "и", "в", "во", "не", "что", "он", "на", "я", "с", "со", "как", "а", "то", "все",
        "она", "так", "его", "но", "да", "ты", "к", "у", "же", "вы", "за", "бы", "по",
        "только", "ее", "мне", "было", "вот", "от", "меня", "еще", "нет", "о", "из", "ему",
        "теперь", "когда", "даже", "ну", "вдруг", "ли", "если", "уже", "или", "ни", "быть",
        "был", "него", "до", "вас", "нибудь", "опять", "уж", "вам", "ведь", "там", "потом",
        "себя", "ничего", "ей", "может", "они", "тут", "где", "есть", "надо", "ней", "для",
        "мы", "тебя", "их", "чем", "была", "сам", "чтоб", "без", "будто", "чего", "раз",
        "тоже", "себе", "под", "будет", "ж", "тогда", "кто", "этот", "того", "потому",
        "этого", "какой", "совсем", "ним", "здесь", "этом", "один", "почти", "мой", "тем",
        "чтобы", "нее", "сейчас", "были", "куда", "зачем", "всех", "никогда", "можно", "при",
        "это", "эту", "эти", "этих",
    ]

    private static let caseEndings: [String] = [
        "ами", "ями", "ого", "его", "ому", "ему", "ом", "ем", "ой", "ей", "ов", "ев",
        "ам", "ям", "ах", "ях", "ия", "ие", "ии", "ию", "а", "я", "у", "ю", "е", "и", "ы", "ь",
    ]

    static func isValid(
        wrongPhrase rawWrong: String,
        canonicalTerm rawRight: String,
        screenTerms: [CallScreenTermCandidate],
        transcriptText: String
    ) -> Bool {
        let wrong = rawWrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rawRight.trimmingCharacters(in: .whitespacesAndNewlines)

        guard wrong.count >= 2, wrong.count <= 48,
              right.count >= 2, right.count <= 48,
              wrong.caseInsensitiveCompare(right) != .orderedSame,
              wrong.rangeOfCharacter(from: forbiddenChars) == nil,
              right.rangeOfCharacter(from: forbiddenChars) == nil else {
            return false
        }

        let words = wrong.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 4 else { return false }

        let totalLetters = words.reduce(0) { $0 + $1.filter(\.isLetter).count }
        if words.count == 1 {
            // Single-word auto-replacement requires >= 6 letters and must never hit a common word/stem.
            guard totalLetters >= 6 else { return false }
            let low = words[0].lowercased()
            if isProtectedCommonWord(low) { return false }
        } else {
            guard totalLetters >= 6 else { return false }
            // Every word in a multi-word replacement must have >= 2 letters (never eat "с", "и", "в", "к")
            // and must not start or end with a Russian function word ("это Алый", "компании и", "продукт с").
            guard words.allSatisfy({ $0.filter(\.isLetter).count >= 2 }) else { return false }
            guard words.contains(where: { $0.filter(\.isLetter).count >= 3 }) else { return false }
            if let first = words.first?.lowercased(), russianFunctionWords.contains(first) { return false }
            if let last = words.last?.lowercased(), russianFunctionWords.contains(last) { return false }
            if words.allSatisfy({ russianFunctionWords.contains($0.lowercased()) }) {
                return false
            }
        }

        // Ground-Truth Check 1: `wrong` must appear on exact word boundaries in the call transcript.
        let escaped = NSRegularExpression.escapedPattern(for: wrong)
        guard let boundaryRegex = try? NSRegularExpression(
            pattern: "(?i)(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
        ) else { return false }
        let nsTranscript = transcriptText as NSString
        guard boundaryRegex.firstMatch(
            in: transcriptText,
            options: [],
            range: NSRange(location: 0, length: nsTranscript.length)
        ) != nil else {
            return false
        }

        // Ground-Truth Check 2: `right` must be anchored in the call's confirmed screen inventory.
        guard isAnchoredInScreenInventory(
            canonicalTerm: right,
            wrongWords: words,
            screenTerms: screenTerms
        ) else {
            return false
        }

        return true
    }

    static func isFunctionWord(_ lowerWord: String) -> Bool {
        russianFunctionWords.contains(lowerWord)
    }

    static func isProtectedCommonWord(_ lowerWord: String) -> Bool {
        if russianFunctionWords.contains(lowerWord) || protectedSingleWordStems.contains(lowerWord) {
            return true
        }
        for ending in caseEndings where lowerWord.hasSuffix(ending) {
            let stem = String(lowerWord.dropLast(ending.count))
            if stem.count >= 4, protectedSingleWordStems.contains(stem) {
                return true
            }
        }
        return false
    }

    private static func isAnchoredInScreenInventory(
        canonicalTerm: String,
        wrongWords: [String],
        screenTerms: [CallScreenTermCandidate]
    ) -> Bool {
        let lowerScreenSet = Set(screenTerms.map { $0.canonical.lowercased() })
        if lowerScreenSet.contains(canonicalTerm.lowercased()) {
            return true
        }
        // Allow context-preserving multi-word phrases (e.g. "модуль Amnime" -> "модуль M&A")
        // where every token in `canonicalTerm` comes either from `screenTerms` or verbatim from `wrongWords`,
        // and at least one token comes from `screenTerms`.
        let rightTokens = canonicalTerm.split(whereSeparator: \.isWhitespace).map(String.init)
        guard rightTokens.count >= 2, rightTokens.count <= 4 else { return false }
        let lowerWrongSet = Set(wrongWords.map { $0.lowercased() })
        var sawScreenToken = false
        for tok in rightTokens {
            let low = tok.lowercased()
            if lowerScreenSet.contains(low) {
                sawScreenToken = true
            } else if !lowerWrongSet.contains(low) {
                return false
            }
        }
        return sawScreenToken
    }
}

extension Notification.Name {
    static let callVocabularyDidUpdate = Notification.Name("zbseye.calls.vocabularyDidUpdate")
}

// MARK: - Service Actor (DB Persistence, Layer 1 Hook, Layer 2 Scoped AI Pass & Privacy Barrier)

actor CallVocabularyService {
    private let database: ZBSEyeDatabase
    private let routerProvider: @Sendable () async -> (any AIConsumerLLMRouting)?
    private let authorizedSelectionProvider: @Sendable () async -> ProviderSelectionSnapshot?
    private let onVocabularyUpdated: @Sendable (Int64) async -> Void

    private var maintenanceSuspended = false
    private var privacySuspensionCount = 0
    private var activeAITasks: [Int64: Task<Void, Never>] = [:]
    private var activeBackfillTask: Task<Void, Never>?

    init(
        database: ZBSEyeDatabase,
        routerProvider: @escaping @Sendable () async -> (any AIConsumerLLMRouting)? = { nil },
        authorizedSelectionProvider: @escaping @Sendable () async -> ProviderSelectionSnapshot? = { nil },
        onVocabularyUpdated: @escaping @Sendable (Int64) async -> Void = { _ in }
    ) {
        self.database = database
        self.routerProvider = routerProvider
        self.authorizedSelectionProvider = authorizedSelectionProvider
        self.onVocabularyUpdated = onVocabularyUpdated
    }

    func suspendAndDrain() async {
        _ = await suspendAndDrainForEvidenceMutation()
    }

    func suspendAndDrainForEvidenceMutation() async -> Bool {
        let ownsResume = !maintenanceSuspended
        maintenanceSuspended = true
        await cancelAndAwaitAllInFlight()
        return ownsResume
    }

    func resume() {
        maintenanceSuspended = false
    }

    func suspendAndDrainForPrivacyBarrier() async {
        privacySuspensionCount += 1
        await cancelAndAwaitAllInFlight()
    }

    func resumeFromPrivacyBarrier() {
        guard privacySuspensionCount > 0 else { return }
        privacySuspensionCount -= 1
    }

    private func cancelAndAwaitAllInFlight() async {
        let backfill = activeBackfillTask
        activeBackfillTask = nil
        backfill?.cancel()

        let running = Array(activeAITasks.values)
        activeAITasks.removeAll()
        for task in running {
            task.cancel()
        }
        await backfill?.value
        for task in running {
            await task.value
        }
    }

    private var isSuspended: Bool { maintenanceSuspended || privacySuspensionCount > 0 }

    /// Runs synchronously right after `.final` Whisper transcript commit (`< 50 ms`, zero egress),
    /// then schedules optional background AI polish only when `.callVocabulary` consent is active.
    @discardableResult
    func processFinalizedCall(
        callID: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000),
        triggerAIPassIfAuthorized: Bool = true
    ) async -> [CallVocabularyRuleRow] {
        guard !isSuspended else { return [] }
        let persisted = (try? await extractAndPersistLocalRules(callID: callID, nowMs: nowMs)) ?? []
        if !persisted.isEmpty {
            await onVocabularyUpdated(callID)
        }
        if triggerAIPassIfAuthorized, !isSuspended, await authorizedSelectionProvider() != nil {
            scheduleAIPass(callID: callID)
        }
        return persisted
    }

    func scheduleAIPass(callID: Int64) {
        guard !isSuspended else { return }
        activeAITasks[callID]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runAuthorizedAIPass(callID: callID)
        }
        activeAITasks[callID] = task
    }

    /// One-time lightweight local backfill on launch for recent ready calls that predate `v21`.
    func startBackgroundBackfill(limit: Int = 10) {
        guard !isSuspended, activeBackfillTask == nil else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.backfillRecentReadyCalls(limit: limit)
        }
        activeBackfillTask = task
    }

    func backfillRecentReadyCalls(limit: Int = 10) async {
        defer { activeBackfillTask = nil }
        guard !isSuspended else { return }
        let candidateCallIDs: [Int64] = (try? await database.pool.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT c.id FROM calls c
                    WHERE c.state = 'ready'
                      AND c.preferredRevisionId IS NOT NULL
                      AND NOT EXISTS (
                          SELECT 1 FROM call_vocabulary_rules r WHERE r.callId = c.id
                      )
                    ORDER BY c.startTs DESC
                    LIMIT ?
                    """,
                arguments: [max(1, limit)]
            )
        }) ?? []

        for callID in candidateCallIDs {
            guard !isSuspended, !Task.isCancelled else { break }
            _ = await processFinalizedCall(
                callID: callID,
                triggerAIPassIfAuthorized: false
            )
        }
    }

    func setRuleEnabled(ruleID: Int64, enabled: Bool) async throws -> Int64? {
        guard !isSuspended else { return nil }
        let callID = try await database.pool.write { db -> Int64? in
            guard var row = try CallVocabularyRuleRow.fetchOne(db, key: ruleID) else { return nil }
            row.enabled = enabled
            if !enabled {
                row.promotedGlobal = false
            }
            try row.update(db)
            return row.callId
        }
        if let callID {
            await onVocabularyUpdated(callID)
        }
        return callID
    }

    func setRulePromotedGlobal(ruleID: Int64, promoted: Bool) async throws -> Int64? {
        guard !isSuspended else { return nil }
        let callID = try await database.pool.write { db -> Int64? in
            guard var row = try CallVocabularyRuleRow.fetchOne(db, key: ruleID) else { return nil }
            row.promotedGlobal = promoted
            if promoted {
                row.enabled = true
            }
            try row.update(db)
            return row.callId
        }
        if let callID {
            await onVocabularyUpdated(callID)
        }
        return callID
    }

    // MARK: - Effective Read-Time Vocabulary Query

    nonisolated static func loadEffectiveVocabulary(
        forCallID callID: Int64,
        db: Database,
        defaults: UserDefaults = .standard
    ) throws -> CallEffectiveVocabularySnapshot {
        let hasTable = try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'call_vocabulary_rules'"
        ) != nil
        guard hasTable else {
            return CallEffectiveVocabularySnapshot(
                map: CallTranscriptNormalizer.activeCustomVocabulary(defaults: defaults) ?? [:],
                callRules: []
            )
        }

        let callRules = try CallVocabularyRuleRow.fetchAll(
            db,
            sql: """
                SELECT r.* FROM call_vocabulary_rules r
                JOIN calls c ON c.id = r.callId AND c.mediaGeneration = r.mediaGeneration
                WHERE r.callId = ?
                  AND COALESCE(c.degradationReason, '') NOT IN ('erase_pending', 'redaction_pending')
                  AND COALESCE(c.degradationReason, '') NOT LIKE 'automatic_reject%'
                ORDER BY r.enabled DESC, r.screenFrames DESC, r.id ASC
                """,
            arguments: [callID]
        )
        let disabledOnThisCall = Set(callRules.filter { !$0.enabled }.map { $0.wrongPhrase.lowercased() })

        // Global rules: explicitly pinned (`promotedGlobal = 1`) OR quorum >= 2 distinct live calls with unanimous canonicalTerm.
        let globalRows = try Row.fetchAll(
            db,
            sql: """
                SELECT r.wrongPhrase AS wrongPhrase,
                       MIN(r.canonicalTerm) AS canonicalTerm,
                       MAX(r.promotedGlobal) AS pinned,
                       COUNT(DISTINCT r.callId) AS callCount,
                       COUNT(DISTINCT r.canonicalTerm) AS termVariants
                FROM call_vocabulary_rules r
                JOIN calls c ON c.id = r.callId AND c.mediaGeneration = r.mediaGeneration
                WHERE r.enabled = 1
                  AND COALESCE(c.degradationReason, '') NOT IN ('erase_pending', 'redaction_pending')
                  AND COALESCE(c.degradationReason, '') NOT LIKE 'automatic_reject%'
                GROUP BY r.wrongPhrase
                HAVING MAX(r.promotedGlobal) = 1 OR (COUNT(DISTINCT r.callId) >= 2 AND COUNT(DISTINCT r.canonicalTerm) = 1)
                ORDER BY pinned DESC, callCount DESC
                LIMIT ?
                """,
            arguments: [CallVocabularySafetyValidator.maximumEffectiveRules]
        )

        var merged: [String: String] = [:]
        var seenLower: [String: String] = [:]

        func put(_ wrong: String, _ right: String) {
            let low = wrong.lowercased()
            if let oldKey = seenLower[low] {
                merged.removeValue(forKey: oldKey)
            }
            if merged.count < CallVocabularySafetyValidator.maximumEffectiveRules {
                merged[wrong] = right
                seenLower[low] = wrong
            }
        }

        // 1. Global quorum / pinned rules (lowest priority, skipped if disabled on this call)
        for row in globalRows {
            let wrong: String = row["wrongPhrase"]
            let right: String = row["canonicalTerm"]
            guard !disabledOnThisCall.contains(wrong.lowercased()) else { continue }
            put(wrong, right)
        }

        // 2. Per-call enabled rules
        for rule in callRules where rule.enabled {
            put(rule.wrongPhrase, rule.canonicalTerm)
        }

        // 3. Explicit UserDefaults overrides (highest priority)
        if let manual = CallTranscriptNormalizer.activeCustomVocabulary(defaults: defaults) {
            for (wrong, right) in manual {
                put(wrong, right)
            }
        }

        return CallEffectiveVocabularySnapshot(map: merged, callRules: callRules)
    }

    // MARK: - Internal Extraction & AI Pass

    private struct LoadedCallContext: Sendable {
        let callID: Int64
        let mediaGeneration: Int
        let segments: [String]
        let screenTerms: [CallScreenTermCandidate]
    }

    private func loadContext(callID: Int64) async throws -> LoadedCallContext? {
        let ignoredApps = CallScreenPrivacyFilter.currentIgnoredBundleIDs()
        return try await database.pool.read { db -> LoadedCallContext? in
            guard let call = try CallRow.fetchOne(db, key: callID),
                  let revisionID = call.preferredRevisionId else {
                return nil
            }
            let segments = try String.fetchAll(
                db,
                sql: """
                    SELECT text FROM call_transcript_segments
                    WHERE revisionId = ?
                    ORDER BY ordinal, id
                    """,
                arguments: [revisionID]
            )
            guard !segments.isEmpty else { return nil }

            let contextRow = try Row.fetchOne(
                db,
                sql: "SELECT sourceAppBundleID, title FROM call_context WHERE callId = ?",
                arguments: [callID]
            )
            let sourceBundleID: String? = contextRow?["sourceAppBundleID"]
            let callTitle: String? = contextRow?["title"]

            let windowStart = call.startTs - 120_000
            let windowEnd = (call.endTs ?? call.updatedAtMs) + 30_000

            var observations: [CallScreenObservation] = []
            if let callTitle, !callTitle.isEmpty {
                observations.append(CallScreenObservation(
                    captureID: -1,
                    source: .authoritative,
                    text: callTitle
                ))
            }

            let captureRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT sc.id AS captureId, sc.windowTitle AS windowTitle, sc.browserUrl AS browserUrl,
                           a.bundleId AS bundleId, a.name AS appName
                    FROM screen_captures sc
                    LEFT JOIN apps a ON a.id = sc.appId
                    WHERE sc.ts BETWEEN ? AND ?
                    ORDER BY sc.ts ASC
                    LIMIT 1500
                    """,
                arguments: [windowStart, windowEnd]
            )

            var allowedCaptureIDs: [Int64] = []
            allowedCaptureIDs.reserveCapacity(captureRows.count)

            for row in captureRows {
                let capID: Int64 = row["captureId"]
                let bundleID: String? = row["bundleId"]
                let appName: String? = row["appName"]
                let browserURL: String? = row["browserUrl"]
                guard CallScreenPrivacyFilter.isAllowedCapture(
                    bundleID: bundleID,
                    appName: appName,
                    browserURL: browserURL,
                    callSourceAppBundleID: sourceBundleID,
                    ignoredBundleIDs: ignoredApps
                ) else { continue }

                allowedCaptureIDs.append(capID)
                if let winTitle: String = row["windowTitle"], !winTitle.isEmpty {
                    observations.append(CallScreenObservation(
                        captureID: capID,
                        source: .authoritative,
                        text: winTitle
                    ))
                }
            }

            if !allowedCaptureIDs.isEmpty {
                // Sample up to 400 evenly spaced allowed captures so a 2-hour call stays under 50 ms.
                let strideStep = max(1, allowedCaptureIDs.count / 400)
                var sampledIDs: [Int64] = []
                for idx in stride(from: 0, to: allowedCaptureIDs.count, by: strideStep) {
                    sampledIDs.append(allowedCaptureIDs[idx])
                }
                let placeholders = Array(repeating: "?", count: sampledIDs.count).joined(separator: ",")
                let blockRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT captureId, source, substr(text, 1, 600) AS snippet
                        FROM text_blocks
                        WHERE captureId IN (\(placeholders))
                        LIMIT 2000
                        """,
                    arguments: StatementArguments(sampledIDs)
                )
                for row in blockRows {
                    let capID: Int64 = row["captureId"]
                    let src: String = row["source"]
                    let snippet: String = row["snippet"]
                    observations.append(CallScreenObservation(
                        captureID: capID,
                        source: src.lowercased() == "ax" ? .authoritative : .ocr,
                        text: snippet
                    ))
                }
            }

            let visitRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, url, title
                    FROM browser_visits
                    WHERE ts BETWEEN ? AND ?
                    LIMIT 200
                    """,
                arguments: [windowStart, windowEnd]
            )
            for row in visitRows {
                let url: String = row["url"]
                guard CallScreenPrivacyFilter.isAllowedCapture(
                    bundleID: nil,
                    appName: nil,
                    browserURL: url,
                    callSourceAppBundleID: sourceBundleID,
                    ignoredBundleIDs: ignoredApps
                ) else { continue }
                if let title: String = row["title"], !title.isEmpty {
                    let visitID: Int64 = row["id"]
                    observations.append(CallScreenObservation(
                        captureID: -10_000 - visitID,
                        source: .authoritative,
                        text: title
                    ))
                }
            }

            let inventory = CallScreenTermExtractor.extractInventory(from: observations)
            return LoadedCallContext(
                callID: callID,
                mediaGeneration: call.mediaGeneration,
                segments: segments,
                screenTerms: inventory
            )
        }
    }

    func extractAndPersistLocalRules(callID: Int64, nowMs: Int64) async throws -> [CallVocabularyRuleRow] {
        guard !isSuspended,
              let ctx = try await loadContext(callID: callID),
              !ctx.screenTerms.isEmpty else {
            return []
        }
        let proposals = LocalScreenPhoneticMatcher.match(
            screenTerms: ctx.screenTerms,
            transcriptSegments: ctx.segments
        )
        guard !proposals.isEmpty, !isSuspended else { return [] }
        return try await persistProposals(
            Array(proposals.prefix(CallVocabularySafetyValidator.maximumRulesPerCall)),
            callID: callID,
            expectedGeneration: ctx.mediaGeneration,
            providerID: nil,
            modelID: nil,
            nowMs: nowMs
        )
    }

    func runAuthorizedAIPass(
        callID: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) async {
        defer { activeAITasks[callID] = nil }
        guard !isSuspended, !Task.isCancelled else { return }
        guard let selection = await authorizedSelectionProvider(),
              let router = await routerProvider() else { return }
        guard let ctx = try? await loadContext(callID: callID),
              !ctx.screenTerms.isEmpty else { return }

        guard let prompt = Self.buildBoundedAIPrompt(
            screenTerms: ctx.screenTerms,
            segments: ctx.segments
        ) else { return }

        let request = LLMRequest(
            id: UUID(),
            consumer: .callVocabulary,
            priority: .generatedLabels,
            systemPrompt: Self.aiSystemPrompt,
            userPrompt: prompt,
            maximumOutputTokens: 512,
            timeout: .seconds(20)
        )

        guard !isSuspended, !Task.isCancelled else { return }
        let response: LLMResponse
        do {
            response = try await router.generate(request, expectedSelection: selection)
        } catch {
            return
        }
        guard !isSuspended, !Task.isCancelled else { return }

        let parsed = Self.parseAIProposals(
            from: response.content,
            screenTerms: ctx.screenTerms,
            segments: ctx.segments
        )
        guard !parsed.isEmpty else { return }

        let saved = (try? await persistProposals(
            parsed,
            callID: callID,
            expectedGeneration: ctx.mediaGeneration,
            providerID: response.provenance.providerID,
            modelID: response.provenance.modelID,
            nowMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )) ?? []
        if !saved.isEmpty {
            await onVocabularyUpdated(callID)
        }
    }

    private func persistProposals(
        _ proposals: [CallVocabularyProposal],
        callID: Int64,
        expectedGeneration: Int,
        providerID: String?,
        modelID: String?,
        nowMs: Int64
    ) async throws -> [CallVocabularyRuleRow] {
        guard !isSuspended else { return [] }
        return try await database.pool.write { db in
            guard let call = try CallRow.fetchOne(db, key: callID),
                  call.mediaGeneration == expectedGeneration else {
                return []
            }
            let existingCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM call_vocabulary_rules WHERE callId = ?",
                arguments: [callID]
            ) ?? 0
            var remainingSlots = max(0, CallVocabularySafetyValidator.maximumRulesPerCall - existingCount)
            var written: [CallVocabularyRuleRow] = []

            for proposal in proposals {
                if let existing = try CallVocabularyRuleRow.fetchOne(
                    db,
                    sql: "SELECT * FROM call_vocabulary_rules WHERE callId = ? AND wrongPhrase = ?",
                    arguments: [callID, proposal.wrongPhrase]
                ) {
                    // Never override a rule the user explicitly disabled or manually edited.
                    guard existing.enabled, existing.source != .userManual else { continue }
                    if proposal.confidence > existing.confidence {
                        var updated = existing
                        updated.canonicalTerm = proposal.canonicalTerm
                        updated.source = proposal.source
                        updated.confidence = proposal.confidence
                        updated.screenFrames = max(existing.screenFrames, proposal.screenFrames)
                        updated.providerId = providerID ?? existing.providerId
                        updated.modelId = modelID ?? existing.modelId
                        try updated.update(db)
                        written.append(updated)
                    }
                    continue
                }

                guard remainingSlots > 0 else { break }
                var row = CallVocabularyRuleRow(
                    id: nil,
                    callId: callID,
                    mediaGeneration: expectedGeneration,
                    wrongPhrase: proposal.wrongPhrase,
                    canonicalTerm: proposal.canonicalTerm,
                    source: proposal.source,
                    confidence: proposal.confidence,
                    screenFrames: proposal.screenFrames,
                    enabled: true,
                    promotedGlobal: false,
                    providerId: providerID,
                    modelId: modelID,
                    createdAtMs: nowMs
                )
                try row.insert(db)
                remainingSlots -= 1
                written.append(row)
            }
            return written
        }
    }

    // MARK: - Sanitized <= 4 KB AI Prompt & Strict JSON Parser

    private static let aiSystemPrompt = """
    You extract exact speech-to-text misrecognition pairs from a call transcript using ONLY the verified screen terms list.
    Return ONLY a JSON array of objects: [{"wrong": "exact phrase in transcript", "right": "exact term from screen"}].
    Hard rules:
    1. NEVER rewrite sentences or paraphrase.
    2. "wrong" MUST appear verbatim in the transcript excerpts.
    3. "right" MUST be a term from SCREEN_TERMS (or "<context word from wrong> <SCREEN_TERM>", e.g. {"wrong": "модуль Amnime", "right": "модуль M&A"}).
    4. NEVER output single common Russian or English dictionary words or short words (<6 letters) alone as "wrong".
    5. If no high-confidence misrecognitions exist, return [].
    """

    private static let suspectTriggerSubstrings: [String] = [
        "модул", "проект", "сервис", "модел", "платформ", "тул", "плагин", "агент", "систем",
    ]

    nonisolated static func buildBoundedAIPrompt(
        screenTerms: [CallScreenTermCandidate],
        segments: [String]
    ) -> String? {
        let topTerms = screenTerms.prefix(50).map(\.canonical)
        guard !topTerms.isEmpty else { return nil }

        // Select up to 35 short suspect snippets (lines with Latin tokens or domain head nouns),
        // stripping any emails, URLs, or file paths before building the <= 4 KB prompt.
        var snippets: [String] = []
        var seen = Set<String>()
        for raw in segments {
            let cleaned = sanitizeExcerpt(raw)
            guard cleaned.count >= 6 else { continue }
            let hasLatin = cleaned.unicodeScalars.contains {
                ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
            }
            let lower = cleaned.lowercased()
            let hasTrigger = suspectTriggerSubstrings.contains { lower.contains($0) }
            guard hasLatin || hasTrigger else { continue }
            let clipped = String(cleaned.prefix(110))
            if seen.insert(clipped).inserted {
                snippets.append(clipped)
                if snippets.count >= 35 { break }
            }
        }
        guard !snippets.isEmpty else { return nil }

        var prompt = "SCREEN_TERMS:\n" + topTerms.joined(separator: ", ") + "\n\nTRANSCRIPT_EXCERPTS:\n"
        for item in snippets {
            let line = "- \(item)\n"
            if prompt.utf8.count + line.utf8.count > 3_900 { break }
            prompt += line
        }
        return prompt
    }

    private nonisolated static func sanitizeExcerpt(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .filter { token in
                !token.contains("/") && !token.contains("@") && !token.contains("://") && !token.hasPrefix("~")
            }
            .joined(separator: " ")
    }

    nonisolated static func parseAIProposals(
        from rawContent: String,
        screenTerms: [CallScreenTermCandidate],
        segments: [String]
    ) -> [CallVocabularyProposal] {
        struct RawPair: Decodable {
            let wrong: String
            let right: String
        }
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let startIdx = trimmed.firstIndex(of: "["),
              let endIdx = trimmed.lastIndex(of: "]"),
              startIdx <= endIdx else {
            return []
        }
        let jsonSlice = String(trimmed[startIdx...endIdx])
        guard let data = jsonSlice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([RawPair].self, from: data) else {
            return []
        }

        let fullTranscript = segments.joined(separator: "\n")
        let framesByLowerTerm = Dictionary(
            screenTerms.map { ($0.canonical.lowercased(), $0.captureCount) },
            uniquingKeysWith: max
        )

        var out: [CallVocabularyProposal] = []
        var seenWrong = Set<String>()
        for pair in decoded {
            let lowWrong = pair.wrong.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard seenWrong.insert(lowWrong).inserted else { continue }
            guard CallVocabularySafetyValidator.isValid(
                wrongPhrase: pair.wrong,
                canonicalTerm: pair.right,
                screenTerms: screenTerms,
                transcriptText: fullTranscript
            ) else { continue }

            let frames = framesByLowerTerm[pair.right.lowercased()] ?? 1
            out.append(CallVocabularyProposal(
                wrongPhrase: pair.wrong.trimmingCharacters(in: .whitespacesAndNewlines),
                canonicalTerm: pair.right.trimmingCharacters(in: .whitespacesAndNewlines),
                source: .aiAssisted,
                confidence: 0.90,
                screenFrames: frames
            ))
            if out.count >= CallVocabularySafetyValidator.maximumRulesPerCall { break }
        }
        return out
    }
}
