import AppKit
import CoreGraphics
import Darwin
import Foundation
import Vision

/// Consolidated screenshot, screen recording, offline Vision OCR, clipboard & browser tab tool (`capture_and_clipboard`).
@MainActor
final class CaptureClipboardTool {
    static let shared = CaptureClipboardTool()

    private var recordingProcess: Process?
    private var recordingOutputURL: URL?

    var onBanner: ((String, TimeInterval) -> Void)?

    private init() {}

    /// Cleanly finalize/stop any active recording when the app quits.
    func shutdown() {
        if let proc = recordingProcess, proc.isRunning {
            kill(proc.processIdentifier, SIGINT)
            proc.waitUntilExit()
        }
        recordingProcess = nil
        recordingOutputURL = nil
    }

    func execute(action rawAction: String, text: String? = nil, path: String? = nil, app: String? = nil) async -> String {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "screenshot_screen", "screenshot":
            return await screenshotScreen(path: path)
        case "screenshot_window_clipboard", "screenshot_window":
            return await screenshotWindowClipboard()
        case "start_screen_recording", "start_recording":
            return startScreenRecording(path: path)
        case "stop_screen_recording", "stop_recording":
            return await stopScreenRecording()
        case "ocr_screen":
            return await ocrScreen()
        case "ocr_latest_screenshot":
            return await ocrLatestScreenshot()
        case "get_clipboard", "read_clipboard":
            return getClipboard()
        case "set_clipboard", "copy_text":
            return setClipboard(text ?? "")
        case "strip_clipboard_formatting", "plain_clipboard":
            return stripClipboardFormatting()
        case "save_clipboard_image":
            return saveClipboardImage(path: path)
        case "copy_browser_url", "get_browser_url":
            return copyBrowserURL(app: app)
        case "export_browser_tabs", "list_browser_tabs":
            return exportBrowserTabs(app: app)
        default:
            return "ERROR: Unknown capture_and_clipboard action '\(rawAction)'."
        }
    }

    // MARK: - Screenshots & Recording

    private func screenshotScreen(path rawPath: String?) async -> String {
        let url = rawPath.flatMap { !$0.isEmpty ? URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) : nil }
            ?? defaultDesktopURL(prefix: "Bloom-Screenshot", ext: "png")
        let res = await runProcess("/usr/sbin/screencapture", ["-x", url.path])
        if res.hasPrefix("ERROR") { return res }
        onBanner?("Saved screenshot", 2.0)
        return "Saved screenshot to \(url.path)."
    }

    private func screenshotWindowClipboard() async -> String {
        guard let windowID = frontmostWindowID() else {
            // Fallback to full screen clipboard capture if window ID unavailable.
            let res = await runProcess("/usr/sbin/screencapture", ["-x", "-c"])
            if res.hasPrefix("ERROR") { return res }
            onBanner?("Screenshot copied", 2.0)
            return "Copied full screen screenshot to clipboard (no front window ID found)."
        }
        let res = await runProcess("/usr/sbin/screencapture", ["-x", "-c", "-l", "\(windowID)"])
        if res.hasPrefix("ERROR") { return res }
        onBanner?("Window copied to clipboard", 2.0)
        return "Copied frontmost window screenshot (ID \(windowID)) to clipboard."
    }

    private func startScreenRecording(path rawPath: String?) -> String {
        if let proc = recordingProcess, proc.isRunning {
            return "Screen recording is already running (\(recordingOutputURL?.lastPathComponent ?? "recording.mov"))."
        }
        let url = rawPath.flatMap { !$0.isEmpty ? URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) : nil }
            ?? defaultDesktopURL(prefix: "Bloom-Recording", ext: "mov")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-v", url.path]
        do {
            try proc.run()
            recordingProcess = proc
            recordingOutputURL = url
            onBanner?("Recording started", 2.5)
            return "Started screen recording -> \(url.path)."
        } catch {
            return "ERROR: Failed to start screen recording: \(error.localizedDescription)"
        }
    }

    private func stopScreenRecording() async -> String {
        guard let proc = recordingProcess, proc.isRunning else {
            return "No active screen recording to stop."
        }
        let outURL = recordingOutputURL
        kill(proc.processIdentifier, SIGINT)
        await Task.detached(priority: .userInitiated) {
            proc.waitUntilExit()
        }.value
        recordingProcess = nil
        recordingOutputURL = nil
        if let outURL, FileManager.default.fileExists(atPath: outURL.path) {
            NSWorkspace.shared.open(outURL)
            onBanner?("Recording saved", 2.5)
            return "Stopped recording and opened \(outURL.path)."
        }
        return "Stopped screen recording."
    }

    // MARK: - Offline Apple Vision OCR

    private func ocrScreen() async -> String {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bloom-ocr-\(Int(Date().timeIntervalSince1970)).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let cap = await runProcess("/usr/sbin/screencapture", ["-x", tempURL.path])
        if cap.hasPrefix("ERROR") { return cap }
        return await runOCR(on: tempURL)
    }

    private func ocrLatestScreenshot() async -> String {
        guard let url = FileOpsTool.shared.latestScreenshot() else {
            return "No screenshot found on Desktop."
        }
        return await runOCR(on: url)
    }

    private func runOCR(on imageURL: URL) async -> String {
        let extracted: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            guard let image = NSImage(contentsOf: imageURL),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return .failure(NSError(domain: "BloomOCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to load image for OCR."]))
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                return .success(lines.joined(separator: "\n"))
            } catch {
                return .failure(error)
            }
        }.value

        switch extracted {
        case .success(let rawText):
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "No readable text found in image." }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(trimmed, forType: .string)
            onBanner?("OCR text copied (\(trimmed.count) chars)", 2.5)
            return SafetyGate.wrapUntrustedData(trimmed)
        case .failure(let err):
            return "ERROR: OCR failed: \(err.localizedDescription)"
        }
    }

    // MARK: - Clipboard

    private func getClipboard() -> String {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if text.isEmpty { return "Clipboard is empty (no plain text)." }
        return SafetyGate.wrapUntrustedData(text)
    }

    private func setClipboard(_ text: String) -> String {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        onBanner?("Copied to clipboard", 1.8)
        return "Copied \(text.count) chars to clipboard."
    }

    private func stripClipboardFormatting() -> String {
        let pb = NSPasteboard.general
        guard let plain = pb.string(forType: .string) else {
            return "No text on clipboard to strip formatting from."
        }
        pb.clearContents()
        pb.setString(plain, forType: .string)
        onBanner?("Clipboard converted to plain text", 2.0)
        return "Stripped formatting from clipboard (\(plain.count) chars plain text)."
    }

    private func saveClipboardImage(path rawPath: String?) -> String {
        let pb = NSPasteboard.general
        guard let image = NSImage(pasteboard: pb),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return "ERROR: No image found on clipboard."
        }
        let url = rawPath.flatMap { !$0.isEmpty ? URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) : nil }
            ?? defaultDesktopURL(prefix: "Bloom-Clipboard", ext: "png")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
            onBanner?("Saved clipboard image", 2.0)
            return "Saved clipboard image to \(url.path)."
        } catch {
            return "ERROR: Failed to save clipboard image: \(error.localizedDescription)"
        }
    }

    // MARK: - Browser URL & Tabs

    private func copyBrowserURL(app rawApp: String?) -> String {
        let browser = resolveBrowserName(rawApp)
        let script: String
        if browser == "Safari" {
            script = "tell application \"Safari\" to return URL of current tab of front window"
        } else {
            script = "tell application \"\(browser)\" to return URL of active tab of front window"
        }
        let out = runAppleScript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("ERROR") || out.isEmpty { return out.isEmpty ? "No active URL found in \(browser)." : out }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(out, forType: .string)
        onBanner?("Copied URL", 2.0)
        return "Copied \(browser) URL: \(out)"
    }

    private func exportBrowserTabs(app rawApp: String?) -> String {
        let browser = resolveBrowserName(rawApp)
        let script: String
        if browser == "Safari" {
            script = """
            tell application "Safari"
                set out to ""
                repeat with t in tabs of front window
                    set out to out & (name of t) & " — " & (URL of t) & linefeed
                end repeat
                return out
            end tell
            """
        } else {
            script = """
            tell application "\(browser)"
                set out to ""
                repeat with t in tabs of front window
                    set out to out & (title of t) & " — " & (URL of t) & linefeed
                end repeat
                return out
            end tell
            """
        }
        let out = runAppleScript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("ERROR") { return out }
        if out.isEmpty { return "No tabs found in \(browser)." }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(out, forType: .string)
        let count = out.components(separatedBy: .newlines).count
        onBanner?("Exported \(count) tabs to clipboard", 2.2)
        return SafetyGate.wrapUntrustedData(out)
    }

    // MARK: - Helpers

    private func resolveBrowserName(_ rawApp: String?) -> String {
        if let raw = rawApp?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let lower = raw.lowercased()
            if lower.contains("safari") { return "Safari" }
            if lower.contains("brave") { return "Brave Browser" }
            if lower.contains("chrome") { return "Google Chrome" }
            if lower.contains("arc") { return "Arc" }
            return raw
        }
        if let front = NSWorkspace.shared.frontmostApplication?.localizedName {
            let lower = front.lowercased()
            if lower.contains("safari") { return "Safari" }
            if lower.contains("brave") { return "Brave Browser" }
            if lower.contains("chrome") { return "Google Chrome" }
            if lower.contains("arc") { return "Arc" }
        }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
        for candidate in ["Brave Browser", "Google Chrome", "Safari", "Arc"] {
            if running.contains(candidate) { return candidate }
        }
        return "Safari"
    }

    private func frontmostWindowID() -> CGWindowID? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let winID = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            return winID
        }
        return nil
    }

    private func defaultDesktopURL(prefix: String, ext: String) -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd-HHmmss"
        let stamp = df.string(from: Date())
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop")
            .appendingPathComponent("\(prefix)-\(stamp).\(ext)")
    }

    private func runProcess(_ executable: String, _ args: [String]) async -> String {
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            let pipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return proc.terminationStatus == 0 ? out : "ERROR (\(proc.terminationStatus)): \(out)"
            } catch {
                return "ERROR: \(error.localizedDescription)"
            }
        }.value
    }

    private func runAppleScript(_ script: String) -> String {
        guard let appleScript = NSAppleScript(source: script) else {
            return "ERROR: Failed to compile AppleScript."
        }
        var errInfo: NSDictionary?
        let result = appleScript.executeAndReturnError(&errInfo)
        if let errInfo {
            let msg = errInfo[NSAppleScript.errorMessage] as? String ?? "AppleScript error"
            return "ERROR: \(msg)"
        }
        return result.stringValue ?? ""
    }
}
