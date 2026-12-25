import Foundation

enum FastCommand: Equatable, Sendable {
    case scroll(direction: String, amount: Int, durationSeconds: Double, speed: String?)
    case pressKey(key: String, modifiers: [String]?)
    case appleScript(script: String, label: String)
    case mediaPlayPause
    case mediaSeek(seconds: Int)
    case quitApp(name: String)
    case deleteReminder(title: String)
    case completeReminder(title: String)
    case createAutomation(title: String, prompt: String, triggerType: AutomationTriggerType, schedule: String)
    case switchMode(ExecutionMode)
    case repeatLast

    var summary: String {
        switch self {
        case .scroll(let direction, let amount, let duration, let speed):
            if duration > 0.05 {
                let spd = speed ?? "auto"
                return "scroll(\(direction), \(String(format: "%.0f", duration))s, \(spd))"
            }
            return "scroll(\(direction), \(amount))"
        case .pressKey(let key, let modifiers):
            if let modifiers, !modifiers.isEmpty {
                return "press_key(\"\(key)\", \(modifiers))"
            }
            return "press_key(\"\(key)\")"
        case .appleScript(_, let label):
            return "applescript(\(label))"
        case .mediaPlayPause:
            return "media_play_pause"
        case .mediaSeek(let seconds):
            return "media_seek(\(seconds >= 0 ? "+\(seconds)" : "\(seconds)")s)"
        case .quitApp(let name):
            return "quit_app(\"\(name)\")"
        case .deleteReminder(let title):
            return "manage_schedule(delete_reminder, \"\(title)\")"
        case .completeReminder(let title):
            return "manage_schedule(complete_reminder, \"\(title)\")"
        case .createAutomation(let title, _, _, let schedule):
            return "manage_automations(create, \"\(title)\", \(schedule))"
        case .switchMode(let mode):
            return "mode(\(mode.displayName))"
        case .repeatLast:
            return "repeat_last"
        }
    }

    var isReplayable: Bool {
        switch self {
        case .switchMode, .repeatLast, .createAutomation:
            return false
        default:
            return true
        }
    }
}

/// 0ms regex grammar for instant local commands with zero LLM calls.
enum FastCommandParser {
    private struct Rule {
        let regex: NSRegularExpression
        let command: FastCommand
    }

    private static let forwardSeekRegex = try? NSRegularExpression(
        pattern: #"^(?:skip(?:\s+(?:ahead|forward|the\s+video|video))?|fast\s+forward(?:\s+(?:the\s+video|video))?|go\s+forward|jump\s+forward)(?:\s+(?:by|ahead|forward))?(?:\s+(\d+)(?:\s*(?:s|sec|secs|second|seconds))?)?$"#,
        options: [.caseInsensitive]
    )

    private static let rewindSeekWithOptionalSecondsRegex = try? NSRegularExpression(
        pattern: #"^(?:rewind(?:\s+(?:the\s+video|video))?|skip\s+back(?:ward)?(?:\s+(?:the\s+video|video))?|jump\s+back(?:ward)?(?:\s+(?:the\s+video|video))?)(?:\s+(?:by|back|backward))?(?:\s+(\d+)(?:\s*(?:s|sec|secs|second|seconds))?)?$"#,
        options: [.caseInsensitive]
    )

    // "go back" without a duration stays browser Back (Cmd+[); only match seek when seconds are given.
    private static let goBackSeekRegex = try? NSRegularExpression(
        pattern: #"^go\s+back(?:\s+(?:the\s+video|video))?(?:\s+by)?\s+(\d+)(?:\s*(?:s|sec|secs|second|seconds))$"#,
        options: [.caseInsensitive]
    )

    private static let spokenNumbers: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
        "twenty five": 25, "twenty-five": 25, "thirty": 30
    ]

    private static let timedScrollRegex = try? NSRegularExpression(
        pattern: #"^(?:keep\s+scrolling|scroll)(?:\s+.+?)?\s+for\s+(\d+|twenty[\s-]five|thirty|twenty|nineteen|eighteen|seventeen|sixteen|fifteen|fourteen|thirteen|twelve|eleven|ten|nine|eight|seven|six|five|four|three|two|one)\s*(?:s|sec|secs|second|seconds)(?:\s+.+)?$"#,
        options: [.caseInsensitive]
    )

    private static let scrollForWhileRegex = try? NSRegularExpression(
        pattern: #"^(?:keep\s+scrolling|scroll)(?:\s+.+?)?\s+for\s+a\s+while(?:\s+.+)?$"#,
        options: [.caseInsensitive]
    )

    private static let keepScrollingRegex = try? NSRegularExpression(
        pattern: #"^keep\s+scrolling(?:\s+(up|down))?(?:\s+(?:on\s+(?:his|her|their|my|the|this)\s+(?:profile|page|feed|screen|site|tab|timeline|posts?|reel|reels|videos?)|the\s+(?:profile|page|feed|timeline)|this\s+(?:profile|page|feed|timeline)|slowly|smoothly|continuously|down|up))*(?:\s+(?:so(?:\s+that)?|to)\s+.+)?$"#,
        options: [.caseInsensitive]
    )

    private static let compoundAfterScrollRegex = try? NSRegularExpression(
        pattern: #"\b(?:and|then|after\s+that)\s+(?:open|launch|click|tap|type|write|send|dm|message|search|google|go|close|switch|play|pause|press|select|watch|create|set|comment|like|post)\b"#,
        options: [.caseInsensitive]
    )

    private static let closeAppRegex = try? NSRegularExpression(
        pattern: #"^(?:close|quit|exit|shut\s+down)\s+(?:the\s+|app\s+)?([a-z0-9][a-z0-9\s\.\-]{0,30})$"#,
        options: [.caseInsensitive]
    )

    private static let rules: [Rule] = {
        let specs: [(String, FastCommand)] = [
            // Execution mode switching
            (#"^(?:switch(?:\s+back)?\s+to\s+|turn\s+on\s+|enter\s+|enable\s+|use\s+)?drive(?:\s+mode)?$"#, .switchMode(.drive)),
            (#"^(?:switch(?:\s+back)?\s+to\s+|turn\s+on\s+|enter\s+|enable\s+|use\s+)?background\s+mode$"#, .switchMode(.background)),
            (#"^(?:switch(?:\s+back)?\s+to\s+|turn\s+on\s+|enter\s+|enable\s+|use\s+)?guide(?:\s+mode)?$"#, .switchMode(.guide)),
            (#"^(?:switch(?:\s+back)?\s+to\s+|turn\s+on\s+|enter\s+|enable\s+|use\s+)?dry[\s-]run(?:\s+mode)?$"#, .switchMode(.dryRun)),

            // Replay last fast command
            (#"^(?:again|more|do\s+(?:that|it)\s+again|one\s+more\s+time|repeat)$"#, .repeatLast),

            // Navigation & scrolling
            (#"^scroll\s+to\s+(?:the\s+)?top|go\s+to\s+(?:the\s+)?top|back\s+to\s+(?:the\s+)?top$"#, .pressKey(key: "up", modifiers: ["cmd"])),
            (#"^scroll\s+to\s+(?:the\s+)?bottom|go\s+to\s+(?:the\s+)?bottom$"#, .pressKey(key: "down", modifiers: ["cmd"])),
            (#"^scroll\s+down(?:\s+(?:a\s+lot|way\s+down))$"#, .scroll(direction: "down", amount: 12, durationSeconds: 0.30, speed: nil)),
            (#"^scroll\s+up(?:\s+(?:a\s+lot|way\s+up))$"#, .scroll(direction: "up", amount: 12, durationSeconds: 0.30, speed: nil)),
            (#"^scroll(?:\s+down(?:\s+(?:a\s+bit|a\s+little|more))?)?$"#, .scroll(direction: "down", amount: 6, durationSeconds: 0.22, speed: nil)),
            (#"^scroll\s+up(?:\s+(?:a\s+bit|a\s+little|more))?$"#, .scroll(direction: "up", amount: 6, durationSeconds: 0.22, speed: nil)),

            // Tabs
            (#"^(?:(?:switch|go)\s+to\s+(?:the\s+)?)?next\s+tab$"#, .pressKey(key: "]", modifiers: ["cmd", "shift"])),
            (#"^(?:(?:switch|go)\s+to\s+(?:the\s+)?)?(?:previous|prev|last)\s+tab$"#, .pressKey(key: "[", modifiers: ["cmd", "shift"])),
            (#"^close\s+(?:(?:this|the|current)\s+)?tab$"#, .pressKey(key: "w", modifiers: ["cmd"])),
            (#"^(?:(?:open|create)\s+(?:a\s+)?)?new\s+tab$"#, .pressKey(key: "t", modifiers: ["cmd"])),

            // Browser history & zoom
            (#"^(?:go\s+back|navigate\s+back|previous\s+page|back)$"#, .pressKey(key: "[", modifiers: ["cmd"])),
            (#"^(?:go\s+forward|navigate\s+forward|next\s+page|forward)$"#, .pressKey(key: "]", modifiers: ["cmd"])),
            (#"^(?:refresh|reload)(?:\s+(?:page|this\s+page|the\s+page|tab))?$"#, .pressKey(key: "r", modifiers: ["cmd"])),
            (#"^zoom\s+in$"#, .pressKey(key: "=", modifiers: ["cmd"])),
            (#"^zoom\s+out$"#, .pressKey(key: "-", modifiers: ["cmd"])),
            (#"^(?:zoom\s+reset|reset\s+zoom|actual\s+size)$"#, .pressKey(key: "0", modifiers: ["cmd"])),

            // Editing & windows
            (#"^copy(?:\s+(?:that|this|selection))?$"#, .pressKey(key: "c", modifiers: ["cmd"])),
            (#"^paste(?:\s+(?:that|here|it))?$"#, .pressKey(key: "v", modifiers: ["cmd"])),
            (#"^cut(?:\s+(?:that|this|selection))?$"#, .pressKey(key: "x", modifiers: ["cmd"])),
            (#"^undo(?:\s+that)?$"#, .pressKey(key: "z", modifiers: ["cmd"])),
            (#"^redo(?:\s+that)?$"#, .pressKey(key: "z", modifiers: ["cmd", "shift"])),
            (#"^select\s+all$"#, .pressKey(key: "a", modifiers: ["cmd"])),
            (#"^(?:switch\s+app|next\s+app|switch\s+application)$"#, .pressKey(key: "tab", modifiers: ["cmd"])),
            (#"^hide(?:\s+(?:app|this\s+app|window|this\s+window))?$"#, .pressKey(key: "h", modifiers: ["cmd"])),
            (#"^(?:(?:toggle|enter|exit|go)\s+)?full\s*screen$"#, .pressKey(key: "f", modifiers: ["ctrl", "cmd"])),

            // Media & audio
            (#"^(?:pause|play|resume|play\s+pause)(?:\s+(?:it|this|that|the\s+video|video|this\s+video|the\s+music|music|the\s+song|song|the\s+audio|audio))?$"#, .mediaPlayPause),
            (#"^(?:volume\s+up|turn\s+(?:the\s+)?volume\s+up|increase\s+(?:the\s+)?volume|louder)$"#,
             .appleScript(script: "set volume output volume ((output volume of (get volume settings)) + 10)", label: "volume_up")),
            (#"^(?:volume\s+down|turn\s+(?:the\s+)?volume\s+down|decrease\s+(?:the\s+)?volume|quieter|softer)$"#,
             .appleScript(script: "set volume output volume ((output volume of (get volume settings)) - 10)", label: "volume_down")),
            (#"^mute(?:\s+(?:audio|volume|sound|it))?$"#,
             .appleScript(script: "set volume with output muted", label: "mute")),
            (#"^unmute(?:\s+(?:audio|volume|sound|it))?$"#,
             .appleScript(script: "set volume without output muted", label: "unmute"))
        ]

        return specs.compactMap { pattern, command in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            return Rule(regex: regex, command: command)
        }
    }()

    private static let inlineModePrefixRegexes: [(ExecutionMode, NSRegularExpression)] = {
        let specs: [(ExecutionMode, String)] = [
            (.guide, #"^(?:(?:hey\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:switch(?:\s+back)?\s+to|turn\s+on|enter|enable|use|in)\s+guide\s+mode(?:\s*[,;:\-]\s*|\s+and\s+|\s+)"#),
            (.dryRun, #"^(?:(?:hey\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:switch(?:\s+back)?\s+to|turn\s+on|enter|enable|use|in)\s+dry[\s-]run(?:\s+mode)?(?:\s*[,;:\-]\s*|\s+and\s+|\s+)"#),
            (.drive, #"^(?:(?:hey\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:switch(?:\s+back)?\s+to|turn\s+on|enter|enable|use|in)\s+drive\s+mode(?:\s*[,;:\-]\s*|\s+and\s+|\s+)"#),
            (.background, #"^(?:(?:hey\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:switch(?:\s+back)?\s+to|turn\s+on|enter|enable|use|in)\s+background\s+mode(?:\s*[,;:\-]\s*|\s+and\s+|\s+)"#)
        ]
        return specs.compactMap { mode, pattern in
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (mode, rx)
        }
    }()

    /// Detects a leading mode-switch clause followed by a command (e.g. "switch to guide mode, open YouTube and show me where search is").
    static func extractInlineModeSwitch(from transcript: String) -> (mode: ExecutionMode, remainder: String)? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for (mode, regex) in inlineModePrefixRegexes {
            if let match = regex.firstMatch(in: trimmed, options: [], range: fullRange),
               match.range.location == 0,
               let matchRange = Range(match.range, in: trimmed) {
                let remainder = String(trimmed[matchRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-")))
                if !remainder.isEmpty {
                    return (mode, remainder)
                }
            }
        }
        return nil
    }

    static func parse(_ transcript: String) -> FastCommand? {
        var normalized = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()

        guard !normalized.isEmpty else { return nil }

        normalized = normalized
            .replacingOccurrences(
                of: #"^(?:(?:hey\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?(?:just\s+)?"#,
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(of: #"\s+(?:on\s+(?:my|the)\s+screen|of\s+(?:my|the)\s+screen|on\s+screen)\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(?:here|right\s+now|please)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+please$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))

        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)

        // Check parameterized media seek rules first.
        if let seconds = matchSeekSeconds(regex: forwardSeekRegex, in: normalized, range: range, defaultSeconds: 10) {
            return .mediaSeek(seconds: seconds)
        }
        if let seconds = matchSeekSeconds(regex: rewindSeekWithOptionalSecondsRegex, in: normalized, range: range, defaultSeconds: 10) {
            return .mediaSeek(seconds: -seconds)
        }
        if let seconds = matchSeekSeconds(regex: goBackSeekRegex, in: normalized, range: range, defaultSeconds: 10) {
            return .mediaSeek(seconds: -seconds)
        }

        // Check continuous timed scroll rules ("scroll ... for N seconds", "for a while", "keep scrolling").
        if let timed = matchTimedScroll(in: normalized, range: range) {
            return timed
        }

        for rule in rules {
            if let match = rule.regex.firstMatch(in: normalized, options: [], range: range),
               match.range.location == 0 && match.range.length == range.length {
                return rule.command
            }
        }

        // Check recurring automation commands deterministically BEFORE LLM routing (task-agnostic).
        if let autoCmd = matchRecurringAutomation(in: transcript) {
            return autoCmd
        }

        // Check reminder delete/remove/complete deterministically before LLM routing.
        if let remCmd = matchReminderCommand(in: normalized) {
            return remCmd
        }

        // Map "close <app>" / "quit <app>" / "shut down <app>" cleanly to quit_app (never Cmd+W unless tab/window).
        if let quitCmd = matchCloseApp(in: normalized, range: range) {
            return quitCmd
        }
        return nil
    }

    private static func matchRecurringAutomation(in rawTranscript: String) -> FastCommand? {
        var text = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Strip leading wake/politeness/automation fillers while preserving original task casing.
        text = text.replacingOccurrences(
            of: #"^(?:(?:hey|hi|okay|ok)\s+bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:just\s+)?"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        let weekdayMap: [String: String] = [
            "sunday": "sun", "sun": "sun",
            "monday": "mon", "mon": "mon",
            "tuesday": "tue", "tue": "tue",
            "wednesday": "wed", "wed": "wed",
            "thursday": "thu", "thu": "thu",
            "friday": "fri", "fri": "fri",
            "saturday": "sat", "sat": "sat"
        ]

        func parseTime(_ hStr: String, _ mStr: String?, _ merStr: String?) -> (Int, Int)? {
            guard var hour = Int(hStr) else { return nil }
            let minute = mStr.flatMap { Int($0) } ?? 0
            if let mer = merStr?.lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: " ", with: "") {
                if mer == "pm" && hour < 12 { hour += 12 }
                if mer == "am" && hour == 12 { hour = 0 }
            }
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            return (hour, minute)
        }

        func cleanTask(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-.")))
            s = s.replacingOccurrences(
                of: #"^(?:set\s+up\s+an?\s+automation\s+(?:to|for)|set\s+an?\s+automation\s+(?:to|for)|create\s+an?\s+automation\s+(?:to|for)|add\s+an?\s+automation\s+(?:to|for)|automate|schedule\s+to|please|to|and|then)\s+"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            s = s.replacingOccurrences(
                of: #"\s+(?:please|for\s+me)$"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            return s.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-.")))
        }

        func buildAutomation(rawTask: String, trigger: AutomationTriggerType, schedule: String) -> FastCommand? {
            let prompt = cleanTask(rawTask)
            let words = prompt.split(whereSeparator: { $0.isWhitespace })
            guard words.count >= 2 else { return nil }
            let title = words.prefix(4).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            return .createAutomation(title: title, prompt: prompt, triggerType: trigger, schedule: schedule)
        }

        let timePat = #"(\d{1,2})(?::(\d{2}))?\s*(a\.?\s*m\.?|p\.?\s*m\.?)?"#
        let range = NSRange(text.startIndex..<text.endIndex, in: text)

        // Pattern specs: (regex, anchor: "start"|"end", kind)
        let clauseSpecs: [(String, Bool, String)] = [
            // Interval: "every N minutes/hours"
            (#"^every\s+(\d+)\s*(min|mins|minute|minutes|hr|hrs|hour|hours)\b[\s,:\-]*(.+)$"#, true, "interval"),
            (#"^(.+?)[\s,:\-]+\bevery\s+(\d+)\s*(min|mins|minute|minutes|hr|hrs|hour|hours)$"#, false, "interval"),

            // Weekdays / Weekends with optional time
            (#"^every\s+(weekday|weekdays|weekend|weekends)(?:\s+at\s+"# + timePat + #")?\b[\s,:\-]*(.+)$"#, true, "weekpart"),
            (#"^(.+?)[\s,:\-]+\bevery\s+(weekday|weekdays|weekend|weekends)(?:\s+at\s+"# + timePat + #")?$"#, false, "weekpart"),

            // Specific weekday with time
            (#"^every\s+(monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tue|wed|thu|fri|sat|sun)\s+at\s+"# + timePat + #"\b[\s,:\-]*(.+)$"#, true, "weekly"),
            (#"^(.+?)[\s,:\-]+\bevery\s+(monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tue|wed|thu|fri|sat|sun)\s+at\s+"# + timePat + #"$"#, false, "weekly"),

            // Daily / Everyday at <time>
            (#"^(?:every\s+day|everyday|daily)\s+at\s+"# + timePat + #"\b[\s,:\-]*(.+)$"#, true, "daily"),
            (#"^(.+?)[\s,:\-]+\b(?:every\s+day|everyday|daily)\s+at\s+"# + timePat + #"$"#, false, "daily"),

            // Every morning/afternoon/evening/night [at <time>]
            (#"^every\s+(morning|afternoon|evening|night)(?:\s+at\s+"# + timePat + #")?\b[\s,:\-]*(.+)$"#, true, "daypart"),
            (#"^(.+?)[\s,:\-]+\bevery\s+(morning|afternoon|evening|night)(?:\s+at\s+"# + timePat + #")?$"#, false, "daypart")
        ]

        func group(_ m: NSTextCheckingResult, _ idx: Int) -> String? {
            guard idx < m.numberOfRanges, m.range(at: idx).location != NSNotFound,
                  let r = Range(m.range(at: idx), in: text) else { return nil }
            return String(text[r])
        }

        for (pattern, isStart, kind) in clauseSpecs {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = rx.firstMatch(in: text, options: [], range: range) else { continue }

            switch kind {
            case "interval":
                let nStr = group(m, isStart ? 1 : 2) ?? ""
                let unit = (group(m, isStart ? 2 : 3) ?? "minutes").lowercased()
                let rawTask = group(m, isStart ? 3 : 1) ?? ""
                guard let n = Int(nStr), n > 0 else { continue }
                let minutes = unit.hasPrefix("h") ? n * 60 : n
                return buildAutomation(rawTask: rawTask, trigger: .interval, schedule: "\(minutes)m")

            case "weekpart":
                let part = (group(m, isStart ? 1 : 2) ?? "weekdays").lowercased()
                let hStr = group(m, isStart ? 2 : 3)
                let mStr = group(m, isStart ? 3 : 4)
                let merStr = group(m, isStart ? 4 : 5)
                let rawTask = group(m, isStart ? 5 : 1) ?? ""
                let isEnd = part.contains("weekend")
                let (hh, mm) = hStr.flatMap { parseTime($0, mStr, merStr) } ?? (isEnd ? (9, 0) : (8, 0))
                let sched = String(format: "%@ %02d:%02d", isEnd ? "weekends" : "weekdays", hh, mm)
                return buildAutomation(rawTask: rawTask, trigger: .schedule, schedule: sched)

            case "weekly":
                let dayKey = (group(m, isStart ? 1 : 2) ?? "monday").lowercased()
                let hStr = group(m, isStart ? 2 : 3) ?? "8"
                let mStr = group(m, isStart ? 3 : 4)
                let merStr = group(m, isStart ? 4 : 5)
                let rawTask = group(m, isStart ? 5 : 1) ?? ""
                guard let abbr = weekdayMap[dayKey], let (hh, mm) = parseTime(hStr, mStr, merStr) else { continue }
                let sched = String(format: "%@ %02d:%02d", abbr, hh, mm)
                return buildAutomation(rawTask: rawTask, trigger: .schedule, schedule: sched)

            case "daily":
                let hStr = group(m, isStart ? 1 : 2) ?? "8"
                let mStr = group(m, isStart ? 2 : 3)
                let merStr = group(m, isStart ? 3 : 4)
                let rawTask = group(m, isStart ? 4 : 1) ?? ""
                guard let (hh, mm) = parseTime(hStr, mStr, merStr) else { continue }
                let sched = String(format: "%02d:%02d", hh, mm)
                return buildAutomation(rawTask: rawTask, trigger: .schedule, schedule: sched)

            case "daypart":
                let part = (group(m, isStart ? 1 : 2) ?? "morning").lowercased()
                let hStr = group(m, isStart ? 2 : 3)
                let mStr = group(m, isStart ? 3 : 4)
                let merStr = group(m, isStart ? 4 : 5)
                let rawTask = group(m, isStart ? 5 : 1) ?? ""
                let defaultHour: Int = {
                    switch part {
                    case "afternoon": return 13
                    case "evening": return 18
                    case "night": return 22
                    default: return 8
                    }
                }()
                let (hh, mm) = hStr.flatMap { parseTime($0, mStr, merStr) } ?? (defaultHour, 0)
                let sched = String(format: "%02d:%02d", hh, mm)
                return buildAutomation(rawTask: rawTask, trigger: .schedule, schedule: sched)

            default:
                continue
            }
        }
        return nil
    }

    private static func matchReminderCommand(in text: String) -> FastCommand? {
        let deletePatterns: [String] = [
            #"^(?:delete|remove)\s+(?:the\s+|my\s+)?reminders?\s+(?:called\s+|named\s+|titled\s+|about\s+)?(.+)$"#,
            #"^(?:delete|remove)\s+(?:the\s+|my\s+)?(.+?)\s+from\s+(?:my\s+)?reminders?$"#,
            #"^(?:delete|remove)\s+(?:the\s+|my\s+)?(first|top|latest|last)\s+reminders?$"#
        ]
        for pat in deletePatterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
               m.numberOfRanges > 1,
               let r = Range(m.range(at: 1), in: text) {
                let rawTitle = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !rawTitle.isEmpty {
                    return .deleteReminder(title: rawTitle)
                }
            }
        }
        let completePatterns: [String] = [
            #"^(?:complete|finish|check\s+off|mark\s+(?:as\s+)?done)\s+(?:the\s+|my\s+)?reminders?\s+(?:called\s+|named\s+|titled\s+|about\s+)?(.+)$"#,
            #"^mark\s+(?:the\s+|my\s+)?(.+?)\s+reminder\s+(?:as\s+)?(?:done|complete|completed)$"#
        ]
        for pat in completePatterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
               m.numberOfRanges > 1,
               let r = Range(m.range(at: 1), in: text) {
                let rawTitle = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !rawTitle.isEmpty {
                    return .completeReminder(title: rawTitle)
                }
            }
        }
        return nil
    }

    private static let nonAppCloseTargets: Set<String> = [
        "tab", "this tab", "the tab", "current tab",
        "window", "this window", "the window", "current window",
        "it", "this", "that", "mac", "my mac", "computer", "laptop", "system",
        "all", "all apps", "all open apps", "all opened apps", "all running apps",
        "all applications", "all programs", "all windows", "every app", "everything",
        "menu", "dialog", "sheet", "popup", "notification"
    ]

    private static func matchCloseApp(in text: String, range: NSRange) -> FastCommand? {
        guard let regex = closeAppRegex,
              let match = regex.firstMatch(in: text, options: [], range: range),
              match.range.location == 0 && match.range.length == range.length,
              match.numberOfRanges > 1,
              let nameRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let target = String(text[nameRange])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty,
              !nonAppCloseTargets.contains(target),
              !target.hasPrefix("all "),
              !target.hasPrefix("every "),
              !target.contains("tab"),
              !target.contains("window"),
              !target.contains(" and "),
              !target.contains(" then ") else {
            return nil
        }
        let formatted = target
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        return .quitApp(name: formatted)
    }

    private static func matchTimedScroll(in text: String, range: NSRange) -> FastCommand? {
        // Never swallow compound commands like "scroll down for 5 seconds and click the video".
        if let compoundRegex = compoundAfterScrollRegex,
           compoundRegex.firstMatch(in: text, options: [], range: range) != nil {
            return nil
        }

        // Never intercept Shorts/Reels/TikTok commands — those belong to watch_shorts.
        if text.range(of: #"\b(?:shorts?|reels?|tiktoks?)\b"#, options: .regularExpression) != nil {
            return nil
        }

        let speed = inferScrollSpeed(from: text)
        let direction = extractScrollDirection(from: text)

        if let regex = timedScrollRegex,
           let match = regex.firstMatch(in: text, options: [], range: range),
           match.range.location == 0 && match.range.length == range.length,
           match.numberOfRanges > 1,
           let durRange = Range(match.range(at: 1), in: text) {
            let rawDur = String(text[durRange]).lowercased().replacingOccurrences(of: "-", with: " ")
            let parsedSeconds = Int(rawDur) ?? spokenNumbers[rawDur]
            if let parsedSeconds {
                let seconds = min(max(parsedSeconds, 1), 30)
                return .scroll(direction: direction, amount: seconds * 18, durationSeconds: Double(seconds), speed: speed)
            }
        }

        if let regex = scrollForWhileRegex,
           let match = regex.firstMatch(in: text, options: [], range: range),
           match.range.location == 0 && match.range.length == range.length {
            return .scroll(direction: direction, amount: 108, durationSeconds: 6.0, speed: speed)
        }

        if let regex = keepScrollingRegex,
           let match = regex.firstMatch(in: text, options: [], range: range),
           match.range.location == 0 && match.range.length == range.length {
            return .scroll(direction: direction, amount: 108, durationSeconds: 6.0, speed: speed)
        }

        return nil
    }

    private static func inferScrollSpeed(from text: String) -> String {
        if text.range(of: #"\b(?:slow|slowly|gently|read|see|binge)\b"#, options: .regularExpression) != nil {
            return "slow"
        }
        if text.range(of: #"\b(?:fast|quickly|rapidly)\b"#, options: .regularExpression) != nil {
            return "fast"
        }
        return "normal"
    }

    private static func extractScrollDirection(from text: String) -> String {
        if text.range(of: #"\bup\b"#, options: .regularExpression) != nil {
            return "up"
        }
        return "down"
    }

    private static func matchSeekSeconds(
        regex: NSRegularExpression?,
        in text: String,
        range: NSRange,
        defaultSeconds: Int
    ) -> Int? {
        guard let regex,
              let match = regex.firstMatch(in: text, options: [], range: range),
              match.range.location == 0 && match.range.length == range.length else {
            return nil
        }
        if match.numberOfRanges > 1,
           let numRange = Range(match.range(at: 1), in: text),
           let parsed = Int(text[numRange]) {
            return min(max(parsed, 1), 300)
        }
        return defaultSeconds
    }
}
