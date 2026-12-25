import Foundation

enum TaskStatus: String, Sendable {
    case pending
    case running
    case done
    case skipped
    case failed
}

struct PlannedTask: Identifiable, Sendable {
    let id: Int
    let text: String
    var status: TaskStatus = .pending
}

/// Lightweight local task-queue planner that splits compound multi-task commands
/// into standalone sequential sub-tasks using local Qwen (LM Studio).
enum TaskPlanner {
    private static let maxSteps = 6
    private static let requestTimeout: TimeInterval = 6.0

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = max(requestTimeout, min(ModelConfig.shared.timeoutSeconds, 15.0))
        config.timeoutIntervalForResource = max(requestTimeout, min(ModelConfig.shared.timeoutSeconds, 15.0))
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let actionVerbs: Set<String> = [
        "open", "launch", "start", "switch", "focus", "close", "quit",
        "search", "google", "find", "set", "create", "make", "add",
        "remind", "schedule", "message", "send", "dm", "text", "email",
        "reply", "write", "post", "tweet", "compose", "play", "pause",
        "watch", "scroll", "binge", "mute", "unmute", "turn", "toggle",
        "connect", "disconnect", "download", "save", "copy", "check"
    ]

    private static let singleAppFastBypassRegexes: [NSRegularExpression] = [
        // "open YouTube and search X"
        #"^(?:please\s+)?(?:open|launch|go\s+to|visit)\s+[a-z0-9\.\-\s]{1,24}\s+and\s+(?:search|google|look\s+up)\b"#,
        // "open X and write a tweet saying ..."
        #"^(?:please\s+)?(?:open|launch|go\s+to|visit)\s+[a-z0-9\.\-\s]{1,24}\s+and\s+(?:write|post|tweet|compose)\b"#,
        // "open Instagram Reels and scroll 5 reels" / "open YouTube Shorts and watch 10 shorts"
        #"^(?:please\s+)?(?:open|launch|go\s+to|visit)\s+[a-z0-9\.\-\s]{1,30}(?:shorts?|reels?|tiktoks?)\s+and\s+(?:scroll|watch|binge)\b"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let sequencingCueRegex = try? NSRegularExpression(
        pattern: #"\b(?:and\s+then|then\s+|after\s+that|also\s+|next,\s*)"#,
        options: [.caseInsensitive]
    )

    private static let openAndScrollRegex = try? NSRegularExpression(
        pattern: #"^(?:please\s+)?((?:open|launch|go\s+to|visit|navigate\s+to)\s+.+?)\s+(?:and\s+then|and|then)\s+((?:keep\s+)?scroll(?:ing)?\b.+)$"#,
        options: [.caseInsensitive]
    )

    /// 0ms deterministic splitter for simple "open <site/app> and scroll ..." commands
    /// (excluding Shorts/Reels/TikTok which stay together for watch_shorts).
    static func splitOpenAndScroll(_ transcript: String) -> [String]? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.range(of: #"\b(?:shorts?|reels?|tiktoks?)\b"#, options: .regularExpression) == nil else {
            return nil
        }
        guard let regex = openAndScrollRegex else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              match.numberOfRanges >= 3,
              let r1 = Range(match.range(at: 1), in: trimmed),
              let r2 = Range(match.range(at: 2), in: trimmed) else {
            return nil
        }
        let step1 = String(trimmed[r1]).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
        let step2 = String(trimmed[r2]).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
        guard !step1.isEmpty, !step2.isEmpty else { return nil }
        // Don't split if step 2 has yet another chained verb (let Qwen planner handle 3+ step chains).
        let step2Lower = step2.lowercased()
        if step2Lower.range(of: #"\b(?:and|then)\s+(?:open|click|tap|type|write|send|dm|message|search|set|create|post|tweet)\b"#, options: .regularExpression) != nil {
            return nil
        }
        return [step1, step2]
    }

    /// 0ms heuristic: returns false for single commands and single-app fast paths,
    /// true only when the transcript likely contains 2+ independent tasks.
    static func mightBeMultiTask(_ transcript: String) -> Bool {
        if splitOpenAndScroll(transcript) != nil {
            return true
        }
        let lower = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !lower.isEmpty else { return false }

        let words = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard words.count >= 6 else { return false }

        let nsRange = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        let hasSequencingCue = sequencingCueRegex?.firstMatch(in: lower, options: [], range: nsRange) != nil
        let hasComma = lower.contains(",")

        // Fast bypass for single-app patterns when there are no sequencing cues or commas.
        if !hasSequencingCue && !hasComma {
            for regex in singleAppFastBypassRegexes {
                if regex.firstMatch(in: lower, options: [], range: nsRange) != nil {
                    return false
                }
            }
        }

        if hasSequencingCue {
            return true
        }

        // Count distinct action-verb clauses separated by commas, semicolons, or "and".
        let normalized = lower
            .replacingOccurrences(of: #"\s*[,;]\s*"#, with: "|", options: .regularExpression)
            .replacingOccurrences(of: #"\s+and\s+"#, with: "|", options: .regularExpression)
        let clauses = normalized
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard clauses.count >= 2 else { return false }
        let actionClauseCount = clauses.filter { clause in
            guard let firstWord = clause
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .first(where: { !$0.isEmpty }) else {
                return false
            }
            return actionVerbs.contains(firstWord)
        }.count

        return actionClauseCount >= 2
    }

    /// Formats a single compact HUD line for persistentBanner (truncating long step text to ~38 chars).
    static func formatCompactBanner(index: Int, total: Int, stepText: String) -> String {
        let clean = stepText.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxLen = 38
        let display: String
        if clean.count > maxLen {
            let end = clean.index(clean.startIndex, offsetBy: maxLen - 1)
            display = String(clean[..<end]).trimmingCharacters(in: .whitespaces) + "…"
        } else {
            display = clean
        }
        return "Task \(index)/\(total): \(display)"
    }

    /// Splits a multi-task command into a JSON array of standalone executable step strings via local Qwen.
    /// Falls back cleanly to [transcript] on any timeout, error, invalid JSON, or single-item output.
    static func planTasks(from transcript: String) async -> [String] {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let pair = splitOpenAndScroll(trimmed) {
            return pair
        }

        let modelID = await resolveLocalModelID()
        let systemPrompt = """
        Split the user's macOS voice command into a strict JSON array of standalone, sequential executable task strings (max 6 items).
        Rules:
        - Preserve EVERY exact app name, URL, person name, time, date, number, and message text verbatim.
        - Make each item completely self-contained so it can run on its own.
        - Bloom has single-call native tools for: timers/alarms/reminders/calendar (manage_schedule), volume/brightness/Dark Mode/DND/wallpaper/battery (system_control), window splitting/tiling (manage_window), file ops/search/organize/zip/PDF (file_ops), and screenshots/OCR/clipboard/tabs (capture_and_clipboard).
        - NEVER decompose a single native tool action into GUI clicks (e.g. NEVER split "set a timer" into "open Clock -> click Timer tab -> set minutes -> label timer", or "set volume" into "open System Settings -> click Sound"). Keep each high-level action as ONE task (e.g. ["Set a 3-minute timer labeled tea", "Set volume to 40%"]).
        - Keep single-app workflows together (do NOT split "open YouTube Shorts and scroll 5 shorts", "open YouTube and watch 10 Shorts/shots", or "open YouTube and search X"). For Shorts/Reels/TikTok commands (including speech variants like "youtube shots"), prefer opening https://www.youtube.com/shorts (or https://www.instagram.com/reels/) directly instead of the plain homepage.
        - For multi-terminal or CLI workflows (e.g. "open two terminal tabs: name one logs and tail /tmp/bloom.log, and name the second status and run git status"), split each named tab into its own standalone step.
        - Output ONLY a valid JSON array of strings, nothing else. /no_think
        """

        let payload: [String: Any] = [
            "model": modelID,
            "temperature": 0.0,
            "max_tokens": 256,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": trimmed]
            ]
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return [trimmed]
        }

        var request = URLRequest(url: ModelConfig.shared.completionsURL)
        request.httpMethod = "POST"
        ModelConfig.shared.applyHeaders(to: &request)
        request.timeoutInterval = max(requestTimeout, min(ModelConfig.shared.timeoutSeconds, 15.0))
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                print("[TaskQueue] Planner HTTP/JSON invalid — falling back to single task")
                return [trimmed]
            }

            let parsed = parseTaskArray(from: content)
            guard parsed.count >= 2 else {
                return [trimmed]
            }
            return Array(parsed.prefix(maxSteps))
        } catch {
            print("[TaskQueue] Planner unreachable (\(error.localizedDescription)) — falling back to single task")
            return [trimmed]
        }
    }

    private static func resolveLocalModelID() async -> String {
        if let explicit = ModelConfig.shared.model, !explicit.isEmpty {
            return explicit
        }
        var req = URLRequest(url: ModelConfig.shared.modelsURL)
        ModelConfig.shared.applyHeaders(to: &req)
        req.timeoutInterval = 1.5
        if let (data, resp) = try? await session.data(for: req),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["data"] as? [[String: Any]] {
            let ids = list.compactMap { $0["id"] as? String }
            if let best = ModelConfig.pickBestModelID(from: ids) {
                return best
            }
        }
        return ModelConfig.defaultFallbackModelID
    }

    private static func parseTaskArray(from raw: String) -> [String] {
        var cleaned = raw.replacingOccurrences(
            of: #"<think>[\s\S]*?</think>"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned
            .replacingOccurrences(of: "```json", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let start = cleaned.firstIndex(of: "["),
           let end = cleaned.lastIndex(of: "]"),
           start <= end {
            cleaned = String(cleaned[start...end])
        }

        guard let data = cleaned.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }

        return arr
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
