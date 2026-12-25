import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Zero-setup deterministic macOS Clock.app alarm driver using Accessibility + tagged CGEvent keystrokes.
enum ClockAlarmDriver {
    static func createAlarm(hour24 rawHour: Int, minute rawMinute: Int, label: String?) async -> (ok: Bool, message: String) {
        let hour24 = min(max(rawHour, 0), 23)
        let minute = min(max(rawMinute, 0), 59)
        let isPM = hour24 >= 12
        let meridiem = isPM ? "PM" : "AM"
        let hour12 = {
            let h = hour24 % 12
            return h == 0 ? 12 : h
        }()
        let hourStr = String(format: "%02d", hour12)
        let minStr = String(format: "%02d", minute)
        let displayTime = "\(hour12):\(minStr) \(meridiem)"

        guard AXIsProcessTrusted() else {
            return (false, "Alarm failed — Accessibility permission required")
        }

        // 1. Launch / focus Clock.app
        let launched = await launchClockApp()
        guard launched else {
            return (false, "Alarm failed — could not open Clock")
        }

        // Wait up to 2.5s for Clock process + window
        guard let clockPID = await waitForClockPID(timeout: 2.5) else {
            return (false, "Alarm failed — Clock window did not appear")
        }

        let cleanCustomLabel = sanitizeCustomLabel(label, displayTime: displayTime)

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(clockPID)
            AXUIElementSetMessagingTimeout(appEl, 1.0)

            guard let windowEl = await Self.waitForClockWindow(appEl: appEl, timeout: 2.0) else {
                return (false, "Alarm failed — Clock window not accessible")
            }

            // 2. If Save sheet is not already open, switch to "Alarms" tab and press "Add an alarm".
            var sheetEl = Self.findAlarmSheet(in: windowEl)
            if sheetEl == nil {
                if let alarmsTab = Self.findElement(
                    in: windowEl,
                    roles: ["AXRadioButton", "AXButton", "AXTabButton"],
                    matching: { title in title.lowercased() == "alarms" },
                    maxDepth: 10,
                    maxNodes: 300
                ) {
                    _ = AXUIElementPerformAction(alarmsTab, kAXPressAction as CFString)
                    try? await Task.sleep(for: .milliseconds(280))
                }

                // Re-fetch window in case tab switch refreshed hierarchy.
                let activeWin = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                    ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute)
                    ?? windowEl

                if let addButton = Self.findElement(
                    in: activeWin,
                    roles: ["AXMenuButton", "AXButton"],
                    matching: { title in
                        let lower = title.lowercased()
                        return lower.contains("add an alarm")
                            || lower.contains("add alarm")
                            || lower == "add"
                    },
                    maxDepth: 12,
                    maxNodes: 400
                ) {
                    _ = AXUIElementPerformAction(addButton, kAXPressAction as CFString)
                    sheetEl = await Self.waitForAlarmSheet(appEl: appEl, fallbackWindow: activeWin, timeout: 1.8)
                }
            }

            guard let activeSheet = sheetEl else {
                return (false, "Alarm failed — Add Alarm sheet did not open")
            }

            // 3. Strictly locate AXDateTimeArea / AXDateField time picker (NEVER the Alarm Label AXTextField).
            guard let pickerEl = Self.findTimePicker(in: activeSheet) else {
                return (false, "Alarm failed — time picker not found in Clock")
            }

            let targetDate = Self.todayDate(hour24: hour24, minute: minute)

            // 4. Attempt 1: direct kAXValueAttribute with Date
            let setStatus = AXUIElementSetAttributeValue(pickerEl, kAXValueAttribute as CFString, targetDate as CFTypeRef)
            try? await Task.sleep(for: .milliseconds(100))
            Self.selectMeridiem(in: activeSheet, wantPM: isPM)
            try? await Task.sleep(for: .milliseconds(80))

            var matched = Self.verifyPickerTime(picker: pickerEl, sheet: activeSheet, hour24: hour24, minute: minute, isPM: isPM)
            print("[ClockAlarmDriver] Direct AXValue set status=\(setStatus.rawValue), verified=\(matched) (target \(displayTime))")

            // Fallback & 1 retry via pure tagged CGEvent keystrokes (NEVER Cmd+A, Backspace, or clipboard paste).
            if !matched {
                for attempt in 1...2 {
                    if Task.isCancelled {
                        return (false, "Alarm cancelled")
                    }
                    let typed = await Self.enterTimeViaKeystrokes(
                        picker: pickerEl,
                        sheet: activeSheet,
                        hourStr: hourStr,
                        minStr: minStr,
                        wantPM: isPM
                    )
                    matched = typed && Self.verifyPickerTime(picker: pickerEl, sheet: activeSheet, hour24: hour24, minute: minute, isPM: isPM)
                    let readDesc = Self.describePickerState(picker: pickerEl, sheet: activeSheet)
                    print("[ClockAlarmDriver] Keystroke attempt \(attempt): read=\(readDesc), expected=\(displayTime), matched=\(matched)")
                    if matched { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }

            // 5. Hard Commit Guard: NEVER click Save if picker does not match requested time.
            guard matched else {
                let readDesc = Self.describePickerState(picker: pickerEl, sheet: activeSheet)
                print("[ClockAlarmDriver] Hard commit guard ABORTED Save — picker shows \(readDesc), expected \(displayTime)")
                return (false, "Alarm failed — picker showed \(readDesc), expected \(displayTime)")
            }

            // 6. Optional custom label (strictly excluding the picker frame).
            if let customLabel = cleanCustomLabel,
               let pickerFrame = Self.copyFrame(from: pickerEl),
               let labelField = Self.findLabelTextField(in: activeSheet, excludingFrame: pickerFrame) {
                let status = AXUIElementSetAttributeValue(labelField, kAXValueAttribute as CFString, customLabel as CFTypeRef)
                print("[ClockAlarmDriver] Set custom label '\(customLabel)' (status=\(status.rawValue))")
            }

            // 7. Press "Save" button.
            guard let saveButton = Self.findElement(
                in: activeSheet,
                roles: ["AXButton"],
                matching: { $0.lowercased() == "save" },
                maxDepth: 8,
                maxNodes: 200
            ) else {
                return (false, "Alarm failed — Save button not found")
            }

            let saveStatus = AXUIElementPerformAction(saveButton, kAXPressAction as CFString)
            guard saveStatus == .success else {
                return (false, "Alarm failed — could not press Save (AXError \(saveStatus.rawValue))")
            }

            if let customLabel = cleanCustomLabel {
                return (true, "Alarm set: \(displayTime) — \(customLabel)")
            }
            return (true, "Alarm set: \(displayTime)")
        }.value
    }

    // MARK: - Clock Launch & Sheet Discovery

    private static func launchClockApp() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", "Clock"]
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }

    private static func waitForClockPID(timeout: TimeInterval) async -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let pid: pid_t? = await MainActor.run {
                let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.clock").first
                    ?? NSWorkspace.shared.runningApplications.first {
                        ($0.localizedName ?? "").lowercased() == "clock"
                    }
                app?.activate(options: [])
                return app?.processIdentifier
            }
            if let pid { return pid }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func waitForClockWindow(appEl: AXUIElement, timeout: TimeInterval) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let win = copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? copyElementAttribute(appEl, kAXMainWindowAttribute) {
                return win
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func waitForAlarmSheet(
        appEl: AXUIElement,
        fallbackWindow: AXUIElement,
        timeout: TimeInterval
    ) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let win = copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? copyElementAttribute(appEl, kAXMainWindowAttribute)
                ?? fallbackWindow
            if let sheet = findAlarmSheet(in: win) {
                return sheet
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func findAlarmSheet(in windowEl: AXUIElement) -> AXUIElement? {
        var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 120 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXSheet" || role == "AXDialog" {
                if findElement(in: node, roles: ["AXButton"], matching: { $0.lowercased() == "save" }, maxDepth: 8, maxNodes: 150) != nil {
                    return node
                }
            }
            guard depth < 3 else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }
        // Inline fallback: window itself has Save + a time picker.
        if findElement(in: windowEl, roles: ["AXButton"], matching: { $0.lowercased() == "save" }, maxDepth: 8, maxNodes: 200) != nil,
           findTimePicker(in: windowEl) != nil {
            return windowEl
        }
        return nil
    }

    private static func findTimePicker(in root: AXUIElement) -> AXUIElement? {
        var dateTimeArea: AXUIElement?
        var dateField: AXUIElement?

        var queue: [(el: AXUIElement, depth: Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 220 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXDateTimeArea" && dateTimeArea == nil {
                dateTimeArea = node
            } else if role == "AXDateField" && dateField == nil {
                dateField = node
            }
            if dateTimeArea != nil { return dateTimeArea }

            guard depth < 10 else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }
        return dateTimeArea ?? dateField
    }

    private static func findLabelTextField(in sheet: AXUIElement, excludingFrame: CGRect) -> AXUIElement? {
        var fallback: AXUIElement?
        var queue: [(el: AXUIElement, depth: Int)] = [(sheet, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 200 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXTextField" {
                if let frame = copyFrame(from: node), !frame.intersects(excludingFrame) {
                    let title = (copyStringAttribute(node, kAXTitleAttribute) ?? "").lowercased()
                    let desc = (copyStringAttribute(node, kAXDescriptionAttribute) ?? "").lowercased()
                    let placeholder = (copyStringAttribute(node, kAXPlaceholderValueAttribute) ?? "").lowercased()
                    if title.contains("label") || desc.contains("label") || placeholder.contains("label") || placeholder.contains("alarm") {
                        return node
                    }
                    if fallback == nil { fallback = node }
                }
            }
            guard depth < 10 else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }
        return fallback
    }

    // MARK: - Keystroke Fallback & Verification

    private static func enterTimeViaKeystrokes(
        picker: AXUIElement,
        sheet: AXUIElement,
        hourStr: String,
        minStr: String,
        wantPM: Bool
    ) async -> Bool {
        guard let pickerFrame = copyFrame(from: picker) else { return false }

        // Click left side (Hour segment) of the picker using tagged synthetic CGEvent.
        let hourPoint = CGPoint(
            x: pickerFrame.minX + min(26.0, pickerFrame.width * 0.22),
            y: pickerFrame.midY
        )
        postTaggedClick(at: hourPoint)
        try? await Task.sleep(for: .milliseconds(120))

        // Type 2-digit 12-hour value via pure tagged CGEvent keystrokes.
        for ch in hourStr {
            postTaggedDigit(ch)
            try? await Task.sleep(for: .milliseconds(35))
        }

        try? await Task.sleep(for: .milliseconds(90))
        postTaggedKey(keyCode: 48) // Tab -> Minutes segment
        try? await Task.sleep(for: .milliseconds(100))

        for ch in minStr {
            postTaggedDigit(ch)
            try? await Task.sleep(for: .milliseconds(35))
        }

        try? await Task.sleep(for: .milliseconds(120))
        selectMeridiem(in: sheet, wantPM: wantPM)
        try? await Task.sleep(for: .milliseconds(120))
        return true
    }

    private static func selectMeridiem(in sheet: AXUIElement, wantPM: Bool) {
        let targetTitle = wantPM ? "pm" : "am"
        if let radio = findElement(
            in: sheet,
            roles: ["AXRadioButton", "AXButton"],
            matching: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetTitle },
            maxDepth: 10,
            maxNodes: 200
        ) {
            _ = AXUIElementPerformAction(radio, kAXPressAction as CFString)
        }
    }

    private static func readMeridiemSelection(in sheet: AXUIElement) -> Bool? {
        let amSelected = readRadioSelected(in: sheet, title: "am")
        let pmSelected = readRadioSelected(in: sheet, title: "pm")
        if pmSelected == true { return true }
        if amSelected == true { return false }
        return nil
    }

    private static func readRadioSelected(in sheet: AXUIElement, title: String) -> Bool? {
        guard let radio = findElement(
            in: sheet,
            roles: ["AXRadioButton"],
            matching: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == title },
            maxDepth: 10,
            maxNodes: 200
        ) else {
            return nil
        }
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(radio, kAXSelectedAttribute as CFString, &ref) == .success,
           let num = ref as? NSNumber {
            return num.boolValue
        }
        if AXUIElementCopyAttributeValue(radio, kAXValueAttribute as CFString, &ref) == .success,
           let num = ref as? NSNumber {
            return num.intValue != 0
        }
        return nil
    }

    private static func readPickerComponents(picker: AXUIElement, sheet: AXUIElement) -> (hour: Int?, minute: Int?, isPM: Bool?) {
        let radioPM = readMeridiemSelection(in: sheet)

        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(picker, kAXValueAttribute as CFString, &valueRef) == .success,
           let value = valueRef {
            if CFGetTypeID(value) == CFDateGetTypeID(), let date = value as? Date {
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                if let h = comps.hour, let m = comps.minute {
                    return (h, m, radioPM ?? (h >= 12))
                }
            } else if let str = value as? String {
                if let parsed = parseTimeString(str) {
                    return (parsed.hour, parsed.minute, radioPM ?? parsed.isPM)
                }
            }
        }

        // Fallback: inspect picker descendants (AXIncrementor / AXStaticText / AXDateField).
        var foundInts: [Int] = []
        var foundPM = radioPM
        var queue: [(el: AXUIElement, depth: Int)] = [(picker, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 40 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXValueAttribute as CFString, &ref) == .success, let val = ref {
                if let str = val as? String {
                    if let parsed = parseTimeString(str) {
                        return (parsed.hour, parsed.minute, radioPM ?? parsed.isPM)
                    }
                    let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if lower == "pm" { foundPM = true }
                    if lower == "am" { foundPM = false }
                    if let intVal = Int(lower) {
                        foundInts.append(intVal)
                    }
                } else if let num = val as? NSNumber, CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() {
                    foundInts.append(num.intValue)
                }
            }

            guard depth < 4 else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }

        if foundInts.count >= 2 {
            return (foundInts[0], foundInts[1], foundPM)
        }
        return (nil, nil, radioPM)
    }

    private static func verifyPickerTime(
        picker: AXUIElement,
        sheet: AXUIElement,
        hour24: Int,
        minute: Int,
        isPM: Bool
    ) -> Bool {
        let state = readPickerComponents(picker: picker, sheet: sheet)
        guard let readHour = state.hour, let readMinute = state.minute else {
            return false
        }
        let hourMatches = (readHour == hour24) || (readHour % 12 == hour24 % 12)
        let minuteMatches = (readMinute == minute)
        let meridiemMatches = (state.isPM ?? isPM) == isPM
        return hourMatches && minuteMatches && meridiemMatches
    }

    private static func describePickerState(picker: AXUIElement, sheet: AXUIElement) -> String {
        let state = readPickerComponents(picker: picker, sheet: sheet)
        guard let h = state.hour, let m = state.minute else {
            return "unreadable"
        }
        let mer = state.isPM.map { $0 ? "PM" : "AM" } ?? "?"
        return String(format: "%d:%02d %@", h, m, mer)
    }

    private static func parseTimeString(_ raw: String) -> (hour: Int, minute: Int, isPM: Bool?)? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(\d{1,2}):(\d{2})(?:\s*(AM|PM))?"#,
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        guard let match = regex.firstMatch(in: raw, options: [], range: range),
              let hRange = Range(match.range(at: 1), in: raw),
              let mRange = Range(match.range(at: 2), in: raw),
              let h = Int(raw[hRange]),
              let m = Int(raw[mRange]) else {
            return nil
        }
        var isPM: Bool?
        if let merRange = Range(match.range(at: 3), in: raw) {
            isPM = raw[merRange].uppercased() == "PM"
        } else if h >= 12 {
            isPM = true
        }
        return (h, m, isPM)
    }

    private static func todayDate(hour24: Int, minute: Int) -> Date {
        let calendar = Calendar.current
        var comps = calendar.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour24
        comps.minute = minute
        comps.second = 0
        return calendar.date(from: comps) ?? Date()
    }

    private static func sanitizeCustomLabel(_ label: String?, displayTime: String) -> String? {
        guard let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "alarm" || lower == displayTime.lowercased() {
            return nil
        }
        // Never write a pure time string like "12:00 PM" or "5 PM" into the alarm label.
        if let timeOnlyRegex = try? NSRegularExpression(
            pattern: #"^\d{1,2}(?::\d{2})?\s*(?:am|pm)?$"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            if timeOnlyRegex.firstMatch(in: raw, options: [], range: range) != nil {
                return nil
            }
        }
        return raw
    }

    // MARK: - Tagged Synthetic CGEvents

    private static func postTaggedClick(at point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: MacExecutor.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
           let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setIntegerValueField(.eventSourceUserData, value: MacExecutor.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: MacExecutor.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func postTaggedDigit(_ ch: Character) {
        let map: [Character: CGKeyCode] = [
            "0": 29, "1": 18, "2": 19, "3": 20, "4": 21,
            "5": 23, "6": 22, "7": 26, "8": 28, "9": 25
        ]
        guard let code = map[ch] else { return }
        postTaggedKey(keyCode: code)
    }

    private static func postTaggedKey(keyCode: CGKeyCode) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            down.setIntegerValueField(.eventSourceUserData, value: MacExecutor.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: MacExecutor.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - AX Helpers

    private static func findElement(
        in root: AXUIElement,
        roles: Set<String>,
        matching predicate: (String) -> Bool,
        maxDepth: Int,
        maxNodes: Int
    ) -> AXUIElement? {
        var queue: [(el: AXUIElement, depth: Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < maxNodes {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if roles.contains(role) {
                let title = copyStringAttribute(node, kAXTitleAttribute) ?? ""
                let desc = copyStringAttribute(node, kAXDescriptionAttribute) ?? ""
                let candidate = !title.isEmpty ? title : desc
                if !candidate.isEmpty && predicate(candidate) {
                    return node
                }
            }

            guard depth < maxDepth else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private static func copyChildren(from element: AXUIElement) -> [AXUIElement] {
        copyElementArrayAttribute(element, kAXChildrenAttribute) ?? []
    }

    private static func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let val = ref,
              CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(val, to: AXUIElement.self)
    }

    private static func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let arr = ref as? [AnyObject] else {
            return nil
        }
        let typeID = AXUIElementGetTypeID()
        return arr.compactMap { CFGetTypeID($0) == typeID ? unsafeBitCast($0, to: AXUIElement.self) : nil }
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func copyFrame(from element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeBitCast(posVal, to: AXValue.self)
        let sizeAX = unsafeBitCast(sizeVal, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetValue(sizeAX, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
