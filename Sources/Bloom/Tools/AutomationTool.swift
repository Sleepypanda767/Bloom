import Foundation

/// Tool wrapper (`manage_automations` / `manage_automation`) exposing AutomationStore to LocalBrain and CloudClient.
@MainActor
enum AutomationTool {
    private static let weekdaySymbols = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    static func execute(args: [String: Any]) -> String {
        let action = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawName = (args["title"] as? String ?? args["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let store = AutomationStore.shared

        switch action {
        case "create", "add", "set":
            let prompt = (args["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                return "ERROR: 'prompt' is required to create an automation."
            }
            let title: String = {
                if let rawName, !rawName.isEmpty { return rawName }
                return Self.deriveTitle(from: prompt)
            }()

            let rawTrigger = (args["trigger_type"] as? String ?? "").lowercased()
            let rawSchedule = (args["schedule"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hour = Self.intValue(args["hour"])
            let minute = Self.intValue(args["minute"]) ?? 0
            let weekday = Self.intValue(args["weekday"])
            let intervalMinutes = Self.intValue(args["interval_minutes"])

            let trigger: AutomationTriggerType
            let normalizedSchedule: String?

            if rawTrigger == "folder_watch" || rawTrigger == "folder" || rawTrigger == "watch" {
                trigger = .folderWatch
                normalizedSchedule = nil
            } else if rawTrigger == "interval" || rawTrigger == "periodic" || rawTrigger == "every" || rawSchedule == "interval" || intervalMinutes != nil {
                trigger = .interval
                if let intervalMinutes {
                    normalizedSchedule = "\(max(1, intervalMinutes))m"
                } else {
                    normalizedSchedule = rawSchedule.isEmpty ? "60m" : rawSchedule
                }
            } else {
                trigger = .schedule
                let hhmm: String? = {
                    if let hour, (0...23).contains(hour), (0...59).contains(minute) {
                        return String(format: "%02d:%02d", hour, minute)
                    }
                    return nil
                }()
                switch rawSchedule {
                case "daily", "everyday", "":
                    normalizedSchedule = hhmm ?? (rawSchedule.isEmpty ? "08:00" : rawSchedule)
                case "weekdays", "weekday":
                    normalizedSchedule = "weekdays \(hhmm ?? "08:00")"
                case "weekends", "weekend":
                    normalizedSchedule = "weekends \(hhmm ?? "09:00")"
                case "weekly":
                    let dayIdx = max(1, min(weekday ?? 2, 7)) - 1
                    normalizedSchedule = "\(weekdaySymbols[dayIdx]) \(hhmm ?? "08:00")"
                default:
                    if let hhmm, !rawSchedule.contains(":") {
                        normalizedSchedule = "\(rawSchedule) \(hhmm)"
                    } else {
                        normalizedSchedule = rawSchedule
                    }
                }
            }

            let enabled = (args["enabled"] as? Bool) ?? true
            let entry = AutomationEntry(
                name: title,
                triggerType: trigger,
                schedule: normalizedSchedule,
                watchPath: args["watch_path"] as? String,
                url: args["url"] as? String,
                prompt: prompt,
                enabled: enabled
            )
            store.add(entry)
            let schedDesc = entry.summaryLabel
            print("[Automations] Created \"\(entry.name)\" (\(entry.triggerType.rawValue) @ \(schedDesc)) -> prompt=\"\(entry.prompt)\"")
            return "Automation saved: \"\(entry.name)\" — \(entry.triggerType.displayName) (\(schedDesc))\nTask: \"\(entry.prompt)\""

        case "list":
            if store.automations.isEmpty { return "No saved automations." }
            let lines = store.automations.map { entry in
                let status = entry.enabled ? "ON" : "OFF"
                return "• [\(status)] \(entry.name) — \(entry.triggerType.displayName) (\(entry.summaryLabel)): \"\(entry.prompt)\""
            }
            return "Automations (\(store.automations.count)):\n" + lines.joined(separator: "\n")

        case "toggle", "enable", "disable", "pause", "resume":
            guard let rawName, !rawName.isEmpty else {
                return "ERROR: 'title' (or 'name') is required to toggle an automation."
            }
            let explicitState: Bool? = {
                if action == "enable" || action == "resume" { return true }
                if action == "disable" || action == "pause" { return false }
                return args["enabled"] as? Bool
            }()
            guard let updated = store.toggle(name: rawName, enabled: explicitState) else {
                return "No automation matching '\(rawName)'."
            }
            return "Automation '\(updated.name)' is now \(updated.enabled ? "ON" : "OFF")."

        case "delete", "remove":
            guard let rawName, !rawName.isEmpty else {
                return "ERROR: 'title' (or 'name') is required to delete an automation."
            }
            guard let removed = store.delete(name: rawName) else {
                return "No automation matching '\(rawName)'."
            }
            return "Deleted automation '\(removed.name)'."

        case "run_now", "run", "trigger":
            guard let rawName, !rawName.isEmpty else {
                return "ERROR: 'title' (or 'name') is required for run_now."
            }
            guard let ran = store.runNow(name: rawName) else {
                return "No automation matching '\(rawName)'."
            }
            return "Triggered automation '\(ran.name)'."

        default:
            return "ERROR: Unknown manage_automations action '\(action)'."
        }
    }

    static func deriveTitle(from prompt: String) -> String {
        let words = prompt
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .split(separator: " ")
            .prefix(4)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let title = words.joined(separator: " ")
        return title.isEmpty ? "Scheduled Automation" : title
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double { return Int(d) }
        if let s = raw as? String, let i = Int(s.trimmingCharacters(in: .whitespaces)) { return i }
        return nil
    }
}
