import AppKit
import Foundation

/// Orchestrates named parallel CLI sessions across macOS Terminal.app (and iTerm2 when installed/frontmost)
/// via AppleScript, guarded with canAutomateWithoutPrompt to prevent surprise mid-command TCC dialogs.
@MainActor
final class CLIOrchestrator {
    struct CLISession: Sendable {
        let app: String
        let windowID: Int
        let tabIndex: Int
    }

    private var sessions: [String: CLISession] = [:]

    private static let terminalBundleID = "com.apple.Terminal"
    private static let itermBundleID = "com.googlecode.iterm2"

    private func resolveTerminalApp(preferred: String?) -> (name: String, bundleID: String, isITerm: Bool) {
        let pref = (preferred ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let itermInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.itermBundleID) != nil
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()

        if pref.contains("iterm") && itermInstalled {
            return ("iTerm2", Self.itermBundleID, true)
        }
        if pref.contains("terminal") {
            return ("Terminal", Self.terminalBundleID, false)
        }
        if itermInstalled && frontBundle == Self.itermBundleID {
            return ("iTerm2", Self.itermBundleID, true)
        }
        return ("Terminal", Self.terminalBundleID, false)
    }

    private func normalizedKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func buildShellCommand(command: String?, directory: String?) -> String? {
        var parts: [String] = []
        if let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            parts.append("cd \(shellQuote(expanded))")
        }
        if let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            parts.append(cmd)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " && ")
    }

    private func ensureAppRunningAndCheckAutomation(appName: String, bundleID: String) async -> Bool {
        if NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier?.lowercased() == bundleID.lowercased() }) == nil {
            _ = await MacExecutor.runProcess(executablePath: "/usr/bin/open", arguments: ["-a", appName], timeout: 3.0)
            try? await Task.sleep(for: .milliseconds(500))
        }
        return MacExecutor.canAutomateWithoutPrompt(bundleID: bundleID)
    }

    // MARK: - Operations

    func openTab(
        name: String,
        command: String? = nil,
        directory: String? = nil,
        app: String? = nil
    ) async -> String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return "ERROR: cli_open_tab requires a non-empty tab name" }
        let key = normalizedKey(cleanName)
        let target = resolveTerminalApp(preferred: app)

        guard await ensureAppRunningAndCheckAutomation(appName: target.name, bundleID: target.bundleID) else {
            return "ERROR: Automation permission required to control \(target.name). Grant Automation access in System Settings -> Privacy & Security -> Automation."
        }

        let fullCmd = buildShellCommand(command: command, directory: directory)

        // Reuse existing tracked tab with the same name if still open.
        if let existing = sessions[key], existing.app == target.name {
            if let cmd = fullCmd {
                let sendRes = await send(tabName: cleanName, command: cmd)
                if !sendRes.hasPrefix("ERROR:") {
                    return "Reused CLI tab '\(cleanName)' in \(target.name) and ran command"
                }
            } else {
                if await focusSession(existing) {
                    return "Switched to existing CLI tab '\(cleanName)' in \(target.name)"
                }
            }
            sessions.removeValue(forKey: key)
        }

        let escapedName = MacExecutor.escapeAppleScriptString(cleanName)
        let escapedCmd = fullCmd.map { MacExecutor.escapeAppleScriptString($0) } ?? ""

        if target.isITerm {
            let script = """
            tell application "iTerm2"
                activate
                if (count of windows) = 0 then
                    create window with default profile
                    set newTab to current tab of current window
                else
                    tell current window
                        set newTab to (create tab with default profile)
                    end tell
                end if
                set winID to id of current window
                set tabIdx to count of tabs of current window
                tell current session of newTab
                    set name to "\(escapedName)"
                    \(escapedCmd.isEmpty ? "" : "write text \"\(escapedCmd)\"")
                end tell
                return (winID as text) & "," & (tabIdx as text)
            end tell
            """
            let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 3.0)
            guard res.exitCode == 0 else {
                return "ERROR: Failed to open iTerm2 tab '\(cleanName)': \(res.output)"
            }
            let parts = res.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
            if parts.count == 2 {
                sessions[key] = CLISession(app: target.name, windowID: parts[0], tabIndex: parts[1])
            }
            print("[CLI] Opened iTerm2 tab '\(cleanName)' (cmd=\(fullCmd ?? "none"))")
            return "Opened iTerm2 tab '\(cleanName)'" + (fullCmd.map { " and ran: \($0)" } ?? "")
        }

        // Terminal.app: open a new tab via Cmd+T when a window already exists (or do script "" for first window).
        let script = """
        tell application "Terminal"
            activate
            if (count of windows) = 0 then
                set newTab to do script ""
                set targetWin to front window
            else
                set targetWin to front window
                tell application "System Events" to tell process "Terminal" to keystroke "t" using command down
                delay 0.25
                set newTab to selected tab of targetWin
            end if
            set winID to id of targetWin
            set tabIdx to count of tabs of targetWin
            set custom title of newTab to "\(escapedName)"
            set title displays custom title of newTab to true
            \(escapedCmd.isEmpty ? "" : "do script \"\(escapedCmd)\" in newTab")
            return (winID as text) & "," & (tabIdx as text)
        end tell
        """
        let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 4.0)
        guard res.exitCode == 0 else {
            return "ERROR: Failed to open Terminal tab '\(cleanName)': \(res.output)"
        }
        let parts = res.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
        if parts.count == 2 {
            sessions[key] = CLISession(app: target.name, windowID: parts[0], tabIndex: parts[1])
        }
        print("[CLI] Opened Terminal tab '\(cleanName)' (cmd=\(fullCmd ?? "none"))")
        return "Opened Terminal tab '\(cleanName)'" + (fullCmd.map { " and ran: \($0)" } ?? "")
    }

    func send(tabName: String, command: String) async -> String {
        let cleanName = tabName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalizedKey(cleanName)
        guard let session = sessions[key] else {
            return "ERROR: Unknown CLI tab '\(cleanName)'. Open it first with cli_open_tab or check cli_list_tabs."
        }
        let bundleID = (session.app == "iTerm2") ? Self.itermBundleID : Self.terminalBundleID
        guard MacExecutor.canAutomateWithoutPrompt(bundleID: bundleID) else {
            return "ERROR: Automation permission required to send to \(session.app)"
        }

        let upper = command.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isCtrlC = (upper == "CTRL_C")
        let isCtrlD = (upper == "CTRL_D")

        if session.app == "iTerm2" {
            let payload: String
            if isCtrlC {
                payload = "write text (ASCII character 3) newline no"
            } else if isCtrlD {
                payload = "write text (ASCII character 4) newline no"
            } else {
                payload = "write text \"\(MacExecutor.escapeAppleScriptString(command))\""
            }
            let script = """
            tell application "iTerm2"
                set targetWin to window id \(session.windowID)
                set targetTab to tab \(session.tabIndex) of targetWin
                tell current session of targetTab
                    \(payload)
                end tell
                return "OK"
            end tell
            """
            let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.5)
            return (res.exitCode == 0 && res.output.contains("OK"))
                ? "Sent to iTerm2 tab '\(cleanName)': \(command)"
                : "ERROR: Failed to send to iTerm2 tab '\(cleanName)': \(res.output)"
        }

        let payload: String
        if isCtrlC {
            payload = "do script (ASCII character 3) in targetTab"
        } else if isCtrlD {
            payload = "do script (ASCII character 4) in targetTab"
        } else {
            payload = "do script \"\(MacExecutor.escapeAppleScriptString(command))\" in targetTab"
        }
        let script = """
        tell application "Terminal"
            set targetWin to window id \(session.windowID)
            set targetTab to tab \(session.tabIndex) of targetWin
            \(payload)
            return "OK"
        end tell
        """
        let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.5)
        if res.exitCode == 0 && res.output.contains("OK") {
            print("[CLI] Sent to Terminal tab '\(cleanName)': \(command)")
            return "Sent to Terminal tab '\(cleanName)': \(command)"
        }
        return "ERROR: Failed to send to Terminal tab '\(cleanName)': \(res.output)"
    }

    func readOutput(tabName: String, lines: Int = 40) async -> String {
        let cleanName = tabName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalizedKey(cleanName)
        let lineCount = min(max(lines, 1), 200)
        guard let session = sessions[key] else {
            return "ERROR: Unknown CLI tab '\(cleanName)'."
        }
        let bundleID = (session.app == "iTerm2") ? Self.itermBundleID : Self.terminalBundleID
        guard MacExecutor.canAutomateWithoutPrompt(bundleID: bundleID) else {
            return "ERROR: Automation permission required to read \(session.app)"
        }

        let script: String
        if session.app == "iTerm2" {
            script = """
            tell application "iTerm2"
                set targetWin to window id \(session.windowID)
                set targetTab to tab \(session.tabIndex) of targetWin
                return contents of current session of targetTab
            end tell
            """
        } else {
            script = """
            tell application "Terminal"
                set targetWin to window id \(session.windowID)
                set targetTab to tab \(session.tabIndex) of targetWin
                return contents of targetTab
            end tell
            """
        }

        let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.5)
        guard res.exitCode == 0 else {
            return "ERROR: Failed to read tab '\(cleanName)': \(res.output)"
        }
        let allLines = res.output.components(separatedBy: .newlines)
        let tail = allLines.suffix(lineCount).joined(separator: "\n")
        return "[\(cleanName) - last \(min(lineCount, allLines.count)) lines]\n\(tail)"
    }

    func listTabs(app: String? = nil) async -> String {
        let target = resolveTerminalApp(preferred: app)
        guard MacExecutor.canAutomateWithoutPrompt(bundleID: target.bundleID) else {
            return "No accessible open tabs in \(target.name) (not running or Automation not granted)."
        }

        let script: String
        if target.isITerm {
            script = """
            set out to ""
            tell application "iTerm2"
                repeat with w in windows
                    set wid to id of w
                    set tc to count of tabs of w
                    repeat with t from 1 to tc
                        set nm to name of current session of tab t of w
                        set out to out & wid & "\t" & t & "\t" & nm & "\tunknown" & linefeed
                    end repeat
                end repeat
            end tell
            return out
            """
        } else {
            script = """
            set out to ""
            tell application "Terminal"
                repeat with w in windows
                    set wid to id of w
                    set tc to count of tabs of w
                    repeat with t from 1 to tc
                        set tb to tab t of w
                        set nm to custom title of tb
                        if nm is "" then set nm to (tty of tb)
                        set isBusy to busy of tb
                        set out to out & wid & "\t" & t & "\t" & nm & "\t" & (isBusy as text) & linefeed
                    end repeat
                end repeat
            end tell
            return out
            """
        }

        let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.5)
        guard res.exitCode == 0 else {
            return "ERROR: Failed to list \(target.name) tabs: \(res.output)"
        }
        let rows = res.output.split(whereSeparator: \.isNewline).map(String.init)
        guard !rows.isEmpty else {
            return "No open tabs in \(target.name)."
        }
        var lines: [String] = []
        for row in rows {
            let cols = row.components(separatedBy: "\t")
            guard cols.count >= 4 else { continue }
            lines.append("win=\(cols[0]) tab=\(cols[1]) name=\"\(cols[2])\" busy=\(cols[3])")
        }
        return "\(target.name) tabs (\(lines.count)):\n" + lines.joined(separator: "\n")
    }

    private func focusSession(_ session: CLISession) async -> Bool {
        let bundleID = (session.app == "iTerm2") ? Self.itermBundleID : Self.terminalBundleID
        guard MacExecutor.canAutomateWithoutPrompt(bundleID: bundleID) else { return false }
        let script: String
        if session.app == "iTerm2" {
            script = """
            tell application "iTerm2"
                activate
                set targetWin to window id \(session.windowID)
                select targetWin
                select tab \(session.tabIndex) of targetWin
                return "OK"
            end tell
            """
        } else {
            script = """
            tell application "Terminal"
                activate
                set targetWin to window id \(session.windowID)
                set selected tab of targetWin to tab \(session.tabIndex) of targetWin
                set index of targetWin to 1
                return "OK"
            end tell
            """
        }
        let res = await MacExecutor.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.0)
        return res.exitCode == 0 && res.output.contains("OK")
    }
}
