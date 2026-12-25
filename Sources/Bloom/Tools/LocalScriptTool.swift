import Darwin
import Foundation

/// Sandboxed local script execution tool (`run_local_script`) supporting python3 and bash.
/// Hard-blocks destructive patterns, requires SafetyGate confirmation for mutations/network/system changes,
/// supports dry_run previews, respects working_dir scope, and enforces a 30s timeout + 4,000-char output cap.
enum LocalScriptTool {
    private static let maxOutputChars = 4_000
    private static let timeoutSeconds: TimeInterval = 30.0

    private static let hardBlockedPatterns: [(label: String, regex: NSRegularExpression)] = {
        let specs: [(String, String)] = [
            ("rm -rf", #"\brm\s+-[a-zA-Z]*r[a-zA-Z]*f|\brm\s+-[a-zA-Z]*f[a-zA-Z]*r|\brm\s+--recursive\s+--force"#),
            ("mkfs", #"\bmkfs(?:\.[a-z0-9]+)?\b"#),
            ("dd", #"\bdd\s+if="#),
            ("sudo", #"\bsudo\b"#),
            ("curl | sh", #"\bcurl\b[^|\n]*\|\s*(?:ba|z)?sh\b"#),
            ("wget | sh", #"\bwget\b[^|\n]*\|\s*(?:ba|z)?sh\b"#),
            ("system path mutation", #"(?:>|>>|\brm\b|\bmv\b|\bcp\b|\bchmod\b|\bchown\b|\bshutil\.rmtree\b|\bos\.remove\b)[^\n]*(?:/System|/Library\b(?!\/Application Support\/Bloom))"#),
            ("ssh access", #"~/\.ssh|\.ssh/"#),
            ("API key access", #"\.bloom_api_key|\.apikeys\.json"#)
        ]
        return specs.compactMap { label, pattern in
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (label, rx)
        }
    }()

    private static let mutatingOrNetworkPatterns: [(label: String, regex: NSRegularExpression)] = {
        let specs: [(String, String)] = [
            ("file write/modify", #"(?:\bopen\([^)]*['"][wa+]['"]|\bwrite_text\b|\bwrite_bytes\b|\bshutil\.(?:move|copy|rmtree)\b|\bos\.(?:remove|unlink|rename|replace|rmdir|makedirs)\b|\bPath\([^)]*\)\.(?:unlink|rename|replace|write_)|\.save\(|(?<!-)>{1,2}\s*[^&\s])"#),
            ("file deletion", #"\b(?:rm|unlink|trash)\b"#),
            ("network request", #"\b(?:requests\.|urllib\.request|httpx\.|aiohttp|curl\s|wget\s|fetch\(|socket\.socket)"#),
            ("system settings", #"\b(?:defaults\s+write|launchctl|networksetup|pmset\s+-|scutil|diskutil\s+(?:erase|partition|unmount)|killall|pkill|osascript)"#),
            ("subprocess", #"\b(?:subprocess\.|os\.system|os\.popen)"#)
        ]
        return specs.compactMap { label, pattern in
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (label, rx)
        }
    }()

    static func checkSafety(
        language: String,
        code: String,
        workingDir: String?,
        description: String,
        dryRun: Bool
    ) -> SafetyCheckResult {
        let range = NSRange(code.startIndex..<code.endIndex, in: code)
        for (label, rx) in hardBlockedPatterns {
            if rx.firstMatch(in: code, options: [], range: range) != nil {
                return .blocked("BLOCKED: Script contains forbidden operation (\(label)).")
            }
        }
        if dryRun {
            return .allowed
        }
        var hitLabels: [String] = []
        for (label, rx) in mutatingOrNetworkPatterns {
            if rx.firstMatch(in: code, options: [], range: range) != nil {
                hitLabels.append(label)
            }
        }
        if !hitLabels.isEmpty {
            let scope = (workingDir?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? workingDir!
                : "~/ (default)"
            let reason = hitLabels.joined(separator: ", ")
            let summary = description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(language) script"
                : description
            return .requiresConfirmation("Run \(language) script (\(reason))?\nTask: \(summary)\nScope: \(scope)")
        }
        return .allowed
    }

    static func execute(
        language rawLang: String,
        code: String,
        workingDir: String?,
        description: String,
        dryRun: Bool
    ) async -> String {
        let lang = rawLang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lang == "python3" || lang == "python" || lang == "bash" || lang == "sh" else {
            return "ERROR: Unsupported language '\(rawLang)'. Use 'python3' or 'bash'."
        }
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            return "ERROR: Empty script code."
        }

        // Re-verify hard blocklist inside execute as defense-in-depth.
        let range = NSRange(trimmedCode.startIndex..<trimmedCode.endIndex, in: trimmedCode)
        for (label, rx) in hardBlockedPatterns {
            if rx.firstMatch(in: trimmedCode, options: [], range: range) != nil {
                return "BLOCKED: Script contains forbidden operation (\(label))."
            }
        }

        let resolvedDir: URL = {
            if let wd = workingDir?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
                let expanded = (wd as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded)
            }
            return FileManager.default.homeDirectoryForCurrentUser
        }()

        guard FileManager.default.fileExists(atPath: resolvedDir.path) else {
            return "ERROR: working_dir does not exist: '\(resolvedDir.path)'."
        }

        if dryRun {
            return "[DRY RUN — NO CHANGES MADE]\nLanguage: \(lang)\nScope: \(resolvedDir.path)\nDescription: \(description)\nCode preview:\n\(String(trimmedCode.prefix(800)))"
        }

        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()

            if lang == "python3" || lang == "python" {
                let pythonPath = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
                    .first(where: { FileManager.default.fileExists(atPath: $0) }) ?? "/usr/bin/python3"
                proc.executableURL = URL(fileURLWithPath: pythonPath)
                proc.arguments = ["-c", trimmedCode]
            } else {
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = ["-lc", trimmedCode]
            }

            proc.currentDirectoryURL = resolvedDir
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe
            // Strip sensitive env variables from child scripts.
            var env = ProcessInfo.processInfo.environment
            for k in env.keys where k.contains("API_KEY") || k.contains("TOKEN") || k.contains("SECRET") {
                env.removeValue(forKey: k)
            }
            env["BLOOM_WORKING_DIR"] = resolvedDir.path
            proc.environment = env

            do {
                try proc.run()
            } catch {
                return "ERROR: Failed to start \(lang): \(error.localizedDescription)"
            }

            var didTimeout = false
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if proc.isRunning {
                    didTimeout = true
                    kill(proc.processIdentifier, SIGTERM)
                    usleep(150_000)
                    if proc.isRunning {
                        kill(proc.processIdentifier, SIGKILL)
                    }
                }
            }
            timer.resume()
            proc.waitUntilExit()
            timer.cancel()

            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let outText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            var combined = ""
            if didTimeout {
                combined += "ERROR: Script timed out after \(Int(timeoutSeconds))s.\n"
            }
            if !outText.isEmpty {
                combined += outText
            }
            if !errText.isEmpty {
                if !combined.isEmpty { combined += "\n[stderr]\n" }
                combined += errText
            }
            if combined.isEmpty {
                combined = proc.terminationStatus == 0 ? "OK (exit 0, no output)" : "ERROR (exit \(proc.terminationStatus))"
            } else if proc.terminationStatus != 0 && !didTimeout {
                combined = "EXIT \(proc.terminationStatus):\n" + combined
            }

            if combined.count > maxOutputChars {
                return String(combined.prefix(maxOutputChars)) + "\n… [truncated at \(maxOutputChars) chars]"
            }
            return combined
        }.value
    }
}
