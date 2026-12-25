import AppKit
import ApplicationServices
import EventKit
import Foundation
import Observation
import SwiftUI
@preconcurrency import UserNotifications

/// Strongly retained, observable timer manager that survives command completion.
@MainActor
@Observable
final class TimerManager {
    static let shared = TimerManager()

    struct ActiveTimer: Identifiable, Equatable {
        let id: UUID
        let label: String
        let endDate: Date
        var remainingSeconds: Int

        var remainingFormatted: String {
            TimerManager.formatClock(remainingSeconds)
        }
    }

    private(set) var activeTimers: [ActiveTimer] = []

    /// Wired by `BloomAppDelegate` to keep the macOS menu bar countdown in sync.
    var onTimersChanged: ((String?, [ActiveTimer]) -> Void)?
    /// Wired by `BloomAppDelegate`/`GeminiBrain` to display a Bloom HUD banner.
    var onBanner: ((String, TimeInterval) -> Void)?

    private var tickTask: Task<Void, Never>?
    private var chimeTask: Task<Void, Never>?
    private var activeSound: NSSound?
    private var donePanel: TimerDonePanelController?
    private var didRequestNotificationAuth = false

    private init() {}

    /// The soonest-finishing timer's formatted countdown (e.g. "01:59" or "1:05:12"), or nil if none active.
    var soonestRemainingFormatted: String? {
        guard let soonest = activeTimers.min(by: { $0.endDate < $1.endDate }) else { return nil }
        return soonest.remainingFormatted
    }

    @discardableResult
    func createTimer(label rawLabel: String?, totalSeconds rawSeconds: Double) -> String {
        requestNotificationAuthIfNeeded()

        let cappedSeconds = max(1, min(Int(rawSeconds.rounded()), 24 * 3600))
        let compact = Self.formatCompact(cappedSeconds)
        let label: String = {
            let trimmed = (rawLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "\(compact) timer" : trimmed
        }()
        let endDate = Date().addingTimeInterval(TimeInterval(cappedSeconds))
        let timer = ActiveTimer(id: UUID(), label: label, endDate: endDate, remainingSeconds: cappedSeconds)

        activeTimers.append(timer)
        activeTimers.sort { $0.endDate < $1.endDate }

        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        print("[Timer] Started \"\(label)\" for \(cappedSeconds)s (ends \(df.string(from: endDate)))")

        ensureTickLoopRunning()
        notifyObservers()

        let banner = "Timer set · \(compact)"
        onBanner?(banner, 2.5)
        return "Timer set: \(label) (\(compact))"
    }

    func cancelTimer(id: UUID) -> String {
        guard let idx = activeTimers.firstIndex(where: { $0.id == id }) else {
            return "Timer not found."
        }
        let removed = activeTimers.remove(at: idx)
        print("[Timer] Cancelled \"\(removed.label)\"")
        if activeTimers.isEmpty {
            stopTickLoop()
        }
        notifyObservers()
        let msg = "Cancelled timer: \(removed.label)"
        onBanner?(msg, 2.0)
        return msg
    }

    func cancelTimer(matching rawQuery: String?) -> String {
        guard !activeTimers.isEmpty else {
            return "No active timers to cancel."
        }
        let query = (rawQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty || query == "all" {
            let count = activeTimers.count
            cancelAllTimers()
            let msg = count == 1 ? "Timer cancelled." : "Cancelled \(count) timers."
            onBanner?(msg, 2.0)
            return msg
        }
        guard let match = activeTimers.first(where: { $0.label.lowercased().contains(query) }) else {
            return "No active timer matching '\(rawQuery ?? "")'."
        }
        return cancelTimer(id: match.id)
    }

    func cancelAllTimers() {
        stopTickLoop()
        activeTimers.removeAll()
        notifyObservers()
    }

    func listTimers() -> String {
        guard !activeTimers.isEmpty else { return "No active timers." }
        let items = activeTimers.map { "\($0.label) (\($0.remainingFormatted) left)" }
        return "Active timers: \(items.joined(separator: "; "))"
    }

    func stopAlert() {
        chimeTask?.cancel()
        chimeTask = nil
        activeSound?.stop()
        activeSound = nil
    }

    func dismissDonePanel() {
        stopAlert()
        donePanel?.close()
        donePanel = nil
    }

    // MARK: - 1-Second Tick Loop

    private func ensureTickLoopRunning() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                self.tick()
                if self.activeTimers.isEmpty {
                    break
                }
            }
            self?.tickTask = nil
        }
    }

    private func stopTickLoop() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func tick() {
        let now = Date()
        var finished: [ActiveTimer] = []
        var updated: [ActiveTimer] = []

        for var timer in activeTimers {
            let remaining = Int(ceil(timer.endDate.timeIntervalSince(now)))
            if remaining <= 0 {
                finished.append(timer)
            } else {
                timer.remainingSeconds = remaining
                updated.append(timer)
            }
        }

        activeTimers = updated.sorted { $0.endDate < $1.endDate }
        notifyObservers()

        for timer in finished {
            handleTimerFinished(timer)
        }
    }

    private func handleTimerFinished(_ timer: ActiveTimer) {
        print("[Timer] Finished \"\(timer.label)\"")
        onBanner?("Timer done: \(timer.label)", 5.0)
        startRepeatingChime()
        showTimerDonePanel(label: timer.label)
        sendLocalNotification(title: "Bloom Timer", body: "\(timer.label) is finished.")
    }

    private func startRepeatingChime() {
        stopAlert()
        chimeTask = Task { @MainActor [weak self] in
            for i in 0..<4 {
                guard let self, !Task.isCancelled else { break }
                let sound = NSSound(contentsOfFile: "/System/Library/Sounds/Glass.aiff", byReference: true)
                    ?? NSSound(named: NSSound.Name("Glass"))
                self.activeSound = sound
                sound?.play()
                if i < 3 {
                    try? await Task.sleep(for: .milliseconds(800))
                }
            }
        }
    }

    private func showTimerDonePanel(label: String) {
        donePanel?.close()
        let controller = TimerDonePanelController(
            label: label,
            onDismiss: { [weak self] in
                self?.dismissDonePanel()
            },
            onSnoozeOneMinute: { [weak self] in
                guard let self else { return }
                self.dismissDonePanel()
                _ = self.createTimer(label: label, totalSeconds: 60)
            }
        )
        self.donePanel = controller
        controller.show()
    }

    private func requestNotificationAuthIfNeeded() {
        guard !didRequestNotificationAuth, Bundle.main.bundleURL.pathExtension == "app" else { return }
        didRequestNotificationAuth = true
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func sendLocalNotification(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(req, withCompletionHandler: nil)
    }

    private func notifyObservers() {
        onTimersChanged?(soonestRemainingFormatted, activeTimers)
    }

    nonisolated static func formatClock(_ totalSeconds: Int) -> String {
        let s = max(0, totalSeconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, sec)
        }
        return String(format: "%02d:%02d", m, sec)
    }

    nonisolated static func formatCompact(_ totalSeconds: Int) -> String {
        let s = max(0, totalSeconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, sec)
        }
        return String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Floating Siri Light Liquid Glass "Timer Done" Panel

@MainActor
private final class TimerDonePanelController {
    private let panel: NSPanel

    init(label: String, onDismiss: @escaping () -> Void, onSnoozeOneMinute: @escaping () -> Void) {
        let width: CGFloat = 330
        let height: CGFloat = 132

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true

        let hosting = NSHostingView(
            rootView: TimerDoneGlassView(
                label: label,
                onDismiss: onDismiss,
                onSnoozeOneMinute: onSnoozeOneMinute
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        panel.contentView = hosting
        self.panel = panel
    }

    func show() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.maxX - panel.frame.width - 20
            let y = vf.maxY - panel.frame.height - 20
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
    }
}

private struct TimerDoneGlassView: View {
    let label: String
    let onDismiss: () -> Void
    let onSnoozeOneMinute: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.44, green: 0.62, blue: 1.0), Color(red: 0.72, green: 0.56, blue: 0.98)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 34, height: 34)
                    Image(systemName: "timer")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Timer Done")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.88))
                    Text(label)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.black.opacity(0.62))
                        .lineLimit(1)
                }
                Spacer()
            }

            HStack(spacing: 10) {
                Button(action: onSnoozeOneMinute) {
                    Text("+1 Min")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.82))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.06))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Text("Dismiss")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.28, green: 0.50, blue: 0.98), Color(red: 0.56, green: 0.42, blue: 0.96)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.white.opacity(0.72))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.95), Color(red: 0.72, green: 0.78, blue: 0.98).opacity(0.55)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.2
                        )
                )
        )
        .environment(\.colorScheme, .light)
    }
}

/// Consolidated schedule, timer, reminder, alarm, and calendar tool (`manage_schedule`).
@MainActor
final class ScheduleTool {
    static let shared = ScheduleTool()

    private let eventStore = EKEventStore()

    /// Optional callback wired by BloomAppDelegate/GeminiBrain to display a Bloom HUD banner.
    var onBanner: ((String, TimeInterval) -> Void)? {
        didSet {
            TimerManager.shared.onBanner = onBanner
        }
    }

    private init() {}

    func execute(
        action rawAction: String,
        title: String? = nil,
        minutes: Double? = nil,
        seconds: Double? = nil,
        hour: Int? = nil,
        minute: Int? = nil,
        daysAhead: Int? = nil
    ) async -> String {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "create_timer", "start_timer", "set_timer", "timer":
            let totalSeconds = max(0, (minutes ?? 0) * 60.0 + (seconds ?? 0))
            guard totalSeconds >= 1 else {
                return "ERROR: Timer duration must be at least 1 second."
            }
            let cappedSeconds = min(Int(totalSeconds.rounded()), 24 * 3600)
            let compact = TimerManager.formatCompact(cappedSeconds)
            let label: String = {
                let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "\(compact) timer" : trimmed
            }()

            let clockResult = await ClockTimerDriver.startTimer(
                totalSeconds: cappedSeconds,
                label: title
            )
            if clockResult.ok {
                onBanner?("Clock timer · \(compact)", 2.5)
                return "Started timer in Apple Clock: \(label) (\(compact))"
            }

            print("[ClockTimer] Apple Clock failed (\(clockResult.reason)) — using Bloom fallback timer")
            _ = TimerManager.shared.createTimer(label: title, totalSeconds: Double(cappedSeconds))
            return "Started timer in Bloom fallback (Apple Clock unavailable: \(clockResult.reason)): \(label) (\(compact))"

        case "cancel_timer", "stop_timer", "delete_timer":
            var results: [String] = []
            if !TimerManager.shared.activeTimers.isEmpty {
                results.append(TimerManager.shared.cancelTimer(matching: title))
            }
            let clockCancelled = await ClockTimerDriver.cancelTimer()
            if clockCancelled.ok {
                results.append("Cancelled timer in Apple Clock.")
            } else if results.isEmpty {
                results.append(clockCancelled.reason)
            }
            let msg = results.joined(separator: " ")
            onBanner?(msg, 2.2)
            return msg

        case "list_timers":
            return TimerManager.shared.listTimers()

        case "list_reminders", "get_reminders":
            return await listReminders()

        case "complete_reminder", "finish_reminder", "check_reminder":
            return await completeReminder(title: title)

        case "delete_reminder", "remove_reminder":
            return await deleteReminder(title: title)

        case "delete_alarm", "remove_alarm":
            return await deleteAlarm(title: title, hour: hour, minute: minute)

        case "list_calendar_events", "list_events", "calendar_events":
            return await listCalendarEvents(daysAhead: daysAhead ?? 0)

        case "delete_calendar_event", "delete_event", "remove_event":
            return await deleteCalendarEvent(title: title, daysAhead: daysAhead ?? 1)

        case "open_next_meeting", "join_next_meeting", "next_meeting":
            return await openNextMeeting()

        default:
            return "ERROR: Unknown manage_schedule action '\(rawAction)'."
        }
    }

    func cancelAllTimers() {
        TimerManager.shared.cancelAllTimers()
    }

    // MARK: - Reminders (EventKit + AppleScript fallback)

    private func requestRemindersAccess() async -> Bool {
        if #available(macOS 14.0, *) {
            do {
                return try await eventStore.requestFullAccessToReminders()
            } catch {
                return false
            }
        } else {
            return await withCheckedContinuation { cont in
                eventStore.requestAccess(to: .reminder) { granted, _ in
                    cont.resume(returning: granted)
                }
            }
        }
    }

    private enum RemindersAuthState {
        case authorized
        case denied
        case failed
    }

    private func ensureRemindersAuthorized() async -> RemindersAuthState {
        if #available(macOS 14.0, *) {
            let status = EKEventStore.authorizationStatus(for: .reminder)
            if status == .fullAccess || status == .writeOnly {
                return .authorized
            }
            if status == .denied || status == .restricted {
                return .denied
            }
            do {
                let granted = try await eventStore.requestFullAccessToReminders()
                if granted {
                    eventStore.reset()
                    return .authorized
                }
                return .denied
            } catch {
                return .failed
            }
        } else {
            let granted = await requestRemindersAccess()
            return granted ? .authorized : .denied
        }
    }

    private func fetchIncompleteReminders() async -> (state: RemindersAuthState, reminders: [EKReminder]) {
        let auth = await ensureRemindersAuthorized()
        guard auth == .authorized else { return (auth, []) }
        let predicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil,
            ending: nil,
            calendars: nil
        )
        let list: [EKReminder] = await withCheckedContinuation { cont in
            eventStore.fetchReminders(matching: predicate) { reminders in
                cont.resume(returning: reminders ?? [])
            }
        }
        return (.authorized, list)
    }

    private func listReminders() async -> String {
        let fetched = await fetchIncompleteReminders()
        if fetched.state == .denied {
            return "ERROR: Reminders access denied — enable Bloom in System Settings -> Privacy & Security -> Reminders"
        }
        if fetched.state == .authorized {
            let reminders = fetched.reminders
            if reminders.isEmpty { return "No incomplete reminders." }
            let df = DateFormatter()
            df.dateStyle = .short
            df.timeStyle = .short
            let lines = reminders.prefix(15).map { r -> String in
                let name = r.title ?? "(untitled)"
                if let comps = r.dueDateComponents, let date = Calendar.current.date(from: comps) {
                    return "• \(name) (due \(df.string(from: date)))"
                }
                return "• \(name)"
            }
            return "Reminders (\(reminders.count)):\n" + lines.joined(separator: "\n")
        }

        let script = """
        tell application "Reminders"
            set names to name of reminders whose completed is false
            set AppleScript's text item delimiters to linefeed
            return names as text
        end tell
        """
        let out = Self.runAppleScript(script)
        if out.hasPrefix("ERROR") { return out }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "No incomplete reminders." : "Reminders:\n\(trimmed)"
    }

    private func completeReminder(title: String?) async -> String {
        let query = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fetched = await fetchIncompleteReminders()
        if fetched.state == .denied {
            return "ERROR: Reminders access denied — enable Bloom in System Settings -> Privacy & Security -> Reminders"
        }
        if fetched.state == .authorized {
            let reminders = fetched.reminders
            print("[Schedule] Found \(reminders.count) incomplete reminders: [\(reminders.compactMap(\.title).joined(separator: ", "))]")
            if let match = Self.matchReminder(query: query, in: reminders) {
                match.isCompleted = true
                do {
                    try eventStore.save(match, commit: true)
                    let label = match.title ?? query
                    print("[Schedule] Completed reminder \"\(label)\" via EventKit")
                    onBanner?("Completed: \(label)", 2.5)
                    return "Completed reminder '\(label)'."
                } catch {
                    return "ERROR: Failed to save reminder: \(error.localizedDescription)"
                }
            }
            return "ERROR: No incomplete reminder matching '\(query.isEmpty ? "first" : query)'."
        }

        guard !query.isEmpty else { return "ERROR: Missing reminder title." }
        let safeQuery = Self.escapeAppleScript(query)
        let script = """
        tell application "Reminders"
            set matched to (first reminder whose completed is false and name contains "\(safeQuery)")
            set completed of matched to true
            return name of matched
        end tell
        """
        let out = Self.runAppleScript(script)
        if out.hasPrefix("ERROR") {
            print("[Schedule] AppleScript complete_reminder error: \(out)")
            return out
        }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        print("[Schedule] Completed reminder \"\(name)\" via AppleScript")
        return "Completed reminder '\(name)'."
    }

    private func deleteReminder(title: String?) async -> String {
        let query = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fetched = await fetchIncompleteReminders()
        if fetched.state == .denied {
            return "ERROR: Reminders access denied — enable Bloom in System Settings -> Privacy & Security -> Reminders"
        }
        if fetched.state == .authorized {
            let reminders = fetched.reminders
            print("[Schedule] Found \(reminders.count) incomplete reminders: [\(reminders.compactMap(\.title).joined(separator: ", "))]")
            if let match = Self.matchReminder(query: query, in: reminders) {
                let label = match.title ?? query
                do {
                    try eventStore.remove(match, commit: true)
                    print("[Schedule] Deleted reminder \"\(label)\" via EventKit")
                    onBanner?("Deleted reminder: \(label)", 2.5)
                    return "Deleted reminder '\(label)'."
                } catch {
                    return "ERROR: Failed to delete reminder: \(error.localizedDescription)"
                }
            }
            return "ERROR: No incomplete reminder matching '\(query.isEmpty ? "first" : query)'."
        }

        // Only fall back to AppleScript if EventKit failed (and was NOT denied by user).
        guard !query.isEmpty else { return "ERROR: Missing reminder title." }
        let safeQuery = Self.escapeAppleScript(query)
        let script = """
        tell application "Reminders"
            set matched to (first reminder whose completed is false and name contains "\(safeQuery)")
            set nm to name of matched
            delete matched
            return nm
        end tell
        """
        let out = Self.runAppleScript(script)
        if out.hasPrefix("ERROR") {
            print("[Schedule] AppleScript delete_reminder error: \(out)")
            return out
        }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        print("[Schedule] Deleted reminder \"\(name)\" via AppleScript")
        return "Deleted reminder '\(name)'."
    }

    private static func matchReminder(query: String, in reminders: [EKReminder]) -> EKReminder? {
        guard !reminders.isEmpty else { return nil }
        let lower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "first" || lower == "top" {
            return reminders.first
        }
        if lower == "latest" || lower == "last" {
            return reminders.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }.first ?? reminders.last
        }
        // Token-subset fuzzy matching (case-insensitive, punctuation-stripped).
        let qTokens = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if !qTokens.isEmpty {
            if let subset = reminders.first(where: { r in
                let rTokens = Set((r.title ?? "").lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
                return qTokens.isSubset(of: rTokens)
            }) {
                return subset
            }
        }
        return bestMatch(query: query, in: reminders, keyPath: \.title)
    }

    // MARK: - Clock Alarm Deletion

    private func deleteAlarm(title: String?, hour: Int?, minute: Int?) async -> String {
        guard AXIsProcessTrusted() else {
            return "ERROR: Accessibility permission required to delete Clock alarms."
        }

        let clockURL = URL(fileURLWithPath: "/System/Applications/Clock.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: clockURL, configuration: config)
        try? await Task.sleep(for: .milliseconds(550))

        guard let clockApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.clock" || $0.localizedName == "Clock"
        }) else {
            return "ERROR: Could not launch Clock app."
        }

        var matchTerms: [String] = []
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            matchTerms.append(title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        if let h = hour {
            let m = minute ?? 0
            let isPM = h >= 12
            let h12 = (h % 12 == 0) ? 12 : (h % 12)
            let meridiem = isPM ? "pm" : "am"
            matchTerms.append(String(format: "%d:%02d", h12, m))
            matchTerms.append(String(format: "%d:%02d %@", h12, m, meridiem))
        }
        guard !matchTerms.isEmpty else {
            return "ERROR: Specify an alarm label or time (hour/minute) to delete."
        }

        let pid = clockApp.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            guard let windowEl = Self.copyElementAttr(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttr(appEl, kAXMainWindowAttribute) else {
                return "ERROR: Clock window not accessible."
            }

            if let alarmsTab = Self.findAXElement(in: windowEl, roles: ["AXRadioButton", "AXButton", "AXTabButton"], predicate: { label in
                label.lowercased() == "alarms"
            }) {
                _ = AXUIElementPerformAction(alarmsTab, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(250))
            }

            let activeWin = Self.copyElementAttr(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttr(appEl, kAXMainWindowAttribute)
                ?? windowEl

            if let alarmEl = Self.findAXElement(in: activeWin, roles: nil, predicate: { label in
                let lower = label.lowercased()
                return matchTerms.contains(where: { lower.contains($0) })
            }) {
                if AXUIElementPerformAction(alarmEl, "AXDelete" as CFString) == .success {
                    return "Deleted matching Clock alarm."
                }
                _ = AXUIElementPerformAction(alarmEl, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(200))
                if let deleteBtn = Self.findAXElement(in: activeWin, roles: ["AXButton"], predicate: { label in
                    let lower = label.lowercased()
                    return lower.contains("delete") || lower.contains("remove")
                }) {
                    _ = AXUIElementPerformAction(deleteBtn, kAXPressAction as CFString)
                    return "Deleted matching Clock alarm."
                }
                return "Opened matching Clock alarm — click Delete in Clock to finish."
            }

            return "No Clock alarm found matching \(matchTerms.joined(separator: " / "))."
        }.value
    }

    // MARK: - Calendar (EventKit)

    private func requestCalendarAccess() async -> Bool {
        if #available(macOS 14.0, *) {
            do {
                return try await eventStore.requestFullAccessToEvents()
            } catch {
                return false
            }
        } else {
            return await withCheckedContinuation { cont in
                eventStore.requestAccess(to: .event) { granted, _ in
                    cont.resume(returning: granted)
                }
            }
        }
    }

    private func fetchEvents(daysAhead: Int) async -> [EKEvent]? {
        guard await requestCalendarAccess() else { return nil }
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let days = max(0, min(daysAhead, 30))
        guard let end = cal.date(byAdding: .day, value: days + 1, to: start) else { return [] }
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        return eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }
    }

    private func listCalendarEvents(daysAhead: Int) async -> String {
        guard let events = await fetchEvents(daysAhead: daysAhead) else {
            return "ERROR: Calendar access denied. Enable Bloom in System Settings > Privacy & Security > Calendars."
        }
        if events.isEmpty {
            return daysAhead == 0 ? "No calendar events today." : "No calendar events in the next \(daysAhead + 1) day(s)."
        }
        let tf = DateFormatter()
        tf.dateStyle = daysAhead > 0 ? .short : .none
        tf.timeStyle = .short
        let lines = events.prefix(15).map { ev in
            let title = ev.title ?? "(untitled)"
            let time = ev.isAllDay ? "All day" : tf.string(from: ev.startDate)
            return "• \(time) — \(title)"
        }
        return "Calendar events (\(events.count)):\n" + lines.joined(separator: "\n")
    }

    private func deleteCalendarEvent(title: String?, daysAhead: Int) async -> String {
        let query = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "ERROR: Missing event title." }
        guard let events = await fetchEvents(daysAhead: max(daysAhead, 1)) else {
            return "ERROR: Calendar access denied."
        }
        guard let match = Self.bestMatch(query: query, in: events, keyPath: \.title) else {
            return "No upcoming calendar event matching '\(query)'."
        }
        let label = match.title ?? query
        do {
            try eventStore.remove(match, span: .thisEvent, commit: true)
            onBanner?("Deleted event: \(label)", 2.5)
            return "Deleted calendar event '\(label)'."
        } catch {
            return "ERROR: Failed to delete event: \(error.localizedDescription)"
        }
    }

    private func openNextMeeting() async -> String {
        guard await requestCalendarAccess() else {
            return "ERROR: Calendar access denied. Enable Bloom in System Settings > Privacy & Security > Calendars."
        }
        let now = Date()
        let windowStart = now.addingTimeInterval(-15 * 60)
        let windowEnd = now.addingTimeInterval(24 * 3600)
        let predicate = eventStore.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)
        let events = eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }

        for event in events {
            if let meetingURL = Self.extractMeetingURL(from: event) {
                let title = event.title ?? "Meeting"
                NSWorkspace.shared.open(meetingURL)
                onBanner?("Opening meeting: \(title)", 3.0)
                return "Opened meeting '\(title)': \(meetingURL.absoluteString)"
            }
        }
        return "No upcoming meetings with a Meet/Zoom/Teams/Webex link in the next 24 hours."
    }

    private static let meetingHostPatterns = [
        "meet.google.com",
        "zoom.us",
        "teams.microsoft.com",
        "webex.com",
        "webex."
    ]

    private static func extractMeetingURL(from event: EKEvent) -> URL? {
        if let url = event.url {
            let lower = url.absoluteString.lowercased()
            if meetingHostPatterns.contains(where: { lower.contains($0) }) {
                return url
            }
        }
        let combined = [event.location, event.notes]
            .compactMap { $0 }
            .joined(separator: "\n")
        guard !combined.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(combined.startIndex..<combined.endIndex, in: combined)
        for match in detector.matches(in: combined, options: [], range: range) {
            if let url = match.url {
                let lower = url.absoluteString.lowercased()
                if meetingHostPatterns.contains(where: { lower.contains($0) }) {
                    return url
                }
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func bestMatch<T>(query: String, in items: [T], keyPath: KeyPath<T, String?>) -> T? {
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        if let exact = items.first(where: { ($0[keyPath: keyPath] ?? "").lowercased() == q }) {
            return exact
        }
        if let contains = items.first(where: { ($0[keyPath: keyPath] ?? "").lowercased().contains(q) }) {
            return contains
        }
        let qTokens = Set(q.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
        guard !qTokens.isEmpty else { return nil }
        var best: (item: T, score: Int)?
        for item in items {
            let title = (item[keyPath: keyPath] ?? "").lowercased()
            let tokens = Set(title.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
            let overlap = qTokens.intersection(tokens).count
            if overlap > 0, (best == nil || overlap > best!.score) {
                best = (item, overlap)
            }
        }
        return best?.item
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func runAppleScript(_ script: String) -> String {
        guard let appleScript = NSAppleScript(source: script) else {
            return "ERROR: Failed to compile AppleScript."
        }
        var errInfo: NSDictionary?
        let result = appleScript.executeAndReturnError(&errInfo)
        if let errInfo {
            let msg = errInfo[NSAppleScript.errorMessage] as? String ?? "AppleScript error"
            return "ERROR: \(msg)"
        }
        return result.stringValue ?? "OK"
    }

    nonisolated private static func copyElementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let val else { return nil }
        guard CFGetTypeID(val) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(val, to: AXUIElement.self)
    }

    nonisolated private static func copyStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let val else { return nil }
        return val as? String
    }

    nonisolated private static func findAXElement(
        in root: AXUIElement,
        roles: Set<String>?,
        predicate: (String) -> Bool,
        maxNodes: Int = 350
    ) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var visited = 0
        while !queue.isEmpty && visited < maxNodes {
            let current = queue.removeFirst()
            visited += 1
            let role = copyStringAttr(current, kAXRoleAttribute) ?? ""
            let title = copyStringAttr(current, kAXTitleAttribute) ?? ""
            let desc = copyStringAttr(current, kAXDescriptionAttribute) ?? ""
            let label = [title, desc].filter { !$0.isEmpty }.joined(separator: " ")
            if (roles == nil || roles!.contains(role)) && !label.isEmpty && predicate(label) {
                return current
            }
            var childrenVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenVal) == .success,
               let children = childrenVal as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }
}

// MARK: - Native Apple Clock Timer Driver (AXUIElement)

enum ClockTimerDriver {
    private struct AXNode {
        let el: AXUIElement
        let role: String
        let title: String
        let desc: String
        let placeholder: String
        let value: String
        let position: CGPoint
        let size: CGSize

        var combinedLabel: String {
            [title, desc, placeholder].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    private static var didLogControls = false
    private static var didLogSliders = false

    static func startTimer(totalSeconds: Int, label: String?) async -> (ok: Bool, reason: String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission required")
        }

        let hours = totalSeconds / 3600
        let mins = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60

        guard let pid = await launchAndFocusClock() else {
            return (false, "Could not launch Clock.app")
        }

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)

            guard let windowEl = await waitForWindow(appEl: appEl, timeout: 2.5) else {
                return (false, "Clock window did not appear in AX")
            }

            // 1. Switch to Timers tab (AX click first, Cmd+4 fallback).
            let nodesBefore = collectNodes(in: windowEl, maxNodes: 400)
            if let timersTab = nodesBefore.first(where: { node in
                let r = node.role
                let l = node.combinedLabel.lowercased()
                return (r == "AXRadioButton" || r == "AXButton" || r == "AXTabButton")
                    && (l == "timers" || l == "timer")
            }) {
                _ = AXUIElementPerformAction(timersTab.el, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(320))
            } else {
                sendShortcut(keyCode: 21, flags: .maskCommand) // Cmd+4
                try? await Task.sleep(for: .milliseconds(320))
            }

            let activeWin = copyElement(appEl, kAXFocusedWindowAttribute)
                ?? copyElement(appEl, kAXMainWindowAttribute)
                ?? windowEl

            var nodes = collectNodes(in: activeWin, maxNodes: 450)
            logControlsOnce(nodes)

            // 2. If a timer is already running or paused (Cancel visible, Start missing), cancel it first.
            var startBtn = nodes.first(where: { node in
                node.role == "AXButton" && node.combinedLabel.lowercased() == "start"
            }) ?? nodes.first(where: { node in
                node.role == "AXButton" && node.combinedLabel.lowercased().contains("start")
            })

            if startBtn == nil,
               let existingCancel = nodes.first(where: { node in
                   node.role == "AXButton" && (node.combinedLabel.lowercased() == "cancel" || node.combinedLabel.lowercased().contains("cancel"))
               }) {
                print("[ClockTimer] Existing timer detected — pressing Cancel before setting new duration")
                _ = AXUIElementPerformAction(existingCancel.el, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(350))
                let refreshedWin = copyElement(appEl, kAXFocusedWindowAttribute)
                    ?? copyElement(appEl, kAXMainWindowAttribute)
                    ?? activeWin
                nodes = collectNodes(in: refreshedWin, maxNodes: 450)
                startBtn = nodes.first(where: { node in
                    node.role == "AXButton" && node.combinedLabel.lowercased() == "start"
                }) ?? nodes.first(where: { node in
                    node.role == "AXButton" && node.combinedLabel.lowercased().contains("start")
                })
            }

            guard let startBtn else {
                return (false, "Start button not found in Clock Timers tab")
            }

            let labelField = nodes.first(where: { node in
                guard node.role == "AXTextField" else { return false }
                let lower = node.combinedLabel.lowercased()
                return lower.contains("label") || lower.contains("name") || lower.contains("timer")
            })

            let sliders = nodes.filter { $0.role == "AXSlider" }
            logSlidersOnce(sliders)

            var hoursSlider: AXNode?
            var minutesSlider: AXNode?
            var secondsSlider: AXNode?

            if !sliders.isEmpty {
                for s in sliders {
                    let hay = "\(s.desc) \(s.title) \(s.value)".lowercased()
                    if hay.contains("hour") { hoursSlider = s }
                    else if hay.contains("min") { minutesSlider = s }
                    else if hay.contains("sec") { secondsSlider = s }
                }
                // Positional fallback: sort left-to-right by kAXPositionAttribute X coordinate.
                if (hoursSlider == nil || minutesSlider == nil || secondsSlider == nil) && sliders.count >= 3 {
                    let sorted = sliders.sorted { $0.position.x < $1.position.x }
                    if hoursSlider == nil { hoursSlider = sorted[0] }
                    if minutesSlider == nil { minutesSlider = sorted[1] }
                    if secondsSlider == nil { secondsSlider = sorted[2] }
                } else if minutesSlider == nil && secondsSlider == nil && sliders.count == 2 {
                    let sorted = sliders.sorted { $0.position.x < $1.position.x }
                    minutesSlider = sorted[0]
                    secondsSlider = sorted[1]
                }

                var setAny = false
                if let hs = hoursSlider {
                    let ok = setSliderValue(hs, target: hours, unit: hours == 1 ? "hour" : "hours")
                    if ok { setAny = true }
                }
                if let ms = minutesSlider {
                    let ok = setSliderValue(ms, target: mins, unit: mins == 1 ? "minute" : "minutes")
                    if ok { setAny = true }
                }
                if let ss = secondsSlider {
                    let ok = setSliderValue(ss, target: secs, unit: secs == 1 ? "second" : "seconds")
                    if ok { setAny = true }
                }
                if !setAny {
                    return (false, "Could not adjust Clock AXSlider duration wheels")
                }
            } else {
                // Legacy fallback: AXTextField / AXIncrementor / AXDateField / AXDateTimeArea.
                var hourField: AXNode?
                var minField: AXNode?
                var secField: AXNode?

                let numericCandidates = nodes.filter { node in
                    let r = node.role
                    if r == "AXIncrementor" || r == "AXStepper" || r == "AXDateField" { return true }
                    if r == "AXTextField" {
                        let lower = node.combinedLabel.lowercased()
                        if lower.contains("label") || lower.contains("name") || lower.contains("search") { return false }
                        return true
                    }
                    return false
                }

                for n in numericCandidates {
                    let lower = n.combinedLabel.lowercased()
                    if lower.contains("hour") { hourField = n }
                    else if lower.contains("min") { minField = n }
                    else if lower.contains("sec") { secField = n }
                }

                if hourField == nil && minField == nil && secField == nil && numericCandidates.count >= 3 {
                    let sorted = numericCandidates.sorted { $0.position.x < $1.position.x }
                    hourField = sorted[0]
                    minField = sorted[1]
                    secField = sorted[2]
                }

                if hourField == nil && minField == nil && secField == nil {
                    if let dateArea = nodes.first(where: { $0.role == "AXDateTimeArea" }) {
                        let str = String(format: "%02d:%02d:%02d", hours, mins, secs)
                        _ = AXUIElementSetAttributeValue(dateArea.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementPerformAction(dateArea.el, kAXPressAction as CFString)
                        try? await Task.sleep(for: .milliseconds(80))
                        _ = AXUIElementSetAttributeValue(dateArea.el, kAXValueAttribute as CFString, str as CFTypeRef)
                    } else {
                        return (false, "Duration AXSlider wheels not found in Clock Timers tab")
                    }
                } else {
                    if let hf = hourField { setNumericField(hf, value: hours) }
                    if let mf = minField { setNumericField(mf, value: mins) }
                    if let sf = secField { setNumericField(sf, value: secs) }
                }
            }

            // 3. Set optional Label field.
            if let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cleanLabel.isEmpty,
               let lf = labelField {
                setTextField(lf, text: cleanLabel)
            }

            // Wait 150ms after setting sliders so Clock enables the Start button.
            try? await Task.sleep(for: .milliseconds(150))

            // 4. Press Start.
            let pressStatus = AXUIElementPerformAction(startBtn.el, kAXPressAction as CFString)
            if pressStatus != .success {
                return (false, "AXPress on Start failed (\(pressStatus.rawValue))")
            }

            // 5. Verify timer is running (Pause/Cancel appeared, or Start disappeared/disabled with countdown).
            try? await Task.sleep(for: .milliseconds(350))
            let deadline = Date().addingTimeInterval(1.4)
            let countdownRegex = try? NSRegularExpression(pattern: #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#)

            while true {
                let verifyWin = copyElement(appEl, kAXFocusedWindowAttribute)
                    ?? copyElement(appEl, kAXMainWindowAttribute)
                    ?? activeWin
                let postNodes = collectNodes(in: verifyWin, maxNodes: 450)
                let hasStopOrPause = postNodes.contains { node in
                    guard node.role == "AXButton" else { return false }
                    let l = node.combinedLabel.lowercased()
                    return l == "pause" || l == "cancel" || l == "stop" || l.contains("pause") || l.contains("cancel")
                }
                let startStillEnabled = postNodes.contains { node in
                    guard node.role == "AXButton" && node.combinedLabel.lowercased() == "start" else { return false }
                    var enabledRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(node.el, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                       let b = enabledRef as? Bool {
                        return b
                    }
                    return true
                }
                let hasCountdownText = postNodes.contains { node in
                    guard let rx = countdownRegex else { return false }
                    let hay = node.value.isEmpty ? node.title : node.value
                    guard !hay.isEmpty else { return false }
                    return rx.firstMatch(in: hay, range: NSRange(hay.startIndex..<hay.endIndex, in: hay)) != nil
                }

                if hasStopOrPause || (!startStillEnabled && hasCountdownText) {
                    print("[ClockTimer] Verified timer started in Apple Clock (\(String(format: "%02d:%02d:%02d", hours, mins, secs)))")
                    return (true, "Started in Apple Clock")
                }
                if Date() >= deadline { break }
                try? await Task.sleep(for: .milliseconds(200))
            }

            return (false, "Could not verify running timer in Clock after pressing Start")
        }.value
    }

    static func cancelTimer() async -> (ok: Bool, reason: String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission required to cancel Clock timer.")
        }
        guard let clockApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.clock" || $0.localizedName == "Clock"
        }) else {
            return (false, "No active Apple Clock timer.")
        }
        clockApp.activate()
        try? await Task.sleep(for: .milliseconds(250))

        let pid = clockApp.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            guard let windowEl = copyElement(appEl, kAXFocusedWindowAttribute)
                ?? copyElement(appEl, kAXMainWindowAttribute) else {
                return (false, "Clock window not accessible.")
            }

            let nodes = collectNodes(in: windowEl, maxNodes: 400)
            if let timersTab = nodes.first(where: {
                ($0.role == "AXRadioButton" || $0.role == "AXButton" || $0.role == "AXTabButton")
                    && $0.combinedLabel.lowercased().contains("timer")
            }) {
                _ = AXUIElementPerformAction(timersTab.el, kAXPressAction as CFString)
                try? await Task.sleep(for: .milliseconds(250))
            }

            let activeWin = copyElement(appEl, kAXFocusedWindowAttribute)
                ?? copyElement(appEl, kAXMainWindowAttribute)
                ?? windowEl
            let postNodes = collectNodes(in: activeWin, maxNodes: 450)
            if let cancelBtn = postNodes.first(where: {
                $0.role == "AXButton" && ($0.combinedLabel.lowercased() == "cancel" || $0.combinedLabel.lowercased().contains("cancel") || $0.combinedLabel.lowercased().contains("reset"))
            }) {
                _ = AXUIElementPerformAction(cancelBtn.el, kAXPressAction as CFString)
                print("[ClockTimer] Cancelled timer in Apple Clock")
                return (true, "Cancelled in Apple Clock")
            }
            return (false, "No active timer found to cancel in Apple Clock.")
        }.value
    }

    // MARK: - Helpers

    private static func launchAndFocusClock() async -> pid_t? {
        let clockURL = URL(fileURLWithPath: "/System/Applications/Clock.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let launched = try? await NSWorkspace.shared.openApplication(at: clockURL, configuration: config)
        if let pid = launched?.processIdentifier {
            try? await Task.sleep(for: .milliseconds(450))
            return pid
        }
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if let existing = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == "com.apple.clock" || $0.localizedName == "Clock"
            }) {
                existing.activate()
                try? await Task.sleep(for: .milliseconds(350))
                return existing.processIdentifier
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    nonisolated private static func waitForWindow(appEl: AXUIElement, timeout: TimeInterval) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let win = copyElement(appEl, kAXFocusedWindowAttribute) ?? copyElement(appEl, kAXMainWindowAttribute) {
                return win
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    nonisolated private static func logControlsOnce(_ nodes: [AXNode]) {
        guard !didLogControls else { return }
        didLogControls = true
        let interesting = nodes
            .filter { ["AXButton", "AXRadioButton", "AXTabButton", "AXTextField", "AXSlider", "AXIncrementor", "AXStepper", "AXDateField", "AXDateTimeArea"].contains($0.role) }
            .prefix(45)
            .map { node in
                let label = node.combinedLabel.isEmpty ? "(no label)" : node.combinedLabel
                let val = node.value.isEmpty ? "" : " val=\(node.value)"
                return "\(node.role)[\(label)\(val)]"
            }
        print("[ClockTimer] Found controls: \(interesting.joined(separator: ", "))")
    }

    nonisolated private static func logSlidersOnce(_ sliders: [AXNode]) {
        guard !didLogSliders else { return }
        didLogSliders = true
        let summaries = sliders.map { s in
            let actions = copyActionNames(s.el).joined(separator: "/")
            return "AXSlider(desc=\"\(s.desc)\", title=\"\(s.title)\", value=\"\(s.value)\", actions=[\(actions)], x=\(Int(s.position.x)))"
        }
        print("[ClockTimer] Sliders: \(summaries.joined(separator: " | "))")
    }

    nonisolated private static func readSliderInt(_ el: AXUIElement) -> Int? {
        var valRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &valRef) == .success, let v = valRef {
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String, let parsed = extractFirstInt(from: s) { return parsed }
        }
        if let desc = copyString(el, kAXDescriptionAttribute), let parsed = extractFirstInt(from: desc) {
            return parsed
        }
        if let title = copyString(el, kAXTitleAttribute), let parsed = extractFirstInt(from: title) {
            return parsed
        }
        return nil
    }

    nonisolated private static func extractFirstInt(from text: String) -> Int? {
        let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted).first(where: { !$0.isEmpty })
        return digits.flatMap { Int($0) }
    }

    nonisolated private static func copyActionNames(_ el: AXUIElement) -> [String] {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(el, &actionsRef) == .success,
              let list = actionsRef as? [String] else { return [] }
        return list
    }

    nonisolated private static func setSliderValue(_ node: AXNode, target: Int, unit: String) -> Bool {
        let current0 = readSliderInt(node.el) ?? 0
        if current0 == target { return true }

        // 1. If kAXValueAttribute is settable, try integer and formatted string.
        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(node.el, kAXValueAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            _ = AXUIElementSetAttributeValue(node.el, kAXValueAttribute as CFString, NSNumber(value: target))
            usleep(25_000)
            if readSliderInt(node.el) == target { return true }

            _ = AXUIElementSetAttributeValue(node.el, kAXValueAttribute as CFString, "\(target) \(unit)" as CFTypeRef)
            usleep(25_000)
            if readSliderInt(node.el) == target { return true }
        }

        // 2. Catalyst picker wheels: step via AXIncrement / AXDecrement (capped at 60 steps, 10ms pause).
        let actions = Set(copyActionNames(node.el))
        let incAction = kAXIncrementAction as String
        let decAction = kAXDecrementAction as String
        if actions.contains(incAction) || actions.contains(decAction) {
            for _ in 0..<60 {
                let cur = readSliderInt(node.el) ?? 0
                if cur == target { return true }
                let stepAction = cur < target ? kAXIncrementAction : kAXDecrementAction
                let status = AXUIElementPerformAction(node.el, stepAction as CFString)
                if status != .success { break }
                usleep(10_000)
            }
            if readSliderInt(node.el) == target { return true }
        }

        // 3. Fallback: click center of slider and press Up (126) / Down (125) arrow keys.
        let center = CGPoint(
            x: node.position.x + max(node.size.width / 2.0, 10.0),
            y: node.position.y + max(node.size.height / 2.0, 10.0)
        )
        clickPoint(center)
        usleep(50_000)
        for _ in 0..<60 {
            let cur = readSliderInt(node.el) ?? 0
            if cur == target { return true }
            let arrowKey: CGKeyCode = cur < target ? 126 : 125 // Up / Down
            sendShortcut(keyCode: arrowKey, flags: [])
            usleep(20_000)
        }
        return readSliderInt(node.el) == target
    }

    nonisolated private static func clickPoint(_ point: CGPoint) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
        down.post(tap: .cghidEventTap)
        usleep(15_000)
        up.post(tap: .cghidEventTap)
    }

    nonisolated private static func setNumericField(_ node: AXNode, value: Int) {
        let strVal = String(format: "%02d", max(0, value))
        _ = AXUIElementSetAttributeValue(node.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let s1 = AXUIElementSetAttributeValue(node.el, kAXValueAttribute as CFString, strVal as CFTypeRef)
        if s1 == .success { return }
        let s2 = AXUIElementSetAttributeValue(node.el, kAXValueAttribute as CFString, NSNumber(value: value))
        if s2 == .success { return }
        // Fallback: click/focus + Cmd+A + type digits.
        _ = AXUIElementPerformAction(node.el, kAXPressAction as CFString)
        usleep(60_000)
        sendShortcut(keyCode: 0, flags: .maskCommand) // Cmd+A
        usleep(40_000)
        typeDigits(strVal)
    }

    nonisolated private static func setTextField(_ node: AXNode, text: String) {
        _ = AXUIElementSetAttributeValue(node.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if AXUIElementSetAttributeValue(node.el, kAXValueAttribute as CFString, text as CFTypeRef) == .success {
            return
        }
        _ = AXUIElementPerformAction(node.el, kAXPressAction as CFString)
        usleep(60_000)
        sendShortcut(keyCode: 0, flags: .maskCommand) // Cmd+A
        usleep(40_000)
        typeUnicodeString(text)
    }

    nonisolated private static func sendShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    nonisolated private static func typeDigits(_ digits: String) {
        let map: [Character: CGKeyCode] = [
            "0": 29, "1": 18, "2": 19, "3": 20, "4": 21,
            "5": 23, "6": 22, "7": 26, "8": 28, "9": 25
        ]
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        for ch in digits {
            guard let code = map[ch],
                  let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { continue }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            usleep(25_000)
        }
    }

    nonisolated private static func typeUnicodeString(_ text: String) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        var utf16 = Array(text.utf16)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    nonisolated private static func collectNodes(in root: AXUIElement, maxNodes: Int) -> [AXNode] {
        var result: [AXNode] = []
        var queue: [AXUIElement] = [root]
        var idx = 0
        while idx < queue.count && result.count < maxNodes {
            let el = queue[idx]
            idx += 1
            let role = copyString(el, kAXRoleAttribute) ?? ""
            let title = copyString(el, kAXTitleAttribute) ?? ""
            let desc = copyString(el, kAXDescriptionAttribute) ?? ""
            let placeholder = copyString(el, kAXPlaceholderValueAttribute) ?? ""
            let value: String = {
                var valRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &valRef) == .success,
                      let v = valRef else { return "" }
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
                return ""
            }()
            let pos: CGPoint = {
                var posRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                      let v = posRef, CFGetTypeID(v) == AXValueGetTypeID() else { return .zero }
                var pt = CGPoint.zero
                return AXValueGetValue(unsafeDowncast(v, to: AXValue.self), .cgPoint, &pt) ? pt : .zero
            }()
            let size: CGSize = {
                var sizeRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let v = sizeRef, CFGetTypeID(v) == AXValueGetTypeID() else { return .zero }
                var sz = CGSize.zero
                return AXValueGetValue(unsafeDowncast(v, to: AXValue.self), .cgSize, &sz) ? sz : .zero
            }()
            result.append(AXNode(el: el, role: role, title: title, desc: desc, placeholder: placeholder, value: value, position: pos, size: size))

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return result
    }

    nonisolated private static func copyElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
              let v = val, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(v, to: AXUIElement.self)
    }

    nonisolated private static func copyString(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
              let s = val as? String else { return nil }
        return s
    }
}
