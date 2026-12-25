import Foundation

enum TranscriptCleanResult: Sendable {
    case cancelled
    case directDictation(String)
    case cleaned(String)
}

/// Wispr-style transcript cleanup: 0ms instant-cancel, zero-overhead bypass on clean commands,
/// and Local Qwen text-only self-correction / dictation wrapper stripping (0 Gemini RPM).
enum TranscriptCleaner {
    private static let cancelPhrases: [String] = [
        "scratch all of that",
        "never mind",
        "cancel that",
        "forget it",
        "forget that"
    ]

    private static let dictationPrefixes: [String] = [
        "can you write here",
        "write down",
        "write here",
        "type here",
        "dictate"
    ]

    private static let correctionSubstrings: [String] = [
        "no no",
        "wait no",
        "actually",
        "i mean",
        "scratch that",
        "change that",
        "sorry,",
        "rather",
        "not that"
    ]

    private static let fillerRegex = try? NSRegularExpression(
        pattern: #"\b(?:uh|um)\b"#,
        options: [.caseInsensitive]
    )

    private static let cleanerSystemPrompt = """
    You clean raw voice transcripts for a macOS assistant.
    Rules:
    - Apply self-corrections strictly: keep ONLY the final intended wording (e.g. "open Chrome, no no no, open Safari" -> "open Safari", "tell him X, wait no, Y" -> "tell him Y").
    - Remove filler words ("uh", "um") and stutters.
    - Preserve Hinglish, casual wording, spelling of names, and exact message tone verbatim.
    - If the transcript starts with a dictation wrapper ("write here", "can you write here", "type here", "dictate", "write down"), strip the wrapper and return ONLY the text to type.
    - Output ONLY the cleaned text with no quotes, no explanation, and no extra punctuation. /no_think
    """

    static func clean(_ raw: String, localBrain: LocalBrain, useLocalLLM: Bool = true) async -> TranscriptCleanResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .cleaned("") }

        // 1. 0ms Instant Cancel (0 LLM calls).
        if isInstantCancel(trimmed) {
            print("[Cleaner] Raw: \"\(trimmed)\" -> CANCELLED")
            return .cancelled
        }

        let lower = trimmed.lowercased()
        let matchedPrefix = dictationPrefixes.first { prefix in
            lower == prefix || lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + ",") || lower.hasPrefix(prefix + ":")
        }
        let isDictation = matchedPrefix != nil
        let hasCorrectionOrFiller = containsCorrectionOrFiller(lower)

        // 2. Clean commands bypass LLM cleanup with 0ms overhead.
        guard isDictation || hasCorrectionOrFiller else {
            return .cleaned(trimmed)
        }

        // 3. Local Qwen text-only cleanup (skipped when useLocalLLM is false, e.g. Full API + MCP mode).
        let llmResult: String? = useLocalLLM
            ? await localBrain.runTextOnlyCompletion(
                systemPrompt: cleanerSystemPrompt,
                userPrompt: trimmed,
                timeout: 6.0
            )
            : nil

        var cleanedText: String
        if let llmResult {
            cleanedText = stripWrappingQuotes(llmResult.trimmingCharacters(in: .whitespacesAndNewlines))
            if cleanedText.isEmpty {
                cleanedText = fallbackClean(trimmed, matchedPrefix: matchedPrefix)
            }
        } else {
            cleanedText = fallbackClean(trimmed, matchedPrefix: matchedPrefix)
        }

        // Ensure any leftover dictation wrapper is stripped cleanly if LLM echoed it.
        if let prefix = matchedPrefix {
            cleanedText = stripLeadingPrefix(prefix, from: cleanedText)
        }

        print("[Cleaner] Raw: \"\(trimmed)\" -> Clean: \"\(cleanedText)\"")

        if isDictation {
            return .directDictation(cleanedText)
        }
        return .cleaned(cleanedText)
    }

    private static func isInstantCancel(_ raw: String) -> Bool {
        let stripped = raw
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        for phrase in cancelPhrases {
            if stripped == phrase || stripped.hasSuffix(" " + phrase) {
                return true
            }
        }
        return false
    }

    private static func containsCorrectionOrFiller(_ lower: String) -> Bool {
        if correctionSubstrings.contains(where: { lower.contains($0) }) {
            return true
        }
        if let fillerRegex {
            let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
            if fillerRegex.firstMatch(in: lower, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    private static func fallbackClean(_ raw: String, matchedPrefix: String?) -> String {
        if let prefix = matchedPrefix {
            return stripLeadingPrefix(prefix, from: raw)
        }
        return raw
    }

    private static func stripLeadingPrefix(_ prefix: String, from text: String) -> String {
        let lower = text.lowercased()
        guard lower == prefix || lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + ",") || lower.hasPrefix(prefix + ":") else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let remainder = text.dropFirst(prefix.count)
        return remainder
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:;-")))
    }

    private static func stripWrappingQuotes(_ text: String) -> String {
        if text.count >= 2,
           ((text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'"))) {
            return String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}
