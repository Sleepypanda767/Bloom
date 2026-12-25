import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import Darwin
import Foundation

/// Consolidated native macOS system control tool (`system_control`).
@MainActor
final class SystemControlTool {
    static let shared = SystemControlTool()

    private let speechSynthesizer = AVSpeechSynthesizer()
    private var caffeinateProcess: Process?
    private var sayProcess: Process?

    var onBanner: ((String, TimeInterval) -> Void)?

    private init() {}

    /// Cleanly terminate any managed helper processes on app quit.
    func shutdown() {
        stopCaffeinate()
        stopSpeaking()
    }

    func execute(action rawAction: String, value: String? = nil, target: String? = nil) async -> String {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let val = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = (target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch action {
        // Appearance & Desktop
        case "set_dark_mode", "dark_mode":
            return setDarkMode(val.isEmpty ? "toggle" : val)
        case "set_wallpaper", "wallpaper":
            return setWallpaper(val.isEmpty ? tgt : val)
        case "desktop_icons":
            return setDesktopIcons(val.isEmpty ? "toggle" : val)
        case "dock":
            return configureDock(val.isEmpty ? tgt : val)
        case "night_shift":
            return setNightShift(val.isEmpty ? "toggle" : val)
        case "dnd", "do_not_disturb", "focus_mode":
            return setDND(val.isEmpty ? "toggle" : val)

        // Audio, Display & Media
        case "set_volume", "volume":
            return setVolume(val)
        case "set_brightness", "brightness":
            return setBrightness(val)
        case "media":
            return controlMedia(val.isEmpty ? "play_pause" : val)
        case "read_aloud", "speak":
            return readAloud(val)
        case "stop_speaking":
            stopSpeaking()
            return "Stopped speaking."

        // Power & System
        case "keep_awake", "caffeinate":
            return setKeepAwake(val)
        case "lock_screen", "lock":
            return lockScreen()
        case "sleep_mac", "sleep":
            return sleepMac()
        case "restart_mac", "restart", "reboot":
            return restartMac()
        case "empty_trash":
            return emptyTrash()
        case "low_power", "low_power_mode":
            return setLowPower(val)

        // Hardware & Diagnostics
        case "battery_status", "battery":
            return await runShellOutput("/usr/bin/pmset", ["-g", "batt"])
        case "top_processes", "processes":
            return await topProcesses()
        case "wifi":
            return await controlWiFi(val.isEmpty ? "toggle" : val)
        case "bluetooth":
            return await controlBluetooth(val: val, target: tgt)
        case "audio_device":
            return await switchAudioDevice(name: val.isEmpty ? tgt : val, direction: tgt.isEmpty ? "output" : tgt)
        case "eject_volume", "eject":
            return await ejectVolume(val.isEmpty ? tgt : val)
        case "internet_speed", "speed_test":
            return await internetSpeed()
        case "airdrop_everyone", "airdrop":
            return setAirDropEveryone(val)

        default:
            return "ERROR: Unknown system_control action '\(rawAction)'."
        }
    }

    // MARK: - Appearance & Desktop

    private func setDarkMode(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let script: String
        switch lower {
        case "on", "true", "dark", "enable":
            script = "tell application \"System Events\" to tell appearance preferences to set dark mode to true"
        case "off", "false", "light", "disable":
            script = "tell application \"System Events\" to tell appearance preferences to set dark mode to false"
        case "auto", "automatic":
            _ = runShellSync("/usr/bin/defaults", ["write", "-g", "AppleInterfaceStyleSwitchesAutomatically", "-bool", "true"])
            onBanner?("Appearance: Auto", 2.0)
            return "Enabled automatic appearance switching."
        default:
            script = "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"
        }
        let out = Self.runAppleScript(script)
        if out.hasPrefix("ERROR") { return out }
        onBanner?("Dark mode: \(lower)", 2.0)
        return "Dark mode set to \(lower)."
    }

    private func setWallpaper(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let fm = FileManager.default
        let targetURL: URL?

        switch lower {
        case "latest_download":
            let downloads = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            targetURL = Self.latestImage(in: downloads)
        case "latest_screenshot":
            let desktop = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
            targetURL = Self.latestImage(in: desktop, prefixFilter: "Screenshot")
                ?? Self.latestImage(in: desktop)
        case "default", "":
            let candidates = [
                "/System/Library/Desktop Pictures/Sequoia.heic",
                "/System/Library/Desktop Pictures/Sonoma.heic",
                "/System/Library/Desktop Pictures/Ventura Graphic.heic",
                "/System/Library/Desktop Pictures/Monterey Graphic.heic"
            ]
            targetURL = candidates.first(where: { fm.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
        default:
            let expanded = (rawValue as NSString).expandingTildeInPath
            targetURL = fm.fileExists(atPath: expanded) ? URL(fileURLWithPath: expanded) : nil
        }

        guard let url = targetURL else {
            return "ERROR: Wallpaper image not found for '\(rawValue)'."
        }

        let ws = NSWorkspace.shared
        var updated = 0
        for screen in NSScreen.screens {
            do {
                try ws.setDesktopImageURL(url, for: screen, options: [:])
                updated += 1
            } catch {
                return "ERROR: Failed to set wallpaper: \(error.localizedDescription)"
            }
        }
        onBanner?("Wallpaper updated", 2.0)
        return "Set wallpaper to \(url.lastPathComponent) across \(updated) display(s)."
    }

    private static func latestImage(in directory: URL, prefixFilter: String? = nil) -> URL? {
        let exts: Set<String> = ["png", "jpg", "jpeg", "heic", "webp", "tiff"]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        return urls
            .filter { url in
                guard exts.contains(url.pathExtension.lowercased()) else { return false }
                if let prefixFilter {
                    return url.lastPathComponent.lowercased().hasPrefix(prefixFilter.lowercased())
                }
                return true
            }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .first
    }

    private func setDesktopIcons(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let show: String
        switch lower {
        case "show", "on", "true":
            show = "true"
        case "hide", "off", "false":
            show = "false"
        default:
            let current = runShellSync("/usr/bin/defaults", ["read", "com.apple.finder", "CreateDesktop"])
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            show = (current == "false" || current == "0") ? "true" : "false"
        }
        _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.finder", "CreateDesktop", "-bool", show])
        _ = runShellSync("/usr/bin/killall", ["Finder"])
        let label = show == "true" ? "shown" : "hidden"
        onBanner?("Desktop icons \(label)", 2.0)
        return "Desktop icons \(label)."
    }

    private func configureDock(_ rawValue: String) -> String {
        switch rawValue.lowercased() {
        case "autohide_on", "hide", "on":
            _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", "true"])
        case "autohide_off", "show", "off":
            _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", "false"])
        case "left":
            _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.dock", "orientation", "-string", "left"])
        case "bottom":
            _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.dock", "orientation", "-string", "bottom"])
        case "right":
            _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.dock", "orientation", "-string", "right"])
        default:
            return "ERROR: Unknown dock option '\(rawValue)' (use autohide_on/autohide_off/left/bottom/right)."
        }
        _ = runShellSync("/usr/bin/killall", ["Dock"])
        return "Dock updated: \(rawValue)."
    }

    private func setNightShift(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let on = (lower == "on" || lower == "true" || lower == "enable")
        // Use CoreBrightness if available via dlopen (safe across macOS / Apple Silicon).
        if let handle = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY),
           let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type {
            defer { dlclose(handle) }
            let client = cls.init()
            let sel = NSSelectorFromString("setEnabled:")
            if client.responds(to: sel) {
                typealias SetEnabledFn = @convention(c) (AnyObject, Selector, Bool) -> Bool
                let fn = unsafeBitCast(client.method(for: sel), to: SetEnabledFn.self)
                let ok = fn(client, sel, on)
                if ok {
                    onBanner?("Night Shift: \(on ? "On" : "Off")", 2.0)
                    return "Night Shift turned \(on ? "on" : "off")."
                }
            }
        }
        // Fallback: open Displays settings.
        _ = runShellSync("/usr/bin/open", ["x-apple.systempreferences:com.apple.Displays-Settings.extension"])
        return "Opened Display settings (Night Shift private API unavailable on this macOS build)."
    }

    private func setDND(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let shortcutName = (lower == "off" || lower == "false" || lower == "disable")
            ? "Turn Off Do Not Disturb"
            : "Turn On Do Not Disturb"
        // Try Shortcuts CLI first if user has a matching Focus shortcut.
        let out = runShellSync("/usr/bin/shortcuts", ["run", shortcutName])
        if !out.contains("ERROR") && !out.lowercased().contains("couldn't find") {
            onBanner?("Do Not Disturb: \(lower == "off" ? "Off" : "On")", 2.0)
            return "Do Not Disturb set to \(lower)."
        }
        // Fallback: open Focus settings directly (never crashes on TCC).
        _ = runShellSync("/usr/bin/open", ["x-apple.systempreferences:com.apple.Focus-Settings.extension"])
        return "Opened Focus settings to toggle Do Not Disturb (create a Shortcuts action named '\(shortcutName)' for instant toggling)."
    }

    // MARK: - Audio, Display & Media

    private func setVolume(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let script: String
        switch lower {
        case "mute":
            script = "set volume with output muted"
        case "unmute":
            script = "set volume without output muted"
        case "up":
            script = "set volume output volume ((output volume of (get volume settings)) + 12)"
        case "down":
            script = "set volume output volume ((output volume of (get volume settings)) - 12)"
        default:
            let cleanedNum = lower.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
            if (cleanedNum.hasPrefix("+") || cleanedNum.hasPrefix("-")), let delta = Int(cleanedNum) {
                let currentStr = Self.runAppleScript("output volume of (get volume settings)").trimmingCharacters(in: .whitespacesAndNewlines)
                let current = Int(currentStr) ?? 50
                let target = min(max(current + delta, 0), 100)
                let out = Self.runAppleScript("set volume output volume \(target)")
                if out.hasPrefix("ERROR") { return out }
                let verb = delta >= 0 ? "raised" : "lowered"
                return "Volume set: \(target)% (\(verb) by \(abs(delta))%)."
            } else if let pct = Int(cleanedNum) {
                let clamped = min(max(pct, 0), 100)
                script = "set volume output volume \(clamped)"
            } else {
                return "ERROR: Invalid volume value '\(rawValue)'."
            }
        }
        let out = Self.runAppleScript(script)
        if out.hasPrefix("ERROR") { return out }
        return "Volume set: \(lower)."
    }

    private func setBrightness(_ rawValue: String) -> String {
        let lower = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "up" {
            return setBrightnessViaDisplayServicesOrKey(delta: 0.1, absolute: nil)
        }
        if lower == "down" {
            return setBrightnessViaDisplayServicesOrKey(delta: -0.1, absolute: nil)
        }
        let cleanedNum = lower.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
        if (cleanedNum.hasPrefix("+") || cleanedNum.hasPrefix("-")), let deltaPct = Double(cleanedNum) {
            return setBrightnessViaDisplayServicesOrKey(delta: Float(deltaPct / 100.0), absolute: nil)
        }
        if let pct = Double(cleanedNum) {
            let clamped = Float(min(max(pct / 100.0, 0.0), 1.0))
            return setBrightnessViaDisplayServicesOrKey(delta: 0, absolute: clamped)
        }
        return "ERROR: Invalid brightness value '\(rawValue)' (use 0-100, +/-N%, up, or down)."
    }

    private func setBrightnessViaDisplayServicesOrKey(delta: Float, absolute: Float?) -> String {
        // Apple Silicon-safe dynamic load of DisplayServices.
        if let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
            defer { dlclose(handle) }
            typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
            typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
            let displayID = CGMainDisplayID()
            if let setSym = dlsym(handle, "DisplayServicesSetBrightness") {
                let setFn = unsafeBitCast(setSym, to: SetBrightnessFn.self)
                let target: Float
                if let absolute {
                    target = absolute
                } else if let getSym = dlsym(handle, "DisplayServicesGetBrightness") {
                    let getFn = unsafeBitCast(getSym, to: GetBrightnessFn.self)
                    var current: Float = 0.5
                    _ = getFn(displayID, &current)
                    target = min(max(current + delta, 0.0), 1.0)
                } else {
                    target = delta > 0 ? 0.7 : 0.3
                }
                if setFn(displayID, target) == 0 {
                    let pct = Int((target * 100).rounded())
                    onBanner?("Brightness: \(pct)%", 2.0)
                    return "Brightness set to \(pct)%."
                }
            }
        }

        // Fallback: synthesize NX_KEYTYPE_BRIGHTNESS_UP (2) / DOWN (3) media key events.
        let keyCode: Int32 = (absolute ?? (delta >= 0 ? 0.6 : 0.4)) >= 0.5 ? 2 : 3
        for _ in 0..<2 {
            postMediaKey(keyCode)
        }
        return "Adjusted brightness via hardware key fallback."
    }

    private func controlMedia(_ rawValue: String) -> String {
        switch rawValue.lowercased() {
        case "play_pause", "play", "pause", "resume", "toggle":
            postMediaKey(16) // NX_KEYTYPE_PLAY
            return "Toggled media play/pause."
        case "next", "skip":
            postMediaKey(17) // NX_KEYTYPE_NEXT
            return "Skipped to next track."
        case "previous", "prev", "back":
            postMediaKey(18) // NX_KEYTYPE_PREVIOUS
            return "Returned to previous track."
        default:
            return "ERROR: Unknown media action '\(rawValue)'."
        }
    }

    private func postMediaKey(_ keyCode: Int32) {
        let send: (Int32) -> Void = { flags in
            let data1 = Int((keyCode << 16) | flags)
            guard let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ) else { return }
            event.cgEvent?.post(tap: .cghidEventTap)
        }
        send(0x0a00) // key down
        send(0x0b00) // key up
    }

    private func readAloud(_ rawText: String) -> String {
        stopSpeaking()
        var text = rawText
        if text.isEmpty {
            // Grab current clipboard after Cmd+C only if explicitly requested without text.
            text = NSPasteboard.general.string(forType: .string) ?? ""
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return "ERROR: No text provided or on clipboard to read aloud."
        }
        let utterance = AVSpeechUtterance(string: cleaned)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speechSynthesizer.speak(utterance)
        return "Reading aloud (\(cleaned.count) chars)."
    }

    private func stopSpeaking() {
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        if let proc = sayProcess, proc.isRunning {
            proc.terminate()
        }
        sayProcess = nil
    }

    // MARK: - Power & System

    private func setKeepAwake(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        if lower == "off" || lower == "stop" || lower == "0" {
            stopCaffeinate()
            onBanner?("Keep awake: Off", 2.0)
            return "Stopped keep-awake timer."
        }
        let minutes = Int(lower) ?? 60
        let seconds = max(60, min(minutes * 60, 12 * 3600))
        stopCaffeinate()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        proc.arguments = ["-di", "-t", "\(seconds)"]
        do {
            try proc.run()
            caffeinateProcess = proc
            onBanner?("Keeping Mac awake for \(seconds / 60)m", 2.5)
            return "Keeping Mac awake for \(seconds / 60) minutes (caffeinate PID \(proc.processIdentifier))."
        } catch {
            return "ERROR: Failed to launch caffeinate: \(error.localizedDescription)"
        }
    }

    private func stopCaffeinate() {
        if let proc = caffeinateProcess, proc.isRunning {
            proc.terminate()
        }
        caffeinateProcess = nil
    }

    private func lockScreen() -> String {
        _ = runShellSync("/usr/bin/pmset", ["displaysleepnow"])
        return "Locked/slept display."
    }

    private func sleepMac() -> String {
        _ = Self.runAppleScript("tell application \"System Events\" to sleep")
        return "Putting Mac to sleep."
    }

    private func restartMac() -> String {
        _ = Self.runAppleScript("tell application \"System Events\" to restart")
        return "Restarting Mac."
    }

    private func emptyTrash() -> String {
        let out = Self.runAppleScript("tell application \"Finder\" to empty trash")
        if out.hasPrefix("ERROR") { return out }
        onBanner?("Trash emptied", 2.0)
        return "Emptied Trash."
    }

    private func setLowPower(_ rawValue: String) -> String {
        let lower = rawValue.lowercased()
        let flag = (lower == "on" || lower == "true" || lower == "1") ? "1" : "0"
        let out = runShellSync("/usr/bin/pmset", ["-a", "lowpowermode", flag])
        if out.contains("must be run as root") || out.contains("ERROR") {
            _ = runShellSync("/usr/bin/open", ["x-apple.systempreferences:com.apple.Battery-Settings.extension"])
            return "Opened Battery settings (toggling Low Power Mode requires admin privileges)."
        }
        return "Low Power Mode set to \(flag == "1" ? "on" : "off")."
    }

    // MARK: - Hardware & Diagnostics

    private func topProcesses() async -> String {
        let cpu = await runShellOutput("/bin/ps", ["-Ao", "pcpu,comm", "-r"])
        let mem = await runShellOutput("/bin/ps", ["-Ao", "pmem,comm", "-m"])
        let topCPU = cpu.split(separator: "\n").dropFirst().prefix(5).map { $0.trimmingCharacters(in: .whitespaces) }
        let topMem = mem.split(separator: "\n").dropFirst().prefix(5).map { $0.trimmingCharacters(in: .whitespaces) }
        return "Top CPU:\n" + topCPU.joined(separator: "\n") + "\nTop RAM:\n" + topMem.joined(separator: "\n")
    }

    private func controlWiFi(_ rawValue: String) async -> String {
        let device = await detectWiFiInterface()
        let lower = rawValue.lowercased()
        switch lower {
        case "on", "enable":
            _ = await runShellOutput("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
            return "Turned Wi-Fi on (\(device))."
        case "off", "disable":
            _ = await runShellOutput("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
            return "Turned Wi-Fi off (\(device))."
        case "cycle", "restart":
            _ = await runShellOutput("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
            try? await Task.sleep(for: .seconds(1))
            _ = await runShellOutput("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
            return "Cycled Wi-Fi (\(device))."
        default:
            let state = await runShellOutput("/usr/sbin/networksetup", ["-getairportpower", device])
            return state.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func detectWiFiInterface() async -> String {
        let out = await runShellOutput("/usr/sbin/networksetup", ["-listallhardwareports"])
        let lines = out.components(separatedBy: .newlines)
        for idx in lines.indices where lines[idx].lowercased().contains("wi-fi") {
            if idx + 1 < lines.count, lines[idx + 1].lowercased().contains("device:") {
                return lines[idx + 1].replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return "en0"
    }

    private func controlBluetooth(val: String, target: String) async -> String {
        let fm = FileManager.default
        let blueutil = ["/opt/homebrew/bin/blueutil", "/usr/local/bin/blueutil"].first(where: { fm.fileExists(atPath: $0) })
        guard let blueutil else {
            _ = runShellSync("/usr/bin/open", ["x-apple.systempreferences:com.apple.BluetoothSettings"])
            return "Opened Bluetooth settings (install 'blueutil' for instant CLI toggling)."
        }
        switch val.lowercased() {
        case "on":
            _ = await runShellOutput(blueutil, ["--power", "1"])
            return "Bluetooth turned on."
        case "off":
            _ = await runShellOutput(blueutil, ["--power", "0"])
            return "Bluetooth turned off."
        case "connect":
            guard !target.isEmpty else { return "ERROR: Specify Bluetooth device name/address." }
            let out = await runShellOutput(blueutil, ["--connect", target])
            return out.isEmpty ? "Connected to \(target)." : out
        default:
            return await runShellOutput(blueutil, ["--power"])
        }
    }

    private func switchAudioDevice(name: String, direction: String) async -> String {
        guard !name.isEmpty else { return "ERROR: Specify audio device name." }
        let fm = FileManager.default
        let sas = ["/opt/homebrew/bin/SwitchAudioSource", "/usr/local/bin/SwitchAudioSource"].first(where: { fm.fileExists(atPath: $0) })
        if let sas {
            let typeFlag = direction.lowercased().contains("in") ? "input" : "output"
            let out = await runShellOutput(sas, ["-s", name, "-t", typeFlag])
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Fallback: open Sound settings.
        _ = runShellSync("/usr/bin/open", ["x-apple.systempreferences:com.apple.Sound-Settings.extension"])
        return "Opened Sound settings (install SwitchAudioSource for direct switching to '\(name)')."
    }

    private func ejectVolume(_ rawName: String) async -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "ERROR: Specify volume name to eject." }
        let path = name.hasPrefix("/Volumes/") ? name : "/Volumes/\(name)"
        return await runShellOutput("/usr/sbin/diskutil", ["eject", path])
    }

    private func internetSpeed() async -> String {
        let out = await runShellOutput("/usr/bin/networkQuality", ["-s"], timeoutSeconds: 18)
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Speed test timed out." : trimmed
    }

    private func setAirDropEveryone(_ rawValue: String) -> String {
        _ = runShellSync("/usr/bin/defaults", ["write", "com.apple.sharingd", "DiscoverableMode", "-string", "Everyone"])
        _ = runShellSync("/usr/bin/killall", ["sharingd"])
        return "Set AirDrop discoverability to Everyone."
    }

    // MARK: - Subprocess & AppleScript Helpers

    private func runShellSync(_ executable: String, _ args: [String]) -> String {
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
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return "ERROR: \(error.localizedDescription)"
        }
    }

    private func runShellOutput(_ executable: String, _ args: [String], timeoutSeconds: TimeInterval = 10) async -> String {
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            let pipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                let timer = DispatchSource.makeTimerSource(queue: .global())
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    if proc.isRunning { proc.terminate() }
                }
                timer.resume()
                proc.waitUntilExit()
                timer.cancel()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                return "ERROR: \(error.localizedDescription)"
            }
        }.value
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
}
