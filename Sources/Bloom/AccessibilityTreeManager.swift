import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct UIElementTarget: Sendable {
    let id: Int
    let role: String
    let label: String
    let value: String?
    let stateFlags: [String]
    let frame: CGRect

    var center: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }
}

struct AXCaptureSnapshot: Sendable {
    let elements: [UIElementTarget]
    let hasActiveModal: Bool
}

/// Thread-safe cancellation token propagated directly into detached AX traversal loops.
final class AXCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private struct CapturedAXNode: @unchecked Sendable {
    let target: UIElementTarget
    let axElement: AXUIElement
}

enum AccessibilityTreeManager {
    private static let globalAXTimeoutSeconds: Float = 0.4
    private static let captureWallClockBudget: TimeInterval = 0.6
    private static let configureGlobalAXTimeoutOnce: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), globalAXTimeoutSeconds)
    }()

    private static func ensureGlobalAXTimeout() {
        _ = configureGlobalAXTimeoutOnce
    }

    private static func shouldStop(deadline: CFAbsoluteTime, cancelToken: AXCancelToken?) -> Bool {
        (cancelToken?.isCancelled ?? false) || Task.isCancelled || CFAbsoluteTimeGetCurrent() >= deadline
    }

    private static let maxDepth = 32
    private static let maxVisitedNodes = 4500
    private static let maxChromePassVisited = 1200
    private static let maxChromeElementsWithWebArea = 18
    private static let maxWebContentElements = 47
    private static let childLabelMaxDepth = 3
    private static let childLabelMaxNodes = 40
    private static let childLabelMaxLength = 50
    private static let promptLabelMaxLength = 50
    private static let valueMaxLength = 40

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXLink",
        "AXTextField",
        "AXSearchField",
        "AXTextArea",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTabButton",
        "AXMenuButton",
        "AXMenuItem",
        "AXComboBox",
        "AXCell",
        "AXIncrementor",
        "AXDateField",
        "AXDateTimeArea",
        "AXSlider",
        "AXSegmentedControl",
        "AXDisclosureTriangle",
        "AXSwitch",
        "AXPopover"
    ]

    private static let modalRoles: Set<String> = [
        "AXSheet",
        "AXDialog",
        "AXPopover"
    ]

    private static let childLabelFallbackRoles: Set<String> = [
        "AXLink",
        "AXButton",
        "AXCell",
        "AXRow",
        "AXMenuItem",
        "AXTabButton"
    ]

    private static let editableRoles: Set<String> = [
        "AXTextField",
        "AXSearchField",
        "AXTextArea",
        "AXComboBox",
        "AXDateField",
        "AXDateTimeArea",
        "AXIncrementor"
    ]

    private static let chromiumKeywords: [String] = [
        "brave",
        "chrome",
        "chromium",
        "edge",
        "arc",
        "code",
        "electron",
        "antigravity",
        "discord",
        "slack"
    ]

    private static let wokenPIDsLock = NSLock()
    private static var wokenChromiumPIDs: Set<pid_t> = []

    /// Live @MainActor lookup map refreshed on every AX scan for Background Mode AXPress and pre-click re-verification.
    @MainActor
    private(set) static var liveElementsByID: [Int: AXUIElement] = [:]

    /// Most recent captured targets and owning app PID for zero-latency speech biasing.
    @MainActor
    private(set) static var lastCapturedElements: [UIElementTarget] = []
    @MainActor
    private(set) static var lastCapturedAppPID: pid_t?

    private static let genericChromeLabels: Set<String> = [
        "back", "forward", "close", "minimize", "maximize", "zoom", "search",
        "home", "settings", "menu", "button", "tab", "more", "ok", "cancel",
        "save", "edit", "copy", "paste", "cut", "undo", "redo", "delete",
        "share", "reply", "like", "send", "add", "new", "refresh", "reload",
        "open", "next", "previous", "done", "skip", "dismiss", "play", "pause",
        "mute", "unmute", "help", "info", "view", "file", "window", "options",
        "filter", "sort", "clear", "select", "show", "hide", "stop", "start"
    ]

    /// Returns up to `limit` short visible labels/names from the latest AX snapshot of the frontmost app.
    @MainActor
    static func recentScreenLabels(limit: Int = 25) -> [String] {
        guard let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              lastCapturedAppPID == currentPID,
              !lastCapturedElements.isEmpty else {
            return []
        }

        let preferredRoles: Set<String> = ["cell", "link", "heading", "button", "text_field", "menu_item"]
        var seen: Set<String> = []
        var labels: [String] = []

        func consider(_ raw: String) {
            guard labels.count < limit else { return }
            let trimmed = raw
                .components(separatedBy: CharacterSet.newlines)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return }

            // Use the leading segment before separators like " | " or " - " if the label is long.
            let candidate: String
            if trimmed.count > 32, let sepRange = trimmed.range(of: " | ") ?? trimmed.range(of: " - ") {
                candidate = String(trimmed[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                candidate = trimmed
            }

            guard candidate.count >= 2, candidate.count <= 32 else { return }
            let lower = candidate.lowercased()
            guard !lower.hasPrefix("http://"), !lower.hasPrefix("https://"),
                  !genericChromeLabels.contains(lower),
                  candidate.rangeOfCharacter(from: .letters) != nil,
                  !seen.contains(lower) else {
                return
            }

            seen.insert(lower)
            labels.append(candidate)
        }

        for el in lastCapturedElements where preferredRoles.contains(el.role) {
            consider(el.label)
            if labels.count >= limit { return labels }
        }
        for el in lastCapturedElements where !preferredRoles.contains(el.role) {
            consider(el.label)
            if labels.count >= limit { return labels }
        }

        return labels
    }

    @MainActor
    static func liveElement(for id: Int) -> AXUIElement? {
        liveElementsByID[id]
    }

    @MainActor
    static func liveFrame(for element: AXUIElement) -> CGRect? {
        copyFrame(from: element)
    }

    @MainActor
    static func performAXPress(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Strips hidden/smuggling Unicode scalars (zero-width, bidi controls, soft hyphen, BOM, and Unicode Tag chars U+E0000...U+E007F).
    static func sanitizeUntrustedText(_ raw: String) -> (cleaned: String, strippedCount: Int) {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(raw.unicodeScalars.count)
        var stripped = 0
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (0x200B...0x200F).contains(v)
                || (0x202A...0x202E).contains(v)
                || (0x2060...0x206F).contains(v)
                || v == 0xFEFF
                || v == 0x00AD
                || (0xE0000...0xE007F).contains(v) {
                stripped += 1
                continue
            }
            result.append(scalar)
        }
        return (String(result), stripped)
    }

    /// Strips invisible Unicode smuggling/control characters.
    static func stripInvisibleUnicode(_ raw: String) -> String {
        sanitizeUntrustedText(raw).cleaned
    }

    @MainActor
    static func frontmostAppName() -> String {
        let raw = NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unknown"
        return stripInvisibleUnicode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Locates the visible search input (AXSearchField / AXComboBox / search-labeled AXTextField) in the frontmost app.
    @MainActor
    static func findSearchInput() -> (frame: CGRect, axElement: AXUIElement)? {
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        guard let windowEl = copyElementAttribute(appEl, kAXFocusedWindowAttribute)
            ?? copyElementAttribute(appEl, kAXMainWindowAttribute) else {
            return nil
        }
        let winFrame = copyFrame(from: windowEl) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        var best: (score: Int, frame: CGRect, el: AXUIElement)?

        var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 1200 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            let subrole = copyStringAttribute(node, kAXSubroleAttribute) ?? ""
            if subrole == kAXSecureTextFieldSubrole { continue }

            if role == "AXSearchField" || role == "AXComboBox" || role == "AXTextField" {
                let title = (copyStringAttribute(node, kAXTitleAttribute) ?? "").lowercased()
                let desc = (copyStringAttribute(node, kAXDescriptionAttribute) ?? "").lowercased()
                let placeholder = (copyStringAttribute(node, kAXPlaceholderValueAttribute) ?? "").lowercased()
                let isSearch = role == "AXSearchField" || subrole == "AXSearchField"
                    || title.contains("search") || desc.contains("search") || placeholder.contains("search")
                if isSearch, let frame = copyFrame(from: node), frame.width >= 40, frame.height >= 16 {
                    // Prefer search bars near the top of the window (avoid bottom composers).
                    let isTopArea = frame.midY < winFrame.minY + winFrame.height * 0.55
                    if isTopArea {
                        let score = (role == "AXSearchField" || subrole == "AXSearchField" ? 4 : 2)
                            + (frame.midX < winFrame.minX + winFrame.width * 0.5 ? 2 : 0)
                        if best == nil || score > best!.score {
                            best = (score, frame, node)
                        }
                    }
                }
            }

            guard depth < 24 else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }

        if let best { return (best.frame, best.el) }
        return nil
    }

    private static let ignoredSidebarTitles: Set<String> = [
        "you", "chats", "calls", "updates", "communities", "channels", "status",
        "settings", "profile", "archived", "starred", "search", "new chat",
        "unread", "all", "groups", "favorites", "favourites", "contacts",
        "messages", "people", "cancel", "clear", "close", "back", "forward",
        "home", "direct", "inbox", "threads", "drafts", "sent"
    ]

    /// Finds the best matching contact/chat row for `recipient` in the sidebar/search results list, including the matched title text frame.
    static func findMatchingContactRow(recipient: String) async -> (frame: CGRect, title: String, titleFrame: CGRect?)? {
        ensureGlobalAXTimeout()
        let cleanRecipient = normalizeText(recipient)
        guard cleanRecipient.count >= 2, AXIsProcessTrusted() else { return nil }

        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.9)
            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }

            let winFrame = Self.copyFrame(from: windowEl) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let isNarrow = winFrame.width < 580
            let sidebarRightX = isNarrow ? winFrame.maxX : (winFrame.minX + winFrame.width * 0.48)
            let minRowY = winFrame.minY + 95.0
            let maxComposerY = winFrame.maxY - 105.0
            let focusedFrame = Self.copyElementAttribute(appEl, kAXFocusedUIElementAttribute)
                .flatMap { Self.copyFrame(from: $0) }

            let recLower = cleanRecipient.lowercased()
            let recWords = recLower
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }

            var best: (score: Int, rowPreference: Int, y: CGFloat, frame: CGRect, title: String, titleFrame: CGRect?)?

            func extractPrimaryTitle(from el: AXUIElement) -> (title: String, titleFrame: CGRect?) {
                // Collect top-left-most title text so message previews/URLs below never win.
                var texts: [(y: CGFloat, x: CGFloat, text: String, frame: CGRect?)] = []
                var q: [(node: AXUIElement, depth: Int)] = [(el, 0)]
                var h = 0
                var v = 0
                while h < q.count && v < 40 {
                    let (n, d) = q[h]
                    h += 1
                    v += 1
                    if let sub = Self.copyStringAttribute(n, kAXSubroleAttribute), sub == kAXSecureTextFieldSubrole { continue }
                    let r = Self.copyStringAttribute(n, kAXRoleAttribute) ?? ""
                    if r == "AXStaticText" || r == "AXHeading" {
                        if let raw = Self.copyStringAttribute(n, kAXValueAttribute) ?? Self.copyStringAttribute(n, kAXTitleAttribute) {
                            let clean = Self.normalizeText(raw)
                            if !clean.isEmpty {
                                let validFrame = Self.copyFrame(from: n).flatMap { ($0.width >= 6 && $0.height >= 6) ? $0 : nil }
                                let sortY = validFrame?.minY ?? 0
                                let sortX = validFrame?.minX ?? 0
                                texts.append((sortY, sortX, clean, validFrame))
                            }
                        }
                    }
                    guard d < 5 else { continue }
                    for ch in Self.copyChildren(from: n) { q.append((ch, d + 1)) }
                }

                let sortedTexts = texts.sorted(by: {
                    let rowA = Int($0.y / 12.0)
                    let rowB = Int($1.y / 12.0)
                    return rowA != rowB ? rowA < rowB : $0.x < $1.x
                })
                if let matchedText = sortedTexts.first(where: { matchScore(for: $0.text) > 0 }) {
                    return (matchedText.text, matchedText.frame)
                }
                if let topText = sortedTexts.first {
                    return (topText.text, topText.frame)
                }

                for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    if let raw = Self.copyStringAttribute(el, attr) {
                        let clean = Self.normalizeText(raw)
                        if !clean.isEmpty { return (clean, nil) }
                    }
                }
                return ("", nil)
            }

            func matchScore(for title: String) -> Int {
                let t = Self.normalizeText(title)
                let lower = t.lowercased()
                guard t.count >= 2, t.count <= 80 else { return 0 }
                if Self.ignoredSidebarTitles.contains(lower) { return 0 }
                if lower.contains("http://") || lower.contains("https://") || lower.contains("www.") { return 0 }
                if lower.hasPrefix("search") { return 0 }
                // Reject pure timestamps/dates like "3:14 PM" or "12/19/26".
                if t.rangeOfCharacter(from: .letters) == nil { return 0 }

                // Split off trailing metadata (e.g. "Name, 3:14 PM" or "Name • Online") for exact title scoring.
                let primarySegment = lower
                    .components(separatedBy: CharacterSet(charactersIn: ",|•\n"))
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? lower

                if primarySegment == recLower { return 4 }

                let primaryTokens = primarySegment
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count >= 2 }
                guard !primaryTokens.isEmpty, !recWords.isEmpty else { return 0 }

                if primarySegment.hasPrefix(recLower + " ") || primaryTokens.contains(recLower) { return 3 }
                if recWords.allSatisfy({ w in primaryTokens.contains(w) }) { return 3 }

                // Tight fuzzy match: same starting letter + Levenshtein <= 1.
                let fuzzyMatch = recWords.allSatisfy { word in
                    primaryTokens.contains { token in
                        guard word.first == token.first else { return false }
                        return Self.levenshteinDistance(word, token) <= 1
                    }
                }
                return fuzzyMatch ? 2 : 0
            }

            var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var head = 0
            var visited = 0
            while head < queue.count && visited < 2200 {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let sub = Self.copyStringAttribute(node, kAXSubroleAttribute), sub == kAXSecureTextFieldSubrole { continue }
                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""

                // Never click embedded links/URLs or search inputs.
                if role == "AXSearchField" || role == "AXComboBox" || role == "AXTextField" || role == "AXTextArea" {
                    continue
                }

                let isRowRole = (role == "AXRow" || role == "AXCell" || role == "AXOutlineRow")
                let isButtonOrGroup = (role == "AXButton" || role == "AXGroup" || role == "AXStaticText")

                if (isRowRole || isButtonOrGroup), let frame = Self.copyFrame(from: node) {
                    let intersectsSearch = focusedFrame.map { frame.intersects($0) } ?? false
                    let inSidebar = frame.midX < sidebarRightX && frame.minY >= minRowY && frame.minY <= maxComposerY
                    let reasonableSize = frame.width >= 60 && frame.height >= 20 && frame.height <= 120
                    if !intersectsSearch && inSidebar && reasonableSize {
                        let extracted = extractPrimaryTitle(from: node)
                        let score = matchScore(for: extracted.title)
                        if score > 0 {
                            let rowPref = isRowRole ? 3 : (role == "AXButton" ? 2 : 1)
                            let better: Bool
                            if let cur = best {
                                if score != cur.score {
                                    better = score > cur.score
                                } else if rowPref != cur.rowPreference {
                                    better = rowPref > cur.rowPreference
                                } else {
                                    better = frame.minY < cur.y
                                }
                            } else {
                                better = true
                            }
                            if better {
                                let tf = extracted.titleFrame ?? (role == "AXStaticText" ? frame : nil)
                                best = (score, rowPref, frame.minY, frame, extracted.title, tf)
                            }
                        }
                    }
                }

                guard depth < 26 else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }

            return best.map { ($0.frame, $0.title, $0.titleFrame) }
        }.value
    }

    /// Finds the bottom message composer (AXTextArea / AXTextField, never the search bar).
    static func findMessageComposer() async -> (frame: CGRect, axElement: AXUIElement)? {
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }

        let result: CapturedComposer? = await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.8)
            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }
            let winFrame = Self.copyFrame(from: windowEl) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let isNarrow = winFrame.width < 580
            let minX = isNarrow ? winFrame.minX : (winFrame.minX + winFrame.width * 0.25)
            let minY = winFrame.minY + winFrame.height * 0.60

            var best: (score: Int, frame: CGRect, el: AXUIElement)?
            var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var head = 0
            var visited = 0
            while head < queue.count && visited < 2000 {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let sub = Self.copyStringAttribute(node, kAXSubroleAttribute),
                   sub == kAXSecureTextFieldSubrole || sub == "AXSearchField" {
                    continue
                }
                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if role == "AXSearchField" || role == "AXComboBox" { continue }

                if role == "AXTextArea" || role == "AXTextField" || role == "AXGroup" {
                    let title = (Self.copyStringAttribute(node, kAXTitleAttribute) ?? "").lowercased()
                    let desc = (Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "").lowercased()
                    let placeholder = (Self.copyStringAttribute(node, kAXPlaceholderValueAttribute) ?? "").lowercased()
                    if title.contains("search") || desc.contains("search") || placeholder.contains("search") {
                        continue
                    }

                    var settable: DarwinBoolean = false
                    let isSettable = (role == "AXGroup")
                        ? (AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue)
                        : true

                    if isSettable, let frame = Self.copyFrame(from: node),
                       frame.midX >= minX, frame.midY >= minY,
                       frame.width >= 60, frame.height >= 16 {
                        let score = (role == "AXTextArea" ? 4 : (role == "AXTextField" ? 3 : 1))
                            + (title.contains("message") || desc.contains("message") || placeholder.contains("message") ? 3 : 0)
                            + (frame.midY >= winFrame.maxY - 140 ? 2 : 0)
                        if best == nil || score > best!.score || (score == best!.score && frame.midY > best!.frame.midY) {
                            best = (score, frame, node)
                        }
                    }
                }

                guard depth < 26 else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }

            return best.map { CapturedComposer(frame: $0.frame, axElement: $0.el) }
        }.value

        return result.map { ($0.frame, $0.axElement) }
    }

    private struct CapturedComposer: @unchecked Sendable {
        let frame: CGRect
        let axElement: AXUIElement
    }

    /// Finds a visible "Send" button near the bottom chat pane.
    static func findSendButtonFrame() async -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.8)
            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }
            let winFrame = Self.copyFrame(from: windowEl) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let minY = winFrame.minY + winFrame.height * 0.65

            var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var head = 0
            var visited = 0
            while head < queue.count && visited < 1800 {
                let (node, depth) = queue[head]
                head += 1
                visited += 1
                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if role == "AXButton", let frame = Self.copyFrame(from: node), frame.midY >= minY {
                    let title = (Self.copyStringAttribute(node, kAXTitleAttribute) ?? "").lowercased()
                    let desc = (Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "").lowercased()
                    if title == "send" || desc == "send" || title.contains("send message") || desc.contains("send message") {
                        return frame
                    }
                }
                guard depth < 24 else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }
            return nil
        }.value
    }

    @MainActor
    static func copyAXValue(from element: AXUIElement) -> String? {
        if let subrole = copyStringAttribute(element, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return nil
        }
        return copyStringAttribute(element, kAXValueAttribute)
    }

    @MainActor
    static func setAXFocus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    @MainActor
    static func isFocusedElementSearchInput() -> Bool {
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return false
        }
        let role = copyStringAttribute(focused, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttribute(focused, kAXSubroleAttribute) ?? ""
        if role == "AXSearchField" || role == "AXComboBox" || subrole == "AXSearchField" {
            return true
        }
        let title = (copyStringAttribute(focused, kAXTitleAttribute) ?? "").lowercased()
        let desc = (copyStringAttribute(focused, kAXDescriptionAttribute) ?? "").lowercased()
        let placeholder = (copyStringAttribute(focused, kAXPlaceholderValueAttribute) ?? "").lowercased()
        return title.contains("search") || desc.contains("search") || placeholder.contains("search")
    }

    /// Strict fuzzy match: case-insensitive exact/substring, or same starting letter + Levenshtein <= 1 (len <= 5) / <= 2 (len > 5).
    static func recipientMatches(_ recipient: String, candidate: String) -> Bool {
        let recNorm = normalizeText(recipient).lowercased()
        let candNorm = normalizeText(candidate).lowercased()
        guard recNorm.count >= 2, !candNorm.isEmpty else { return false }

        if candNorm.contains(recNorm) {
            return true
        }

        let recWords = recNorm
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        let candTokens = candNorm
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        guard !recWords.isEmpty, !candTokens.isEmpty else { return false }

        func tokenMatches(_ target: String, _ token: String) -> Bool {
            if target == token || token.contains(target) {
                return true
            }
            guard target.first == token.first else { return false }
            let threshold = target.count <= 5 ? 1 : 2
            return levenshteinDistance(target, token) <= threshold
        }

        // Every word in recipient must match some token in the active conversation metadata.
        return recWords.allSatisfy { word in
            candTokens.contains { token in tokenMatches(word, token) }
        }
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        if abs(a.count - b.count) > 2 { return abs(a.count - b.count) }

        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for (i, ca) in a.enumerated() {
            curr[0] = i + 1
            for (j, cb) in b.enumerated() {
                let cost = (ca == cb) ? 0 : 1
                curr[j + 1] = min(
                    prev[j + 1] + 1,
                    curr[j] + 1,
                    prev[j] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// Inspects window title, conversation headers (jumping into Chromium AXWebArea right-hand header band when present),
    /// focused chat area metadata (never secure/typed values), and selected chat rows.
    static func activeConversationMatchesRecipient(_ recipient: String) async -> (matches: Bool, summary: String) {
        ensureGlobalAXTimeout()
        let cleanRecipient = normalizeText(recipient)
        guard cleanRecipient.count >= 2 else { return (true, "") }
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility unavailable")
        }

        let (pid, cachedElements): (pid_t?, [UIElementTarget]) = await MainActor.run {
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let cached = (frontPID != nil && frontPID == lastCapturedAppPID) ? lastCapturedElements : []
            return (frontPID, cached)
        }
        guard let pid else { return (false, "no active app") }

        return await Task.detached(priority: .userInitiated) {
            let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.4)

            var candidates: [String] = []
            var seen: Set<String> = []
            func addCandidate(_ raw: String?) {
                guard let raw else { return }
                let collapsed = Self.normalizeText(raw)
                guard collapsed.count >= 2, collapsed.count <= 120 else { return }
                let key = collapsed.lowercased()
                guard !seen.contains(key) else { return }
                seen.insert(key)
                candidates.append(collapsed)
            }

            func addMetadata(from el: AXUIElement) {
                addCandidate(Self.copyStringAttribute(el, kAXTitleAttribute))
                addCandidate(Self.copyStringAttribute(el, kAXDescriptionAttribute))
                addCandidate(Self.copyStringAttribute(el, kAXPlaceholderValueAttribute))
                if let titleEl = Self.copyElementAttribute(el, kAXTitleUIElementAttribute) {
                    let sub = Self.copyStringAttribute(titleEl, kAXSubroleAttribute)
                    if sub != kAXSecureTextFieldSubrole {
                        addCandidate(Self.copyStringAttribute(titleEl, kAXValueAttribute))
                        addCandidate(Self.copyStringAttribute(titleEl, kAXTitleAttribute))
                    }
                }
            }

            let screenFallback = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute)
            let winFrame = windowEl.flatMap { Self.copyFrame(from: $0) } ?? screenFallback
            let webRightPaneMinX = winFrame.minX + winFrame.width * 0.28
            let webHeaderBottomY = winFrame.minY + 210.0

            // 1. Focused chat input metadata & ancestor chain (never reads kAXValueAttribute of typed message!).
            if let focused = Self.copyElementAttribute(appEl, kAXFocusedUIElementAttribute) {
                addMetadata(from: focused)
                var current: AXUIElement? = focused
                for _ in 0..<4 {
                    guard CFAbsoluteTimeGetCurrent() < deadline,
                          let node = current,
                          let parent = Self.copyElementAttribute(node, kAXParentAttribute) else { break }
                    let pRole = Self.copyStringAttribute(parent, kAXRoleAttribute) ?? ""
                    if pRole == "AXWindow" || pRole == "AXApplication" { break }
                    if let pFrame = Self.copyFrame(from: parent), pFrame.maxX < webRightPaneMinX {
                        break
                    }
                    addMetadata(from: parent)
                    current = parent
                }
            }

            if let windowEl {
                addCandidate(Self.copyStringAttribute(windowEl, kAXTitleAttribute))

                // Detect Chromium/Web apps by checking for an AXWebArea inside the window.
                var webAreas: [AXUIElement] = []
                var findQueue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
                var findHead = 0
                var findVisited = 0
                while findHead < findQueue.count && findVisited < 400 && CFAbsoluteTimeGetCurrent() < deadline {
                    let (node, depth) = findQueue[findHead]
                    findHead += 1
                    findVisited += 1
                    let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                    if role == "AXWebArea" {
                        webAreas.append(node)
                        continue
                    }
                    guard depth < 14 else { continue }
                    for child in Self.copyChildren(from: node) {
                        findQueue.append((child, depth + 1))
                    }
                }

                if !webAreas.isEmpty {
                    // 2a. Chromium/Web fast path: jump directly into AXWebArea and scan only the right-hand chat header band.
                    let webHeaderRoles: Set<String> = ["AXStaticText", "AXHeading", "AXLink", "AXButton", "AXGroup"]
                    var wQueue: [(el: AXUIElement, depth: Int)] = webAreas.map { ($0, 0) }
                    var wHead = 0
                    var wVisited = 0
                    while wHead < wQueue.count && wVisited < 2600 && CFAbsoluteTimeGetCurrent() < deadline {
                        let (node, depth) = wQueue[wHead]
                        wHead += 1
                        wVisited += 1

                        if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                           subrole == kAXSecureTextFieldSubrole {
                            continue
                        }

                        let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                        let nodeFrame = Self.copyFrame(from: node)

                        if role != "AXWebArea", let f = nodeFrame {
                            // Skip left-sidebar subtrees entirely and avoid scanning message history below the header.
                            if f.maxX < webRightPaneMinX {
                                continue
                            }
                            if f.height >= 20.0 && f.minY > webHeaderBottomY {
                                continue
                            }
                        }

                        if webHeaderRoles.contains(role),
                           let f = nodeFrame,
                           f.midX >= webRightPaneMinX,
                           f.minY <= webHeaderBottomY {
                            addMetadata(from: node)
                            if role == "AXStaticText" || role == "AXHeading" || role == "AXGroup" {
                                addCandidate(Self.copyStringAttribute(node, kAXValueAttribute))
                            } else if role == "AXLink" || role == "AXButton" {
                                addCandidate(Self.copyStringAttribute(node, kAXValueAttribute))
                                addCandidate(Self.extractDescendantTextLabel(from: node))
                            }
                            if role == "AXHeading" {
                                addCandidate(Self.extractDescendantTextLabel(from: node))
                            }
                        }

                        guard depth < 42 else { continue }
                        for child in Self.copyChildren(from: node) {
                            wQueue.append((child, depth + 1))
                        }
                    }
                } else {
                    // 2b. Native right-hand chat pane fast path: walk up from message composer (e.g. Catalyst WhatsApp).
                    let minPaneLeftX = winFrame.width < 580 ? winFrame.minX : (winFrame.minX + winFrame.width * 0.20)
                    let minPaneWidth = winFrame.width * 0.35

                    if let composer = await Self.findMessageComposer() {
                        var paneEl: AXUIElement?
                        var cursor: AXUIElement? = composer.axElement
                        for _ in 0..<18 {
                            guard CFAbsoluteTimeGetCurrent() < deadline,
                                  let node = cursor,
                                  let parent = Self.copyElementAttribute(node, kAXParentAttribute) else { break }
                            let pRole = Self.copyStringAttribute(parent, kAXRoleAttribute) ?? ""
                            if pRole == "AXApplication" { break }
                            if let pFrame = Self.copyFrame(from: parent),
                               pFrame.width >= minPaneWidth,
                               pFrame.minX >= minPaneLeftX {
                                paneEl = parent
                                if pFrame.height >= winFrame.height * 0.55 {
                                    break
                                }
                            }
                            if pRole == "AXWindow" { break }
                            cursor = parent
                        }

                        if let paneEl, let paneFrame = Self.copyFrame(from: paneEl) {
                            let paneHeaderBottomY = paneFrame.minY + 160.0
                            var pQueue: [(el: AXUIElement, depth: Int)] = [(paneEl, 0)]
                            var pHead = 0
                            var pVisited = 0
                            let headerRoles: Set<String> = ["AXStaticText", "AXHeading", "AXButton", "AXLink", "AXGroup"]
                            while pHead < pQueue.count && pVisited < 600 && CFAbsoluteTimeGetCurrent() < deadline {
                                let (node, depth) = pQueue[pHead]
                                pHead += 1
                                pVisited += 1

                                if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                                   subrole == kAXSecureTextFieldSubrole {
                                    continue
                                }

                                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                                if let frame = Self.copyFrame(from: node) {
                                    if frame.minY > paneHeaderBottomY {
                                        continue
                                    }
                                    if headerRoles.contains(role) {
                                        addMetadata(from: node)
                                        if role == "AXStaticText" || role == "AXHeading" || role == "AXGroup" {
                                            addCandidate(Self.copyStringAttribute(node, kAXValueAttribute))
                                        }
                                        if role == "AXHeading" || role == "AXButton" || role == "AXLink" {
                                            addCandidate(Self.extractDescendantTextLabel(from: node))
                                        }
                                    }
                                }

                                guard depth < 18 else { continue }
                                for child in Self.copyChildren(from: node) {
                                    pQueue.append((child, depth + 1))
                                }
                            }

                            for candidate in candidates {
                                if Self.recipientMatches(cleanRecipient, candidate: candidate) {
                                    return (true, candidate)
                                }
                            }
                        }
                    }

                    // 3. Fallback native window scan (skip children of unselected left-sidebar rows).
                    let headerBottomY = winFrame.minY + 160.0
                    let paneLeftX = winFrame.minX + winFrame.width * 0.25

                    if let selectedRows = Self.copyElementArrayAttribute(windowEl, kAXSelectedRowsAttribute) {
                        for row in selectedRows.prefix(3) {
                            addMetadata(from: row)
                            addCandidate(Self.extractDescendantTextLabel(from: row))
                        }
                    }

                    var queue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
                    var head = 0
                    var visited = 0
                    while head < queue.count && visited < 1400 && CFAbsoluteTimeGetCurrent() < deadline {
                        let (node, depth) = queue[head]
                        head += 1
                        visited += 1

                        if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                           subrole == kAXSecureTextFieldSubrole {
                            continue
                        }

                        let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                        let nodeFrame = Self.copyFrame(from: node)

                        if role == "AXRow" || role == "AXCell" || role == "AXOutlineRow" {
                            let isSelected = Self.copyBoolAttribute(node, kAXSelectedAttribute) == true
                            if isSelected {
                                addMetadata(from: node)
                                addCandidate(Self.extractDescendantTextLabel(from: node))
                            } else if let f = nodeFrame, f.midX < paneLeftX {
                                continue
                            }
                        }

                        if role == "AXTable" || role == "AXOutline" || role == "AXList" {
                            if let rows = Self.copyElementArrayAttribute(node, kAXSelectedRowsAttribute) {
                                for row in rows.prefix(3) {
                                    addMetadata(from: row)
                                    addCandidate(Self.extractDescendantTextLabel(from: row))
                                }
                            }
                        }

                        if role == "AXHeading" || role == "AXToolbar" || role == "AXStaticText" || role == "AXButton" || role == "AXLink" || role == "AXGroup" {
                            if let frame = nodeFrame {
                                let isHeader = (role == "AXHeading")
                                    || (frame.minY <= headerBottomY && frame.midX >= paneLeftX)
                                if isHeader {
                                    addMetadata(from: node)
                                    if role == "AXStaticText" || role == "AXGroup" {
                                        addCandidate(Self.copyStringAttribute(node, kAXValueAttribute))
                                    } else if role == "AXHeading" || role == "AXButton" || role == "AXLink" {
                                        addCandidate(Self.extractDescendantTextLabel(from: node))
                                    }
                                }
                            }
                        }

                        guard depth < 24 else { continue }
                        for child in Self.copyChildren(from: node) {
                            queue.append((child, depth + 1))
                        }
                    }
                }
            }

            // Instant zero-IPC supplement from the latest captured AX snapshot's right-hand header band.
            for el in cachedElements {
                if el.frame.midX >= webRightPaneMinX && el.frame.minY <= webHeaderBottomY {
                    addCandidate(el.label)
                }
            }

            for candidate in candidates {
                if Self.recipientMatches(cleanRecipient, candidate: candidate) {
                    return (true, candidate)
                }
            }
            let preview = candidates.prefix(12).joined(separator: " | ")
            return (false, preview.isEmpty ? "(no active chat text)" : preview)
        }.value
    }

    /// Finds an active video scrubber/progress AXSlider in the frontmost window (jumps into AXWebArea when present).
    /// Returns (value, maxValue) when a visible slider with maxValue > 0 is readable within the 600ms wall-clock budget.
    static func findActiveVideoSliderProgress() async -> (value: Double, maxValue: Double)? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.4)

            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }

            func copyDouble(_ el: AXUIElement, _ attr: String) -> Double? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success,
                      let unwrapped = value else { return nil }
                if let num = unwrapped as? NSNumber,
                   CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() {
                    let d = num.doubleValue
                    return d.isFinite ? d : nil
                }
                if let str = unwrapped as? String {
                    let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let d = Double(cleaned), d.isFinite { return d }
                }
                return nil
            }

            // Locate AXWebArea first so browser chrome doesn't starve the scan.
            var roots: [AXUIElement] = []
            var fQueue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var fHead = 0
            var fVisited = 0
            while fHead < fQueue.count && fVisited < 400 && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = fQueue[fHead]
                fHead += 1
                fVisited += 1
                if (Self.copyStringAttribute(node, kAXRoleAttribute) ?? "") == "AXWebArea" {
                    roots.append(node)
                    continue
                }
                guard depth < 14 else { continue }
                for child in Self.copyChildren(from: node) {
                    fQueue.append((child, depth + 1))
                }
            }
            let scanRoots = roots.isEmpty ? [windowEl] : roots
            let maxDepth = roots.isEmpty ? 22 : 38
            let visitCap = roots.isEmpty ? 1200 : 2400

            var bestPreferred: (value: Double, maxValue: Double)?
            let excludedKeywords = ["volume", "audio", "sound", "mute", "brightness", "zoom"]
            let playbackCueKeywords = ["seek", "timeline", "progress", "scrubber", "duration", "seconds", "minutes"]

            func readSliderProgress(_ el: AXUIElement) -> (value: Double, maxValue: Double)? {
                if let maxVal = copyDouble(el, kAXMaxValueAttribute), maxVal > 0,
                   let curVal = copyDouble(el, kAXValueAttribute), curVal >= 0 {
                    return (curVal, maxVal)
                }
                // Parse time strings like "14 seconds of 32 seconds" or "0:14 / 0:32".
                if let desc = Self.copyStringAttribute(el, kAXValueDescriptionAttribute),
                   let parsed = Self.parseProgressTimeString(desc) {
                    return parsed
                }
                if let valStr = Self.copyStringAttribute(el, kAXValueAttribute),
                   let parsed = Self.parseProgressTimeString(valStr) {
                    return parsed
                }
                return nil
            }

            var queue: [(el: AXUIElement, depth: Int)] = scanRoots.map { ($0, 0) }
            var head = 0
            var visited = 0
            while head < queue.count && visited < visitCap && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                   subrole == kAXSecureTextFieldSubrole {
                    continue
                }

                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if role == "AXSlider",
                   let frame = Self.copyFrame(from: node),
                   frame.width >= 20, frame.height >= 2 {
                    let combinedLabel = (
                        (Self.copyStringAttribute(node, kAXTitleAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXHelpAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXValueDescriptionAttribute) ?? "")
                    ).lowercased()

                    // Strictly exclude volume, audio, sound, mute, brightness, and zoom sliders.
                    if excludedKeywords.contains(where: { combinedLabel.contains($0) }) {
                        continue
                    }

                    // Require an explicit playback cue (never blindly match an unrelated AXSlider).
                    let hasPlaybackCue = playbackCueKeywords.contains(where: { combinedLabel.contains($0) })
                        || combinedLabel.contains(":")
                    if hasPlaybackCue, let progress = readSliderProgress(node) {
                        bestPreferred = progress
                        break
                    }
                }

                guard depth < maxDepth else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }
            return bestPreferred
        }.value
    }

    /// Parses slider progress strings such as "0:14 / 0:32", "1:05 / 2:10", or "14 seconds of 32 seconds".
    private static func parseProgressTimeString(_ raw: String) -> (value: Double, maxValue: Double)? {
        let lower = normalizeText(raw).lowercased()
        guard !lower.isEmpty else { return nil }

        func parseClockSeconds(_ text: String) -> Double? {
            let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
            guard parts.count == 2 || parts.count == 3 else { return nil }
            if parts.count == 2 {
                return parts[0] * 60.0 + parts[1]
            }
            return parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
        }

        // Format 1: "0:14 / 0:32" or "1:02:03 / 1:10:00"
        if let regex = try? NSRegularExpression(pattern: #"(\d{1,2}:\d{2}(?::\d{2})?)\s*(?:/|of)\s*(\d{1,2}:\d{2}(?::\d{2})?)"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..<lower.endIndex, in: lower)),
           let r1 = Range(match.range(at: 1), in: lower),
           let r2 = Range(match.range(at: 2), in: lower),
           let cur = parseClockSeconds(String(lower[r1])),
           let maxVal = parseClockSeconds(String(lower[r2])),
           maxVal > 0, cur >= 0 {
            return (cur, maxVal)
        }

        // Format 2: "1 minute 5 seconds of 2 minutes 10 seconds" or "14 seconds of 32 seconds"
        func parseSpokenDuration(_ phrase: String) -> Double? {
            var total = 0.0
            var matched = false
            let ns = NSRange(phrase.startIndex..<phrase.endIndex, in: phrase)
            let units: [(String, Double)] = [
                (#"(\d+(?:\.\d+)?)\s*(?:h|hr|hrs|hour|hours)\b"#, 3600.0),
                (#"(\d+(?:\.\d+)?)\s*(?:m|min|mins|minute|minutes)\b"#, 60.0),
                (#"(\d+(?:\.\d+)?)\s*(?:s|sec|secs|second|seconds)\b"#, 1.0)
            ]
            for (pat, mult) in units {
                if let rx = try? NSRegularExpression(pattern: pat),
                   let m = rx.firstMatch(in: phrase, range: ns),
                   let r = Range(m.range(at: 1), in: phrase),
                   let num = Double(phrase[r]) {
                    total += num * mult
                    matched = true
                }
            }
            return matched ? total : nil
        }

        if let sepRange = lower.range(of: " of ") {
            let lhs = String(lower[..<sepRange.lowerBound])
            let rhs = String(lower[sepRange.upperBound...])
            if let cur = parseSpokenDuration(lhs),
               let maxVal = parseSpokenDuration(rhs),
               maxVal > 0, cur >= 0 {
                return (cur, maxVal)
            }
        }
        return nil
    }

    /// Returns the frontmost app's focused/main window frame in top-left global logical screen points.
    static func frontmostWindowFrame() async -> CGRect? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.3)
            guard let winEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }
            return Self.copyFrame(from: winEl)
        }.value
    }

    /// Finds a visible AXButton matching any of the given labels (jumps into AXWebArea when present).
    /// Used by watch_shorts for auto-unpause ("Play") and verified advancing ("Next video").
    static func findActionButton(matching labels: [String], allowContains: Bool = false) async -> (frame: CGRect, label: String)? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }
        let loweredTargets = labels.map { $0.lowercased() }

        return await Task.detached(priority: .userInitiated) {
            let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.4)

            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }

            var webAreas: [AXUIElement] = []
            var fQueue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var fHead = 0
            var fVisited = 0
            while fHead < fQueue.count && fVisited < 400 && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = fQueue[fHead]
                fHead += 1
                fVisited += 1
                if (Self.copyStringAttribute(node, kAXRoleAttribute) ?? "") == "AXWebArea" {
                    webAreas.append(node)
                    continue
                }
                guard depth < 14 else { continue }
                for child in Self.copyChildren(from: node) {
                    fQueue.append((child, depth + 1))
                }
            }

            let scanRoots = webAreas.isEmpty ? [windowEl] : webAreas
            let maxDepth = webAreas.isEmpty ? 22 : 38
            let visitCap = webAreas.isEmpty ? 1200 : 2400

            var queue: [(el: AXUIElement, depth: Int)] = scanRoots.map { ($0, 0) }
            var head = 0
            var visited = 0
            while head < queue.count && visited < visitCap && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                   subrole == kAXSecureTextFieldSubrole {
                    continue
                }

                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if role == "AXButton",
                   let frame = Self.copyFrame(from: node),
                   frame.width >= 10, frame.height >= 10 {
                    let rawTitle = Self.copyStringAttribute(node, kAXTitleAttribute)
                        ?? Self.copyStringAttribute(node, kAXDescriptionAttribute)
                        ?? Self.copyStringAttribute(node, kAXHelpAttribute)
                        ?? Self.extractDescendantTextLabel(from: node)
                    let clean = Self.normalizeText(rawTitle)
                    let lower = clean.lowercased()
                    if !lower.isEmpty {
                        if loweredTargets.contains(lower) {
                            return (frame, clean)
                        }
                        if allowContains,
                           !lower.contains("previous"),
                           loweredTargets.contains(where: { lower.contains($0) }) {
                            return (frame, clean)
                        }
                    }
                }

                guard depth < maxDepth else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }
            return nil
        }.value
    }

    enum ReelsAudioState: Sendable {
        case muted(frame: CGRect, label: String)
        case unmuted(label: String)
        case unknown
    }

    /// Inspects the active Reels viewport for audio mute state without blindly toggling ambiguous controls.
    static func inspectReelsAudioState(windowFrame: CGRect) async -> ReelsAudioState {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted() else { return .unknown }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return .unknown }

        return await Task.detached(priority: .userInitiated) {
            let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.4)

            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return .unknown
            }

            var webAreas: [AXUIElement] = []
            var fQueue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var fHead = 0
            var fVisited = 0
            while fHead < fQueue.count && fVisited < 400 && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = fQueue[fHead]
                fHead += 1
                fVisited += 1
                if (Self.copyStringAttribute(node, kAXRoleAttribute) ?? "") == "AXWebArea" {
                    webAreas.append(node)
                    continue
                }
                guard depth < 14 else { continue }
                for child in Self.copyChildren(from: node) {
                    fQueue.append((child, depth + 1))
                }
            }

            let scanRoots = webAreas.isEmpty ? [windowEl] : webAreas
            let maxDepth = webAreas.isEmpty ? 22 : 38
            let visitCap = webAreas.isEmpty ? 1200 : 2400

            var foundUnmuted: ReelsAudioState?
            var queue: [(el: AXUIElement, depth: Int)] = scanRoots.map { ($0, 0) }
            var head = 0
            var visited = 0

            while head < queue.count && visited < visitCap && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                   subrole == kAXSecureTextFieldSubrole {
                    continue
                }

                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if (role == "AXButton" || role == "AXSlider"),
                   let frame = Self.copyFrame(from: node),
                   frame.width >= 10, frame.height >= 4 {
                    let combined = (
                        (Self.copyStringAttribute(node, kAXTitleAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXHelpAttribute) ?? "") + " " +
                        (Self.copyStringAttribute(node, kAXValueDescriptionAttribute) ?? "")
                    ).lowercased()

                    if role == "AXButton" {
                        let inLowerReelsColumn = frame.midY >= windowFrame.minY + windowFrame.height * 0.45
                            && frame.midX >= windowFrame.minX + windowFrame.width * 0.25
                            && frame.midX <= windowFrame.minX + windowFrame.width * 0.85
                        // Explicit muted indicators -> safe to click Unmute.
                        if combined.contains("unmute")
                            || combined.contains("audio is muted")
                            || combined.contains("sound off")
                            || combined.contains("muted") {
                            let clean = Self.normalizeText(Self.copyStringAttribute(node, kAXTitleAttribute) ?? Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "Unmute")
                            return .muted(frame: frame, label: clean)
                        }
                        // Instagram Reels lower-half audio/mute/sound toggle buttons.
                        if inLowerReelsColumn && (combined.contains("audio") || combined.contains("mute") || combined.contains("sound")) {
                            let clean = Self.normalizeText(Self.copyStringAttribute(node, kAXTitleAttribute) ?? Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? Self.copyStringAttribute(node, kAXHelpAttribute) ?? "Audio toggle")
                            return .muted(frame: frame, label: clean)
                        }
                        // Explicit unmuted indicators -> do NOT click!
                        if combined.contains("audio is playing")
                            || combined.contains("sound on") {
                            let clean = Self.normalizeText(Self.copyStringAttribute(node, kAXTitleAttribute) ?? Self.copyStringAttribute(node, kAXDescriptionAttribute) ?? "Mute")
                            foundUnmuted = .unmuted(label: clean)
                        }
                    } else if role == "AXSlider",
                              combined.contains("volume") || combined.contains("audio") {
                        var valueRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(node, kAXValueAttribute as CFString, &valueRef) == .success,
                           let num = valueRef as? NSNumber,
                           CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID(),
                           num.doubleValue > 0.01 {
                            foundUnmuted = .unmuted(label: "volume slider (\(String(format: "%.2f", num.doubleValue)))")
                        }
                    }
                }

                guard depth < maxDepth else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }

            return foundUnmuted ?? .unknown
        }.value
    }

    /// Reads the active Reel's visible "Audio image ..." link label and/or creator handle inside the Reels viewport.
    static func extractActiveReelSignature(windowFrame: CGRect? = nil) async -> String? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted() else { return nil }
        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.4)

            guard let windowEl = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute) else {
                return nil
            }
            let winFrame = windowFrame ?? Self.copyFrame(from: windowEl) ?? CGDisplayBounds(CGMainDisplayID())
            let minX = winFrame.minX + winFrame.width * 0.22
            let maxX = winFrame.minX + winFrame.width * 0.85

            var webAreas: [AXUIElement] = []
            var fQueue: [(el: AXUIElement, depth: Int)] = [(windowEl, 0)]
            var fHead = 0
            var fVisited = 0
            while fHead < fQueue.count && fVisited < 400 && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = fQueue[fHead]
                fHead += 1
                fVisited += 1
                if (Self.copyStringAttribute(node, kAXRoleAttribute) ?? "") == "AXWebArea" {
                    webAreas.append(node)
                    continue
                }
                guard depth < 14 else { continue }
                for child in Self.copyChildren(from: node) {
                    fQueue.append((child, depth + 1))
                }
            }

            let scanRoots = webAreas.isEmpty ? [windowEl] : webAreas
            let maxDepth = webAreas.isEmpty ? 22 : 38
            let visitCap = webAreas.isEmpty ? 1200 : 2400

            let ignoredLabels: Set<String> = [
                "like", "unlike", "comment", "share", "save", "unsave", "more",
                "follow", "following", "audio", "audio image", "toggle audio",
                "mute", "unmute", "next", "previous", "play", "pause", "close",
                "home", "search", "explore", "reels", "messages", "notifications", "create"
            ]

            var audioLinkLabel: String?
            var creatorHandle: String?

            var queue: [(el: AXUIElement, depth: Int)] = scanRoots.map { ($0, 0) }
            var head = 0
            var visited = 0
            while head < queue.count && visited < visitCap && CFAbsoluteTimeGetCurrent() < deadline {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                if let subrole = Self.copyStringAttribute(node, kAXSubroleAttribute),
                   subrole == kAXSecureTextFieldSubrole {
                    continue
                }

                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if (role == "AXLink" || role == "AXButton"),
                   let frame = Self.copyFrame(from: node),
                   frame.midX >= minX, frame.midX <= maxX,
                   frame.minY >= winFrame.minY + 40, frame.maxY <= winFrame.maxY + 20 {
                    let raw = Self.copyStringAttribute(node, kAXTitleAttribute)
                        ?? Self.copyStringAttribute(node, kAXDescriptionAttribute)
                        ?? Self.copyStringAttribute(node, kAXHelpAttribute)
                        ?? Self.extractDescendantTextLabel(from: node)
                    let clean = Self.normalizeText(raw)
                    let lower = clean.lowercased()
                    if !clean.isEmpty && !ignoredLabels.contains(lower) {
                        if role == "AXLink" && (lower.contains("audio") || lower.contains("original audio")) {
                            if audioLinkLabel == nil { audioLinkLabel = clean }
                        } else if role == "AXButton" && creatorHandle == nil && clean.count >= 2 && clean.count <= 45 {
                            // Ignore obvious UI action labels like "6 unread chats" or "See translation".
                            if !lower.contains("unread")
                                && !lower.contains("translation")
                                && !lower.contains("like")
                                && !lower.contains("comment")
                                && !lower.contains("reply") {
                                creatorHandle = clean
                            }
                        }
                    }
                    if audioLinkLabel != nil && creatorHandle != nil {
                        break
                    }
                }

                guard depth < maxDepth else { continue }
                for child in Self.copyChildren(from: node) {
                    queue.append((child, depth + 1))
                }
            }

            let parts = [creatorHandle, audioLinkLabel].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " | ")
        }.value
    }

    /// Strictly verifies focus is an AXTextArea or AXTextField with settable kAXValueAttribute (never secure fields/web areas/buttons).
    @MainActor
    static func isFocusedElementEditableForReplace() -> Bool {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return false
        }
        if let subrole = copyStringAttribute(focused, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return false
        }
        let role = copyStringAttribute(focused, kAXRoleAttribute) ?? ""
        guard role == "AXTextArea" || role == "AXTextField" else {
            return false
        }
        var isSettable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &isSettable) == .success
            && isSettable.boolValue
    }

    @MainActor
    static func focusedElementEditability() -> (role: String, isEditable: Bool) {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return (role: "unknown", isEditable: false)
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return (role: "none", isEditable: false)
        }
        let role = copyStringAttribute(focused, kAXRoleAttribute) ?? "unknown"
        let subrole = copyStringAttribute(focused, kAXSubroleAttribute)
        if subrole == kAXSecureTextFieldSubrole || subrole == "AXSearchField" {
            return (role: role, isEditable: true)
        }
        if editableRoles.contains(role) {
            return (role: role, isEditable: true)
        }
        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            return (role: role, isEditable: true)
        }
        return (role: role, isEditable: false)
    }

    @MainActor
    static func isFocusedElementSecureField() -> Bool {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.4)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return false
        }
        let subrole = copyStringAttribute(focused, kAXSubroleAttribute)
        return subrole == kAXSecureTextFieldSubrole
    }

    @MainActor
    static func focusedElementRole() -> String? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return nil
        }
        if let subrole = copyStringAttribute(focused, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return nil
        }
        return copyStringAttribute(focused, kAXRoleAttribute)
    }

    @MainActor
    static func focusedElementValue() -> String? {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return nil
        }
        if let subrole = copyStringAttribute(focused, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return nil
        }
        return copyStringAttribute(focused, kAXValueAttribute)
    }

    @MainActor
    static func setFocusedElementValue(_ text: String) -> Bool {
        ensureGlobalAXTimeout()
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.8)

        guard let focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute) else {
            return false
        }
        if let subrole = copyStringAttribute(focused, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return false
        }

        let role = copyStringAttribute(focused, kAXRoleAttribute) ?? ""
        guard editableRoles.contains(role) else { return false }

        return AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, text as CFTypeRef) == .success
    }

    /// Walks the frontmost app's native kAXMenuBarAttribute and presses the target menu item.
    static func clickMenuBar(path: [String]) async -> String {
        guard !path.isEmpty else { return "Menu path is empty" }
        guard AXIsProcessTrusted() else { return "Accessibility permission not granted" }

        let pid: pid_t? = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let pid else { return "No frontmost application" }

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)

            guard let menuBar = Self.copyElementAttribute(appEl, kAXMenuBarAttribute) else {
                return "Menu bar not available"
            }

            var currentContainer: AXUIElement = menuBar
            for (index, segment) in path.enumerated() {
                let targetName = Self.normalizeMenuTitle(segment)
                let children = Self.copyElementArrayAttribute(currentContainer, kAXChildrenAttribute) ?? []

                let titledChildren: [(element: AXUIElement, title: String)] = children.compactMap { item in
                    guard let rawTitle = Self.copyStringAttribute(item, kAXTitleAttribute) else { return nil }
                    let normalized = Self.normalizeMenuTitle(rawTitle)
                    guard !normalized.isEmpty else { return nil }
                    return (item, normalized)
                }

                // Prefer exact match, then prefix match, then contains fallback (e.g., "Brave Browser" -> "Brave", "Quit" -> "Quit Brave").
                let match = titledChildren.first(where: { $0.title == targetName })?.element
                    ?? titledChildren.first(where: { $0.title.hasPrefix(targetName) || targetName.hasPrefix($0.title) })?.element
                    ?? titledChildren.first(where: { $0.title.contains(targetName) || targetName.contains($0.title) })?.element

                guard let match else {
                    return "Menu item '\(segment)' not found"
                }

                if index == path.count - 1 {
                    let status = AXUIElementPerformAction(match, kAXPressAction as CFString)
                    return status == .success
                        ? "Clicked menu bar: \(path.joined(separator: " > "))"
                        : "Failed to press menu item '\(segment)' (AXError \(status.rawValue))"
                }

                let subChildren = Self.copyElementArrayAttribute(match, kAXChildrenAttribute) ?? []
                guard let submenu = subChildren.first(where: {
                    Self.copyStringAttribute($0, kAXRoleAttribute) == "AXMenu"
                }) ?? subChildren.first else {
                    return "Submenu for '\(segment)' not found"
                }
                currentContainer = submenu
            }

            return "Menu path traversal ended unexpectedly"
        }.value
    }

    private struct CandidateElement {
        let role: String
        let label: String
        let value: String?
        let stateFlags: [String]
        let frame: CGRect
        let axElement: AXUIElement
        var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    }

    /// For .accessory (menu-bar) apps with no visible window, presses the app's status item in kAXExtrasMenuBarAttribute.
    static func openMenuBarExtraIfNoWindow(for pid: pid_t) async -> Bool {
        ensureGlobalAXTimeout()
        let screenBounds: CGRect = await MainActor.run {
            NSScreen.screens.first?.frame
                ?? NSScreen.main?.frame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }

        return await Task.detached(priority: .userInitiated) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, Self.globalAXTimeoutSeconds)

            // If a visible window already exists, do not press the status item (which would toggle it closed).
            if let existing = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute),
               let f = Self.copyFrame(from: existing),
               f.width >= 100, f.height >= 100, f.intersects(screenBounds) {
                return false
            }
            if Self.findVisibleFallbackWindow(appEl: appEl, screenBounds: screenBounds, excluding: nil) != nil {
                return false
            }

            guard let extrasMenuBar = Self.copyElementAttribute(appEl, "AXExtrasMenuBar") else {
                return false
            }

            var queue: [(el: AXUIElement, depth: Int)] = []
            for child in Self.copyElementArrayAttribute(extrasMenuBar, kAXChildrenAttribute) ?? [] {
                queue.append((child, 0))
            }

            var head = 0
            var visited = 0
            while head < queue.count && visited < 25 {
                let (node, depth) = queue[head]
                head += 1
                visited += 1

                let role = Self.copyStringAttribute(node, kAXRoleAttribute) ?? ""
                if role == "AXMenuBarItem" || role == "AXButton" || Self.supportsPressAction(node) {
                    if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                        return true
                    }
                }

                guard depth < 3 else { continue }
                for child in Self.copyElementArrayAttribute(node, kAXChildrenAttribute) ?? [] {
                    queue.append((child, depth + 1))
                }
            }
            return false
        }.value
    }

    private static func findVisibleFallbackWindow(
        appEl: AXUIElement,
        screenBounds: CGRect,
        excluding: AXUIElement?
    ) -> AXUIElement? {
        guard let windows = copyElementArrayAttribute(appEl, kAXWindowsAttribute) else {
            return nil
        }
        for win in windows {
            if let excluding, CFEqual(win, excluding) {
                continue
            }
            guard let frame = copyFrame(from: win),
                  frame.width >= 100,
                  frame.height >= 100,
                  frame.intersects(screenBounds) else {
                continue
            }
            return win
        }
        return nil
    }

    /// Convenience wrapper returning only the sorted UI elements.
    static func captureFrontmostElements(
        maxElements: Int = 65,
        idOffset: Int = 0,
        cancelToken: AXCancelToken? = nil
    ) async -> [UIElementTarget] {
        await captureFrontmostSnapshot(maxElements: maxElements, idOffset: idOffset, cancelToken: cancelToken).elements
    }

    /// Captures visible interactive UI elements (prioritizing active sheets/dialogs/popovers) with a hard 600ms deadline.
    static func captureFrontmostSnapshot(
        maxElements: Int = 65,
        idOffset: Int = 0,
        cancelToken: AXCancelToken? = nil
    ) async -> AXCaptureSnapshot {
        ensureGlobalAXTimeout()
        let activeToken = cancelToken ?? AXCancelToken()
        let deadline = CFAbsoluteTimeGetCurrent() + captureWallClockBudget

        guard AXIsProcessTrusted() else {
            await MainActor.run {
                liveElementsByID = [:]
                lastCapturedElements = []
                lastCapturedAppPID = nil
            }
            return AXCaptureSnapshot(elements: [], hasActiveModal: false)
        }

        let snapshot: (pid: pid_t, name: String, bundleID: String, screenBounds: CGRect)? = await MainActor.run {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            let screenSize = NSScreen.screens.first?.frame.size
                ?? NSScreen.main?.frame.size
                ?? CGSize(width: 1440, height: 900)
            return (
                pid: app.processIdentifier,
                name: app.localizedName ?? "",
                bundleID: app.bundleIdentifier ?? "",
                screenBounds: CGRect(origin: .zero, size: screenSize)
            )
        }

        guard let snapshot else {
            await MainActor.run {
                liveElementsByID = [:]
                lastCapturedElements = []
                lastCapturedAppPID = nil
            }
            return AXCaptureSnapshot(elements: [], hasActiveModal: false)
        }

        if Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
            return AXCaptureSnapshot(elements: [], hasActiveModal: false)
        }

        let result: (nodes: [CapturedAXNode], hasActiveModal: Bool) = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                if Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                    return ([], false)
                }

                let appEl = AXUIElementCreateApplication(snapshot.pid)
                AXUIElementSetMessagingTimeout(appEl, Self.globalAXTimeoutSeconds)

                let lowerName = snapshot.name.lowercased()
                let lowerBundle = snapshot.bundleID.lowercased()
                let isChromium = Self.chromiumKeywords.contains { lowerName.contains($0) || lowerBundle.contains($0) }
                if isChromium && Self.markChromiumWokenIfNeeded(snapshot.pid) {
                    AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    try? await Task.sleep(for: .milliseconds(150))
                }

                if Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                    return ([], false)
                }

                func scanWindow(_ windowEl: AXUIElement) -> (nodes: [CapturedAXNode], hasActiveModal: Bool) {
                    // 1. Check for active AXSheet / AXDialog / AXPopover first (ignoring small Find/utility bars).
                    if !Self.shouldStop(deadline: deadline, cancelToken: activeToken),
                       let modalEl = Self.findActiveModal(in: windowEl, deadline: deadline, cancelToken: activeToken) {
                        let modalCandidates = Self.scanSubtree(
                            roots: [modalEl],
                            inWebArea: false,
                            visitLimit: Self.maxVisitedNodes,
                            maxCount: maxElements,
                            screenBounds: snapshot.screenBounds,
                            deadline: deadline,
                            cancelToken: activeToken
                        )
                        let looksLikeFindBar = modalCandidates.count <= 6 && modalCandidates.contains { cand in
                            let lower = cand.label.lowercased()
                            return lower.contains("close find bar") || lower == "find" || lower.contains("find in page") || lower.contains("match case")
                        }
                        if !modalCandidates.isEmpty && !looksLikeFindBar {
                            let sorted = Self.sortAndNumber(modalCandidates, maxElements: maxElements, idOffset: idOffset)
                            return (sorted, true)
                        }
                    }

                    // 2. Normal window pass: traverse window chrome while collecting AXWebArea subtrees separately.
                    var visited = 0
                    var chromeCandidates: [CandidateElement] = []
                    var webAreas: [AXUIElement] = []
                    var scrollAreasFallback: [AXUIElement] = []

                    var chromeQueue: [(element: AXUIElement, depth: Int, parentClickable: Bool)] = [(windowEl, 0, false)]
                    var chromeHead = 0
                    let chromeVisitLimit = min(Self.maxVisitedNodes, Self.maxChromePassVisited)

                    while chromeHead < chromeQueue.count && visited < chromeVisitLimit && chromeCandidates.count < maxElements {
                        if Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                            if !activeToken.isCancelled && !Task.isCancelled {
                                print("[Bloom] AX chrome scan hit 600ms deadline (\(chromeCandidates.count) els)")
                            }
                            break
                        }
                        let (current, depth, parentClickable) = chromeQueue[chromeHead]
                        chromeHead += 1
                        visited += 1

                        if let subrole = Self.copyStringAttribute(current, kAXSubroleAttribute),
                           subrole == kAXSecureTextFieldSubrole {
                            continue
                        }

                        let rawRole = Self.copyStringAttribute(current, kAXRoleAttribute) ?? ""
                        if rawRole == "AXWebArea" {
                            webAreas.append(current)
                            continue
                        }
                        if rawRole == "AXScrollArea" {
                            scrollAreasFallback.append(current)
                        }

                        let eval = Self.evaluateCandidate(
                            element: current,
                            rawRole: rawRole,
                            inWebArea: false,
                            parentClickable: parentClickable,
                            screenBounds: snapshot.screenBounds,
                            existing: chromeCandidates
                        )
                        if let candidate = eval.candidate {
                            chromeCandidates.append(candidate)
                        }

                        guard depth < Self.maxDepth else { continue }
                        for child in Self.copyChildren(from: current) {
                            chromeQueue.append((child, depth + 1, eval.isClickable))
                        }
                    }

                    var finalCandidates: [CandidateElement]
                    if !webAreas.isEmpty && !Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                        let cappedChrome = Array(chromeCandidates.prefix(min(Self.maxChromeElementsWithWebArea, maxElements)))
                        let webBudget = min(Self.maxWebContentElements, max(0, maxElements - cappedChrome.count))
                        let contentCandidates = Self.scanSubtree(
                            roots: webAreas,
                            inWebArea: true,
                            visitLimit: max(0, Self.maxVisitedNodes - visited),
                            maxCount: webBudget,
                            screenBounds: snapshot.screenBounds,
                            secondaryExisting: cappedChrome,
                            deadline: deadline,
                            cancelToken: activeToken
                        )
                        finalCandidates = cappedChrome + contentCandidates
                    } else {
                        finalCandidates = chromeCandidates
                        if !scrollAreasFallback.isEmpty && finalCandidates.count < maxElements && visited < Self.maxVisitedNodes && !Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                            let extra = Self.scanSubtree(
                                roots: scrollAreasFallback,
                                inWebArea: false,
                                visitLimit: max(0, Self.maxVisitedNodes - visited),
                                maxCount: maxElements - finalCandidates.count,
                                screenBounds: snapshot.screenBounds,
                                secondaryExisting: finalCandidates,
                                deadline: deadline,
                                cancelToken: activeToken
                            )
                            finalCandidates.append(contentsOf: extra)
                        }
                    }

                    return (Self.sortAndNumber(finalCandidates, maxElements: maxElements, idOffset: idOffset), false)
                }

                let primaryWindow = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute)
                    ?? Self.copyElementAttribute(appEl, kAXMainWindowAttribute)

                if let primaryWindow {
                    let primaryResult = scanWindow(primaryWindow)
                    if !primaryResult.nodes.isEmpty || Self.shouldStop(deadline: deadline, cancelToken: activeToken) {
                        return primaryResult
                    }
                }

                // Fallback: scan ALL visible on-screen windows in kAXWindowsAttribute, prioritizing
                // popovers/floating panels/sheets/system dialogs (e.g. menu-bar utilities like Cloudflare WARP).
                if !Self.shouldStop(deadline: deadline, cancelToken: activeToken),
                   let allWindows = Self.copyElementArrayAttribute(appEl, kAXWindowsAttribute) {
                    let prioritySubroles: Set<String> = ["AXPopover", "AXFloatingWindow", "AXSheet", "AXSystemDialog"]
                    let candidates = allWindows.filter { win in
                        if let primaryWindow, CFEqual(win, primaryWindow) { return false }
                        guard let frame = Self.copyFrame(from: win),
                              frame.width >= 40, frame.height >= 40,
                              frame.intersects(snapshot.screenBounds) else {
                            return false
                        }
                        return true
                    }.sorted { a, b in
                        let subA = Self.copyStringAttribute(a, kAXSubroleAttribute) ?? ""
                        let subB = Self.copyStringAttribute(b, kAXSubroleAttribute) ?? ""
                        let pA = prioritySubroles.contains(subA) ? 0 : 1
                        let pB = prioritySubroles.contains(subB) ? 0 : 1
                        return pA < pB
                    }
                    for win in candidates {
                        if Self.shouldStop(deadline: deadline, cancelToken: activeToken) { break }
                        let fallbackResult = scanWindow(win)
                        if !fallbackResult.nodes.isEmpty {
                            let sub = Self.copyStringAttribute(win, kAXSubroleAttribute) ?? "window"
                            print("[Bloom] AX fallback kAXWindowsAttribute (\(sub)) captured \(fallbackResult.nodes.count) elements")
                            return fallbackResult
                        }
                    }
                }

                return ([], false)
            }.value
        } onCancel: {
            activeToken.cancel()
        }

        // Do not overwrite liveElementsByID if this scan was cancelled (avoid clobbering a newer scan).
        if activeToken.isCancelled || Task.isCancelled {
            return AXCaptureSnapshot(elements: result.nodes.map(\.target), hasActiveModal: result.hasActiveModal)
        }

        let targets = result.nodes.map(\.target)
        let capturedPID = snapshot.pid
        await MainActor.run {
            liveElementsByID = Dictionary(uniqueKeysWithValues: result.nodes.map { ($0.target.id, $0.axElement) })
            lastCapturedElements = targets
            lastCapturedAppPID = capturedPID
        }

        return AXCaptureSnapshot(elements: targets, hasActiveModal: result.hasActiveModal)
    }

    static func formatForPrompt(_ elements: [UIElementTarget]) -> String {
        let hasSearchInput = elements.contains { isSearchInput($0) }
        var totalStripped = 0
        let lines = elements.map { el in
            let sanitizedRole = sanitizeUntrustedText(isSearchInput(el) ? "search_input" : el.role)
            totalStripped += sanitizedRole.strippedCount
            let displayRole = sanitizedRole.cleaned

            let sanitizedLabel = sanitizeUntrustedText(el.label)
            totalStripped += sanitizedLabel.strippedCount
            let rawLabel = sanitizedLabel.cleaned.count > promptLabelMaxLength
                ? String(sanitizedLabel.cleaned.prefix(promptLabelMaxLength))
                : sanitizedLabel.cleaned
            var safeLabel = rawLabel.replacingOccurrences(of: "\"", with: "'")
            if hasSearchInput && el.role == "button" {
                let lower = safeLabel.lowercased()
                let nonSubmitKeywords = ["voice", "clear", "close", "cancel", "filter", "mic", "image", "camera", "lens"]
                if lower.contains("search") && !lower.contains("(submit)") && !nonSubmitKeywords.contains(where: { lower.contains($0) }) {
                    safeLabel = lower == "search" ? "Search (submit)" : "\(safeLabel) (submit)"
                }
            }
            var parts: [String] = ["\(el.id): \(displayRole) \"\(safeLabel)\""]
            if let value = el.value, !value.isEmpty {
                let sanitizedVal = sanitizeUntrustedText(value)
                totalStripped += sanitizedVal.strippedCount
                let safeVal = sanitizedVal.cleaned.replacingOccurrences(of: "\"", with: "'")
                parts.append("val=\"\(safeVal)\"")
            }
            if !el.stateFlags.isEmpty {
                parts.append(el.stateFlags.joined(separator: " "))
            }
            return parts.joined(separator: " ")
        }
        if totalStripped > 0 {
            print("[AX] Stripped \(totalStripped) hidden Unicode scalars from untrusted screen text")
        }
        return lines.joined(separator: "\n")
    }

    private static func isSearchInput(_ el: UIElementTarget) -> Bool {
        if el.role == "combo_box" || el.role == "search_field" || el.role == "search_input" {
            return true
        }
        return el.role == "text_field" && el.label.lowercased().contains("search")
    }

    /// Compact 1-line change summary (paired with a freshly numbered live element list).
    static func formatDiff(previous: [UIElementTarget], current: [UIElementTarget]) -> String {
        func signature(_ el: UIElementTarget) -> String {
            "\(el.role)|\(el.label.lowercased())|\(el.value ?? "")|\(el.stateFlags.joined(separator: ","))"
        }

        var prevCounts: [String: Int] = [:]
        for el in previous { prevCounts[signature(el), default: 0] += 1 }
        var curCounts: [String: Int] = [:]
        for el in current { curCounts[signature(el), default: 0] += 1 }

        var remainingPrev = prevCounts
        var added = 0
        for el in current {
            let sig = signature(el)
            if let count = remainingPrev[sig], count > 0 {
                remainingPrev[sig] = count - 1
            } else {
                added += 1
            }
        }

        var remainingCur = curCounts
        var removed = 0
        for el in previous {
            let sig = signature(el)
            if let count = remainingCur[sig], count > 0 {
                remainingCur[sig] = count - 1
            } else {
                removed += 1
            }
        }

        return "Changed: +\(added)/-\(removed) elements"
    }

    // MARK: - Modal & Subtree Traversal

    private static func findActiveModal(
        in windowEl: AXUIElement,
        deadline: CFAbsoluteTime,
        cancelToken: AXCancelToken?
    ) -> AXUIElement? {
        var queue: [(element: AXUIElement, depth: Int)] = []
        for child in copyElementArrayAttribute(windowEl, kAXChildrenAttribute) ?? [] {
            queue.append((child, 1))
        }

        var head = 0
        var visited = 0
        while head < queue.count && visited < 80 {
            if shouldStop(deadline: deadline, cancelToken: cancelToken) { return nil }
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if modalRoles.contains(role) {
                if let frame = copyFrame(from: node), frame.width >= 60, frame.height >= 40 {
                    // Never treat browser Find bars or small non-blocking utility bars as blocking modals.
                    if role != "AXSheet" && frame.height < 95 {
                        continue
                    }
                    if role != "AXSheet" && isFindUtilityBar(node, deadline: deadline, cancelToken: cancelToken) {
                        continue
                    }
                    return node
                }
            }

            guard depth < 3 else { continue }
            for child in copyElementArrayAttribute(node, kAXChildrenAttribute) ?? [] {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private static func isFindUtilityBar(
        _ root: AXUIElement,
        deadline: CFAbsoluteTime,
        cancelToken: AXCancelToken?
    ) -> Bool {
        var queue: [(el: AXUIElement, depth: Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        let findMarkers = ["close find bar", "find in page", "match case"]

        while head < queue.count && visited < 60 {
            if shouldStop(deadline: deadline, cancelToken: cancelToken) { return false }
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            if let sub = copyStringAttribute(node, kAXSubroleAttribute), sub == kAXSecureTextFieldSubrole {
                continue
            }

            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute] {
                if shouldStop(deadline: deadline, cancelToken: cancelToken) { return false }
                if let text = copyStringAttribute(node, attr)?.lowercased(),
                   findMarkers.contains(where: { text.contains($0) }) {
                    return true
                }
            }

            guard depth < 6 else { continue }
            for child in copyElementArrayAttribute(node, kAXChildrenAttribute) ?? [] {
                queue.append((child, depth + 1))
            }
        }
        return false
    }

    private static func scanSubtree(
        roots: [AXUIElement],
        inWebArea: Bool,
        visitLimit: Int,
        maxCount: Int,
        screenBounds: CGRect,
        secondaryExisting: [CandidateElement] = [],
        deadline: CFAbsoluteTime,
        cancelToken: AXCancelToken?
    ) -> [CandidateElement] {
        var queue: [(element: AXUIElement, depth: Int, parentClickable: Bool)] = roots.map { ($0, 0, false) }
        var head = 0
        var visited = 0
        var candidates: [CandidateElement] = []

        while head < queue.count && visited < visitLimit && candidates.count < maxCount {
            if shouldStop(deadline: deadline, cancelToken: cancelToken) {
                if !(cancelToken?.isCancelled ?? false) && !Task.isCancelled {
                    print("[Bloom] AX subtree scan hit 600ms deadline (\(candidates.count) els)")
                }
                break
            }
            let (current, depth, parentClickable) = queue[head]
            head += 1
            visited += 1

            if let subrole = copyStringAttribute(current, kAXSubroleAttribute),
               subrole == kAXSecureTextFieldSubrole {
                continue
            }

            let rawRole = copyStringAttribute(current, kAXRoleAttribute) ?? ""
            let eval = evaluateCandidate(
                element: current,
                rawRole: rawRole,
                inWebArea: inWebArea,
                parentClickable: parentClickable,
                screenBounds: screenBounds,
                existing: candidates,
                secondaryExisting: secondaryExisting
            )
            if let candidate = eval.candidate {
                candidates.append(candidate)
            }

            guard depth < maxDepth else { continue }
            for child in copyChildren(from: current) {
                queue.append((child, depth + 1, eval.isClickable))
            }
        }

        return candidates
    }

    private static func sortAndNumber(_ candidates: [CandidateElement], maxElements: Int, idOffset: Int = 0) -> [CapturedAXNode] {
        // Visual reading order: top-to-bottom in 16pt horizontal rows, then left-to-right.
        let sorted = candidates.sorted { a, b in
            let rowA = Int(a.frame.midY / 16.0)
            let rowB = Int(b.frame.midY / 16.0)
            if rowA != rowB {
                return rowA < rowB
            }
            return a.frame.minX < b.frame.minX
        }

        return sorted.prefix(maxElements).enumerated().map { index, item in
            let target = UIElementTarget(
                id: idOffset + index + 1,
                role: item.role,
                label: item.label,
                value: item.value,
                stateFlags: item.stateFlags,
                frame: item.frame
            )
            return CapturedAXNode(target: target, axElement: item.axElement)
        }
    }

    // MARK: - Candidate Evaluation

    private static func evaluateCandidate(
        element: AXUIElement,
        rawRole: String,
        inWebArea: Bool,
        parentClickable: Bool,
        screenBounds: CGRect,
        existing: [CandidateElement],
        secondaryExisting: [CandidateElement] = []
    ) -> (candidate: CandidateElement?, isClickable: Bool) {
        let isEditable = editableRoles.contains(rawRole)
        let isRoleInteractive = interactiveRoles.contains(rawRole)
        let hasPress = supportsPressAction(element)
        let isHeadingInteractive = (rawRole == "AXHeading") && (parentClickable || (inWebArea && hasPress) || hasPress)
        let isClickable = isRoleInteractive || hasPress

        var label = extractLabel(from: element, isEditable: isEditable)
        if label.isEmpty && (childLabelFallbackRoles.contains(rawRole) || isHeadingInteractive) {
            label = extractDescendantTextLabel(from: element)
        }

        let shouldConsider = isRoleInteractive
            || isHeadingInteractive
            || (!label.isEmpty && hasPress)

        guard shouldConsider,
              let frame = copyFrame(from: element),
              frame.width >= 10,
              frame.height >= 10 else {
            return (nil, isClickable)
        }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard screenBounds.contains(center), (!label.isEmpty || isEditable) else {
            return (nil, isClickable)
        }

        let lowerLabel = label.lowercased()
        let dupInPrimary = existing.contains {
            $0.label.lowercased() == lowerLabel && hypot($0.center.x - center.x, $0.center.y - center.y) <= 6.0
        }
        let dupInSecondary = !secondaryExisting.isEmpty && secondaryExisting.contains {
            $0.label.lowercased() == lowerLabel && hypot($0.center.x - center.x, $0.center.y - center.y) <= 6.0
        }
        guard !dupInPrimary && !dupInSecondary else {
            return (nil, isClickable)
        }

        let liveValue = extractValue(from: element, rawRole: rawRole)
        let stateFlags = extractStateFlags(from: element, rawRole: rawRole)

        return (
            CandidateElement(
                role: cleanRole(rawRole),
                label: label,
                value: liveValue,
                stateFlags: stateFlags,
                frame: frame,
                axElement: element
            ),
            isClickable
        )
    }

    // MARK: - Attribute Extraction

    private static func extractLabel(from element: AXUIElement, isEditable: Bool) -> String {
        let baseAttributes: [(String, Int?)] = [
            (kAXTitleAttribute, nil),
            (kAXDescriptionAttribute, nil),
            (kAXPlaceholderValueAttribute, nil)
        ]

        for (attr, maxLength) in baseAttributes {
            if let text = copyCollapsedString(element, attr, maxLength: maxLength) {
                return text
            }
        }

        // Follow kAXTitleUIElementAttribute so inputs next to "Label", "To", "Subject", "Hour", etc. get their real name.
        if let titleElement = copyElementAttribute(element, kAXTitleUIElementAttribute) {
            if let subrole = copyStringAttribute(titleElement, kAXSubroleAttribute),
               subrole != kAXSecureTextFieldSubrole {
                if let text = copyCollapsedString(titleElement, kAXValueAttribute, maxLength: 60)
                    ?? copyCollapsedString(titleElement, kAXTitleAttribute, maxLength: 60) {
                    return text
                }
            } else if copyStringAttribute(titleElement, kAXSubroleAttribute) == nil {
                if let text = copyCollapsedString(titleElement, kAXValueAttribute, maxLength: 60)
                    ?? copyCollapsedString(titleElement, kAXTitleAttribute, maxLength: 60) {
                    return text
                }
            }
        }

        if !isEditable, let valText = copyCollapsedString(element, kAXValueAttribute, maxLength: 60) {
            return valText
        }

        if let helpText = copyCollapsedString(element, kAXHelpAttribute, maxLength: 60) {
            return helpText
        }

        return ""
    }

    private static func extractValue(from element: AXUIElement, rawRole: String) -> String? {
        // Security: never read values on secure text fields.
        if let subrole = copyStringAttribute(element, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return nil
        }

        guard editableRoles.contains(rawRole) || rawRole == "AXPopUpButton" || rawRole == "AXSlider" else {
            return nil
        }

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let value = valueRef else {
            return nil
        }

        if let str = value as? String {
            let collapsed = normalizeText(str)
            guard !collapsed.isEmpty else { return nil }
            return collapsed.count > valueMaxLength
                ? String(collapsed.prefix(valueMaxLength))
                : collapsed
        }

        if let num = value as? NSNumber, CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() {
            return num.stringValue
        }

        return nil
    }

    private static func extractStateFlags(from element: AXUIElement, rawRole: String) -> [String] {
        var flags: [String] = []

        if copyBoolAttribute(element, kAXEnabledAttribute) == false {
            flags.append("disabled")
        }
        if copyBoolAttribute(element, kAXFocusedAttribute) == true {
            flags.append("focused")
        }

        if rawRole == "AXRadioButton" || rawRole == "AXTabButton" || rawRole == "AXSegmentedControl" {
            if let selected = copyBoolAttribute(element, kAXSelectedAttribute) {
                flags.append("selected=\(selected)")
            } else if let checked = copyToggleValue(element) {
                flags.append("selected=\(checked)")
            }
        } else if rawRole == "AXCheckBox" || rawRole == "AXSwitch" {
            if let checked = copyToggleValue(element) {
                flags.append("checked=\(checked)")
            }
        } else if copyBoolAttribute(element, kAXSelectedAttribute) == true {
            flags.append("selected=true")
        }

        return flags
    }

    private static func copyToggleValue(_ element: AXUIElement) -> Bool? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let value = valueRef else {
            return nil
        }
        if let num = value as? NSNumber {
            return num.intValue != 0
        }
        return nil
    }

    private static func copyBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let value = valueRef else {
            return nil
        }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func copyCollapsedString(_ element: AXUIElement, _ attribute: String, maxLength: Int?) -> String? {
        guard let raw = copyStringAttribute(element, attribute) else { return nil }
        let collapsed = normalizeText(raw)
        guard !collapsed.isEmpty else { return nil }
        if let maxLength, collapsed.count > maxLength {
            return String(collapsed.prefix(maxLength))
        }
        return collapsed
    }

    // MARK: - Helpers

    private static func markChromiumWokenIfNeeded(_ pid: pid_t) -> Bool {
        wokenPIDsLock.lock()
        defer { wokenPIDsLock.unlock() }
        return wokenChromiumPIDs.insert(pid).inserted
    }

    private static func normalizeMenuTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .lowercased()
    }

    private static func cleanRole(_ rawRole: String) -> String {
        switch rawRole {
        case "AXButton": return "button"
        case "AXLink": return "link"
        case "AXTextField": return "text_field"
        case "AXSearchField": return "search_field"
        case "AXTextArea": return "text_area"
        case "AXPopUpButton": return "popup"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio_button"
        case "AXTabButton": return "tab"
        case "AXMenuButton": return "menu_button"
        case "AXMenuItem": return "menu_item"
        case "AXComboBox": return "combo_box"
        case "AXCell": return "cell"
        case "AXHeading": return "heading"
        case "AXIncrementor": return "incrementor"
        case "AXDateField": return "date_field"
        case "AXDateTimeArea": return "date_time_area"
        case "AXSlider": return "slider"
        case "AXSegmentedControl": return "segmented_control"
        case "AXDisclosureTriangle": return "disclosure_triangle"
        case "AXSwitch": return "switch"
        case "AXPopover": return "popover"
        default:
            let stripped = rawRole.hasPrefix("AX") ? String(rawRole.dropFirst(2)) : rawRole
            guard !stripped.isEmpty else { return "element" }
            var snake = ""
            for (index, char) in stripped.enumerated() {
                if char.isUppercase && index > 0 {
                    snake.append("_")
                }
                snake.append(char.lowercased())
            }
            return snake
        }
    }

    private static func extractDescendantTextLabel(from root: AXUIElement) -> String {
        var queue: [(element: AXUIElement, depth: Int)] = []
        for child in copyChildren(from: root) {
            queue.append((child, 1))
        }

        var head = 0
        var visited = 0
        while head < queue.count && visited < childLabelMaxNodes {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            if let subrole = copyStringAttribute(node, kAXSubroleAttribute),
               subrole == kAXSecureTextFieldSubrole {
                continue
            }

            let role = copyStringAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" || role == "AXHeading" {
                for attr in [kAXValueAttribute, kAXTitleAttribute] {
                    if let text = copyCollapsedString(node, attr, maxLength: childLabelMaxLength) {
                        return text
                    }
                }
            }

            guard depth < childLabelMaxDepth else { continue }
            for child in copyChildren(from: node) {
                queue.append((child, depth + 1))
            }
        }

        return ""
    }

    private static func normalizeText(_ raw: String) -> String {
        stripInvisibleUnicode(raw)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func supportsPressAction(_ element: AXUIElement) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
              let actions = actionsRef as? [String] else {
            return false
        }
        return actions.contains(kAXPressAction)
    }

    private static func copyChildren(from element: AXUIElement) -> [AXUIElement] {
        if let visible = copyElementArrayAttribute(element, "AXVisibleChildren"), !visible.isEmpty {
            return visible
        }
        return copyElementArrayAttribute(element, kAXChildrenAttribute) ?? []
    }

    private static func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let value = valueRef,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let array = valueRef as? [AnyObject] else {
            return nil
        }
        let targetTypeID = AXUIElementGetTypeID()
        var result: [AXUIElement] = []
        result.reserveCapacity(array.count)
        for item in array where CFGetTypeID(item) == targetTypeID {
            result.append(unsafeBitCast(item, to: AXUIElement.self))
        }
        return result
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let value = valueRef,
              let str = value as? String else {
            return nil
        }
        return stripInvisibleUnicode(str)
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
