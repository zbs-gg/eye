import Darwin
import Foundation
import os

/// Exact, word-boundary-gated, reversible normalizer for Call transcripts.
///
/// Design invariants (anti-Handy-Levenshtein guarantee):
/// 1. ZERO fuzzy / edit-distance matching: short acronyms (`MCP`, `API`, `RAG`) can never
///    corrupt ordinary Russian or English words of similar length.
/// 2. Read-time only: raw `call_transcript_segments` in SQLite remain 100% immutable evidence;
///    normalization runs during `CallConversationSnapshot` assembly (UI, Markdown/TXT export, MCP turns),
///    so existing recorded calls benefit immediately and rules are always reversible.
enum CallTranscriptNormalizer {
    static let customVocabularyDefaultsKey = "zbseye.calls.customExactVocabulary"

    private struct RegexRule: @unchecked Sendable {
        let hintUTF8: [[UInt8]]
        let regex: NSRegularExpression
        let transform: @Sendable (NSTextCheckingResult, NSString) -> String
    }

    struct CompiledCustomRule: @unchecked Sendable {
        let needleUTF8: [UInt8]
        let regex: NSRegularExpression
        let template: String
    }

    private struct CachedCustomVocabulary: @unchecked Sendable {
        let source: [String: String]
        let rules: [CompiledCustomRule]
    }

    private static let customCache = OSAllocatedUnfairLock<CachedCustomVocabulary?>(initialState: nil)

    private static let subtitleWatermarkUTF8: [[UInt8]] = [
        "продолжение следует",
        "редактор субтитров",
        "субтитры сделал",
        "субтитры создавал",
        "спасибо за просмотр",
        "подписывайтесь на канал",
    ].map { Array($0.utf8) }

    private static let mspUTF8: [UInt8] = Array("мсп".utf8)

    /// Single-token foreign-language or function-word Whisper silence glitches that never constitute
    /// a meaningful standalone utterance in a conversation turn.
    private static let standaloneHistoricalGlitches: Set<String> = [
        "the",
        "you",
        "uh",
        "um",
        "gracias",
        "obrigado",
        "finanze",
        "individuels",
        "βέβαια",
        "jeg lægger",
    ]

    /// Unambiguous AI / developer-tooling markers that justify `МСП -> MCP` anywhere in the same turn.
    /// Generic business roots (`клиент`, `подключ`, `домашк`) are deliberately excluded here so
    /// B2B sentences like "Мы подключили новых клиентов из сегмента МСП" are never corrupted.
    private static let mcpContextRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(claude|клод|кодекс|codex|antigravity|антигравит|opencode|опенкод|gemini|гемин|агент|протокол|тул|llm|рэдди|ready)"#
    )

    /// Direct adjacency patterns (`МСП сервер`, `МСП-клиент`, `сервер МСП`) where `сервер`/`клиент`
    /// unambiguously modifies `MCP` rather than small-and-medium business (`сегмент МСП`).
    private static let mcpAdjacentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}])(?:мсп[-\s]+(?:сервер|клиент|тул|протокол|рэдди|ready)[\p{L}]*|(?:сервер|клиент)[\p{L}]*\s+мсп)(?![\p{L}\p{N}])"#
    )

    private static let mcpTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}])мсп(?![\p{L}\p{N}])"#
    )

    private static let builtInRules: [RegexRule] = {
        var rules: [RegexRule] = []

        func add(
            hints: [String],
            _ pattern: String,
            _ transform: @escaping @Sendable (NSTextCheckingResult, NSString) -> String
        ) {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let encodedHints = hints.map {
                    Array($0.precomposedStringWithCanonicalMapping.lowercased().utf8)
                }
                rules.append(RegexRule(hintUTF8: encodedHints, regex: regex, transform: transform))
            }
        }

        // 1. вайп-код* / вайп код* / вайпкод* -> вайбкод*
        add(
            hints: ["вайп"],
            #"(?i)(?<![\p{L}\p{N}])(в)айп[-\s]?код(ить|ишь|им|ит|ят|ил|или|инг[\p{L}]*|женн[\p{L}]*|ер[\p{L}]*|а|у|ом|е)?(?![\p{L}\p{N}])"#
        ) { match, ns in
            let first = ns.substring(with: match.range(at: 1))
            let suffix = match.range(at: 2).location != NSNotFound ? ns.substring(with: match.range(at: 2)) : ""
            let prefix = first == first.uppercased() ? "Вайбкод" : "вайбкод"
            return prefix + suffix
        }

        // 2. аж темелькой -> HTML-кой
        add(
            hints: ["темельк"],
            #"(?i)(?<![\p{L}\p{N}])аж\s+темельк(ой|а|у|и|е)(?![\p{L}\p{N}])"#
        ) { match, ns in
            let ending = ns.substring(with: match.range(at: 1)).lowercased()
            return "HTML-к" + ending
        }

        // 3. CyberED phonetic misrecognitions
        add(
            hints: ["cyber", "сайбер", "кибер"],
            #"(?i)(?<![\p{L}\p{N}])(?:cyber\s*eddie|cyberedge|сайберуса|сайбер\s*эд|кибер\s*эд)(?![\p{L}\p{N}])"#
        ) { _, _ in
            "CyberED"
        }

        // 4. Sputnik AI
        add(
            hints: ["спутник"],
            #"(?i)(?<![\p{L}\p{N}])спутник\s+а[ий](?![\p{L}\p{N}])"#
        ) { _, _ in
            "Sputnik AI"
        }

        // 5. промт* -> промпт* (preserving case and Russian inflections / compound hyphen)
        add(
            hints: ["промт"],
            #"(?i)(?<![\p{L}\p{N}])(п)ромт(ы|а|у|ом|е|ов|ам|ами|ах|ить|ил|или|инг[\p{L}]*)?(?![\p{L}\p{N}])"#
        ) { match, ns in
            let first = ns.substring(with: match.range(at: 1))
            let suffix = match.range(at: 2).location != NSNotFound ? ns.substring(with: match.range(at: 2)) : ""
            let prefix = first == first.uppercased() ? "Промпт" : "промпт"
            return prefix + suffix
        }

        // 6. Claude Code / Claude.ru
        add(
            hints: ["клод", "клауд", "кодкод"],
            #"(?i)(?<![\p{L}\p{N}])(?:(?:клод|клауд)\s+код(?:а|у|ом|е)?|кодкод(?:а|у|ом|е)?)(?![\p{L}\p{N}])"#
        ) { _, _ in
            "Claude Code"
        }
        add(
            hints: ["клаудру"],
            #"(?i)(?<![\p{L}\p{N}])клаудру(?![\p{L}\p{N}])"#
        ) { _, _ in
            "Claude.ru"
        }

        // 7. Gemini (гемини / гемине -> Gemini)
        add(
            hints: ["гемин"],
            #"(?i)(?<![\p{L}\p{N}])гемин[ие](?![\p{L}\p{N}])"#
        ) { _, _ in
            "Gemini"
        }

        // 8. Antigravity (антигравити / антигравите -> Antigravity)
        add(
            hints: ["антигравит"],
            #"(?i)(?<![\p{L}\p{N}])антигравит[ие](?![\p{L}\p{N}])"#
        ) { _, _ in
            "Antigravity"
        }

        // 9. OpenCode (опенкод* -> OpenCode)
        add(
            hints: ["опен"],
            #"(?i)(?<![\p{L}\p{N}])опен\s*код(?:а|у|ом|е)?(?![\p{L}\p{N}])"#
        ) { _, _ in
            "OpenCode"
        }

        // 10. Krisp (криспом / криспе / криспа / криспу)
        add(
            hints: ["крисп"],
            #"(?i)(?<![\p{L}\p{N}])крисп(ом|а|у|е)(?![\p{L}\p{N}])"#
        ) { match, ns in
            let ending = ns.substring(with: match.range(at: 1)).lowercased()
            return "Krisp-" + ending
        }

        return rules
    }()

    static func activeCustomVocabulary(defaults: UserDefaults = .standard) -> [String: String]? {
        guard let map = defaults.dictionary(forKey: customVocabularyDefaultsKey) as? [String: String],
              !map.isEmpty else {
            return nil
        }
        return map
    }

    static func compiledCustomRules(for customExactVocabulary: [String: String]?) -> [CompiledCustomRule] {
        guard let customMap = customExactVocabulary, !customMap.isEmpty else {
            return []
        }
        if let cached = customCache.withLock({ $0 }), cached.source == customMap {
            return cached.rules
        }
        // Apply longer keys first so multi-word exact phrases win cleanly over single words.
        var compiled: [CompiledCustomRule] = []
        compiled.reserveCapacity(customMap.count)
        for (wrong, right) in customMap.sorted(by: { $0.key.count > $1.key.count }) {
            let needle = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
            guard needle.count >= 2 else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: needle)
            guard let regex = try? NSRegularExpression(
                pattern: "(?i)(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
            ) else { continue }
            let template = NSRegularExpression.escapedTemplate(for: right)
            let utf8 = Array(needle.precomposedStringWithCanonicalMapping.lowercased().utf8)
            compiled.append(CompiledCustomRule(needleUTF8: utf8, regex: regex, template: template))
        }
        let snapshot = CachedCustomVocabulary(source: customMap, rules: compiled)
        customCache.withLock { $0 = snapshot }
        return snapshot.rules
    }

    static func isStandaloneHistoricalPhantom(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        // Fast O(1) bound: watermarks are <= 48 chars (<= 96 UTF-8 bytes) and standalone glitches <= 16 chars.
        let utf8Count = trimmed.utf8.count
        guard utf8Count <= 96 else { return false }
        let lowered = trimmed.lowercased()
        let loweredBytes = makeLoweredUTF8(fromLowered: lowered)
        let matchesWatermark = loweredBytes.withUnsafeBufferPointer { buf in
            subtitleWatermarkUTF8.contains { utf8Contains(buf, $0) }
        }
        if matchesWatermark, lowered.count <= 48 {
            return true
        }
        guard utf8Count <= 28 else { return false }
        let stripped = stripPunctuation(lowered)
        guard !stripped.isEmpty else { return true }
        return standaloneHistoricalGlitches.contains(stripped)
    }

    static func normalize(
        _ text: String,
        customExactVocabulary: [String: String]? = nil
    ) -> String {
        let map = customExactVocabulary ?? activeCustomVocabulary()
        return normalize(text, compiledCustomRules: compiledCustomRules(for: map))
    }

    static func normalize(
        _ text: String,
        compiledCustomRules: [CompiledCustomRule]
    ) -> String {
        guard !text.isEmpty else { return text }
        var current = text
        var loweredUTF8 = makeLoweredUTF8(current)

        for rule in builtInRules {
            let hit = loweredUTF8.withUnsafeBufferPointer { buf in
                rule.hintUTF8.contains { utf8Contains(buf, $0) }
            }
            guard hit else { continue }
            let updated = apply(rule: rule, to: current)
            if updated != current {
                current = updated
                loweredUTF8 = makeLoweredUTF8(current)
            }
        }

        // Contextual МСП -> MCP only when unambiguous AI/dev context or direct МСП+сервер/клиент adjacency is present.
        let hasMSP = loweredUTF8.withUnsafeBufferPointer { utf8Contains($0, mspUTF8) }
        if let mcpTokenRegex, hasMSP {
            let nsLen = (current as NSString).length
            let fullRange = NSRange(location: 0, length: nsLen)
            let hasDirectAdjacency = mcpAdjacentRegex?.firstMatch(in: current, options: [], range: fullRange) != nil
            let hasUnambiguousContext = mcpContextRegex?.firstMatch(in: current, options: [], range: fullRange) != nil
            if hasDirectAdjacency || hasUnambiguousContext {
                let updated = mcpTokenRegex.stringByReplacingMatches(
                    in: current,
                    options: [],
                    range: fullRange,
                    withTemplate: "MCP"
                )
                if updated != current {
                    current = updated
                    loweredUTF8 = makeLoweredUTF8(current)
                }
            }
        }

        for rule in compiledCustomRules {
            let hit = loweredUTF8.withUnsafeBufferPointer { utf8Contains($0, rule.needleUTF8) }
            guard hit else { continue }
            let range = NSRange(location: 0, length: (current as NSString).length)
            let updated = rule.regex.stringByReplacingMatches(
                in: current,
                options: [],
                range: range,
                withTemplate: rule.template
            )
            if updated != current {
                current = updated
                loweredUTF8 = makeLoweredUTF8(current)
            }
        }

        return current
    }

    static func stripPunctuation(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let scalars = text.unicodeScalars.filter { allowed.contains($0) || $0 == "-" }
        return String(String.UnicodeScalarView(scalars))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func makeLoweredUTF8(_ s: String) -> [UInt8] {
        makeLoweredUTF8(fromLowered: s.lowercased())
    }

    private static func makeLoweredUTF8(fromLowered lowered: String) -> [UInt8] {
        let bytes = Array(lowered.utf8)
        let hasCombining = bytes.withUnsafeBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress, buf.count > 0 else { return false }
            return Darwin.memchr(base, 0xCC, buf.count) != nil
                || Darwin.memchr(base, 0xCD, buf.count) != nil
        }
        if hasCombining {
            return Array(lowered.precomposedStringWithCanonicalMapping.utf8)
        }
        return bytes
    }

    @inline(__always)
    private static func utf8Contains(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count, let hBase = haystack.baseAddress else {
            return false
        }
        return needle.withUnsafeBytes { nRaw in
            guard let nBase = nRaw.baseAddress else { return false }
            return Darwin.memmem(hBase, haystack.count, nBase, needle.count) != nil
        }
    }

    private static func apply(rule: RegexRule, to input: String) -> String {
        let ns = input as NSString
        let matches = rule.regex.matches(in: input, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            let replacement = rule.transform(match, ns)
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }
}
