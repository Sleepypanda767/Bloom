import Darwin
import Foundation
import Observation

enum AutomationTriggerType: String, Codable, CaseIterable, Identifiable {
    case schedule
    case folderWatch = "folder_watch"
    case interval

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .schedule: return "Schedule"
        case .folderWatch: return "Folder Watch"
        case .interval: return "Interval"
        }
    }
}

struct AutomationEntry: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var triggerType: AutomationTriggerType
    var schedule: String?
    var watchPath: String?
    var url: String?
    var prompt: String
    var enabled: Bool
    var lastRunAt: Date?
    var lastFiredKey: String? = nil

    var summaryLabel: String {
        switch triggerType {
        case .schedule:
            return schedule ?? "Daily"
        case .folderWatch:
            return watchPath ?? "~/Downloads"
        case .interval:
            return schedule.map { "Every \($0)" } ?? "Every 60m"
        }
    }
}

/// Persistent automation & folder-watcher manager backed by `~/Library/Application Support/Bloom/automations.json`.
/// Background triggers always run through GeminiBrain and still obey SafetyGate.
@MainActor
@Observable
final class AutomationStore {
    static let shared = AutomationStore()

    private(set) var automations: [AutomationEntry] = []

    /// Wired by BloomAppDelegate to execute an automation's plain-English prompt safely through GeminiBrain.
    var onTriggerAutomation: ((AutomationEntry) -> Void)?

    /// Wired by BloomAppDelegate so scheduled runs wait until Bloom returns to `.standby` instead of interrupting.
    var isBusy: (() -> Bool)?

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Bloom/automations.json")
    }

    private var folderWatchers: [UUID: (source: DispatchSourceFileSystemObject, fd: Int32)] = [:]
    private var watcherDebounces: [UUID: Task<Void, Never>] = [:]
    private var schedulerTask: Task<Void, Never>?
    private var lastIntervalRuns: [UUID: Date] = [:]
    private var pendingQueue: [(entry: AutomationEntry, enqueuedAt: Date)] = []
    private static let maxDeferSeconds: TimeInterval = 180.0

    private init() {
        load()
    }

    func start() {
        reloadWatchers()
        ensureSchedulerRunning()
    }

    func shutdown() {
        schedulerTask?.cancel()
        schedulerTask = nil
        stopAllWatchers()
    }

    func add(_ entry: AutomationEntry) {
        var newEntry = entry
        if let idx = automations.firstIndex(where: { $0.name.lowercased() == entry.name.lowercased() }) {
            newEntry.id = automations[idx].id
            automations[idx] = newEntry
        } else {
            automations.append(newEntry)
        }
        save()
        reloadWatchers()
    }

    func toggle(name: String, enabled: Bool? = nil) -> AutomationEntry? {
        guard let idx = findIndex(matching: name) else { return nil }
        automations[idx].enabled = enabled ?? !automations[idx].enabled
        let updated = automations[idx]
        save()
        reloadWatchers()
        return updated
    }

    func toggle(id: UUID) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        automations[idx].enabled.toggle()
        save()
        reloadWatchers()
    }

    func delete(name: String) -> AutomationEntry? {
        guard let idx = findIndex(matching: name) else { return nil }
        let removed = automations.remove(at: idx)
        lastIntervalRuns.removeValue(forKey: removed.id)
        save()
        reloadWatchers()
        return removed
    }

    func delete(id: UUID) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        automations.remove(at: idx)
        lastIntervalRuns.removeValue(forKey: id)
        save()
        reloadWatchers()
    }

    func runNow(id: UUID) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        fire(index: idx, firedKey: nil, allowDefer: false)
    }

    func runNow(name: String) -> AutomationEntry? {
        guard let idx = findIndex(matching: name) else { return nil }
        let entry = automations[idx]
        fire(index: idx, firedKey: nil, allowDefer: false)
        return entry
    }

    /// Runs the next deferred automation once Bloom returns to `.standby`, dropping any delayed > 3 minutes.
    func flushPendingIfIdle() {
        guard !(isBusy?() ?? false) else { return }
        let now = Date()
        pendingQueue.removeAll { item in
            let expired = now.timeIntervalSince(item.enqueuedAt) > Self.maxDeferSeconds
            if expired {
                print("[Automation] Dropped deferred \"\(item.entry.name)\" (delayed > 3 min)")
            }
            return expired
        }
        guard !pendingQueue.isEmpty else { return }
        let next = pendingQueue.removeFirst()
        print("[Automation] Dispatching deferred \"\(next.entry.name)\"")
        onTriggerAutomation?(next.entry)
    }

    private func fire(index: Int, firedKey: String?, allowDefer: Bool = true) {
        let now = Date()
        automations[index].lastRunAt = now
        if let firedKey {
            automations[index].lastFiredKey = firedKey
        }
        let entry = automations[index]
        save()

        if allowDefer && (isBusy?() ?? false) {
            if !pendingQueue.contains(where: { $0.entry.id == entry.id }) {
                pendingQueue.append((entry: entry, enqueuedAt: now))
                print("[Automation] Deferred \"\(entry.name)\" (Bloom busy)")
            }
            return
        }

        print("[Automation] Triggered \"\(entry.name)\" (\(entry.triggerType.rawValue))")
        onTriggerAutomation?(entry)
    }

    private func findIndex(matching query: String) -> Int? {
        let lower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if let exact = automations.firstIndex(where: { $0.name.lowercased() == lower }) { return exact }
        if let byName = automations.firstIndex(where: { $0.name.lowercased().contains(lower) }) { return byName }
        if let byPrompt = automations.firstIndex(where: { $0.prompt.lowercased().contains(lower) }) { return byPrompt }

        // Support matching by time strings like "8 am" / "8:00" / "08:00"
        if let hhmm = Self.extractNormalizedHHMM(from: lower),
           let byTime = automations.firstIndex(where: { ($0.schedule ?? "").lowercased().contains(hhmm) }) {
            return byTime
        }
        // Token subset fuzzy match across name + prompt + schedule
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 2 }
        if !tokens.isEmpty {
            return automations.firstIndex { entry in
                let hay = "\(entry.name) \(entry.prompt) \(entry.schedule ?? "")".lowercased()
                return tokens.allSatisfy { hay.contains($0) }
            }
        }
        return nil
    }

    private static func extractNormalizedHHMM(from text: String) -> String? {
        let pattern = #"(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"#
        guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let hRange = Range(m.range(at: 1), in: text),
              var hour = Int(text[hRange]) else { return nil }
        let minute: Int = {
            if m.range(at: 2).location != NSNotFound, let r = Range(m.range(at: 2), in: text), let v = Int(text[r]) { return v }
            return 0
        }()
        if m.range(at: 3).location != NSNotFound, let r = Range(m.range(at: 3), in: text) {
            let mer = text[r].lowercased()
            if mer == "pm" && hour < 12 { hour += 12 }
            if mer == "am" && hour == 12 { hour = 0 }
        }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return String(format: "%02d:%02d", hour, minute)
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([AutomationEntry].self, from: data) else {
            return
        }
        automations = decoded
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(automations)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("[Automation] Failed to save automations.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Folder Watchers (DispatchSourceFileSystemObject)

    private func stopAllWatchers() {
        for (_, task) in watcherDebounces { task.cancel() }
        watcherDebounces.removeAll()
        for (_, watcher) in folderWatchers {
            watcher.source.cancel()
        }
        folderWatchers.removeAll()
    }

    private func reloadWatchers() {
        stopAllWatchers()
        for entry in automations where entry.enabled && entry.triggerType == .folderWatch {
            guard let rawPath = entry.watchPath, !rawPath.isEmpty else { continue }
            let expanded = (rawPath as NSString).expandingTildeInPath
            let fd = open(expanded, O_EVTONLY)
            guard fd >= 0 else {
                print("[Automation] Could not watch folder '\(expanded)' for \"\(entry.name)\"")
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: .write,
                queue: .main
            )
            let entryID = entry.id
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleFolderWatcherDebounce(id: entryID)
                }
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            folderWatchers[entryID] = (source, fd)
            print("[Automation] Watching folder '\(expanded)' for \"\(entry.name)\"")
        }
    }

    private func scheduleFolderWatcherDebounce(id: UUID) {
        watcherDebounces[id]?.cancel()
        watcherDebounces[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            if let idx = self.automations.firstIndex(where: { $0.id == id && $0.enabled }) {
                self.fire(index: idx, firedKey: nil, allowDefer: true)
            }
        }
    }

    // MARK: - Schedule & Interval Loop

    private func ensureSchedulerRunning() {
        guard schedulerTask == nil else { return }
        schedulerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { break }
                self.evaluateTimeTriggers()
            }
        }
    }

    private func evaluateTimeTriggers() {
        let now = Date()
        let cal = Calendar.current
        let hhmm = String(format: "%02d:%02d", cal.component(.hour, from: now), cal.component(.minute, from: now))
        let slotKey = String(
            format: "%04d-%02d-%02d %@",
            cal.component(.year, from: now),
            cal.component(.month, from: now),
            cal.component(.day, from: now),
            hhmm
        )

        let weekdayNum = cal.component(.weekday, from: now) // 1=Sun ... 7=Sat
        let weekdaySymbols = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let todayWeekday = weekdaySymbols[max(0, min(weekdayNum - 1, 6))]
        let isWeekday = (2...6).contains(weekdayNum)
        let isWeekend = (weekdayNum == 1 || weekdayNum == 7)

        for idx in automations.indices {
            let entry = automations[idx]
            guard entry.enabled else { continue }

            switch entry.triggerType {
            case .schedule:
                guard entry.lastFiredKey != slotKey,
                      let rawSched = entry.schedule?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawSched.isEmpty else { continue }

                let matchesDaily = (rawSched == hhmm) || (rawSched == "daily \(hhmm)")
                let matchesWeekdays = isWeekday && (rawSched == "weekdays \(hhmm)" || rawSched == "weekday \(hhmm)")
                let matchesWeekends = isWeekend && (rawSched == "weekends \(hhmm)" || rawSched == "weekend \(hhmm)")
                let matchesWeekly = (rawSched.hasPrefix(todayWeekday) || rawSched.hasPrefix("weekly \(todayWeekday)"))
                    && rawSched.hasSuffix(hhmm)
                if matchesDaily || matchesWeekdays || matchesWeekends || matchesWeekly {
                    fire(index: idx, firedKey: slotKey, allowDefer: true)
                }

            case .interval:
                let minutes = Self.parseIntervalMinutes(entry.schedule) ?? 60
                let last = lastIntervalRuns[entry.id] ?? entry.lastRunAt ?? .distantPast
                if now.timeIntervalSince(last) >= Double(minutes * 60) {
                    lastIntervalRuns[entry.id] = now
                    fire(index: idx, firedKey: "\(Int(now.timeIntervalSince1970))", allowDefer: true)
                }

            case .folderWatch:
                break
            }
        }
        flushPendingIfIdle()
    }

    private static func parseIntervalMinutes(_ raw: String?) -> Int? {
        guard var raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("every ") {
            raw = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }
        if raw.hasSuffix("h"), let h = Int(raw.dropLast()) {
            return max(1, h * 60)
        }
        if raw.hasSuffix("m"), let m = Int(raw.dropLast()) {
            return max(1, m)
        }
        return Int(raw).map { max(1, $0) }
    }
}
