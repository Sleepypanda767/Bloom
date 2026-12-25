import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Dedicated session handle for autonomous Shorts/Reels/TikTok binge-watching,
/// kept separate from Bloom's normal activeTask so live "skip" voice commands work with 0 LLM calls.
final class BingeWatchSession: @unchecked Sendable {
    private let lock = NSLock()
    private var _skipRequested = false
    private var _cancelled = false
    private var task: Task<Void, Never>?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil && !_cancelled
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled || Task.isCancelled
    }

    var hasPendingSkip: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _skipRequested
    }

    func attachTask(_ newTask: Task<Void, Never>) {
        lock.lock()
        task = newTask
        lock.unlock()
    }

    func markFinished() {
        lock.lock()
        task = nil
        _cancelled = true
        lock.unlock()
    }

    func skipCurrent() {
        lock.lock()
        _skipRequested = true
        lock.unlock()
    }

    func consumeSkip() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _skipRequested {
            _skipRequested = false
            return true
        }
        return false
    }

    func stop() {
        lock.lock()
        _cancelled = true
        let running = task
        task = nil
        lock.unlock()
        running?.cancel()
    }
}

@MainActor
final class MacExecutor {
    /// Tag attached to every synthetic mouse/scroll CGEvent so HotkeyManager ignores Bloom's own events.
    nonisolated static let syntheticEventTag: Int64 = 0xB10042

    private let cursorWindow: AICursorWindow
    private let guideOverlay: GuideOverlayWindow
    private let stateModel: BloomStateModel

    private let execCancelLock = NSLock()
    private var _executionEpoch: UInt64 = 0

    func currentExecutionEpoch() -> UInt64 {
        execCancelLock.lock()
        defer { execCancelLock.unlock() }
        return _executionEpoch
    }

    func isExecutionCancelled(since epoch: UInt64) -> Bool {
        if Task.isCancelled { return true }
        execCancelLock.lock()
        let current = _executionEpoch
        execCancelLock.unlock()
        return current != epoch
    }

    /// Immediately signals all in-flight timed scrolls, draw_path loops, and binge sessions to abort.
    func cancelActiveExecution() {
        execCancelLock.lock()
        _executionEpoch &+= 1
        execCancelLock.unlock()
        stopBingeWatch(notifyEnded: false)
    }

    var onCursorDrivingChanged: ((Bool) -> Void)?
    var onBingeSessionChanged: ((BingeWatchSession?) -> Void)?
    var onBingeSessionEnded: ((String) -> Void)?
    var onConfirmLastTabClose: ((String) async -> Bool)?
    var onRequestDryRunConfirm: ((String) async -> Bool)?

    private func confirmDryRun(frame: CGRect?, label: String, payload: String) async -> Bool {
        if let frame {
            guideOverlay.showHighlight(topLeftFrame: frame, label: label, duration: 0, isPulsing: true)
        }
        let approved = await (onRequestDryRunConfirm?(payload) ?? false)
        guideOverlay.hide()
        return approved
    }

    /// Renders a glowing non-activating Guide highlight box for 6 seconds without clicking.
    /// Rejects blind (x, y) guesses on text-only AX turns unless a strong AX role/title match exists.
    func highlightRegion(
        target: UIElementTarget?,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?,
        label: String,
        elements: [UIElementTarget] = [],
        hasScreenshot: Bool = false
    ) async -> String {
        let displayLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target {
            var liveFrame = target.frame
            if let liveAX = AccessibilityTreeManager.liveElement(for: target.id),
               let refreshed = AccessibilityTreeManager.liveFrame(for: liveAX),
               refreshed.width >= 10, refreshed.height >= 10 {
                liveFrame = refreshed
            }
            let text = displayLabel.isEmpty ? target.label : displayLabel
            guideOverlay.showHighlight(topLeftFrame: liveFrame, label: text, duration: 6.0, isPulsing: false)
            print("[Guide] Highlighted AX element #\(target.id) \(target.role) \"\(text)\" frame=(\(Int(liveFrame.minX)),\(Int(liveFrame.minY)),\(Int(liveFrame.width))x\(Int(liveFrame.height)))")
            return "Highlighted element #\(target.id) \"\(text)\" for 6 seconds"
        }

        // On text-only AX turns, refuse blind (x, y) guesses — first try a strong AX match for `label`.
        if !hasScreenshot {
            if let matched = Self.findStrongAXMatch(for: displayLabel, in: elements) {
                var liveFrame = matched.frame
                if let liveAX = AccessibilityTreeManager.liveElement(for: matched.id),
                   let refreshed = AccessibilityTreeManager.liveFrame(for: liveAX),
                   refreshed.width >= 10, refreshed.height >= 10 {
                    liveFrame = refreshed
                }
                let text = displayLabel.isEmpty ? matched.label : displayLabel
                guideOverlay.showHighlight(topLeftFrame: liveFrame, label: text, duration: 6.0, isPulsing: false)
                print("[Guide] Matched AX element #\(matched.id) \(matched.role) \"\(matched.label)\" for label=\"\(text)\" (replaced blind coords)")
                return "Highlighted element #\(matched.id) \"\(text)\" for 6 seconds"
            }
            print("[Guide] Rejected blind highlight_region coordinates (\(x.map { String(format: "%.2f", $0) } ?? "nil"), \(y.map { String(format: "%.2f", $0) } ?? "nil")) — no element_id and no strong AX match for \"\(displayLabel)\"")
            return "ERROR: highlight_region on a text-only AX turn requires a valid element_id from Visible UI elements (do not guess x, y coordinates). Call with element_id, or call inspect_region / escalate for vision."
        }

        if let x, let y {
            let w = width ?? 0.08
            let h = height ?? 0.06
            guideOverlay.showNormalizedHighlight(x: x, y: y, width: w, height: h, label: displayLabel, duration: 6.0, isPulsing: false)
            print("[Guide] Highlighted region (\(String(format: "%.2f", x)), \(String(format: "%.2f", y))) \"\(displayLabel)\"")
            return "Highlighted region \"\(displayLabel)\" for 6 seconds"
        }
        return "ERROR: highlight_region requires either element_id or x,y coordinates"
    }

    /// Finds a high-confidence AX control matching a highlight label (e.g. "YouTube search bar" -> combo_box "Search",
    /// skipping browser chrome "Address and search bar").
    private static func findStrongAXMatch(for label: String, in elements: [UIElementTarget]) -> UIElementTarget? {
        let lowerLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerLabel.isEmpty, !elements.isEmpty else { return nil }

        let wantsSearch = lowerLabel.contains("search")
        let wantsSiteSearch = wantsSearch && !lowerLabel.contains("address") && !lowerLabel.contains("url")
        let stopWords: Set<String> = ["the", "a", "an", "bar", "box", "field", "input", "button", "click", "here", "youtube", "google", "safari", "brave", "chrome", "instagram", "reddit", "github", "x", "twitter"]
        let queryWords = Set(
            lowerLabel
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 && !stopWords.contains($0) }
        )

        let editableRoles: Set<String> = ["search_input", "search_field", "combo_box", "text_field", "text_area"]
        var best: (el: UIElementTarget, score: Int)?

        for el in elements {
            let elLabel = el.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let elRole = el.role.lowercased()
            guard !elLabel.isEmpty else { continue }

            // Skip browser address bar when highlighting a page/site search bar.
            if wantsSiteSearch && elLabel.contains("address and search bar") {
                continue
            }

            var score = 0
            if wantsSearch && editableRoles.contains(elRole) && elLabel.contains("search") {
                score = elLabel == "search" ? 120 : 100
            } else if elLabel == lowerLabel {
                score = 110
            } else if !queryWords.isEmpty {
                let elWords = Set(elLabel.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
                let overlap = queryWords.intersection(elWords).count
                if overlap > 0 {
                    score = overlap * 30 + (editableRoles.contains(elRole) && wantsSearch ? 40 : 0)
                }
            }

            guard score >= 60 else { continue }
            if best == nil || score > best!.score {
                best = (el, score)
            }
        }
        return best?.el
    }
    private(set) var activeBingeSession: BingeWatchSession?
    var isBingeWatchActive: Bool { activeBingeSession?.isActive ?? false }
    private var cursorDrivingDepth = 0

    init(
        cursorWindow: AICursorWindow,
        guideOverlay: GuideOverlayWindow,
        stateModel: BloomStateModel
    ) {
        self.cursorWindow = cursorWindow
        self.guideOverlay = guideOverlay
        self.stateModel = stateModel
    }

    private func withCursorDriving<T>(_ body: () async -> T) async -> T {
        cursorDrivingDepth += 1
        if cursorDrivingDepth == 1 {
            onCursorDrivingChanged?(true)
        }
        defer {
            cursorDrivingDepth = max(0, cursorDrivingDepth - 1)
            if cursorDrivingDepth == 0 {
                onCursorDrivingChanged?(false)
            }
        }
        return await body()
    }

    var currentMode: ExecutionMode {
        stateModel.executionMode
    }

    // MARK: - Installed App Index

    private static let appIndexLock = NSLock()
    private static var cachedInstalledApps: [(name: String, url: URL, bundleID: String?)] = []

    /// Scans /Applications, /System/Applications, ~/Applications, and running apps into an in-memory index.
    func refreshInstalledAppsIndex() async {
        let running = Self.collectRunningRegularApps()
        let indexed = await Self.scanInstalledApps(runningApps: running)
        Self.setCachedInstalledApps(indexed)
        print("[OpenApp] Indexed \(indexed.count) installed apps")
    }

    /// Matches unigrams/bigrams in `command` against cached installed app names (lazily populated if empty).
    func matchingInstalledApps(for command: String) -> [String] {
        var apps = Self.getCachedInstalledApps()
        if apps.isEmpty {
            let running = Self.collectRunningRegularApps()
            apps = Self.scanInstalledAppsSync(runningApps: running)
            Self.appIndexLock.lock()
            Self.cachedInstalledApps = apps
            Self.appIndexLock.unlock()
        }
        guard !apps.isEmpty else { return [] }

        // Strip generic spatial/media phrases BEFORE checking app-targeting cues or tokenizing.
        var cleaned = AccessibilityTreeManager.stripInvisibleUnicode(command).lowercased()
        let genericPhrases = [
            "on my screen", "on the screen", "of my screen", "of the screen",
            "on screen", "this video", "the video", "this audio", "the audio",
            "this song", "the song", "this call", "the call"
        ]
        for phrase in genericPhrases {
            cleaned = cleaned.replacingOccurrences(of: phrase, with: " ")
        }

        let rawTokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return [] }

        // Only suggest installed apps when the command actually contains an app-targeting cue.
        let appTargetingCues: Set<String> = [
            "open", "launch", "switch", "focus", "close", "quit",
            "connect", "disconnect", "message", "send", "dm", "text",
            "call", "in", "on", "via", "using"
        ]
        guard rawTokens.contains(where: { appTargetingCues.contains($0) }) else {
            return []
        }

        let stopwords: Set<String> = [
            "open", "launch", "start", "switch", "turn", "focus", "show", "hide",
            "close", "quit", "exit", "kill", "go", "visit", "navigate", "search",
            "google", "find", "look", "up", "for", "on", "in", "at", "to", "with",
            "from", "by", "and", "or", "the", "a", "an", "my", "this", "that",
            "app", "application", "browser", "website", "site", "page", "tab",
            "window", "please", "hey", "bloom", "me", "it", "now", "set", "make",
            "create", "add", "put", "send", "message", "text", "write", "type",
            "click", "tap", "press", "scroll", "play", "pause", "alarm", "timer",
            "reminder", "event", "calendar", "note", "notes", "new", "use",
            "screen", "display", "monitor", "video", "audio", "sound", "volume",
            "music", "song", "track", "call", "file", "folder", "document",
            "image", "photo", "picture", "link", "button", "bar", "menu",
            "icon", "box", "field", "chat", "second", "seconds", "minute",
            "minutes", "skip", "forward", "rewind", "backward", "back", "next",
            "previous", "share", "sharing", "connect", "disconnect", "off",
            "can", "you", "could", "would", "just", "want", "need", "help",
            "tell", "give", "let", "see", "check", "here", "there",
            "not", "dont", "no", "another", "other", "different", "separate",
            "slow", "slowly", "fast", "finish", "wait", "each", "before",
            "after", "shorts", "short", "posts", "post", "read", "watch",
            "binge", "cancel", "keep"
        ]

        var candidateQueries: [String] = []
        // Bigrams (e.g. "vs code", "cloudflare warp", "google chrome")
        if rawTokens.count >= 2 {
            for i in 0..<(rawTokens.count - 1) {
                let a = rawTokens[i]
                let b = rawTokens[i + 1]
                if stopwords.contains(a) && stopwords.contains(b) { continue }
                let pair = "\(a) \(b)"
                if pair.count >= 4 {
                    candidateQueries.append(pair)
                }
            }
        }
        // Unigrams (>= 3 chars, excluding generic verbs/stopwords)
        for token in rawTokens where token.count >= 3 && !stopwords.contains(token) {
            candidateQueries.append(token)
        }
        guard !candidateQueries.isEmpty else { return [] }

        var bestByApp: [String: (name: String, score: Int, length: Int)] = [:]
        for app in apps {
            let appLower = app.name.lowercased()
            let appTokens = appLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            guard !appTokens.isEmpty else { continue }
            let appInitials = String(appTokens.compactMap(\.first))

            for query in candidateQueries {
                let qTokens = query.split(separator: " ").map(String.init)
                var score = 0
                if appLower == query {
                    score = 100
                } else if qTokens.count == 1 {
                    let qt = qTokens[0]
                    if appTokens.contains(where: { $0 == qt }) {
                        score = 92
                    } else if qt.count >= 4 && (appLower.hasPrefix(qt) || appTokens.contains(where: { $0.hasPrefix(qt) })) {
                        score = 84
                    } else if qt.count >= 4 && appLower.contains(qt) {
                        score = 70
                    }
                } else {
                    if appLower.hasPrefix(query) {
                        score = 95
                    } else if qTokens.allSatisfy({ qt in appTokens.contains(where: { $0.hasPrefix(qt) }) }) {
                        score = 88
                    } else if qTokens.allSatisfy({ qt in
                        appTokens.contains(where: { $0.hasPrefix(qt) })
                            || (qt.count >= 2 && appInitials.contains(qt))
                    }) {
                        score = 80
                    } else if appLower.contains(query) {
                        score = 72
                    }
                }
                guard score > 0 else { continue }
                let key = appLower
                if let existing = bestByApp[key] {
                    if score > existing.score {
                        bestByApp[key] = (app.name, score, app.name.count)
                    }
                } else {
                    bestByApp[key] = (app.name, score, app.name.count)
                }
            }
        }

        return bestByApp.values
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.length < $1.length
            }
            .prefix(5)
            .map(\.name)
    }

    /// Returns the dynamically indexed installed app names (for STT contextualStrings).
    static func cachedInstalledAppNames() -> [String] {
        return getCachedInstalledApps().map(\.name)
    }

    private static var cachedTabTitles: [String] = []

    /// Returns the most recently cached open browser tab titles without blocking audio startup.
    static func cachedOpenBrowserTabTitles() -> [String] {
        return cachedTabTitles
    }

    /// Asynchronously refreshes open browser tab titles across running browsers (safe, no TCC prompts).
    static func refreshOpenBrowserTabTitles() {
        Task { @MainActor in
            let defaultBundleID = Self.systemDefaultBrowser()?.bundleID
            var collected: [String] = []
            var seen: Set<String> = []
            for app in NSWorkspace.shared.runningApplications {
                guard app.activationPolicy == .regular,
                      !Self.isChromiumPWABundleID(app.bundleIdentifier),
                      let name = app.localizedName.map({ AccessibilityTreeManager.stripInvisibleUnicode($0) }),
                      let family = Self.browserFamily(name: name, bundleID: app.bundleIdentifier, defaultBrowserBundleID: defaultBundleID),
                      Self.canAutomateWithoutPrompt(bundleID: app.bundleIdentifier) else { continue }
                let tabs = await Self.listBrowserTabs(family: family, bundleID: app.bundleIdentifier)
                for tab in tabs {
                    let cleanTitle = AccessibilityTreeManager.stripInvisibleUnicode(tab.title)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanTitle.isEmpty, cleanTitle.count <= 60 else { continue }
                    let key = cleanTitle.lowercased()
                    guard !seen.contains(key) else { continue }
                    seen.insert(key)
                    collected.append(cleanTitle)
                    if collected.count >= 25 { break }
                }
                if collected.count >= 25 { break }
            }
            cachedTabTitles = collected
        }
    }

    private static func getCachedInstalledApps() -> [(name: String, url: URL, bundleID: String?)] {
        appIndexLock.lock()
        defer { appIndexLock.unlock() }
        return cachedInstalledApps
    }

    private static func setCachedInstalledApps(_ apps: [(name: String, url: URL, bundleID: String?)]) {
        appIndexLock.lock()
        cachedInstalledApps = apps
        appIndexLock.unlock()
    }

    private static func collectRunningRegularApps() -> [(name: String, url: URL, bundleID: String?)] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  let url = app.bundleURL else { return nil }
            let appName = AccessibilityTreeManager.stripInvisibleUnicode(
                app.localizedName ?? url.deletingPathExtension().lastPathComponent
            )
            return (appName, url, app.bundleIdentifier)
        }
    }

    nonisolated private static func scanInstalledApps(
        runningApps: [(name: String, url: URL, bundleID: String?)]
    ) async -> [(name: String, url: URL, bundleID: String?)] {
        await Task.detached(priority: .utility) {
            Self.scanInstalledAppsSync(runningApps: runningApps)
        }.value
    }

    nonisolated private static func scanInstalledAppsSync(
        runningApps: [(name: String, url: URL, bundleID: String?)]
    ) -> [(name: String, url: URL, bundleID: String?)] {
        var results: [(name: String, url: URL, bundleID: String?)] = runningApps
        var seenPaths: Set<String> = Set(runningApps.map { $0.url.standardizedFileURL.path })

        let fm = FileManager.default
        let searchRoots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        func collectApps(in dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                if item.pathExtension.lowercased() == "app" {
                    let stdPath = item.standardizedFileURL.path
                    if seenPaths.insert(stdPath).inserted {
                        let name = AccessibilityTreeManager.stripInvisibleUnicode(
                            item.deletingPathExtension().lastPathComponent
                        )
                        let bundleID = Bundle(url: item)?.bundleIdentifier
                        results.append((name, item, bundleID))
                    }
                } else if depth > 0 {
                    let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDir {
                        collectApps(in: item, depth: depth - 1)
                    }
                }
            }
        }

        for root in searchRoots {
            collectApps(in: root, depth: 1)
        }
        return results
    }

    // MARK: - Browser-Agnostic URL Opening

    private enum BrowserFamily {
        case safari(scriptName: String)
        case chromium(scriptName: String)
        case other
    }

    private static let chromiumBundleIDs: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.beta",
        "com.google.chrome.canary",
        "com.brave.browser",
        "com.brave.browser.beta",
        "com.brave.browser.nightly",
        "company.thebrowser.browser",
        "com.microsoft.edgemac",
        "com.vivaldi.vivaldi",
        "org.chromium.chromium",
        "com.operasoftware.opera"
    ]

    private static let chromiumNameHints: [String] = [
        "google chrome", "chromium", "arc", "microsoft edge", "vivaldi", "opera", "brave browser"
    ]

    private static let otherBrowserBundleIDs: Set<String> = [
        "org.mozilla.firefox",
        "org.mozilla.nightly",
        "app.zen-browser.zen",
        "com.kagi.kagimacOS",
        "net.imput.helium"
    ]

    private static func browserFamily(name: String, bundleID: String?, defaultBrowserBundleID: String?) -> BrowserFamily? {
        let lowerName = AccessibilityTreeManager.stripInvisibleUnicode(name).lowercased()
        let lowerBundle = bundleID?.lowercased() ?? ""

        if lowerBundle.hasPrefix("com.apple.safari") || lowerName == "safari" || lowerName == "safari technology preview" {
            return .safari(scriptName: name.isEmpty ? "Safari" : name)
        }
        if chromiumBundleIDs.contains(lowerBundle) || chromiumNameHints.contains(where: { lowerName == $0 || lowerName.contains($0) }) {
            return .chromium(scriptName: name)
        }
        if otherBrowserBundleIDs.contains(lowerBundle)
            || lowerName.contains("firefox")
            || lowerName == "zen"
            || lowerName.contains("zen browser")
            || lowerName == "orion" {
            return .other
        }
        if let defaultID = defaultBrowserBundleID?.lowercased(), !lowerBundle.isEmpty, lowerBundle == defaultID {
            return .other
        }
        return nil
    }

    private static func systemDefaultBrowser() -> (name: String, url: URL, bundleID: String?)? {
        guard let probeURL = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL) else {
            return nil
        }
        let name = AccessibilityTreeManager.stripInvisibleUnicode(appURL.deletingPathExtension().lastPathComponent)
        let bundleID = Bundle(url: appURL)?.bundleIdentifier
        return (name, appURL, bundleID)
    }

    static func escapeAppleScriptString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Checks Automation permission without prompting (-1743 / -1744 / -600 return false immediately).
    static func canAutomateWithoutPrompt(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        let isRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.lowercased() == bundleID.lowercased()
        }
        guard isRunning else { return false }
        let targetDesc = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let aeDesc = targetDesc.aeDesc else { return false }
        let status = AEDeterminePermissionToAutomateTarget(
            aeDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        )
        return status == noErr
    }

    private static func resolveBrowserTarget(named requestedApp: String) async -> (name: String, url: URL, bundleID: String?)? {
        let running = collectRunningRegularApps().map { ($0.name, $0.url) }
        if let direct = await resolveFuzzyApp(query: requestedApp, runningApps: running) {
            return (direct.name, direct.url, Bundle(url: direct.url)?.bundleIdentifier)
        }
        let lower = requestedApp.lowercased()
        if lower.hasSuffix(" browser") {
            let stripped = String(requestedApp.dropLast(" browser".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty, let match = await resolveFuzzyApp(query: stripped, runningApps: running) {
                return (match.name, match.url, Bundle(url: match.url)?.bundleIdentifier)
            }
        }
        return nil
    }

    struct BrowserTabEntry: Sendable {
        let windowIndex: Int
        let tabIndex: Int
        let totalTabsInWindow: Int
        let url: String
        let title: String
    }

    private static func canonicalHost(for url: URL) -> String {
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return "" }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        if host == "twitter.com" || host == "mobile.twitter.com" || host == "x.com" {
            return "x.com"
        }
        return host
    }

    private static func normalizedPath(for url: URL) -> String {
        let p = url.path.lowercased()
        if p.count > 1 && p.hasSuffix("/") {
            return String(p.dropLast())
        }
        return p
    }

    private static func normalizedQuery(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty else {
            return (url.query ?? "").lowercased()
        }
        return items
            .sorted { ($0.name.lowercased(), $0.value ?? "") < ($1.name.lowercased(), $1.value ?? "") }
            .map { "\($0.name.lowercased())=\(($0.value ?? "").lowercased())" }
            .joined(separator: "&")
    }

    private static func expandTabQueryAliases(_ query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var terms: [String] = [q]
        func add(_ t: String) {
            if !terms.contains(t) { terms.append(t) }
        }
        if q.contains("twitter") || q == "x" || q.contains("x.com") {
            add("x.com")
            add("twitter.com")
            add("twitter")
        }
        if q == "yt" || q.contains("youtube") {
            add("youtube.com")
            add("youtube")
        }
        if q == "ig" || q.contains("insta") {
            add("instagram.com")
            add("instagram")
        }
        if q == "fb" || q.contains("facebook") {
            add("facebook.com")
            add("facebook")
        }
        if q == "gh" || q.contains("github") {
            add("github.com")
            add("github")
        }
        if q == "li" || q.contains("linkedin") {
            add("linkedin.com")
            add("linkedin")
        }
        if q.contains("reddit") {
            add("reddit.com")
            add("reddit")
        }
        return terms
    }

    private static func resolveBrowserTargetOrFrontmost(requestedApp: String?) async -> (name: String, url: URL, bundleID: String?, family: BrowserFamily)? {
        let defaultBrowser = Self.systemDefaultBrowser()
        let cleanedApp = requestedApp.map { AccessibilityTreeManager.stripInvisibleUnicode($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        let candidate: (name: String, url: URL, bundleID: String?)?
        if !cleanedApp.isEmpty {
            candidate = await Self.resolveBrowserTarget(named: cleanedApp)
        } else if let frontApp = NSWorkspace.shared.frontmostApplication,
                  let frontURL = frontApp.bundleURL,
                  let frontName = frontApp.localizedName.map({ AccessibilityTreeManager.stripInvisibleUnicode($0) }),
                  !Self.isChromiumPWABundleID(frontApp.bundleIdentifier),
                  Self.browserFamily(name: frontName, bundleID: frontApp.bundleIdentifier, defaultBrowserBundleID: defaultBrowser?.bundleID) != nil {
            candidate = (frontName, frontURL, frontApp.bundleIdentifier)
        } else {
            candidate = defaultBrowser
        }

        guard let target = candidate,
              let family = Self.browserFamily(name: target.name, bundleID: target.bundleID, defaultBrowserBundleID: defaultBrowser?.bundleID) else {
            return nil
        }
        return (target.name, target.url, target.bundleID, family)
    }

    private static func listBrowserTabs(family: BrowserFamily, bundleID: String?) async -> [BrowserTabEntry] {
        guard canAutomateWithoutPrompt(bundleID: bundleID) else { return [] }
        let script: String?
        switch family {
        case .chromium(let scriptName):
            let escapedApp = escapeAppleScriptString(scriptName)
            script = """
            set out to ""
            tell application "\(escapedApp)"
                set winCount to count of windows
                repeat with w from 1 to winCount
                    set tabList to tabs of window w
                    set tCount to count of tabList
                    repeat with t from 1 to tCount
                        set tabObj to item t of tabList
                        set u to ""
                        set ttl to ""
                        try
                            set u to URL of tabObj
                        end try
                        try
                            set ttl to title of tabObj
                        end try
                        set out to out & w & "\t" & t & "\t" & tCount & "\t" & u & "\t" & ttl & linefeed
                    end repeat
                end repeat
            end tell
            return out
            """
        case .safari(let scriptName):
            let escapedApp = escapeAppleScriptString(scriptName)
            script = """
            set out to ""
            tell application "\(escapedApp)"
                set winCount to count of windows
                repeat with w from 1 to winCount
                    set tabList to tabs of window w
                    set tCount to count of tabList
                    repeat with t from 1 to tCount
                        set tabObj to item t of tabList
                        set u to ""
                        set ttl to ""
                        try
                            set u to URL of tabObj
                        end try
                        try
                            set ttl to name of tabObj
                        end try
                        set out to out & w & "\t" & t & "\t" & tCount & "\t" & u & "\t" & ttl & linefeed
                    end repeat
                end repeat
            end tell
            return out
            """
        case .other:
            script = nil
        }

        guard let script else { return [] }
        let result = await runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.5)
        guard result.exitCode == 0, !result.output.isEmpty else { return [] }

        var entries: [BrowserTabEntry] = []
        for rawLine in result.output.split(whereSeparator: \.isNewline) {
            let cols = String(rawLine).components(separatedBy: "\t")
            guard cols.count >= 4,
                  let w = Int(cols[0]),
                  let t = Int(cols[1]),
                  let tCount = Int(cols[2]) else { continue }
            let url = cols[3].trimmingCharacters(in: .whitespacesAndNewlines)
            let title = cols.count >= 5 ? cols[4...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines) : ""
            entries.append(BrowserTabEntry(windowIndex: w, tabIndex: t, totalTabsInWindow: tCount, url: url, title: title))
        }
        return entries
    }

    private static func activateBrowserTab(
        family: BrowserFamily,
        bundleID: String?,
        windowIndex: Int,
        tabIndex: Int,
        updateURL: String?
    ) async -> Bool {
        guard canAutomateWithoutPrompt(bundleID: bundleID) else { return false }
        let script: String?
        switch family {
        case .chromium(let scriptName):
            let escapedApp = escapeAppleScriptString(scriptName)
            let setURLLine = updateURL.map { "set URL of active tab of window \(windowIndex) to \"\(escapeAppleScriptString($0))\"" } ?? ""
            script = """
            tell application "\(escapedApp)"
                set active tab index of window \(windowIndex) to \(tabIndex)
                set index of window \(windowIndex) to 1
                \(setURLLine)
                activate
                return "OK"
            end tell
            """
        case .safari(let scriptName):
            let escapedApp = escapeAppleScriptString(scriptName)
            let setURLLine = updateURL.map { "set URL of tab \(tabIndex) of window \(windowIndex) to \"\(escapeAppleScriptString($0))\"" } ?? ""
            script = """
            tell application "\(escapedApp)"
                set current tab of window \(windowIndex) to tab \(tabIndex) of window \(windowIndex)
                set index of window \(windowIndex) to 1
                \(setURLLine)
                activate
                return "OK"
            end tell
            """
        case .other:
            script = nil
        }
        guard let script else { return false }
        let result = await runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.0)
        return result.exitCode == 0 && result.output.contains("OK")
    }

    private static func findBestMatchingTab(query: String, in tabs: [BrowserTabEntry]) -> BrowserTabEntry? {
        let terms = expandTabQueryAliases(query)
        guard !terms.isEmpty else { return nil }
        var best: (entry: BrowserTabEntry, score: Int)?
        for tab in tabs {
            let lowerURL = tab.url.lowercased()
            let lowerTitle = tab.title.lowercased()
            let host = URL(string: tab.url).map { canonicalHost(for: $0) } ?? ""
            var score = 0
            for term in terms {
                if !host.isEmpty && (host == term || host.hasPrefix(term + ".")) {
                    score = max(score, 100)
                } else if lowerURL.contains(term) {
                    score = max(score, 80)
                } else if lowerTitle.contains(term) {
                    score = max(score, 70)
                }
            }
            if score > 0 {
                if let current = best {
                    if score > current.score { best = (tab, score) }
                } else {
                    best = (tab, score)
                }
            }
        }
        return best?.entry
    }

    /// Switches to an already-open tab matching `query` (title/URL + common aliases like twitter <-> x.com).
    func switchTab(query: String, app: String? = nil) async -> String {
        let cleanQuery = AccessibilityTreeManager.stripInvisibleUnicode(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return "ERROR: switch_tab requires a non-empty query" }

        // Allow read-only tab switching in Guide Mode so Bloom can bring the target tab on screen before highlighting.
        if currentMode == .dryRun {
            stateModel.showBanner("[\(currentMode.displayName)] Would switch to tab '\(cleanQuery)'")
            return "[\(currentMode.displayName)] Simulated switch_tab(\(cleanQuery))"
        }

        guard let target = await Self.resolveBrowserTargetOrFrontmost(requestedApp: app) else {
            return "ERROR: Could not find browser for switch_tab"
        }

        let tabs = await Self.listBrowserTabs(family: target.family, bundleID: target.bundleID)
        guard let match = Self.findBestMatchingTab(query: cleanQuery, in: tabs) else {
            print("[SwitchTab] No open tab matching '\(cleanQuery)' in \(target.name) (scanned \(tabs.count) tabs)")
            return "ERROR: No open tab matching '\(cleanQuery)' in \(target.name)"
        }

        let ok = await Self.activateBrowserTab(
            family: target.family,
            bundleID: target.bundleID,
            windowIndex: match.windowIndex,
            tabIndex: match.tabIndex,
            updateURL: nil
        )
        if ok {
            let display = match.title.isEmpty ? match.url : match.title
            print("[SwitchTab] Switched to w=\(match.windowIndex) t=\(match.tabIndex) in \(target.name): \(display)")
            return "Switched to tab: \(display)"
        }
        return "ERROR: Failed to switch to tab '\(cleanQuery)' in \(target.name)"
    }

    /// Closes ONLY the tab matching `query` by exact (windowIndex, tabIndex), never clicking a generic Close button.
    func closeTab(query: String, app: String? = nil) async -> String {
        let cleanQuery = AccessibilityTreeManager.stripInvisibleUnicode(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return "ERROR: close_tab requires a non-empty query" }

        if currentMode == .dryRun || currentMode == .guide {
            stateModel.showBanner("[\(currentMode.displayName)] Would close tab '\(cleanQuery)'")
            return "[\(currentMode.displayName)] Simulated close_tab(\(cleanQuery))"
        }

        guard let target = await Self.resolveBrowserTargetOrFrontmost(requestedApp: app) else {
            return "ERROR: Could not find browser for close_tab"
        }

        let tabs = await Self.listBrowserTabs(family: target.family, bundleID: target.bundleID)
        guard let match = Self.findBestMatchingTab(query: cleanQuery, in: tabs) else {
            print("[CloseTab] No open tab matching '\(cleanQuery)' in \(target.name) (scanned \(tabs.count) tabs)")
            return "ERROR: No open tab matching '\(cleanQuery)' in \(target.name)"
        }

        let display = match.title.isEmpty ? match.url : match.title
        if match.totalTabsInWindow == 1 || SafetyGate.confirmCloseAndQuit {
            guard let confirm = onConfirmLastTabClose else {
                return "Cancelled by SafetyGate (no confirmation handler)"
            }
            let prompt = match.totalTabsInWindow == 1
                ? "Allow closing the last tab \"\(display)\" (closes window)?"
                : "Allow closing tab \"\(display)\"?"
            let allowed = await confirm(prompt)
            if !allowed {
                return "Cancelled by SafetyGate"
            }
        }

        guard Self.canAutomateWithoutPrompt(bundleID: target.bundleID) else {
            return "ERROR: Automation permission required to close tab in \(target.name)"
        }

        let script: String?
        switch target.family {
        case .chromium(let scriptName), .safari(let scriptName):
            let escapedApp = Self.escapeAppleScriptString(scriptName)
            script = """
            tell application "\(escapedApp)"
                close tab \(match.tabIndex) of window \(match.windowIndex)
                return "CLOSED"
            end tell
            """
        case .other:
            script = nil
        }

        guard let script else {
            return "ERROR: close_tab is not supported in \(target.name)"
        }
        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.0)
        if result.exitCode == 0 && result.output.contains("CLOSED") {
            print("[CloseTab] Closed tab w=\(match.windowIndex) t=\(match.tabIndex) in \(target.name): \(display)")
            return "Closed tab: \(display)"
        }
        return "ERROR: Failed to close tab '\(display)' in \(target.name)"
    }

    func openURL(app: String?, url: String, newTab: Bool = false, securityContext: TaskSecurityContext? = nil) async -> String {
        let cleanURLString = AccessibilityTreeManager.stripInvisibleUnicode(url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedURL = URL(string: cleanURLString), parsedURL.scheme != nil else {
            return "ERROR: Invalid URL '\(cleanURLString)'"
        }

        // Enforce deterministic URL egress rules inside MacExecutor (zero bypasses).
        if let ctx = securityContext {
            let egress = SafetyGate.checkURLEgress(url: cleanURLString, context: ctx)
            if case .blocked(let reason) = egress {
                stateModel.showBanner("Blocked unsafe URL", duration: 3.0)
                return reason
            }
        } else {
            let scheme = parsedURL.scheme?.lowercased() ?? ""
            if scheme == "javascript" || scheme == "file" || scheme == "data" {
                print("[SafetyGate] BLOCKED forbidden URL scheme: \(scheme)")
                return "BLOCKED: Forbidden URL scheme '\(scheme):'"
            }
        }

        // Allow read-only URL navigation/tab reuse in Guide Mode so Bloom can highlight controls inside the target page.
        if currentMode == .dryRun {
            stateModel.showBanner("[\(currentMode.displayName)] Would open \(cleanURLString)")
            return "[\(currentMode.displayName)] Simulated open_url \(cleanURLString)"
        }

        let defaultBrowser = Self.systemDefaultBrowser()
        let requestedApp = app.map { AccessibilityTreeManager.stripInvisibleUnicode($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        let explicitBrowserBundleIDs: [(keys: [String], bundleID: String, displayName: String)] = [
            (["safari"], "com.apple.Safari", "Safari"),
            (["brave", "brave browser"], "com.brave.Browser", "Brave Browser"),
            (["chrome", "google chrome"], "com.google.Chrome", "Google Chrome"),
            (["arc", "arc browser"], "company.thebrowser.Browser", "Arc"),
            (["firefox", "mozilla firefox"], "org.mozilla.firefox", "Firefox"),
            (["edge", "microsoft edge"], "com.microsoft.edgemac", "Microsoft Edge"),
            (["vivaldi"], "com.vivaldi.Vivaldi", "Vivaldi")
        ]

        let targetApp: (name: String, url: URL, bundleID: String?)?
        if !requestedApp.isEmpty {
            let lowerReq = requestedApp.lowercased()
            if let hit = explicitBrowserBundleIDs.first(where: { $0.keys.contains(lowerReq) }),
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: hit.bundleID) {
                targetApp = (hit.displayName, appURL, hit.bundleID)
            } else if let resolved = await Self.resolveBrowserTarget(named: requestedApp) {
                targetApp = resolved
            } else {
                print("[OpenURL] Unknown browser '\(requestedApp)' — refusing to hijack to default browser")
                return "ERROR: Browser '\(requestedApp)' is not installed"
            }
        } else if let frontApp = NSWorkspace.shared.frontmostApplication,
                  let frontURL = frontApp.bundleURL,
                  let frontName = frontApp.localizedName.map({ AccessibilityTreeManager.stripInvisibleUnicode($0) }),
                  !Self.isChromiumPWABundleID(frontApp.bundleIdentifier),
                  Self.browserFamily(name: frontName, bundleID: frontApp.bundleIdentifier, defaultBrowserBundleID: defaultBrowser?.bundleID) != nil {
            // Reuse the currently frontmost real browser (never treat a PWA shim window as a browser tab host).
            targetApp = (frontName, frontURL, frontApp.bundleIdentifier)
        } else {
            targetApp = defaultBrowser
        }

        if let target = targetApp,
           let family = Self.browserFamily(name: target.name, bundleID: target.bundleID, defaultBrowserBundleID: defaultBrowser?.bundleID) {
            let escapedURL = Self.escapeAppleScriptString(cleanURLString)
            let canAutomate = Self.canAutomateWithoutPrompt(bundleID: target.bundleID)
            let frontIsPWA = Self.isChromiumPWABundleID(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            let browserPID = Self.runningPID(forBundleID: target.bundleID)
            let normalWindows: (count: Int, titles: [String]) = {
                switch family {
                case .chromium:
                    return browserPID.map { Self.normalOnScreenWindows(forPID: $0) } ?? (count: 0, titles: [])
                case .safari:
                    return (count: canAutomate ? 1 : 0, titles: [])
                case .other:
                    return (count: 0, titles: [])
                }
            }()

            // Smart existing-tab reuse (skipped when user explicitly requested a new tab).
            if !newTab && canAutomate && normalWindows.count > 0 && !frontIsPWA {
                    let reqHost = Self.canonicalHost(for: parsedURL)
                let reqPath = Self.normalizedPath(for: parsedURL)
                let reqQuery = Self.normalizedQuery(for: parsedURL)
                let reqHasSpecificTarget = (!reqPath.isEmpty && reqPath != "/") || !reqQuery.isEmpty

                if !reqHost.isEmpty {
                    let existingTabs = await Self.listBrowserTabs(family: family, bundleID: target.bundleID)
                    var bestMatch: (tab: BrowserTabEntry, score: Int, samePathAndQuery: Bool)?
                    for tab in existingTabs {
                        guard let tabURL = URL(string: tab.url),
                              Self.canonicalHost(for: tabURL) == reqHost else { continue }
                        let tabPath = Self.normalizedPath(for: tabURL)
                        let tabQuery = Self.normalizedQuery(for: tabURL)
                        let samePathAndQuery = (tabPath == reqPath) && (tabQuery == reqQuery)
                        let samePath = (tabPath == reqPath) && (!reqPath.isEmpty && reqPath != "/")
                        let score: Int
                        if samePathAndQuery {
                            score = 100
                        } else if samePath {
                            score = 80
                        } else {
                            score = 40
                        }
                        if bestMatch == nil || score > bestMatch!.score {
                            bestMatch = (tab, score, samePathAndQuery)
                        }
                    }

                    if let found = bestMatch {
                        let shouldUpdateURL = reqHasSpecificTarget && !found.samePathAndQuery
                        let ok = await Self.activateBrowserTab(
                            family: family,
                            bundleID: target.bundleID,
                            windowIndex: found.tab.windowIndex,
                            tabIndex: found.tab.tabIndex,
                            updateURL: shouldUpdateURL ? cleanURLString : nil
                        )
                        if ok {
                            if shouldUpdateURL {
                                print("[OpenURL] Reused tab w=\(found.tab.windowIndex) t=\(found.tab.tabIndex) in \(target.name) and navigated: \(found.tab.url) -> \(cleanURLString)")
                                return "Navigated existing \(reqHost) tab in \(target.name) to \(cleanURLString)"
                            } else {
                                print("[OpenURL] Reused existing tab w=\(found.tab.windowIndex) t=\(found.tab.tabIndex) in \(target.name): \(found.tab.url)")
                                return "Switched to existing \(reqHost) tab in \(target.name)"
                            }
                        }
                    }
                }
            }

            // No matching tab found (or newTab requested): open a new tab in a normal window so unrelated tabs are never overwritten.
            let script: String?
            switch family {
            case .safari(let scriptName):
                let escapedApp = Self.escapeAppleScriptString(scriptName)
                script = """
                tell application "\(escapedApp)"
                    if (count of windows) > 0 then
                        tell front window to set current tab to (make new tab with properties {URL:"\(escapedURL)"})
                        activate
                        return "OPENED_NEW_TAB"
                    end if
                end tell
                return "NO_WINDOW"
                """

            case .chromium(let scriptName):
                let escapedApp = Self.escapeAppleScriptString(scriptName)
                let hasAnyOpenPWA = NSWorkspace.shared.runningApplications.contains { Self.isChromiumPWABundleID($0.bundleIdentifier) }

                if normalWindows.count == 0 || frontIsPWA {
                    print("[OpenURL] \(target.name) owns \(normalWindows.count) normal window(s) (frontIsPWA=\(frontIsPWA)) — opening new window instead of reusing active tab")
                    script = """
                    tell application "\(escapedApp)"
                        set newWin to make new window
                        set URL of active tab of newWin to "\(escapedURL)"
                        activate
                        return "OPENED_NEW_WINDOW"
                    end tell
                    """
                } else if hasAnyOpenPWA && !normalWindows.titles.isEmpty {
                    let escapedTitles = normalWindows.titles
                        .map { "\"\(Self.escapeAppleScriptString($0.lowercased()))\"" }
                        .joined(separator: ", ")
                    script = """
                    set realTitles to {\(escapedTitles)}
                    tell application "\(escapedApp)"
                        if (count of windows) > 0 then
                            set frontTabTitle to ""
                            try
                                set frontTabTitle to (title of active tab of front window)
                            end try
                            set isRealBrowserWindow to false
                            if frontTabTitle is not "" then
                                ignoring case
                                    repeat with rt in realTitles
                                        if (rt contains frontTabTitle) or (frontTabTitle contains rt) then
                                            set isRealBrowserWindow to true
                                            exit repeat
                                        end if
                                    end repeat
                                end ignoring
                            end if
                            if isRealBrowserWindow then
                                tell front window to make new tab with properties {URL:"\(escapedURL)"}
                                activate
                                return "OPENED_NEW_TAB"
                            end if
                        end if
                        set newWin to make new window
                        set URL of active tab of newWin to "\(escapedURL)"
                        activate
                        return "OPENED_NEW_WINDOW"
                    end tell
                    """
                } else {
                    script = """
                    tell application "\(escapedApp)"
                        if (count of windows) > 0 then
                            tell front window to make new tab with properties {URL:"\(escapedURL)"}
                            activate
                            return "OPENED_NEW_TAB"
                        end if
                    end tell
                    return "NO_WINDOW"
                    """
                }

            case .other:
                script = nil
            }

            if let script {
                if canAutomate {
                    let scriptResult = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.0)
                    if scriptResult.exitCode == 0 && (scriptResult.output.contains("REUSED_TAB") || scriptResult.output.contains("OPENED_NEW_TAB") || scriptResult.output.contains("OPENED_NEW_WINDOW")) {
                        let modeLabel: String
                        if scriptResult.output.contains("REUSED_TAB") {
                            modeLabel = "active tab"
                        } else if scriptResult.output.contains("OPENED_NEW_WINDOW") {
                            modeLabel = "new window"
                        } else {
                            modeLabel = "new tab"
                        }
                        print("[OpenURL] Opened in \(target.name) (\(modeLabel)): \(cleanURLString)")
                        return "Opened URL \(cleanURLString) in \(modeLabel)"
                    }
                    print("[OpenURL] AppleScript fallback for \(target.name) (exit=\(scriptResult.exitCode)): \(scriptResult.output)")
                } else {
                    print("[OpenURL] Skipping AppleScript for \(target.name) (not running or no Automation grant) -> NSWorkspace")
                }
            }
        }

        // Direct NSWorkspace open into the resolved .app bundle (zero permission popups, never hijacked to default browser).
        if let target = targetApp {
            let opened = await Self.openURLViaWorkspace(parsedURL, withApplicationAt: target.url)
            if opened {
                print("[OpenURL] Opened \(cleanURLString) via \(target.name) (NSWorkspace)")
                return "Opened URL \(cleanURLString) in \(target.name)"
            }
            return "Failed to open URL \(cleanURLString) in \(target.name)"
        }

        let openedDefault = await MainActor.run { NSWorkspace.shared.open(parsedURL) }
        return openedDefault ? "Opened URL \(cleanURLString)" : "Failed to open URL \(cleanURLString)"
    }

    nonisolated static func isChromiumPWABundleID(_ bundleID: String?) -> Bool {
        guard let lower = bundleID?.lowercased(), !lower.isEmpty else { return false }
        return lower.hasPrefix("com.brave.browser.app.")
            || lower.hasPrefix("com.google.chrome.app.")
            || lower.hasPrefix("com.microsoft.edgemac.app.")
            || lower.hasPrefix("org.chromium.chromium.app.")
            || lower.hasPrefix("company.thebrowser.browser.app.")
            || lower.hasPrefix("com.vivaldi.vivaldi.app.")
    }

    private static func runningPID(forBundleID bundleID: String?) -> pid_t? {
        guard let target = bundleID?.lowercased(), !target.isEmpty else { return nil }
        return NSWorkspace.shared.runningApplications
            .first { ($0.bundleIdentifier ?? "").lowercased() == target }?
            .processIdentifier
    }

    /// Inspects CGWindowList across all Spaces and minimized windows (falling back to kAXWindowsAttribute titles)
    /// to count normal browser windows owned strictly by `pid`.
    private static func normalOnScreenWindows(forPID pid: pid_t) -> (count: Int, titles: [String]) {
        var count = 0
        var titles: [String] = []
        // Omit .optionOnScreenOnly so browser windows on other Spaces or minimized windows are still detected.
        if let infoList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in infoList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? NSNumber,
                      ownerPID.int32Value == pid,
                      let layer = info[kCGWindowLayer as String] as? NSNumber,
                      layer.intValue == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                      let width = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                      let height = (boundsDict["Height"] as? NSNumber)?.doubleValue,
                      width >= 200.0, height >= 150.0 else {
                    continue
                }
                count += 1
                if let name = info[kCGWindowName as String] as? String {
                    let clean = AccessibilityTreeManager.stripInvisibleUnicode(name).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        titles.append(clean)
                    }
                }
            }
        }

        if count > 0 && titles.isEmpty && AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.3)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement] {
                for win in windows {
                    var titleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                       let title = titleRef as? String {
                        let clean = AccessibilityTreeManager.stripInvisibleUnicode(title).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            titles.append(clean)
                        }
                    }
                }
            }
        }

        return (count, titles)
    }

    private static func openURLViaWorkspace(_ url: URL, withApplicationAt appURL: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    func openApp(name: String) async -> String {
        let cleanName = AccessibilityTreeManager.stripInvisibleUnicode(name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return "ERROR: App name cannot be empty" }
        // Allow non-destructive app focusing in Guide Mode so Bloom can highlight controls inside the target app.
        if currentMode == .dryRun {
            stateModel.showBanner("[\(currentMode.displayName)] Would open \(cleanName)")
            return "[\(currentMode.displayName)] Simulated open_app \(cleanName)"
        }

        let directResult = await Self.runProcess(executablePath: "/usr/bin/open", arguments: ["-a", cleanName])
        if directResult.exitCode == 0 {
            await Self.openAccessoryPopoverIfNeeded(matchingName: cleanName, bundleURL: nil)
            return "Opened app \(cleanName)"
        }

        // Fuzzy fallback against running apps (.regular and .accessory) and /Applications, /System/Applications, ~/Applications.
        let runningApps: [(name: String, url: URL)] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular || app.activationPolicy == .accessory,
                  let url = app.bundleURL else { return nil }
            let appName = AccessibilityTreeManager.stripInvisibleUnicode(
                app.localizedName ?? url.deletingPathExtension().lastPathComponent
            )
            return (appName, url)
        }

        if let resolved = await Self.resolveFuzzyApp(query: cleanName, runningApps: runningApps) {
            let resolvedResult = await Self.runProcess(executablePath: "/usr/bin/open", arguments: ["-a", resolved.url.path])
            if resolvedResult.exitCode == 0 {
                print("[OpenApp] Fuzzy-resolved '\(cleanName)' -> '\(resolved.name)' (\(resolved.url.path))")
                await Self.openAccessoryPopoverIfNeeded(matchingName: resolved.name, bundleURL: resolved.url)
                return "Opened app \(resolved.name)"
            }
            return "Failed to open app \(resolved.name): \(resolvedResult.output)"
        }

        return "Failed to open app \(cleanName): \(directResult.output)"
    }

    /// For .accessory (menu-bar) utilities with no visible window after launch, clicks their status bar item.
    private static func openAccessoryPopoverIfNeeded(matchingName: String, bundleURL: URL?) async {
        try? await Task.sleep(for: .milliseconds(350))
        if Task.isCancelled { return }

        let targetNameLower = AccessibilityTreeManager.stripInvisibleUnicode(matchingName).lowercased()
        let targetBundlePath = bundleURL?.standardizedFileURL.path
        let targetBundleID = bundleURL.flatMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() }

        let matchingApp: NSRunningApplication? = NSWorkspace.shared.runningApplications.first { app in
            guard app.activationPolicy == .regular || app.activationPolicy == .accessory else { return false }
            if let targetBundlePath, app.bundleURL?.standardizedFileURL.path == targetBundlePath {
                return true
            }
            if let targetBundleID, app.bundleIdentifier?.lowercased() == targetBundleID {
                return true
            }
            let appName = AccessibilityTreeManager.stripInvisibleUnicode(app.localizedName ?? "").lowercased()
            return !appName.isEmpty && (appName == targetNameLower || appName.contains(targetNameLower) || targetNameLower.contains(appName))
        }

        guard let matchingApp, matchingApp.activationPolicy == .accessory else {
            return
        }

        let pressed = await AccessibilityTreeManager.openMenuBarExtraIfNoWindow(for: matchingApp.processIdentifier)
        if pressed {
            print("[OpenApp] Pressed menu-bar status item for '\(matchingName)' (.accessory popover opened)")
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    nonisolated private static func resolveFuzzyApp(
        query: String,
        runningApps: [(name: String, url: URL)]
    ) async -> (name: String, url: URL)? {
        await Task.detached(priority: .userInitiated) {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty else { return nil }
            let qCompact = q.filter { $0.isLetter || $0.isNumber }
            let qTokens = q.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }

            var candidates: [(name: String, url: URL, isRunning: Bool)] = runningApps.map { ($0.name, $0.url, true) }
            var seenPaths: Set<String> = Set(runningApps.map { $0.url.standardizedFileURL.path })

            let fm = FileManager.default
            let searchRoots: [URL] = [
                URL(fileURLWithPath: "/Applications", isDirectory: true),
                URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
                fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            ]

            func collectApps(in dir: URL, depth: Int) {
                guard let items = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { return }
                for item in items {
                    if item.pathExtension.lowercased() == "app" {
                        let stdPath = item.standardizedFileURL.path
                        if seenPaths.insert(stdPath).inserted {
                            candidates.append((item.deletingPathExtension().lastPathComponent, item, false))
                        }
                    } else if depth > 0 {
                        let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if isDir {
                            collectApps(in: item, depth: depth - 1)
                        }
                    }
                }
            }

            for root in searchRoots {
                collectApps(in: root, depth: 1)
            }

            func score(candidateName: String, isRunning: Bool) -> Int {
                let cLower = candidateName.lowercased()
                let cCompact = cLower.filter { $0.isLetter || $0.isNumber }
                let cTokens = cLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
                guard !cTokens.isEmpty else { return 0 }

                var base = 0
                if cLower == q || (!qCompact.isEmpty && cCompact == qCompact) {
                    base = 100
                } else if cLower.hasPrefix(q) {
                    base = 90
                } else if !qTokens.isEmpty && qTokens.allSatisfy({ qt in cTokens.contains(where: { $0.hasPrefix(qt) }) }) {
                    base = 80
                } else if !qTokens.isEmpty {
                    let initials = String(cTokens.compactMap(\.first))
                    let matchesTokensOrInitials = qTokens.allSatisfy { qt in
                        cTokens.contains(where: { $0.hasPrefix(qt) })
                            || (qt.count >= 2 && initials.contains(qt))
                    }
                    if matchesTokensOrInitials {
                        base = 75
                    } else if cLower.contains(q) || (!qCompact.isEmpty && cCompact.contains(qCompact)) {
                        base = 65
                    }
                }
                guard base > 0 else { return 0 }
                return base + (isRunning ? 1 : 0)
            }

            var best: (score: Int, length: Int, name: String, url: URL)?
            for item in candidates {
                let s = score(candidateName: item.name, isRunning: item.isRunning)
                guard s > 0 else { continue }
                let len = item.name.count
                if best == nil || s > best!.score || (s == best!.score && len < best!.length) {
                    best = (s, len, item.name, item.url)
                }
            }
            return best.map { ($0.name, $0.url) }
        }.value
    }

    func runAppleScript(script: String) async -> String {
        if currentMode == .dryRun || currentMode == .guide {
            stateModel.showBanner("[\(currentMode.displayName)] Skipped AppleScript")
            return "[\(currentMode.displayName)] Simulated run_applescript"
        }

        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script])
        if result.exitCode == 0 {
            return result.output.isEmpty ? "AppleScript executed" : result.output
        }
        return "AppleScript error: \(result.output)"
    }

    private static let appleScriptMonths = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"
    ]

    /// Creates a macOS Reminder with deterministic Swift year-rollover date calculation.
    func createReminder(
        title: String,
        month: Int?,
        day: Int?,
        year: Int?,
        hour: Int?,
        minute: Int?
    ) async -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return "Reminder title cannot be empty" }

        let targetDate = Self.resolveUpcomingDate(month: month, day: day, year: year, hour: hour, minute: minute)
        if currentMode == .dryRun || currentMode == .guide {
            let desc = targetDate.map { " for \(Self.formatReadableDate($0))" } ?? ""
            stateModel.showBanner("[\(currentMode.displayName)] Reminder: \(cleanTitle)\(desc)")
            return "[\(currentMode.displayName)] Simulated create_reminder '\(cleanTitle)'\(desc)"
        }

        let escapedTitle = cleanTitle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let script: String
        let formatted: String
        if let targetDate {
            let dateLines = Self.appleScriptDateSetup(for: targetDate, varName: "d")
            script = """
            \(dateLines)
            tell application "Reminders" to make new reminder with properties {name:"\(escapedTitle)", due date:d}
            """
            formatted = Self.formatReadableDate(targetDate)
        } else {
            script = "tell application \"Reminders\" to make new reminder with properties {name:\"\(escapedTitle)\"}"
            formatted = "no due date"
        }

        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script])
        if result.exitCode == 0 {
            let message = "Created reminder '\(cleanTitle)' for \(formatted)"
            print("[Reminder] \(message)")
            stateModel.showBanner("Reminder set: \(cleanTitle) — \(formatted)", duration: 3.5)
            return message
        }
        return "Failed to create reminder: \(result.output)"
    }

    func showHUDMessage(_ message: String, duration: TimeInterval = 3.5) {
        stateModel.showBanner(message, duration: duration)
    }

    /// Deterministic 1-step messaging flow (search -> match row -> verify header -> focus composer -> type -> verify -> send).
    func sendMessage(app: String, recipient: String, message: String) async -> String {
        let cleanRecipient = AccessibilityTreeManager.stripInvisibleUnicode(recipient).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMessage = AccessibilityTreeManager.stripInvisibleUnicode(message).trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedApp = AccessibilityTreeManager.stripInvisibleUnicode(app).trimmingCharacters(in: .whitespacesAndNewlines)
        let targetApp = requestedApp.isEmpty ? AccessibilityTreeManager.frontmostAppName() : requestedApp

        guard !cleanRecipient.isEmpty else {
            return "ERROR: send_message requires a non-empty recipient."
        }

        if currentMode == .dryRun || currentMode == .guide {
            let verb = cleanMessage.isEmpty ? "open chat with" : "message"
            stateModel.showBanner("[\(currentMode.displayName)] Would \(verb) \(cleanRecipient) on \(targetApp)", duration: 3.5)
            return "[\(currentMode.displayName)] Simulated send_message to \(cleanRecipient) on \(targetApp)"
        }

        // 1. Activate target app only if not already frontmost (after stripping invisible Unicode).
        let currentApp = AccessibilityTreeManager.frontmostAppName()
        let appMatchesFrontmost = currentApp.lowercased() == targetApp.lowercased()
            || currentApp.lowercased().contains(targetApp.lowercased())
            || targetApp.lowercased().contains(currentApp.lowercased())
        if !appMatchesFrontmost {
            let openRes = await openApp(name: targetApp)
            if openRes.lowercased().hasPrefix("failed") {
                stateModel.showBanner("Could not open \(targetApp)", duration: 3.5)
                return "ERROR: Could not open app '\(targetApp)': \(openRes)"
            }
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline {
                if Task.isCancelled { return "Cancelled" }
                let nowFront = AccessibilityTreeManager.frontmostAppName().lowercased()
                if nowFront == targetApp.lowercased() || nowFront.contains(targetApp.lowercased()) || targetApp.lowercased().contains(nowFront) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(300))
        }

        // 1b. Restrict send_message to native 2-pane desktop chat apps (never run Cmd+F on social/PWA home feeds).
        let frontApp = NSWorkspace.shared.frontmostApplication
        let resolvedBundleID = (frontApp?.bundleIdentifier ?? "").lowercased()
        let lowerTarget = targetApp.lowercased()
        let nativeChatAllowlist = ["whatsapp", "messages", "telegram", "slack", "discord", "signal"]
        let isChromiumPWA = resolvedBundleID.hasPrefix("com.brave.browser.app.")
            || resolvedBundleID.hasPrefix("com.google.chrome.app.")
            || resolvedBundleID.hasPrefix("com.microsoft.edgemac.app.")
            || resolvedBundleID.hasPrefix("org.chromium.chromium.app.")
        let isNativeChatApp = nativeChatAllowlist.contains(where: { lowerTarget.contains($0) }) && !isChromiumPWA
        if !isNativeChatApp {
            print("[SendMessage] Non-native/PWA app '\(targetApp)' (bundle=\(resolvedBundleID)) — escalating to Cloud Gemini")
            return "ERROR: \(targetApp) requires multi-step UI navigation (e.g. opening DMs) — escalate to Cloud Gemini."
        }

        // 2. Focus the app's search bar (prefer visible AXSearchField/search input, then Cmd+F; NEVER accept AXStaticText).
        var searchFocused = false
        if let searchBar = AccessibilityTreeManager.findSearchInput() {
            let center = CGPoint(x: searchBar.frame.midX, y: searchBar.frame.midY)
            _ = await clickScreenPoint(center, description: "search bar")
            try? await Task.sleep(for: .milliseconds(140))
            let focus = AccessibilityTreeManager.focusedElementEditability()
            searchFocused = (focus.role != "AXStaticText")
                && (AccessibilityTreeManager.isFocusedElementSearchInput() || focus.isEditable)
        }
        if !searchFocused {
            _ = await pressKey(key: "f", modifiers: ["cmd"])
            try? await Task.sleep(for: .milliseconds(220))
            let focus = AccessibilityTreeManager.focusedElementEditability()
            searchFocused = (focus.role != "AXStaticText")
                && (AccessibilityTreeManager.isFocusedElementSearchInput() || focus.isEditable)
        }
        guard searchFocused else {
            stateModel.showBanner("Search bar not found in \(targetApp)", duration: 3.5)
            return "ERROR: Could not focus search bar in \(targetApp)."
        }

        // 3. Clear search bar and type recipient, wait ~450ms for search results, find matching contact row.
        let typeRecipientRes = await typeText(text: cleanRecipient, clearFirst: true)
        if typeRecipientRes.uppercased().hasPrefix("ERROR:") {
            stateModel.showBanner("Could not search \(cleanRecipient)", duration: 3.5)
            return typeRecipientRes
        }
        try? await Task.sleep(for: .milliseconds(450))
        if Task.isCancelled { return "Cancelled" }

        var matchedRow = await AccessibilityTreeManager.findMatchingContactRow(recipient: cleanRecipient)
        if matchedRow == nil {
            try? await Task.sleep(for: .milliseconds(450))
            if Task.isCancelled { return "Cancelled" }
            matchedRow = await AccessibilityTreeManager.findMatchingContactRow(recipient: cleanRecipient)
        }
        // Token-by-token retry (e.g. "Harshit", then "Jain") if full spoken name returned no row.
        if matchedRow == nil {
            let tokens = cleanRecipient
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
            if tokens.count >= 2 {
                for tok in tokens {
                    if Task.isCancelled { return "Cancelled" }
                    print("[SendMessage] Full name '\(cleanRecipient)' had no row — retrying search token '\(tok)'")
                    _ = await typeText(text: tok, clearFirst: true)
                    try? await Task.sleep(for: .milliseconds(550))
                    var row = await AccessibilityTreeManager.findMatchingContactRow(recipient: cleanRecipient)
                    if row == nil {
                        row = await AccessibilityTreeManager.findMatchingContactRow(recipient: tok)
                    }
                    if let row {
                        matchedRow = row
                        break
                    }
                }
            }
        }

        guard let contactRow = matchedRow else {
            print("[SendMessage] Contact not found: '\(cleanRecipient)' in \(targetApp)")
            stateModel.showBanner("Contact not found: \(cleanRecipient)", duration: 3.5)
            return "ERROR: Contact not found: \(cleanRecipient)"
        }

        // 4. Click directly on the matched contact title text (avoiding left avatar/rail and bottom preview links).
        let titleClickPoint: CGPoint
        if let tf = contactRow.titleFrame, tf.width >= 6, tf.height >= 6 {
            titleClickPoint = CGPoint(x: tf.midX, y: tf.midY)
        } else {
            titleClickPoint = CGPoint(
                x: contactRow.frame.minX + max(110.0, contactRow.frame.width * 0.42),
                y: contactRow.frame.minY + min(22.0, max(14.0, contactRow.frame.height * 0.30))
            )
        }
        print("[SendMessage] Clicking contact '\(contactRow.title)' at (\(Int(titleClickPoint.x)), \(Int(titleClickPoint.y))) (titleFrame=\(contactRow.titleFrame != nil))")
        _ = await clickScreenPoint(titleClickPoint, description: "contact \(contactRow.title)")
        try? await Task.sleep(for: .milliseconds(350))
        if Task.isCancelled { return "Cancelled" }

        var headerCheck = await AccessibilityTreeManager.activeConversationMatchesRecipient(cleanRecipient)
        if !headerCheck.matches {
            // Retry once by clicking the horizontal center of the row (upper 35% height) and waiting 350ms.
            let retryPoint = CGPoint(
                x: contactRow.frame.midX,
                y: contactRow.frame.minY + max(14.0, contactRow.frame.height * 0.35)
            )
            print("[SendMessage] Header mismatch after first click — retrying row center (\(Int(retryPoint.x)), \(Int(retryPoint.y)))")
            _ = await clickScreenPoint(retryPoint, description: "contact \(contactRow.title) retry")
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return "Cancelled" }
            headerCheck = await AccessibilityTreeManager.activeConversationMatchesRecipient(cleanRecipient)
        }
        guard headerCheck.matches else {
            print("[SendMessage] Active chat mismatch — expected '\(cleanRecipient)', saw: \(headerCheck.summary)")
            stateModel.showBanner("Blocked: wrong chat (looking for \(cleanRecipient))", duration: 3.5)
            return "ERROR: Active chat does not match recipient '\(cleanRecipient)' (saw: \(headerCheck.summary))."
        }

        // 5. Explicitly focus the bottom message composer (NOT the search bar).
        guard let composer = await AccessibilityTreeManager.findMessageComposer() else {
            stateModel.showBanner("Message box not found", duration: 3.5)
            return "ERROR: Could not find message composer in \(targetApp)."
        }

        _ = await clickScreenPoint(
            CGPoint(x: composer.frame.midX, y: composer.frame.midY),
            description: "message composer"
        )
        try? await Task.sleep(for: .milliseconds(120))
        if AccessibilityTreeManager.isFocusedElementSearchInput() || !AccessibilityTreeManager.focusedElementEditability().isEditable {
            _ = AccessibilityTreeManager.setAXFocus(composer.axElement)
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !AccessibilityTreeManager.isFocusedElementSearchInput(),
              AccessibilityTreeManager.focusedElementEditability().isEditable else {
            stateModel.showBanner("Could not focus message box", duration: 3.5)
            return "ERROR: Focused element is not the message composer — did not send."
        }

        // If user did not specify message text, open the chat and leave the composer blank.
        if cleanMessage.isEmpty {
            print("[SendMessage] Opened chat with '\(cleanRecipient)' on \(targetApp) (empty message — composer left blank)")
            stateModel.showBanner("Opened chat with \(cleanRecipient)", duration: 3.5)
            return "Opened chat with \(cleanRecipient) on \(targetApp) (message left blank)."
        }

        // Type message WITHOUT clear_first so search bar is never cleared.
        let typeMsgRes = await typeText(text: cleanMessage, clearFirst: false)
        if typeMsgRes.uppercased().hasPrefix("ERROR:") {
            stateModel.showBanner("Could not type message", duration: 3.5)
            return typeMsgRes
        }
        try? await Task.sleep(for: .milliseconds(140))

        // Verify composer contains message (if the app exposes AXValue on the composer).
        let readBack = { () -> String? in
            let v1 = AccessibilityTreeManager.focusedElementValue()
            if let v1, !v1.isEmpty { return v1 }
            return AccessibilityTreeManager.copyAXValue(from: composer.axElement) ?? v1
        }
        var currentText = readBack()
        if let txt = currentText, !txt.lowercased().contains(cleanMessage.lowercased()) {
            try? await Task.sleep(for: .milliseconds(120))
            currentText = readBack()
        }
        if let txt = currentText, !txt.lowercased().contains(cleanMessage.lowercased()) {
            print("[SendMessage] Composer verification failed — expected '\(cleanMessage)', got '\(txt)'")
            stateModel.showBanner("Message text mismatch — not sent", duration: 3.5)
            return "ERROR: Composer did not contain expected message — did not send."
        }

        // Final recipient check immediately prior to sending.
        let finalCheck = await AccessibilityTreeManager.activeConversationMatchesRecipient(cleanRecipient)
        guard finalCheck.matches else {
            stateModel.showBanner("Blocked: wrong chat (looking for \(cleanRecipient))", duration: 3.5)
            return "ERROR: Active chat changed before send (looking for '\(cleanRecipient)'). Did not send."
        }

        _ = await pressKey(key: "return", modifiers: nil)
        try? await Task.sleep(for: .milliseconds(180))

        // If composer still holds the exact message text, fall back to clicking the visible Send button.
        if let afterReturn = readBack(),
           !afterReturn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           afterReturn.lowercased().contains(cleanMessage.lowercased()),
           let sendFrame = await AccessibilityTreeManager.findSendButtonFrame() {
            _ = await clickScreenPoint(CGPoint(x: sendFrame.midX, y: sendFrame.midY), description: "Send button")
        }

        print("[SendMessage] Sent to '\(cleanRecipient)' on \(targetApp)")
        stateModel.showBanner("Sent to \(cleanRecipient)", duration: 3.5)
        return "Sent message to \(cleanRecipient) on \(targetApp)"
    }

    /// Creates a macOS Clock alarm deterministically via ClockAlarmDriver.
    func createAlarm(hour: Int, minute: Int, label: String?) async -> String {
        let clampedHour = min(max(hour, 0), 23)
        let clampedMinute = min(max(minute, 0), 59)
        let isPM = clampedHour >= 12
        let hour12 = {
            let h = clampedHour % 12
            return h == 0 ? 12 : h
        }()
        let displayTime = String(format: "%d:%02d %@", hour12, clampedMinute, isPM ? "PM" : "AM")

        if currentMode == .dryRun || currentMode == .guide {
            let suffix = label.map { " — \($0)" } ?? ""
            stateModel.showBanner("[\(currentMode.displayName)] Alarm: \(displayTime)\(suffix)", duration: 3.5)
            return "[\(currentMode.displayName)] Simulated create_alarm \(displayTime)\(suffix)"
        }

        let result = await ClockAlarmDriver.createAlarm(hour24: clampedHour, minute: clampedMinute, label: label)
        print("[Alarm] ok=\(result.ok) -> \(result.message)")
        stateModel.showBanner(result.ok ? result.message : "Alarm failed — check Clock", duration: 3.5)
        return result.message
    }

    /// Creates a macOS Calendar event with deterministic Swift year-rollover date calculation.
    func createCalendarEvent(
        title: String,
        month: Int?,
        day: Int?,
        year: Int?,
        hour: Int?,
        minute: Int?
    ) async -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return "Event title cannot be empty" }

        let targetDate = Self.resolveUpcomingDate(month: month, day: day, year: year, hour: hour, minute: minute)
            ?? Calendar.current.date(byAdding: .hour, value: 1, to: Date())
            ?? Date()
        let endDate = Calendar.current.date(byAdding: .hour, value: 1, to: targetDate) ?? targetDate
        let formatted = Self.formatReadableDate(targetDate)

        if currentMode == .dryRun || currentMode == .guide {
            stateModel.showBanner("[\(currentMode.displayName)] Event: \(cleanTitle) for \(formatted)")
            return "[\(currentMode.displayName)] Simulated create_calendar_event '\(cleanTitle)' for \(formatted)"
        }

        let escapedTitle = cleanTitle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let startLines = Self.appleScriptDateSetup(for: targetDate, varName: "sd")
        let endLines = Self.appleScriptDateSetup(for: endDate, varName: "ed")

        let script = """
        \(startLines)
        \(endLines)
        tell application "Calendar"
            if (count of calendars) = 0 then return "NO_CALENDAR"
            tell first calendar to make new event with properties {summary:"\(escapedTitle)", start date:sd, end date:ed}
        end tell
        """

        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script])
        if result.exitCode == 0 && !result.output.contains("NO_CALENDAR") {
            let message = "Created calendar event '\(cleanTitle)' for \(formatted)"
            print("[Calendar] \(message)")
            stateModel.showBanner("Event set: \(cleanTitle) — \(formatted)", duration: 3.5)
            return message
        }
        return "Failed to create calendar event: \(result.output)"
    }

    private static func resolveUpcomingDate(
        month: Int?,
        day: Int?,
        year: Int?,
        hour: Int?,
        minute: Int?
    ) -> Date? {
        if month == nil && day == nil && year == nil && hour == nil && minute == nil {
            return nil
        }

        let calendar = Calendar.current
        let now = Date()
        let nowComps = calendar.dateComponents([.year, .month, .day], from: now)

        let targetHour = min(max(hour ?? 9, 0), 23)
        let targetMinute = min(max(minute ?? 0, 0), 59)

        if month != nil || day != nil {
            let targetMonth = min(max(month ?? (nowComps.month ?? 1), 1), 12)
            let targetDay = min(max(day ?? (nowComps.day ?? 1), 1), 31)
            var targetYear = year ?? (nowComps.year ?? 2026)

            var candidate = calendar.date(from: DateComponents(
                year: targetYear,
                month: targetMonth,
                day: targetDay,
                hour: targetHour,
                minute: targetMinute
            ))

            // Roll forward automatically if omitted year or past date (e.g. Jan 5, 2026 on Dec 19, 2026 -> Jan 5, 2027).
            if candidate == nil || (candidate! <= now) {
                var safety = 0
                while (candidate == nil || candidate! <= now) && safety < 5 {
                    targetYear += 1
                    safety += 1
                    candidate = calendar.date(from: DateComponents(
                        year: targetYear,
                        month: targetMonth,
                        day: targetDay,
                        hour: targetHour,
                        minute: targetMinute
                    ))
                }
            }
            return candidate
        }

        // Only hour/minute provided: today at that time, or tomorrow if already passed.
        var candidate = calendar.date(from: DateComponents(
            year: nowComps.year,
            month: nowComps.month,
            day: nowComps.day,
            hour: targetHour,
            minute: targetMinute
        ))
        if let c = candidate, c <= now {
            candidate = calendar.date(byAdding: .day, value: 1, to: c)
        }
        return candidate
    }

    private static func appleScriptDateSetup(for date: Date, varName: String) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let y = comps.year ?? 2027
        let m = max(1, min(comps.month ?? 1, 12))
        let d = comps.day ?? 1
        let seconds = (comps.hour ?? 9) * 3600 + (comps.minute ?? 0) * 60
        let monthName = appleScriptMonths[m - 1]
        return """
        set \(varName) to (current date)
        set day of \(varName) to 1
        set year of \(varName) to \(y)
        set month of \(varName) to \(monthName)
        set day of \(varName) to \(d)
        set time of \(varName) to \(seconds)
        """
    }

    private static func formatReadableDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "MMM d, yyyy 'at' h:mm a"
        return formatter.string(from: date)
    }

    /// Returns active app name, plus active tab URL & title when focused on a supported browser.
    func getActiveBrowserContext() async -> String {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = AccessibilityTreeManager.frontmostAppName()
        let defaultBundleID = Self.systemDefaultBrowser()?.bundleID

        guard let family = Self.browserFamily(
            name: appName,
            bundleID: frontApp?.bundleIdentifier,
            defaultBrowserBundleID: defaultBundleID
        ) else {
            return "Active app: \(appName)"
        }

        let script: String?
        switch family {
        case .safari(let scriptName):
            let escaped = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escaped)\" to if (count of documents) > 0 then return (URL of front document) & \" | Title: \" & (name of front document)"
        case .chromium(let scriptName):
            let escaped = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escaped)\" to if (count of windows) > 0 then return (URL of active tab of front window) & \" | Title: \" & (title of active tab of front window)"
        case .other:
            script = nil
        }

        guard let script, Self.canAutomateWithoutPrompt(bundleID: frontApp?.bundleIdentifier) else {
            return "Active app: \(appName)"
        }

        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 2.0)
        if result.exitCode == -2 {
            print("[Context] getActiveBrowserContext timed out (2.0s) for \(appName)")
            return "Active app: \(appName)"
        }
        if result.exitCode == 0 && !result.output.isEmpty {
            let sanitized = AccessibilityTreeManager.sanitizeUntrustedText(result.output)
            if sanitized.strippedCount > 0 {
                print("[AX] Stripped \(sanitized.strippedCount) hidden Unicode scalars from browser title/URL")
            }
            return "Active app: \(appName) | URL: \(sanitized.cleaned)"
        }
        return "Active app: \(appName)"
    }

    /// Glides the Terracotta AI cursor to a top-left global screen point and performs `count` clean left-clicks.
    func clickScreenPoint(_ point: CGPoint, description: String, count: Int = 1) async -> String {
        ensureAccessibilityPromptIfNeeded()
        let clickCount = min(max(count, 1), 20)

        return await withCursorDriving {
            await cursorWindow.glideTopLeft(to: point, label: "", duration: 0.42)
            if Task.isCancelled {
                cursorWindow.hide()
                return "Cancelled"
            }

            moveCursor(to: point)
            try? await Task.sleep(for: .milliseconds(80))

            var performed = 0
            for i in 0..<clickCount {
                if Task.isCancelled {
                    cursorWindow.hide()
                    return "Cancelled"
                }
                postMouseButton(type: .leftMouseDown, at: point, button: .left, clickState: 1)
                try? await Task.sleep(for: .milliseconds(50))
                postMouseButton(type: .leftMouseUp, at: point, button: .left, clickState: 1)
                performed += 1
                if i + 1 < clickCount {
                    try? await Task.sleep(for: .milliseconds(70))
                }
            }

            try? await Task.sleep(for: .milliseconds(100))
            cursorWindow.hide()
            if performed > 1 {
                return "Clicked \(description) ×\(performed) at (\(Int(point.x)), \(Int(point.y)))"
            }
            return "Clicked \(description) at (\(Int(point.x)), \(Int(point.y)))"
        }
    }

    /// Clicks at normalized 0-1000 screen coordinates (0,0 = top-left, 1000,1000 = bottom-right).
    func mouseClick(x: Double, y: Double) async -> String {
        let point = normalizedToScreenPoint(x: x, y: y)
        let box = CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36)
        if currentMode == .guide {
            guideOverlay.showHighlight(topLeftFrame: box, label: "Click here (\(Int(point.x)), \(Int(point.y)))", duration: 6.0, isPulsing: false)
            return "[Guide] Highlighted (\(Int(point.x)), \(Int(point.y))) without clicking"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: box,
                label: "Dry Run: click",
                payload: "Dry Run: click (\(Int(point.x)), \(Int(point.y)))"
            )
            if !ok { return "[Dry Run] Cancelled click (\(Int(point.x)), \(Int(point.y)))" }
        }

        print("[Click] AXIsProcessTrusted=\(AXIsProcessTrusted()), norm=(\(x), \(y)) -> cg=(\(Int(point.x)), \(Int(point.y)))")
        return await clickScreenPoint(point, description: "normalized (\(Int(x)), \(Int(y)))")
    }

    func doubleClick(x: Double, y: Double) async -> String {
        let point = normalizedToScreenPoint(x: x, y: y)
        let box = CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36)
        if currentMode == .guide {
            guideOverlay.showHighlight(topLeftFrame: box, label: "Double-click here", duration: 6.0, isPulsing: false)
            return "[Guide] Highlighted double-click (\(Int(point.x)), \(Int(point.y))) without clicking"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: box,
                label: "Dry Run: double-click",
                payload: "Dry Run: double-click (\(Int(point.x)), \(Int(point.y)))"
            )
            if !ok { return "[Dry Run] Cancelled double-click" }
        }

        ensureAccessibilityPromptIfNeeded()
        let drawEpoch = currentExecutionEpoch()
        return await withCursorDriving {
            await cursorWindow.glideTopLeft(to: point, label: "", duration: 0.42)
            if isExecutionCancelled(since: drawEpoch) {
                cursorWindow.hide()
                return "Cancelled"
            }

            moveCursor(to: point)
            try? await Task.sleep(for: .milliseconds(70))

            postMouseButton(type: .leftMouseDown, at: point, button: .left, clickState: 1)
            try? await Task.sleep(for: .milliseconds(35))
            postMouseButton(type: .leftMouseUp, at: point, button: .left, clickState: 1)
            try? await Task.sleep(for: .milliseconds(55))
            postMouseButton(type: .leftMouseDown, at: point, button: .left, clickState: 2)
            try? await Task.sleep(for: .milliseconds(35))
            postMouseButton(type: .leftMouseUp, at: point, button: .left, clickState: 2)

            try? await Task.sleep(for: .milliseconds(120))
            cursorWindow.hide()
            return "Double-clicked at (\(Int(point.x)), \(Int(point.y)))"
        }
    }

    func rightClick(x: Double, y: Double) async -> String {
        let point = normalizedToScreenPoint(x: x, y: y)
        let box = CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36)
        if currentMode == .guide {
            guideOverlay.showHighlight(topLeftFrame: box, label: "Right-click here", duration: 6.0, isPulsing: false)
            return "[Guide] Highlighted right-click (\(Int(point.x)), \(Int(point.y))) without clicking"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: box,
                label: "Dry Run: right-click",
                payload: "Dry Run: right-click (\(Int(point.x)), \(Int(point.y)))"
            )
            if !ok { return "[Dry Run] Cancelled right-click" }
        }

        ensureAccessibilityPromptIfNeeded()
        let drawEpoch = currentExecutionEpoch()
        return await withCursorDriving {
            await cursorWindow.glideTopLeft(to: point, label: "", duration: 0.42)
            if isExecutionCancelled(since: drawEpoch) {
                cursorWindow.hide()
                return "Cancelled"
            }

            moveCursor(to: point)
            try? await Task.sleep(for: .milliseconds(80))

            postMouseButton(type: .rightMouseDown, at: point, button: .right, clickState: 1)
            try? await Task.sleep(for: .milliseconds(60))
            postMouseButton(type: .rightMouseUp, at: point, button: .right, clickState: 1)

            try? await Task.sleep(for: .milliseconds(120))
            cursorWindow.hide()
            return "Right-clicked at (\(Int(point.x)), \(Int(point.y)))"
        }
    }

    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double) async -> String {
        let start = normalizedToScreenPoint(x: fromX, y: fromY)
        let end = normalizedToScreenPoint(x: toX, y: toY)

        let minX = min(start.x, end.x)
        let minY = min(start.y, end.y)
        let rect = CGRect(x: minX, y: minY, width: max(24, abs(end.x - start.x)), height: max(24, abs(end.y - start.y)))
        if currentMode == .guide {
            guideOverlay.showHighlight(topLeftFrame: rect, label: "Drag here", duration: 6.0, isPulsing: false)
            return "[Guide] Highlighted drag without moving mouse"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: rect,
                label: "Dry Run: drag",
                payload: "Dry Run: drag (\(Int(start.x)), \(Int(start.y))) → (\(Int(end.x)), \(Int(end.y)))"
            )
            if !ok { return "[Dry Run] Cancelled drag" }
        }

        ensureAccessibilityPromptIfNeeded()
        let drawEpoch = currentExecutionEpoch()
        return await withCursorDriving {
            await cursorWindow.glideTopLeft(to: start, label: "", duration: 0.35)
            if isExecutionCancelled(since: drawEpoch) {
                cursorWindow.hide()
                return "Cancelled"
            }

            moveCursor(to: start)
            try? await Task.sleep(for: .milliseconds(60))
            postMouseButton(type: .leftMouseDown, at: start, button: .left, clickState: 1)

            let steps = 14
            var lastPoint = start
            for step in 1...steps {
                if isExecutionCancelled(since: drawEpoch) {
                    postMouseButton(type: .leftMouseUp, at: lastPoint, button: .left, clickState: 1)
                    cursorWindow.hide()
                    return "Cancelled"
                }
                let t = Double(step) / Double(steps)
                let current = CGPoint(
                    x: start.x + (end.x - start.x) * t,
                    y: start.y + (end.y - start.y) * t
                )
                lastPoint = current
                CGWarpMouseCursorPosition(current)
                if let dragEvent = CGEvent(
                    mouseEventSource: nil,
                    mouseType: .leftMouseDragged,
                    mouseCursorPosition: current,
                    mouseButton: .left
                ) {
                    tagAndPost(dragEvent)
                }
                try? await Task.sleep(for: .milliseconds(16))
            }

            postMouseButton(type: .leftMouseUp, at: end, button: .left, clickState: 1)
            cursorWindow.hide()
            return "Dragged from (\(Int(start.x)), \(Int(start.y))) to (\(Int(end.x)), \(Int(end.y)))"
        }
    }

    /// Draws a smooth freehand/shape path through normalized (0.0...1.0) or pixel [x, y] points.
    /// Always releases leftMouseUp at the current cursor position even if cancelled via Esc / Human Takeover.
    func drawPath(points: [[Double]], durationSeconds: Double = 0.8) async -> String {
        guard points.count >= 2 else {
            return "ERROR: draw_path requires at least 2 points"
        }
        let validPairs = points.compactMap { p -> (Double, Double)? in
            guard p.count >= 2, p[0].isFinite, p[1].isFinite else { return nil }
            return (p[0], p[1])
        }
        guard validPairs.count >= 2 else {
            return "ERROR: draw_path requires at least 2 valid [x, y] points"
        }

        let isNormalized = validPairs.allSatisfy { $0.0 >= 0.0 && $0.0 <= 1.0 && $0.1 >= 0.0 && $0.1 <= 1.0 }
        let screenSize = NSScreen.screens.first?.frame.size
            ?? NSScreen.main?.frame.size
            ?? CGSize(width: 1440, height: 900)
        let cgPoints: [CGPoint] = validPairs.map { x, y in
            if isNormalized {
                return CGPoint(x: x * screenSize.width, y: y * screenSize.height)
            }
            return CGPoint(x: x, y: y)
        }

        let xs = cgPoints.map(\.x)
        let ys = cgPoints.map(\.y)
        let pathRect = CGRect(
            x: xs.min() ?? 0,
            y: ys.min() ?? 0,
            width: max(24, (xs.max() ?? 0) - (xs.min() ?? 0)),
            height: max(24, (ys.max() ?? 0) - (ys.min() ?? 0))
        )
        if currentMode == .guide {
            guideOverlay.showHighlight(topLeftFrame: pathRect, label: "Draw path (\(cgPoints.count) pts)", duration: 6.0, isPulsing: false)
            return "[Guide] Highlighted draw_path (\(cgPoints.count) points) without drawing"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: pathRect,
                label: "Dry Run: draw path",
                payload: "Dry Run: draw path (\(cgPoints.count) pts)"
            )
            if !ok { return "[Dry Run] Cancelled draw_path" }
        }

        ensureAccessibilityPromptIfNeeded()
        let drawEpoch = currentExecutionEpoch()
        return await withCursorDriving {
            let clampedDuration = min(max(durationSeconds, 0.2), 6.0)
            let segmentCount = max(1, cgPoints.count - 1)
            let subStepsPerSegment = max(4, min(20, Int(round(48.0 / Double(segmentCount)))))
            let totalSteps = segmentCount * subStepsPerSegment
            let stepDelayMs = max(8, Int(round((clampedDuration * 1000.0) / Double(max(totalSteps, 1)))))

            let start = cgPoints[0]
            await cursorWindow.glideTopLeft(to: start, label: "", duration: 0.28)
            if Task.isCancelled {
                cursorWindow.hide()
                return "Cancelled"
            }

            moveCursor(to: start)
            try? await Task.sleep(for: .milliseconds(45))
            postMouseButton(type: .leftMouseDown, at: start, button: .left, clickState: 1)

            var lastPoint = start
            defer {
                postMouseButton(type: .leftMouseUp, at: lastPoint, button: .left, clickState: 1)
                cursorWindow.hide()
            }

            for i in 0..<segmentCount {
                let p0 = cgPoints[i]
                let p1 = cgPoints[i + 1]
                for s in 1...subStepsPerSegment {
                    if isExecutionCancelled(since: drawEpoch) {
                        return "Cancelled"
                    }
                    let t = Double(s) / Double(subStepsPerSegment)
                    let current = CGPoint(
                        x: p0.x + (p1.x - p0.x) * t,
                        y: p0.y + (p1.y - p0.y) * t
                    )
                    lastPoint = current
                    CGWarpMouseCursorPosition(current)
                    if let dragEvent = CGEvent(
                        mouseEventSource: nil,
                        mouseType: .leftMouseDragged,
                        mouseCursorPosition: current,
                        mouseButton: .left
                    ) {
                        tagAndPost(dragEvent)
                    }
                    try? await Task.sleep(for: .milliseconds(stepDelayMs))
                }
            }

            return "Drew path through \(cgPoints.count) points over \(String(format: "%.2f", clampedDuration))s"
        }
    }

    /// Clicks an indexed UI element `count` times (clamped 1...20) with pre-click AX re-verification and ExecutionMode support.
    func clickElement(_ target: UIElementTarget, count: Int = 1) async -> String {
        let clickCount = min(max(count, 1), 20)
        var liveFrame = target.frame
        let liveAX = AccessibilityTreeManager.liveElement(for: target.id)

        // Pre-click AX re-verification: update coordinates if the webpage shifted after loading.
        if let liveAX, let refreshed = AccessibilityTreeManager.liveFrame(for: liveAX),
           refreshed.width >= 10, refreshed.height >= 10 {
            let delta = hypot(refreshed.midX - target.frame.midX, refreshed.midY - target.frame.midY)
            if delta > 2.0 {
                print("[Click AX] Re-verified #\(target.id) moved from (\(Int(target.frame.midX)), \(Int(target.frame.midY))) -> (\(Int(refreshed.midX)), \(Int(refreshed.midY)))")
            }
            liveFrame = refreshed
        }

        let liveCenter = CGPoint(x: liveFrame.midX, y: liveFrame.midY)
        let countSuffix = clickCount > 1 ? " ×\(clickCount)" : ""

        switch currentMode {
        case .guide:
            let label = target.label.isEmpty ? "#\(target.id) \(target.role)\(countSuffix)" : "Click: \(target.label)\(countSuffix)"
            guideOverlay.showHighlight(topLeftFrame: liveFrame, label: label, duration: 6.0, isPulsing: false)
            print("[Guide] Highlighted #\(target.id) \(target.role) \"\(target.label)\"\(countSuffix)")
            return "[Guide] Highlighted #\(target.id) \(target.label)\(countSuffix) without clicking"

        case .dryRun:
            let nameLabel = target.label.isEmpty ? target.role : "\"\(target.label)\""
            let payload = "Dry Run: click (\(Int(liveCenter.x)), \(Int(liveCenter.y))) \(nameLabel)\(countSuffix)"
            let ok = await confirmDryRun(frame: liveFrame, label: "Dry Run: click", payload: payload)
            if !ok { return "[Dry Run] Cancelled click #\(target.id) \(target.label)" }
            print("[DryRun] Executing approved click #\(target.id) \(target.role) \"\(target.label)\"\(countSuffix)")
            return await clickScreenPoint(liveCenter, description: "#\(target.id) \(target.label)", count: clickCount)

        case .background:
            if let liveAX, AccessibilityTreeManager.performAXPress(liveAX) {
                if clickCount > 1 {
                    for _ in 1..<clickCount {
                        if Task.isCancelled { return "Cancelled" }
                        try? await Task.sleep(for: .milliseconds(70))
                        if Task.isCancelled { return "Cancelled" }
                        _ = AccessibilityTreeManager.performAXPress(liveAX)
                    }
                }
                print("[Click BG] AXPress #\(target.id) \(target.role) \"\(target.label)\"\(countSuffix) (no cursor movement)")
                return "Background AXPress #\(target.id) \(target.label)\(countSuffix)"
            }
            print("[Click BG] AXPress unavailable for #\(target.id), falling back to screen click")
            return await clickScreenPoint(liveCenter, description: "#\(target.id) \(target.label)", count: clickCount)

        case .drive:
            print("[Click AX] #\(target.id) \(target.role) \"\(target.label)\"\(countSuffix) -> cg=(\(Int(liveCenter.x)), \(Int(liveCenter.y)))")
            return await clickScreenPoint(liveCenter, description: "#\(target.id) \(target.label)", count: clickCount)
        }
    }

    func clickMenuBar(path: [String]) async -> String {
        if currentMode == .guide || currentMode == .dryRun {
            let summary = path.joined(separator: " → ")
            stateModel.showBanner("[\(currentMode.displayName)] Menu: \(summary)")
            return "[\(currentMode.displayName)] Simulated menu click \(summary)"
        }
        let result = await AccessibilityTreeManager.clickMenuBar(path: path)
        print("[MenuBar] \(result)")
        return result
    }

    /// Replaces a specific word, phrase, or placeholder (e.g. [Your Name]) inside the focused editor without wiping it.
    func replaceText(find: String, replaceWith: String) async -> String {
        if currentMode == .guide {
            let preview = find.count > 24 ? String(find.prefix(24)) + "…" : find
            stateModel.showBanner("[Guide] Replace \"\(preview)\"", duration: 4.0)
            return "[Guide] Highlighted replace_text without editing"
        }
        if currentMode == .dryRun {
            let preview = find.count > 24 ? String(find.prefix(24)) + "…" : find
            let ok = await confirmDryRun(
                frame: nil,
                label: "Dry Run: replace text",
                payload: "Dry Run: replace \"\(preview)\" (\(replaceWith.count) chars)"
            )
            if !ok { return "[Dry Run] Cancelled replace_text" }
        }

        let needle = AccessibilityTreeManager.stripInvisibleUnicode(find).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return "ERROR: replace_text requires non-empty find text. Use type_text or send_message instead."
        }

        // Strict guard: require an actually editable AXTextArea/AXTextField with settable kAXValueAttribute BEFORE Cmd+A/copy.
        guard AccessibilityTreeManager.isFocusedElementEditableForReplace() else {
            print("[ReplaceText] Blocked: focused element is not an editable AXTextArea/AXTextField with settable AXValue")
            return "ERROR: No editable text field focused — click the input first and use type_text."
        }

        let pasteboard = NSPasteboard.general
        var previousClipboard: String?
        var usedClipboardFallback = false

        var fullText = AccessibilityTreeManager.focusedElementValue()
        if fullText == nil || fullText!.isEmpty {
            usedClipboardFallback = true
            previousClipboard = pasteboard.string(forType: .string)
            pasteboard.clearContents()

            postKey(keyCode: 0, flags: .maskCommand) // Cmd + A
            try? await Task.sleep(for: .milliseconds(40))
            postKey(keyCode: 8, flags: .maskCommand) // Cmd + C
            try? await Task.sleep(for: .milliseconds(80))
            fullText = pasteboard.string(forType: .string)
        }

        func restoreClipboard() {
            guard usedClipboardFallback else { return }
            pasteboard.clearContents()
            if let previousClipboard {
                pasteboard.setString(previousClipboard, forType: .string)
            }
        }

        guard let sourceText = fullText, !sourceText.isEmpty else {
            restoreClipboard()
            if usedClipboardFallback {
                postKey(keyCode: 124, flags: []) // Right Arrow to clear selection
            }
            return "Text '\(find)' not found in focused document — no changes made"
        }

        // Smart substring match: prefer full bracketed placeholder "[find]" when unbracketed so no stray [] remain,
        // then (1) exact match, (2) case-insensitive match.
        let bracketedRange: Range<String.Index>? = (!needle.hasPrefix("[") && !needle.hasSuffix("]"))
            ? sourceText.range(of: "[\(needle)]", options: .caseInsensitive)
            : nil
        let matchRange = bracketedRange
            ?? sourceText.range(of: find)
            ?? sourceText.range(of: needle)
            ?? sourceText.range(of: needle, options: .caseInsensitive)

        guard let matchRange else {
            restoreClipboard()
            if usedClipboardFallback {
                postKey(keyCode: 124, flags: []) // Right Arrow to clear selection
            }
            print("[ReplaceText] '\(find)' not found in focused document (\(sourceText.count) chars)")
            return "Text '\(find)' not found in focused document — no changes made"
        }

        let matched = String(sourceText[matchRange])
        let updatedText = sourceText.replacingCharacters(in: matchRange, with: replaceWith)

        if AccessibilityTreeManager.setFocusedElementValue(updatedText) {
            restoreClipboard()
            try? await Task.sleep(for: .milliseconds(60))
            let afterText = AccessibilityTreeManager.focusedElementValue()
            if let afterText,
               afterText != sourceText || replaceWith == matched,
               replaceWith.isEmpty || afterText.contains(replaceWith) {
                print("[ReplaceText] AX replaced '\(matched)' with '\(replaceWith)' (verified)")
                return "Replaced '\(matched)' with '\(replaceWith)'"
            }
            print("[ReplaceText] AX write verification failed — text unchanged or missing '\(replaceWith)'")
            return "ERROR: replace_text did not modify the field (verification failed). Click the input first and use type_text."
        }

        if !usedClipboardFallback {
            usedClipboardFallback = true
            previousClipboard = pasteboard.string(forType: .string)
        }

        pasteboard.clearContents()
        pasteboard.setString(updatedText, forType: .string)
        try? await Task.sleep(for: .milliseconds(20))
        postKey(keyCode: 0, flags: .maskCommand) // Cmd + A
        try? await Task.sleep(for: .milliseconds(30))
        postKey(keyCode: 9, flags: .maskCommand) // Cmd + V
        try? await Task.sleep(for: .milliseconds(120))
        restoreClipboard()

        let afterText = AccessibilityTreeManager.focusedElementValue()
        if let afterText,
           afterText != sourceText || replaceWith == matched,
           replaceWith.isEmpty || afterText.contains(replaceWith) {
            print("[ReplaceText] Pasteboard replaced '\(matched)' with '\(replaceWith)' (verified)")
            return "Replaced '\(matched)' with '\(replaceWith)'"
        }

        print("[ReplaceText] Pasteboard write verification failed — text unchanged or unreadable")
        return "ERROR: replace_text did not modify the field (verification failed). Click the input first and use type_text."
    }

    /// Types text using real CGEvent keystrokes for short strings / pickers, or NSPasteboard + Cmd+V for long text.
    func typeText(text: String, clearFirst: Bool = false) async -> String {
        if currentMode == .guide {
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            stateModel.showBanner("[Guide] Type \"\(preview)\"", duration: 4.0)
            return "[Guide] Blocked typing (\(text.count) chars)"
        }
        if currentMode == .dryRun {
            let ok = await confirmDryRun(
                frame: nil,
                label: "Dry Run: type text",
                payload: "Dry Run: type \(text.count) chars into focused field"
            )
            if !ok { return "[Dry Run] Cancelled type_text" }
        }

        let focus = AccessibilityTreeManager.focusedElementEditability()
        guard focus.isEditable else {
            print("[Type] Blocked on non-editable focus (role=\(focus.role), clearFirst=\(clearFirst))")
            return "ERROR: Focused element is \(focus.role) (not a text input). Click the text_field or search_input element first."
        }

        let focusedRole = focus.role
        let isStrictPickerRole = focusedRole == "AXDateTimeArea" || focusedRole == "AXDateField" || focusedRole == "AXIncrementor"
        let isPickerRole = isStrictPickerRole || focusedRole == "AXComboBox"
        let isShortSingleLine = text.count <= 12 && !text.contains("\n") && !text.contains("\r")

        // Protect multi-line documents from accidental clear_first wipes.
        if clearFirst && focusedRole == "AXTextArea",
           let existing = AccessibilityTreeManager.focusedElementValue(),
           existing.count > 80, text.count <= 60 {
            print("[Type] Blocked clear_first on AXTextArea (\(existing.count) chars -> \(text.count) chars)")
            return "Blocked clear_first on multi-line document (>80 chars); use replace_text instead"
        }

        if clearFirst {
            if isStrictPickerRole {
                print("[Type] Skipping Cmd+A/Backspace for native picker role=\(focusedRole)")
            } else {
                postKey(keyCode: 0, flags: .maskCommand) // Cmd + A
                try? await Task.sleep(for: .milliseconds(30))
                postKey(keyCode: 51, flags: []) // Backspace
                try? await Task.sleep(for: .milliseconds(30))
            }
        }

        if !clearFirst && !isPickerRole && currentMode == .background,
           AccessibilityTreeManager.setFocusedElementValue(text) {
            print("[Type BG] Set focused kAXValueAttribute (\(text.count) chars)")
            return "Background-typed \(text.count) characters"
        }

        if isShortSingleLine || isPickerRole {
            for scalar in text.unicodeScalars {
                if Task.isCancelled { return "Cancelled" }
                postCharacter(scalar)
                try? await Task.sleep(for: .milliseconds(15))
            }
            print("[Type] Native keystrokes (\(text.count) chars, role=\(focusedRole), clearFirst=\(clearFirst && !isStrictPickerRole))")
            return "Typed \(text.count) characters via keystrokes"
        }

        let pasteboard = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }.filter { !$0.isEmpty }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        postKey(keyCode: 9, flags: .maskCommand) // Cmd + V
        try? await Task.sleep(for: .milliseconds(120))

        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let restored: [NSPasteboardItem] = savedItems.map { pairs in
                let item = NSPasteboardItem()
                for (type, data) in pairs {
                    item.setData(data, forType: type)
                }
                return item
            }
            pasteboard.writeObjects(restored)
        }

        return "Typed \(text.count) characters"
    }

    private func postCharacter(_ scalar: Unicode.Scalar) {
        let str = String(scalar)
        let lower = str.lowercased()
        let keyCode = Self.virtualKeyCode(for: lower) ?? 0
        let utf16 = Array(str.utf16)

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            down.flags = []
            up.flags = []
            utf16.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                }
            }
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Normalizes +-delimited shortcut strings (e.g. "cmd+shift+w") and merges/deduplicates modifiers with alias canonicalization.
    nonisolated static func normalizeKeyShortcut(key: String, modifiers: [String]?) -> (key: String, modifiers: [String]) {
        func canonicalModifier(_ raw: String) -> String? {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "⌘": return "cmd"
            case "shift", "⇧": return "shift"
            case "opt", "option", "alt", "⌥": return "opt"
            case "ctrl", "control", "⌃": return "ctrl"
            default: return nil
            }
        }

        var mergedMods: [String] = []
        var seenMods: Set<String> = []
        func addMod(_ mod: String) {
            if !seenMods.contains(mod) {
                seenMods.insert(mod)
                mergedMods.append(mod)
            }
        }

        for raw in (modifiers ?? []) {
            for part in raw.split(separator: "+").map(String.init) {
                if let canonical = canonicalModifier(part) {
                    addMod(canonical)
                }
            }
        }

        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var resolvedKey = trimmedKey

        if trimmedKey == "+" {
            resolvedKey = "+"
        } else if trimmedKey.hasSuffix("++") {
            let prefix = String(trimmedKey.dropLast(2))
            for part in prefix.split(separator: "+").map(String.init) {
                if let canonical = canonicalModifier(part) {
                    addMod(canonical)
                }
            }
            resolvedKey = "+"
        } else if trimmedKey.contains("+") {
            let parts = trimmedKey.split(separator: "+").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if parts.count >= 2 {
                for part in parts.dropLast() {
                    if let canonical = canonicalModifier(part) {
                        addMod(canonical)
                    }
                }
                resolvedKey = parts.last ?? trimmedKey
            }
        }

        return (resolvedKey, mergedMods)
    }

    /// Presses a named key with optional modifier keys (e.g. ["cmd", "l"] or combo string "cmd+shift+w").
    func pressKey(key: String, modifiers: [String]?) async -> String {
        let normalized = Self.normalizeKeyShortcut(key: key, modifiers: modifiers)
        let resolvedKey = normalized.key
        let resolvedMods = normalized.modifiers

        if currentMode == .guide {
            let combo = resolvedMods.joined(separator: "+")
            let label = combo.isEmpty ? resolvedKey : "\(combo)+\(resolvedKey)"
            stateModel.showBanner("[Guide] Press \(label)", duration: 4.0)
            return "[Guide] Blocked press_key \(label)"
        }
        if currentMode == .dryRun {
            let combo = resolvedMods.joined(separator: "+")
            let label = combo.isEmpty ? resolvedKey : "\(combo)+\(resolvedKey)"
            let ok = await confirmDryRun(
                frame: nil,
                label: "Dry Run: press \(label)",
                payload: "Dry Run: press \(label)"
            )
            if !ok { return "[Dry Run] Cancelled press_key \(label)" }
        }

        guard let keyCode = Self.virtualKeyCode(for: resolvedKey) else {
            return "Unsupported key: \(key)"
        }

        let flags = Self.modifierFlags(from: resolvedMods)
        postKey(keyCode: keyCode, flags: flags)
        try? await Task.sleep(for: .milliseconds(50))
        let display = resolvedMods.isEmpty ? resolvedKey : (resolvedMods + [resolvedKey]).joined(separator: "+")
        return "Pressed key \(display)"
    }

    /// Quits or force-quits a running macOS application by name or bundle identifier.
    func quitApp(name: String, force: Bool = false) async -> String {
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "Error: app name is empty" }
        let lowerQuery = query.lowercased()

        if currentMode == .guide {
            let verb = force ? "Force Quit" : "Quit"
            stateModel.showBanner("[Guide] \(verb) \(query)", duration: 4.0)
            return "[Guide] Blocked quit_app(\(query), force: \(force))"
        }
        if currentMode == .dryRun {
            let verb = force ? "Force Quit" : "Quit"
            let ok = await confirmDryRun(
                frame: nil,
                label: "Dry Run: \(verb) \(query)",
                payload: "Dry Run: \(verb) \(query)"
            )
            if !ok { return "[Dry Run] Cancelled quit_app(\(query), force: \(force))" }
        }

        let selfBundleID = Bundle.main.bundleIdentifier ?? "com.bloom.desktop"
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier != selfBundleID && $0.activationPolicy != .prohibited
        }

        let match = running.first(where: {
            ($0.localizedName?.lowercased() == lowerQuery) ||
            ($0.bundleIdentifier?.lowercased() == lowerQuery)
        })

        guard let app = match else {
            return "App '\(query)' is not currently running"
        }

        let appDisplay = app.localizedName ?? query
        if force {
            let ok = app.forceTerminate()
            print("[MacExecutor] forceTerminate('\(appDisplay)') -> \(ok)")
            return ok ? "Force-quit \(appDisplay)" : "Failed to force-quit \(appDisplay)"
        } else {
            let ok = app.terminate()
            print("[MacExecutor] terminate('\(appDisplay)') -> \(ok)")
            return ok ? "Quit \(appDisplay)" : "Failed to quit \(appDisplay) (app may have unsaved changes or resisted quit)"
        }
    }

    // MARK: - Context-Aware Media Play/Pause & Seek

    private static let knownMediaHints: [String] = [
        "youtube.com", "youtu.be", "netflix", "primevideo", "prime video",
        "amazon prime", "vlc", "quicktime", "iina", "mpv", "plex", "twitch",
        "vimeo", "hotstar", "disneyplus", "disney+", "crunchyroll", "hulu",
        "max.com", "tv.apple", "apple tv", "spotify", "music", "podcasts",
        "watch", "player", "video"
    ]

    private func isYouTubeContext(_ ctx: String) -> Bool {
        let lower = ctx.lowercased()
        return lower.contains("youtube.com") || lower.contains("youtu.be")
    }

    private func isKnownVideoAppOrSite(appName: String, ctx: String) -> Bool {
        let combined = (appName + " " + ctx).lowercased()
        return Self.knownMediaHints.contains { combined.contains($0) }
    }

    private func unfocusTextFieldForMediaKey() async {
        let isEditable = AccessibilityTreeManager.isFocusedElementSearchInput()
            || AccessibilityTreeManager.focusedElementEditability().isEditable
        guard isEditable else { return }

        _ = await pressKey(key: "escape", modifiers: nil)
        try? await Task.sleep(for: .milliseconds(60))

        if AccessibilityTreeManager.isFocusedElementSearchInput()
            || AccessibilityTreeManager.focusedElementEditability().isEditable {
            let screenSize = NSScreen.screens.first?.frame.size
                ?? NSScreen.main?.frame.size
                ?? CGSize(width: 1440, height: 900)
            let playerPoint = CGPoint(x: screenSize.width * 0.35, y: screenSize.height * 0.42)
            _ = await clickScreenPoint(playerPoint, description: "video player area")
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    func mediaPlayPause() async -> String {
        if currentMode == .dryRun || currentMode == .guide {
            stateModel.showBanner("[\(currentMode.displayName)] Would play/pause")
            return "[\(currentMode.displayName)] Simulated mediaPlayPause"
        }

        let appName = AccessibilityTreeManager.frontmostAppName()
        let ctx = await getActiveBrowserContext()

        if isYouTubeContext(ctx) {
            await unfocusTextFieldForMediaKey()
            _ = await pressKey(key: "k", modifiers: nil)
            print("[Media] YouTube play/pause via 'k'")
            return "Toggled YouTube play/pause (k)"
        }

        // Non-YouTube players: try clicking a visible Play/Pause button in AX first.
        let elements = await AccessibilityTreeManager.captureFrontmostElements(maxElements: 65)
        if let btn = elements.first(where: { el in
            guard el.role == "button" else { return false }
            let lower = el.label.lowercased()
            return lower == "play" || lower == "pause" || lower.hasPrefix("play ") || lower.hasPrefix("pause ")
        }) {
            print("[Media] Clicking AX play/pause button '\(btn.label)'")
            return await clickElement(btn)
        }

        if isKnownVideoAppOrSite(appName: appName, ctx: ctx),
           !AccessibilityTreeManager.focusedElementEditability().isEditable {
            _ = await pressKey(key: "space", modifiers: nil)
            return "Toggled media play/pause (space)"
        }

        return "ERROR: No video player or play/pause control found"
    }

    func mediaSeek(seconds: Int) async -> String {
        let clamped = max(-300, min(300, seconds == 0 ? 10 : seconds))
        let isForward = clamped > 0
        let absSeconds = abs(clamped)

        if currentMode == .dryRun || currentMode == .guide {
            let label = isForward ? "+\(absSeconds)s" : "-\(absSeconds)s"
            stateModel.showBanner("[\(currentMode.displayName)] Would seek \(label)")
            return "[\(currentMode.displayName)] Simulated mediaSeek(\(label))"
        }

        let appName = AccessibilityTreeManager.frontmostAppName()
        let ctx = await getActiveBrowserContext()

        // YouTube: l (+10s) / j (-10s) for 10s chunks, right (+5s) / left (-5s) for 5s remainders.
        if isYouTubeContext(ctx) {
            await unfocusTextFieldForMediaKey()
            var tens = absSeconds / 10
            let rem = absSeconds % 10
            var fives = 0
            if rem >= 8 {
                tens += 1
            } else if rem >= 3 {
                fives = 1
            }
            if tens == 0 && fives == 0 {
                fives = 1
            }

            let tenKey = isForward ? "l" : "j"
            let fiveKey = isForward ? "right" : "left"
            var presses: [String] = []
            for _ in 0..<tens {
                _ = await pressKey(key: tenKey, modifiers: nil)
                presses.append(tenKey)
                try? await Task.sleep(for: .milliseconds(60))
            }
            for _ in 0..<fives {
                _ = await pressKey(key: fiveKey, modifiers: nil)
                presses.append(fiveKey)
                try? await Task.sleep(for: .milliseconds(60))
            }
            let summary = "YouTube seek \(isForward ? "+\(absSeconds)" : "-\(absSeconds)")s via \(presses.joined(separator: ", "))"
            print("[Media] \(summary)")
            return summary
        }

        // Other video apps/sites: scan AX tree for matching skip button first.
        let elements = await AccessibilityTreeManager.captureFrontmostElements(maxElements: 65)
        let matchKeywords: [String] = isForward
            ? ["skip forward", "forward 10", "10 seconds forward", "10s forward", "fast forward", "jump forward", "ahead 10", "seek forward", "+10"]
            : ["rewind", "skip back", "back 10", "10 seconds back", "10s back", "jump back", "seek back", "backward", "-10"]

        if let skipBtn = elements.first(where: { el in
            guard el.role == "button" || el.role == "link" else { return false }
            let lower = el.label.lowercased()
            return matchKeywords.contains { lower.contains($0) }
        }) {
            let taps = max(1, Int((Double(absSeconds) / 10.0).rounded()))
            print("[Media] Clicking AX skip button '\(skipBtn.label)' × \(taps)")
            for i in 0..<taps {
                if Task.isCancelled { return "Cancelled" }
                _ = await clickElement(skipBtn)
                if i + 1 < taps {
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
            return "Clicked '\(skipBtn.label)' × \(taps)"
        }

        // Arrow-key fallback on known video apps/sites when focus is not in a text box.
        if isKnownVideoAppOrSite(appName: appName, ctx: ctx),
           !AccessibilityTreeManager.focusedElementEditability().isEditable,
           !AccessibilityTreeManager.isFocusedElementSearchInput() {
            let arrowKey = isForward ? "right" : "left"
            let taps = max(1, absSeconds / 10)
            for i in 0..<taps {
                if Task.isCancelled { return "Cancelled" }
                _ = await pressKey(key: arrowKey, modifiers: nil)
                if i + 1 < taps {
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
            let summary = "Seeked \(isForward ? "forward" : "back") via \(arrowKey) × \(taps)"
            print("[Media] \(summary)")
            return summary
        }

        print("[Media] No video player or skip control found in '\(appName)' (\(ctx))")
        return "ERROR: No video player or skip control found"
    }

    /// Scrolls "up" or "down" by the given line amount, optionally smoothly over durationSeconds (up to 30.0s)
    /// with speed pacing ("slow": 1 line/280ms, "normal": 1 line/170ms, "fast": 2 lines/100ms).
    func scroll(
        direction: String,
        amount: Int,
        durationSeconds: Double = 0.0,
        speed: String? = nil,
        userIntent: String = ""
    ) async -> String {
        if currentMode == .guide || currentMode == .dryRun {
            stateModel.showBanner("[\(currentMode.displayName)] Would scroll \(direction)")
            return "[\(currentMode.displayName)] Simulated scroll \(direction)"
        }

        let scrollEpoch = currentExecutionEpoch()
        return await withCursorDriving {
            // Move pointer (tagged synthetic) into the main page area so scroll events never miss.
            let screenSize = NSScreen.screens.first?.frame.size
                ?? NSScreen.main?.frame.size
                ?? CGSize(width: 1440, height: 900)
            moveCursor(to: CGPoint(x: screenSize.width * 0.55, y: screenSize.height * 0.55))

            let clamped = Int32(min(max(amount, 1), 60))
            let isUp = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "up"
            let sign: Int32 = isUp ? 1 : -1

            if durationSeconds > 0.05 {
                let totalDuration = min(max(durationSeconds, 0.1), 30.0)

                if totalDuration < 0.5 {
                    // Crisp short flicks (e.g. "scroll down" / "scroll down a lot").
                    let totalTicks = max(2, Int(round(totalDuration * 10.0)))
                    let stepDelayMs = max(20, Int(round((totalDuration / Double(totalTicks)) * 1000.0)))
                    let linesPerTick = max(2, Int32(ceil(Double(clamped) / Double(totalTicks))))
                    var totalPosted: Int32 = 0
                    for _ in 0..<totalTicks {
                        if isExecutionCancelled(since: scrollEpoch) { return "Cancelled" }
                        if let event = CGEvent(
                            scrollWheelEvent2Source: nil,
                            units: .line,
                            wheelCount: 1,
                            wheel1: sign * linesPerTick,
                            wheel2: 0,
                            wheel3: 0
                        ) {
                            tagAndPost(event)
                            totalPosted += linesPerTick
                        }
                        try? await Task.sleep(for: .milliseconds(stepDelayMs))
                    }
                    return "Smooth-scrolled \(isUp ? "up" : "down") by \(totalPosted) over \(String(format: "%.2f", totalDuration))s"
                }

                let explicitSpeed = speed?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let lowerIntent = userIntent.lowercased()
                let effectiveSpeed: String
                if explicitSpeed == "slow" || explicitSpeed == "normal" || explicitSpeed == "fast" {
                    effectiveSpeed = explicitSpeed!
                } else if lowerIntent.range(of: #"\b(?:slow|slowly|gently|read|binge)\b"#, options: .regularExpression) != nil
                    || lowerIntent.contains("see the posts")
                    || lowerIntent.contains("see the messages")
                    || lowerIntent.contains("see some of his posts")
                    || lowerIntent.contains("see his posts")
                    || lowerIntent.contains("see posts")
                    || lowerIntent.contains("see messages") {
                    effectiveSpeed = "slow"
                } else {
                    effectiveSpeed = "normal"
                }

                let linesPerTick: Int32
                let stepDelayMs: Int
                switch effectiveSpeed {
                case "slow":
                    linesPerTick = 1
                    stepDelayMs = 280
                case "fast":
                    linesPerTick = 2
                    stepDelayMs = 100
                default:
                    linesPerTick = 1
                    stepDelayMs = 170
                }

                let totalTicks = max(1, Int(round((totalDuration * 1000.0) / Double(stepDelayMs))))
                var totalPosted: Int32 = 0

                for _ in 0..<totalTicks {
                    if isExecutionCancelled(since: scrollEpoch) { return "Cancelled" }
                    if let event = CGEvent(
                        scrollWheelEvent2Source: nil,
                        units: .line,
                        wheelCount: 1,
                        wheel1: sign * linesPerTick,
                        wheel2: 0,
                        wheel3: 0
                    ) {
                        tagAndPost(event)
                        totalPosted += linesPerTick
                    }
                    try? await Task.sleep(for: .milliseconds(stepDelayMs))
                }
                return "Smooth-scrolled \(isUp ? "up" : "down") (\(effectiveSpeed)) by \(totalPosted) over \(String(format: "%.2f", totalDuration))s"
            }

            let delta: Int32 = sign * clamped
            if let event = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .line,
                wheelCount: 1,
                wheel1: delta,
                wheel2: 0,
                wheel3: 0
            ) {
                tagAndPost(event)
            }
            try? await Task.sleep(for: .milliseconds(60))
            return "Scrolled \(isUp ? "up" : "down") by \(clamped)"
        }
    }

    func stopBingeWatch(notifyEnded: Bool = false, message: String = "Stopped") {
        guard let session = activeBingeSession else {
            stateModel.setPersistentBanner(nil)
            return
        }
        activeBingeSession = nil
        stateModel.setPersistentBanner(nil)
        session.stop()
        onBingeSessionChanged?(nil)
        if notifyEnded {
            onBingeSessionEnded?(message)
        }
    }

    /// Launches a dedicated BingeWatchSession supporting count (1...100) OR duration_seconds (10...3600)
    /// across YouTube Shorts, Instagram Reels, and TikTok using 3-tier end-of-video detection:
    /// Tier 1: Browser JS <video> element -> Tier 2: AX Seek slider (numeric + time strings) -> Tier 3: 64x40 visual loop detector.
    func watchShorts(
        count: Int? = nil,
        durationSeconds: Double? = nil,
        platform: String? = nil,
        app: String? = nil,
        userIntent: String = ""
    ) async -> String {
        let normPlatform = (platform ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerIntent = userIntent.lowercased()
        let targetFeedURL: String
        let labelSingular: String
        let labelPlural: String
        if normPlatform.contains("reel") || normPlatform.contains("insta") || lowerIntent.contains("reel") || lowerIntent.contains("instagram") {
            targetFeedURL = "https://www.instagram.com/reels/"
            labelSingular = "Reel"
            labelPlural = "Reels"
        } else if normPlatform.contains("tiktok") || normPlatform.contains("tik") || lowerIntent.contains("tiktok") {
            targetFeedURL = "https://www.tiktok.com/"
            labelSingular = "TikTok"
            labelPlural = "TikTok"
        } else {
            targetFeedURL = "https://www.youtube.com/shorts"
            labelSingular = "Short"
            labelPlural = "Shorts"
        }

        let activeCtx = await getActiveBrowserContext()
        let lowerCtx = activeCtx.lowercased()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontName = (frontApp?.localizedName ?? "").lowercased()
        let frontBundle = (frontApp?.bundleIdentifier ?? "").lowercased()
        let isInstagramPWA = frontName == "instagram"
            || frontBundle == "com.brave.browser.app.akpamiohjfcnimfljfndmaldlcfphjmp"
        let isVerticalFeedURL = lowerCtx.contains("youtube.com/shorts")
            || lowerCtx.contains("instagram.com/reels")
            || lowerCtx.contains("tiktok.com")

        if !isVerticalFeedURL && currentMode != .guide && currentMode != .dryRun {
            if labelSingular == "Reel" && isInstagramPWA {
                if let reelsBtn = await AccessibilityTreeManager.findActionButton(matching: ["reels"], allowContains: false) {
                    print("[WatchShorts] Clicking left-sidebar 'Reels' tab in Instagram PWA (no extra Brave window)")
                    let reelsPt = CGPoint(x: reelsBtn.frame.midX, y: reelsBtn.frame.midY)
                    _ = await clickScreenPoint(reelsPt, description: "Reels tab")
                    try? await Task.sleep(for: .milliseconds(2500))
                } else {
                    print("[WatchShorts] Instagram PWA already frontmost — starting watch loop directly without opening a new Brave window")
                }
            } else {
                print("[WatchShorts] Auto-navigating to \(targetFeedURL) (app=\(app ?? "active"))")
                let navResult = await openURL(app: app, url: targetFeedURL, newTab: false, securityContext: nil)
                if navResult.hasPrefix("ERROR") || navResult.hasPrefix("BLOCKED") {
                    return "ERROR: Failed to navigate to \(targetFeedURL): \(navResult)"
                }
                try? await Task.sleep(for: .milliseconds(2500))
            }
        }

        let clampedDuration = durationSeconds.map { min(max($0, 10.0), 3600.0) }
        let targetCount: Int?
        if let count {
            targetCount = min(max(count, 1), 100)
        } else if clampedDuration == nil {
            targetCount = 10
        } else {
            targetCount = nil
        }

        let summaryDesc: String = {
            if let targetCount, let clampedDuration {
                return "\(targetCount) \(labelPlural) or \(Self.formatRemainingSeconds(clampedDuration))"
            } else if let targetCount {
                return "\(targetCount) \(targetCount == 1 ? labelSingular : labelPlural)"
            } else if let clampedDuration {
                return "\(labelPlural) for \(Self.formatRemainingSeconds(clampedDuration))"
            }
            return "10 \(labelPlural)"
        }()

        if currentMode == .guide || currentMode == .dryRun {
            stateModel.showBanner("[\(currentMode.displayName)] Would watch \(summaryDesc)", duration: 3.5)
            return "[\(currentMode.displayName)] Simulated watch_shorts(\(summaryDesc))"
        }

        stopBingeWatch(notifyEnded: false)
        let session = BingeWatchSession()
        activeBingeSession = session
        onBingeSessionChanged?(session)
        let initialEnd = clampedDuration.map { Date().addingTimeInterval($0) }
        stateModel.setPersistentBanner(
            bingeToast(index: 1, targetCount: targetCount, endTime: initialEnd, labelSingular: labelSingular, labelPlural: labelPlural, prefix: "Watching ")
        )

        let task = Task { [weak self] in
            guard let self else { return }
            let endMessage = await self.runBingeWatchLoop(
                session: session,
                targetCount: targetCount,
                durationSeconds: clampedDuration,
                labelSingular: labelSingular,
                labelPlural: labelPlural
            )
            session.markFinished()
            if self.activeBingeSession === session {
                self.activeBingeSession = nil
                self.stateModel.setPersistentBanner(nil)
                self.onBingeSessionChanged?(nil)
                if let endMessage {
                    self.onBingeSessionEnded?(endMessage)
                }
            }
        }
        session.attachTask(task)

        print("[WatchShorts] Started binge session: \(summaryDesc)")
        return "Started watching \(summaryDesc)"
    }

    private func readActiveBrowserTabURL(family: BrowserFamily?, bundleID: String?) async -> String? {
        guard let family, Self.canAutomateWithoutPrompt(bundleID: bundleID) else { return nil }
        let script: String?
        switch family {
        case .chromium(let scriptName):
            let escaped = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escaped)\" to if (count of windows) > 0 then return URL of active tab of front window"
        case .safari(let scriptName):
            let escaped = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escaped)\" to if (count of documents) > 0 then return URL of current tab of front window"
        case .other:
            script = nil
        }
        guard let script else { return nil }
        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 1.5)
        guard result.exitCode == 0 else { return nil }
        let url = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    private func activateTargetBrowser(bundleID: String?) {
        guard let targetBundle = bundleID?.lowercased(), !targetBundle.isEmpty else { return }
        if let app = NSWorkspace.shared.runningApplications.first(where: { ($0.bundleIdentifier ?? "").lowercased() == targetBundle }) {
            app.activate(options: [])
        }
    }

    private func runBrowserJS(
        _ js: String,
        family: BrowserFamily?,
        bundleID: String?
    ) async -> String? {
        guard let family, Self.canAutomateWithoutPrompt(bundleID: bundleID) else { return nil }
        let escapedJS = Self.escapeAppleScriptString(js)
        let script: String?
        switch family {
        case .chromium(let scriptName):
            let escapedApp = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escapedApp)\" to if (count of windows) > 0 then return execute active tab of front window javascript \"\(escapedJS)\""
        case .safari(let scriptName):
            let escapedApp = Self.escapeAppleScriptString(scriptName)
            script = "tell application \"\(escapedApp)\" to if (count of documents) > 0 then return do JavaScript \"\(escapedJS)\" in current tab of front window"
        case .other:
            script = nil
        }
        guard let script else { return nil }
        let result = await Self.runProcess(executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 1.5)
        guard result.exitCode == 0 else { return nil }
        let out = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }

    private func readActiveVideoSrcViaJS(family: BrowserFamily?, bundleID: String?) async -> String? {
        let js = "(function(){var cx=window.innerWidth/2,cy=window.innerHeight/2;var vids=Array.prototype.slice.call(document.querySelectorAll('video')).filter(function(x){var r=x.getBoundingClientRect();return r.height>150&&r.width>100&&r.bottom>0&&r.top<window.innerHeight;});if(!vids.length)return '';vids.sort(function(a,b){var ra=a.getBoundingClientRect(),rb=b.getBoundingClientRect();return Math.abs((ra.top+ra.bottom)/2-cy)-Math.abs((rb.top+rb.bottom)/2-cy);});return vids[0].currentSrc||vids[0].src||'';})()"
        return await runBrowserJS(js, family: family, bundleID: bundleID)
    }

    private func scrollNextVideoIntoViewViaJS(family: BrowserFamily?, bundleID: String?) async -> Bool {
        let js = "(function(){var cy=window.innerHeight/2;var vids=Array.prototype.slice.call(document.querySelectorAll('video')).filter(function(x){var r=x.getBoundingClientRect();return r.height>150&&r.width>100;});if(vids.length<2)return 'NO_NEXT';vids.sort(function(a,b){return a.getBoundingClientRect().top-b.getBoundingClientRect().top;});var bestIdx=0,bestDist=1e9;for(var i=0;i<vids.length;i++){var r=vids[i].getBoundingClientRect();var d=Math.abs((r.top+r.bottom)/2-cy);if(d<bestDist){bestDist=d;bestIdx=i;}}if(bestIdx+1>=vids.length)return 'NO_NEXT';vids[bestIdx+1].scrollIntoView({behavior:'smooth',block:'center'});return 'SCROLLED';})()"
        let out = await runBrowserJS(js, family: family, bundleID: bundleID)
        return out == "SCROLLED"
    }

    /// Sends an eased pixel-unit trackpad swipe downward (hover-only, no clicking)
    /// so CSS scroll-snap-type: y mandatory feeds (Instagram Reels, TikTok) snap cleanly.
    private func sendPixelSwipeDown(
        at point: CGPoint,
        totalPixels: Int = 850,
        steps: Int = 15,
        durationMs: Int = 260,
        session: BingeWatchSession
    ) async {
        moveCursor(to: point)
        try? await Task.sleep(for: .milliseconds(30))
        let delayMs = max(10, durationMs / max(steps, 1))

        // Always pass negative pixel wheel1 deltas with trackpad scrollPhase fields so Chromium CSS scroll-snap commits downward.
        let safeTotal = abs(totalPixels)
        let perTickBase = max(1, safeTotal / max(steps, 1))
        var remaining = safeTotal

        for i in 0..<steps {
            if session.isCancelled { return }
            let rawStep = (i == steps - 1) ? remaining : min(remaining, max(1, perTickBase))
            remaining -= rawStep
            if rawStep > 0,
               let event = CGEvent(
                   scrollWheelEvent2Source: nil,
                   units: .pixel,
                   wheelCount: 1,
                   wheel1: -Int32(rawStep),
                   wheel2: 0,
                   wheel3: 0
               ) {
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                let phase: Int64
                if i == 0 {
                    phase = 1 // kCGScrollPhaseBegan
                } else if i == steps - 1 {
                    phase = 4 // kCGScrollPhaseEnded
                } else {
                    phase = 2 // kCGScrollPhaseChanged
                }
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                tagAndPost(event)
            }
            try? await Task.sleep(for: .milliseconds(delayMs))
        }
    }

    private static func shortenURLForLog(_ urlString: String?) -> String {
        guard let raw = urlString, !raw.isEmpty else { return "nil" }
        if let u = URL(string: raw) {
            let path = u.path.isEmpty ? "/" : u.path
            return path.count > 44 ? String(path.prefix(44)) + "…" : path
        }
        return raw.count > 44 ? String(raw.prefix(44)) + "…" : raw
    }

    private static func shortenSigForLog(_ sig: String?) -> String {
        guard let raw = sig, !raw.isEmpty else { return "nil" }
        return raw.count > 36 ? String(raw.prefix(36)) + "…" : raw
    }

    /// Visually & AX-verified advance to the next Short/Reel/TikTok.
    /// On Instagram Reels: NEVER clicks MarginFocus (which pauses Reels). Uses smooth pixel-unit trackpad swipe
    /// and verifies strictly via URL change OR AX Reel signature change (creator handle / audio link).
    private func advanceToNextShort(
        session: BingeWatchSession,
        family: BrowserFamily?,
        browserBundleID: String?,
        jsAllowed: Bool,
        labelSingular: String,
        nextIndex: Int,
        totalLabel: String
    ) async -> Bool {
        let isInstagramReels = (labelSingular == "Reel")
        let winFrame = await AccessibilityTreeManager.frontmostWindowFrame()
            ?? CGDisplayBounds(CGMainDisplayID())
        let videoCenter = CGPoint(
            x: winFrame.minX + winFrame.width * 0.52,
            y: winFrame.minY + winFrame.height * 0.50
        )

        let beforeURL = await readActiveBrowserTabURL(family: family, bundleID: browserBundleID)
        let beforeSig = isInstagramReels ? await AccessibilityTreeManager.extractActiveReelSignature(windowFrame: winFrame) : nil
        let beforeThumb = isInstagramReels ? nil : await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: winFrame)
        activateTargetBrowser(bundleID: browserBundleID)

        if isInstagramReels {
            // Pure-Swift trackpad pixel-swipe (hover only — never click inside Reels!).
            var method = "PixelSwipe(-975px)"
            if jsAllowed, await scrollNextVideoIntoViewViaJS(family: family, bundleID: browserBundleID) {
                method = "JS.scrollIntoView"
            } else {
                await sendPixelSwipeDown(at: videoCenter, totalPixels: 975, steps: 15, durationMs: 260, session: session)
            }

            func evaluateReelAdvance() async -> (urlChanged: Bool, sigChanged: Bool, afterURL: String?, afterSig: String?, verified: Bool) {
                let afterURL = await readActiveBrowserTabURL(family: family, bundleID: browserBundleID)
                let afterSig = await AccessibilityTreeManager.extractActiveReelSignature(windowFrame: winFrame)
                let urlChanged = (beforeURL != nil && afterURL != nil && afterURL != beforeURL)
                let sigChanged = (beforeSig != nil && afterSig != nil && afterSig != beforeSig)
                return (urlChanged, sigChanged, afterURL, afterSig, urlChanged || sigChanged)
            }

            guard await sleepInterruptible(ms: 750, session: session, breakOnSkip: false) else { return false }
            var check = await evaluateReelAdvance()

            if !check.verified {
                print("[WatchShorts] Reel advance unverified (urlChanged=false, sigChanged=false) — retrying stronger PixelSwipe(-1170px)")
                await sendPixelSwipeDown(at: videoCenter, totalPixels: 1170, steps: 18, durationMs: 280, session: session)
                method += "+PixelSwipe(-1170px)"
                guard await sleepInterruptible(ms: 750, session: session, breakOnSkip: false) else { return false }
                check = await evaluateReelAdvance()
            }

            if !check.verified {
                // Method A: Vertical CGEvent scroll-wheel down burst (-6 lines across 4 steps) right-of-center.
                let scrollPoint = CGPoint(x: winFrame.midX + min(120, winFrame.width * 0.14), y: winFrame.midY)
                moveCursor(to: scrollPoint)
                try? await Task.sleep(for: .milliseconds(35))
                if let src = CGEventSource(stateID: .hidSystemState) {
                    for _ in 0..<4 {
                        if let wheel = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: -6, wheel2: 0, wheel3: 0) {
                            wheel.post(tap: .cghidEventTap)
                        }
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                }
                method += "+WheelDown"
                guard await sleepInterruptible(ms: 600, session: session, breakOnSkip: false) else { return false }
                check = await evaluateReelAdvance()

                // Method B: Down Arrow (keyCode 125).
                if !check.urlChanged && !check.sigChanged && !check.verified {
                    _ = await pressKey(key: "down", modifiers: nil)
                    method += "+DownArrow"
                    guard await sleepInterruptible(ms: 600, session: session, breakOnSkip: false) else { return false }
                    check = await evaluateReelAdvance()
                }

                // Method C: Visible AX Next/Down button or Page Down (keyCode 121).
                if !check.urlChanged && !check.sigChanged && !check.verified {
                    if let nextBtn = await AccessibilityTreeManager.findActionButton(matching: ["next", "down"], allowContains: false) {
                        let nextPt = CGPoint(x: nextBtn.frame.midX, y: nextBtn.frame.midY)
                        _ = await clickScreenPoint(nextPt, description: "Next Reel button")
                        method += "+NextBtn"
                    } else {
                        _ = await pressKey(key: "pagedown", modifiers: nil)
                        method += "+PageDown"
                    }
                    guard await sleepInterruptible(ms: 600, session: session, breakOnSkip: false) else { return false }
                    check = await evaluateReelAdvance()
                }
            }

            let frameDiffVal: Double = {
                if beforeThumb != nil {
                    // Use visual change flag from check when thumb diff isn't stored.
                    return check.sigChanged ? 0.25 : 0.0
                }
                return 0.0
            }()
            guard await sleepInterruptible(ms: 500, session: session, breakOnSkip: false) else { return false }
            print("[WatchShorts] Advanced Reel \(nextIndex)/\(totalLabel) via \(method) (urlChanged=\(check.urlChanged), frameDiff=\(String(format: "%.3f", frameDiffVal)))")
            return check.urlChanged || check.sigChanged
        }

        // YouTube Shorts / TikTok advance path.
        moveCursor(to: videoCenter)
        try? await Task.sleep(for: .milliseconds(40))

        var method = "DownArrow"
        if let nextBtn = await AccessibilityTreeManager.findActionButton(matching: ["next video"], allowContains: false) {
            let center = CGPoint(x: nextBtn.frame.midX, y: nextBtn.frame.midY)
            if center.x >= winFrame.minX + winFrame.width * 0.30 {
                _ = await clickScreenPoint(center, description: "Next button")
                method = "NextButton"
            } else {
                _ = await pressKey(key: "down", modifiers: nil)
            }
        } else {
            _ = await pressKey(key: "down", modifiers: nil)
        }

        func evaluateAdvance() async -> (urlChanged: Bool, visualChanged: Bool, diff: Double) {
            let afterURL = await readActiveBrowserTabURL(family: family, bundleID: browserBundleID)
            let urlChanged = (beforeURL != nil && afterURL != nil && afterURL != beforeURL)
            var visualChanged = false
            var diff = 0.0
            if let bThumb = beforeThumb,
               let aThumb = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: winFrame) {
                diff = ScreenCaptureManager.thumbnailDiff(bThumb, aThumb)
                visualChanged = diff > 0.12
            }
            return (urlChanged, visualChanged, diff)
        }

        guard await sleepInterruptible(ms: 650, session: session, breakOnSkip: false) else { return false }
        var check = await evaluateAdvance()

        if !check.urlChanged && !check.visualChanged {
            print("[WatchShorts] \(labelSingular) advance unverified (urlChanged=false, visualDiff=\(String(format: "%.3f", check.diff))) — scrolling at video center")
            await sendPixelSwipeDown(at: videoCenter, totalPixels: 850, steps: 15, durationMs: 260, session: session)
            method += "+PixelSwipe"
            guard await sleepInterruptible(ms: 650, session: session, breakOnSkip: false) else { return false }
            check = await evaluateAdvance()
        }

        guard await sleepInterruptible(ms: 600, session: session, breakOnSkip: false) else { return false }
        print("[WatchShorts] Advanced -> \(labelSingular) \(nextIndex)/\(totalLabel) (urlChanged=\(check.urlChanged), visualChanged=\(check.visualChanged), diff=\(String(format: "%.3f", check.diff)), method=\(method))")
        return check.urlChanged
    }

    private static func formatRemainingSeconds(_ rawSeconds: TimeInterval) -> String {
        let secs = max(0, Int(ceil(rawSeconds)))
        let m = secs / 60
        let s = secs % 60
        if m > 0 {
            return String(format: "%dm %02ds", m, s)
        }
        return "\(s)s"
    }

    private func bingeToast(
        index: Int,
        targetCount: Int?,
        endTime: Date?,
        labelSingular: String,
        labelPlural: String,
        prefix: String = ""
    ) -> String {
        if let targetCount {
            return "\(prefix)\(labelSingular) \(index)/\(targetCount)"
        }
        if let endTime {
            return "\(prefix)\(labelPlural) • \(Self.formatRemainingSeconds(endTime.timeIntervalSinceNow)) left"
        }
        return "\(prefix)\(labelSingular) \(index)"
    }

    /// Pure-Swift audio-RMS auto-unmute check for Instagram Reels (100% in RAM, zero extensions).
    /// Waits 1.5s for playback, verifies Reel is visibly playing (frameDiff > 0.01 over 600ms),
    /// then measures browser audio RMS: skips if >= 0.002, unmutes once if < 0.001.
    private func ensureReelsUnmutedIfMuted(
        family: BrowserFamily?,
        bundleID: String?,
        jsAllowed: Bool,
        windowFrame: CGRect
    ) async {
        try? await Task.sleep(for: .milliseconds(1500))

        // Confirm Reel is visibly playing before probing audio.
        let thumbA = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: windowFrame)
        try? await Task.sleep(for: .milliseconds(600))
        let thumbB = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: windowFrame)
        if let a = thumbA, let b = thumbB {
            let playDiff = ScreenCaptureManager.thumbnailDiff(a, b)
            if playDiff <= 0.01 {
                print("[WatchShorts] Reels not visibly playing yet (diff=\(String(format: "%.3f", playDiff))) — skipping audio unmute")
                return
            }
        }

        let rmsBefore = await ScreenCaptureManager.measureAppAudioRMS(bundleID: bundleID, durationSeconds: 0.55)
        if rmsBefore >= 0.002 {
            print("[WatchShorts] Reels audio already ON (rms=\(String(format: "%.4f", rmsBefore))) — skipping unmute")
            return
        }

        if rmsBefore < 0.001 {
            // Try clicking bottom-right audio toggle button via AX first; fallback to bottom-right corner speaker icon.
            let audioState = await AccessibilityTreeManager.inspectReelsAudioState(windowFrame: windowFrame)
            var didToggle = false
            var strategy = "none"
            switch audioState {
            case .muted(let frame, let label):
                strategy = "AX button '\(label)' frame=(\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height)))"
                print("[WatchShorts] Unmute attempt via \(strategy)")
                _ = await clickScreenPoint(CGPoint(x: frame.midX, y: frame.midY), description: label)
                didToggle = true
            case .unmuted(let label):
                if jsAllowed {
                    strategy = "JS unmute (AX said '\(label)')"
                    let js = "(function(){var cx=window.innerWidth/2,cy=window.innerHeight/2;var vids=Array.prototype.slice.call(document.querySelectorAll('video')).filter(function(x){var r=x.getBoundingClientRect();return r.height>150&&r.width>100&&r.bottom>0&&r.top<window.innerHeight;});if(!vids.length)return 'NONE';vids.sort(function(a,b){var ra=a.getBoundingClientRect(),rb=b.getBoundingClientRect();return Math.abs((ra.top+ra.bottom)/2-cy)-Math.abs((rb.top+rb.bottom)/2-cy);});var v=vids[0];if(v.muted){v.muted=false;return 'UNMUTED';}return 'ALREADY_ON';})()"
                    if let res = await runBrowserJS(js, family: family, bundleID: bundleID), res == "UNMUTED" {
                        print("[WatchShorts] Unmute attempt via \(strategy)")
                        didToggle = true
                    }
                }
            case .unknown:
                if let toggleBtn = await AccessibilityTreeManager.findActionButton(matching: ["toggle audio", "audio is muted", "unmute", "mute", "sound"], allowContains: true) {
                    strategy = "AX fallback '\(toggleBtn.label)' frame=(\(Int(toggleBtn.frame.minX)),\(Int(toggleBtn.frame.minY)),\(Int(toggleBtn.frame.width))x\(Int(toggleBtn.frame.height)))"
                    print("[WatchShorts] Unmute attempt via \(strategy)")
                    _ = await clickScreenPoint(CGPoint(x: toggleBtn.frame.midX, y: toggleBtn.frame.midY), description: toggleBtn.label)
                    didToggle = true
                } else {
                    // Instagram Reels video column sits roughly 32%...68% width, 12%...88% height.
                    // Click bottom-right corner speaker icon (safely away from center play/pause toggle).
                    let videoRect = CGRect(
                        x: windowFrame.minX + windowFrame.width * 0.32,
                        y: windowFrame.minY + windowFrame.height * 0.12,
                        width: windowFrame.width * 0.36,
                        height: windowFrame.height * 0.76
                    )
                    let speakerPoint = CGPoint(x: videoRect.maxX - 28, y: videoRect.maxY - 28)
                    strategy = "corner fallback (\(Int(speakerPoint.x)),\(Int(speakerPoint.y)))"
                    print("[WatchShorts] Unmute attempt via \(strategy)")
                    _ = await clickScreenPoint(speakerPoint, description: "Reels audio toggle corner")
                    didToggle = true
                }
            }

            if didToggle {
                try? await Task.sleep(for: .milliseconds(450))
                let rmsAfter = await ScreenCaptureManager.measureAppAudioRMS(bundleID: bundleID, durationSeconds: 0.55)
                print("[WatchShorts] Reels unmute result [\(strategy)]: rmsBefore=\(String(format: "%.4f", rmsBefore)), rmsAfter=\(String(format: "%.4f", rmsAfter))")
            }
        }
    }

    private func sleepInterruptible(ms: Int, session: BingeWatchSession, breakOnSkip: Bool) async -> Bool {
        var remaining = ms
        while remaining > 0 {
            if session.isCancelled { return false }
            if breakOnSkip && session.hasPendingSkip { return true }
            let chunk = min(100, remaining)
            try? await Task.sleep(for: .milliseconds(chunk))
            remaining -= chunk
        }
        return !session.isCancelled
    }

    /// Returns an optional completion/error message to surface via onBingeSessionEnded (nil when cancelled externally).
    private func runBingeWatchLoop(
        session: BingeWatchSession,
        targetCount: Int?,
        durationSeconds: Double?,
        labelSingular: String,
        labelPlural: String
    ) async -> String? {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let browserBundleID = frontApp?.bundleIdentifier
        let appName = AccessibilityTreeManager.frontmostAppName()
        let defaultBundleID = Self.systemDefaultBrowser()?.bundleID
        let family = Self.browserFamily(
            name: appName,
            bundleID: browserBundleID,
            defaultBrowserBundleID: defaultBundleID
        )
        let jsProbeScript: String? = {
            // Select the in-viewport <video> overlapping viewport center (not the first DOM video).
            let js = "(function(){var cx=window.innerWidth/2,cy=window.innerHeight/2;var vids=Array.prototype.slice.call(document.querySelectorAll('video')).filter(function(x){if(!x.duration||!isFinite(x.duration)||x.duration<=0)return false;var r=x.getBoundingClientRect();if(r.height<=150||r.width<=100)return false;var visY=r.bottom>0&&r.top<window.innerHeight;var ovY=r.top<=cy+r.height*0.45&&r.bottom>=cy-r.height*0.45;var ovX=r.left<=cx+220&&r.right>=cx-220;return visY&&ovY&&ovX;});if(!vids.length)return 'NONE';vids.sort(function(a,b){var ra=a.getBoundingClientRect(),rb=b.getBoundingClientRect();return Math.abs((ra.top+ra.bottom)/2-cy)-Math.abs((rb.top+rb.bottom)/2-cy);});var a=vids.find(function(x){return !x.paused&&x.readyState>=2&&!x.ended;})||vids.find(function(x){return !x.paused&&!x.ended;})||vids[0];return a.currentTime+','+a.duration+','+(a.ended?'true':'false')+','+(a.paused?'true':'false');})()"
            let escapedJS = Self.escapeAppleScriptString(js)
            switch family {
            case .chromium(let scriptName):
                let escapedApp = Self.escapeAppleScriptString(scriptName)
                return "tell application \"\(escapedApp)\" to if (count of windows) > 0 then return execute active tab of front window javascript \"\(escapedJS)\""
            case .safari(let scriptName):
                let escapedApp = Self.escapeAppleScriptString(scriptName)
                return "tell application \"\(escapedApp)\" to if (count of documents) > 0 then return do JavaScript \"\(escapedJS)\" in current tab of front window"
            case .other, .none:
                return nil
            }
        }()

        var jsAllowed = (jsProbeScript != nil) && Self.canAutomateWithoutPrompt(bundleID: browserBundleID)
        let endTime = durationSeconds.map { Date().addingTimeInterval($0) }
        let totalLabel = targetCount.map(String.init) ?? "timer"
        print("[WatchShorts] Loop active in '\(appName)' (count=\(targetCount.map(String.init) ?? "∞"), duration=\(durationSeconds.map { "\(Int($0))s" } ?? "∞"), jsAllowed=\(jsAllowed))")

        // One-time URL hydration + auto-unmute check for Instagram Reels (only unmutes when confirmed muted).
        if labelSingular == "Reel" {
            // Wait up to 2.5s for instagram.com/reels/ to redirect/hydrate to /reels/<id>/ before Reel 1 starts.
            let hydrateDeadline = CFAbsoluteTimeGetCurrent() + 2.5
            while CFAbsoluteTimeGetCurrent() < hydrateDeadline && !session.isCancelled {
                if let curURL = await readActiveBrowserTabURL(family: family, bundleID: browserBundleID) {
                    let lower = curURL.lowercased()
                    if lower.contains("/reels/") && !lower.hasSuffix("/reels/") && !lower.hasSuffix("/reels") {
                        print("[WatchShorts] Reels URL hydrated: \(Self.shortenURLForLog(curURL))")
                        break
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            let winFrame = await AccessibilityTreeManager.frontmostWindowFrame() ?? CGDisplayBounds(CGMainDisplayID())
            await ensureReelsUnmutedIfMuted(family: family, bundleID: browserBundleID, jsAllowed: jsAllowed, windowFrame: winFrame)
        }

        var index = 1
        var watchedCount = 0
        var everHadDetectorSignal = false
        var lastURLChanged = true

        while !session.isCancelled {
            if let targetCount, index > targetCount { break }
            if let endTime, Date() >= endTime { break }

            stateModel.setPersistentBanner(
                bingeToast(index: index, targetCount: targetCount, endTime: endTime, labelSingular: labelSingular, labelPlural: labelPlural, prefix: "Watching ")
            )

            let startTime = CFAbsoluteTimeGetCurrent()
            let startupWaitSeconds = 8.0
            let maxWaitSeconds = 95.0

            var gotTier1Or2Signal = false
            var prevVideoTime: Double?
            var prevSliderRatio: Double?
            // Tier 3 multi-frame anchor set (captured at ~0.8s, 1.2s, 1.6s into the video).
            let anchorTargetTimes: [Double] = [0.8, 1.2, 1.6]
            var anchorThumbs: [[UInt8]] = []
            var lastVisualThumb: [UInt8]?
            var lastCaptureGen: UInt64 = 0
            var consecutiveIdenticalFrames = 0
            var warnedCaptureStall = false
            var stillFrameSince: CFAbsoluteTime?
            var hasDiverged = false
            var didAttemptAutoUnpause = false
            var consecutiveLowDiffs = 0
            var lastTier3PollLogTime: CFAbsoluteTime = 0
            var armedForEndTrigger = (index == 1) || lastURLChanged
            var skippedThisVideo = false
            var finishedNaturally = false
            var hitDurationEnd = false
            var lastBannerSecond = -1
            let activeWinFrame = await AccessibilityTreeManager.frontmostWindowFrame()
                ?? CGDisplayBounds(CGMainDisplayID())

            while (CFAbsoluteTimeGetCurrent() - startTime) < maxWaitSeconds {
                if session.isCancelled {
                    print("[WatchShorts] Cancelled at \(labelSingular) \(index)")
                    return nil
                }
                if session.consumeSkip() {
                    skippedThisVideo = true
                    break
                }
                if let endTime {
                    let rem = endTime.timeIntervalSinceNow
                    if rem <= 0 {
                        hitDurationEnd = true
                        break
                    }
                    let remInt = Int(ceil(rem))
                    if remInt != lastBannerSecond {
                        lastBannerSecond = remInt
                        stateModel.setPersistentBanner(
                            bingeToast(index: index, targetCount: targetCount, endTime: endTime, labelSingular: labelSingular, labelPlural: labelPlural, prefix: "Watching ")
                        )
                    }
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                if !armedForEndTrigger && elapsed >= 3.0 {
                    armedForEndTrigger = true
                }
                var sampledTier12 = false

                // Tier 1: Browser JS <video> element (exact on Shorts, Reels & TikTok).
                if jsAllowed, let script = jsProbeScript {
                    let result = await Self.runProcess(
                        executablePath: "/usr/bin/osascript",
                        arguments: ["-e", script],
                        timeout: 1.5
                    )
                    if result.exitCode == 0 {
                        let out = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                        let parts = out.split(separator: ",").map(String.init)
                        if parts.count >= 3,
                           let curTime = Double(parts[0]),
                           let duration = Double(parts[1]),
                           duration > 0 {
                            let ended = (parts[2].lowercased() == "true")
                            let paused = parts.count >= 4 ? (parts[3].lowercased() == "true") : false
                            gotTier1Or2Signal = true
                            everHadDetectorSignal = true
                            sampledTier12 = true
                            let ratio = curTime / duration
                            if ratio < 0.50 { armedForEndTrigger = true }
                            if armedForEndTrigger && (ended || (!paused && curTime >= (duration - 0.6))) {
                                print("[WatchShorts] \(labelSingular) \(index)/\(totalLabel) completed via Tier 1 JS (\(String(format: "%.1f", curTime))/\(String(format: "%.1f", duration))s, ended=\(ended))")
                                finishedNaturally = true
                                break
                            }
                            if armedForEndTrigger && !paused, let prev = prevVideoTime, prev >= duration * 0.65, curTime <= 2.0 {
                                print("[WatchShorts] \(labelSingular) \(index)/\(totalLabel) auto-looped via Tier 1 JS (\(String(format: "%.1f", prev))s -> \(String(format: "%.1f", curTime))s / \(String(format: "%.1f", duration))s)")
                                finishedNaturally = true
                                break
                            }
                            if !paused {
                                prevVideoTime = curTime
                            }
                        }
                    } else {
                        let lowerOut = result.output.lowercased()
                        if lowerOut.contains("javascript through apple events")
                            || lowerOut.contains("not authorized")
                            || lowerOut.contains("turned off")
                            || result.exitCode == -2 {
                            print("[WatchShorts] Disabling Tier 1 JS polling (exit=\(result.exitCode): \(result.output.prefix(120)))")
                            jsAllowed = false
                        }
                    }
                }

                // Tier 2: AX Seek slider (strictly playback sliders; excludes volume/audio/sound/mute/brightness/zoom).
                if !sampledTier12, let slider = await AccessibilityTreeManager.findActiveVideoSliderProgress() {
                    let ratio = slider.value / slider.maxValue
                    gotTier1Or2Signal = true
                    everHadDetectorSignal = true
                    sampledTier12 = true
                    if ratio < 0.50 { armedForEndTrigger = true }

                    if armedForEndTrigger && ratio >= 0.93 {
                        print("[WatchShorts] \(labelSingular) \(index)/\(totalLabel) completed via Tier 2 AXSlider (\(String(format: "%.0f", ratio * 100))%)")
                        finishedNaturally = true
                        break
                    }
                    if armedForEndTrigger, let prevRatio = prevSliderRatio, prevRatio >= 0.65, ratio <= 0.15 {
                        print("[WatchShorts] \(labelSingular) \(index)/\(totalLabel) auto-looped via Tier 2 AXSlider (\(String(format: "%.0f", prevRatio * 100))% -> \(String(format: "%.0f", ratio * 100))%)")
                        finishedNaturally = true
                        break
                    }
                    prevSliderRatio = ratio
                }

                // Verified 3-signal is-playing check before ever pressing 'k' (only after >= 2.5s to load/buffer).
                if !didAttemptAutoUnpause && labelSingular == "Short" && elapsed >= 2.5 && !jsAllowed {
                    didAttemptAutoUnpause = true
                    let sliderStart = await AccessibilityTreeManager.findActiveVideoSliderProgress()
                    let thumbA = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: activeWinFrame)
                    guard await sleepInterruptible(ms: 900, session: session, breakOnSkip: true) else { return nil }
                    let thumbB = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: activeWinFrame)
                    let frameDiff: Double = {
                        if let a = thumbA, let b = thumbB {
                            return ScreenCaptureManager.thumbnailDiff(a, b)
                        }
                        return 1.0 // Unable to verify static frame -> do NOT press 'k'.
                    }()

                    var sliderDelta = 0.0
                    if let s0 = sliderStart {
                        guard await sleepInterruptible(ms: 300, session: session, breakOnSkip: true) else { return nil }
                        if let s1 = await AccessibilityTreeManager.findActiveVideoSliderProgress() {
                            sliderDelta = s1.value - s0.value
                        }
                    }

                    let pauseBtn = await AccessibilityTreeManager.findActionButton(matching: ["pause", "pause (k)", "pause video"], allowContains: false)
                    let hasActivePauseButton = pauseBtn.map { btn in
                        btn.frame.midX >= activeWinFrame.minX + activeWinFrame.width * 0.15
                            && btn.frame.midX <= activeWinFrame.maxX - activeWinFrame.width * 0.10
                    } ?? false

                    if sliderDelta > 0 {
                        print("[WatchShorts] \(labelSingular) \(index) already playing (sliderDelta=\(String(format: "%.2f", sliderDelta))) — not pressing 'k'")
                    } else if frameDiff >= 0.012 {
                        print("[WatchShorts] \(labelSingular) \(index) already playing (diff=\(String(format: "%.3f", frameDiff))) — not pressing 'k'")
                    } else if hasActivePauseButton {
                        print("[WatchShorts] \(labelSingular) \(index) already playing (Pause button visible) — not pressing 'k'")
                    } else if frameDiff < 0.005 {
                        print("[WatchShorts] Confirmed paused (diff=\(String(format: "%.3f", frameDiff)), sliderDelta=\(String(format: "%.2f", sliderDelta))) -> pressing 'k'")
                        _ = await pressKey(key: "k", modifiers: nil)
                    } else {
                        print("[WatchShorts] Playback state ambiguous (diff=\(String(format: "%.3f", frameDiff)), sliderDelta=\(String(format: "%.2f", sliderDelta))) — not pressing 'k'")
                    }
                }

                // Tier 3: Window-aware Visual Loop Detector with 3-frame anchors (0.8s, 1.2s, 1.6s) + stalled-frame end check.
                if !gotTier1Or2Signal {
                    if anchorThumbs.count < anchorTargetTimes.count, elapsed >= anchorTargetTimes[anchorThumbs.count] {
                        if let thumb = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: activeWinFrame) {
                            let gen = ScreenCaptureManager.currentCaptureGeneration
                            if anchorThumbs.isEmpty {
                                print("[WatchShorts] Tier 3 VisualLoop active for \(labelSingular) \(index)")
                            }
                            anchorThumbs.append(thumb)
                            lastVisualThumb = thumb
                            lastCaptureGen = gen
                            everHadDetectorSignal = true
                            print("[WatchShorts] Tier 3 anchor \(anchorThumbs.count)/\(anchorTargetTimes.count) captured at \(String(format: "%.1f", elapsed))s for \(labelSingular) \(index)/\(totalLabel)")
                        }
                    } else if !anchorThumbs.isEmpty, elapsed >= 4.0 {
                        // Tier 3 safety cap: never hang forever on Reel 1 if loop detection misses.
                        if labelSingular == "Reel" && elapsed >= 35.0 {
                            print("[WatchShorts] \(labelSingular) \(index) hit 35s Tier 3 cap — advancing automatically")
                            finishedNaturally = true
                            break
                        }
                        if let curThumb = await ScreenCaptureManager.captureVideoColumnThumb64x40(windowFrame: activeWinFrame) {
                            let curGen = ScreenCaptureManager.currentCaptureGeneration
                            let frameIsFresh = curGen > lastCaptureGen
                            let minAnchorDiff = anchorThumbs
                                .map { ScreenCaptureManager.thumbnailDiff(curThumb, $0) }
                                .min() ?? 1.0

                            if elapsed - lastTier3PollLogTime >= 3.0 {
                                lastTier3PollLogTime = elapsed
                                print("[WatchShorts] Tier 3 poll t=\(String(format: "%.1f", elapsed))s bestDiff=\(String(format: "%.3f", minAnchorDiff))")
                            }

                            if minAnchorDiff > 0.085 {
                                hasDiverged = true
                            }
                            if minAnchorDiff < 0.065 {
                                consecutiveLowDiffs += 1
                            } else {
                                consecutiveLowDiffs = 0
                            }
                            if (hasDiverged && minAnchorDiff < 0.065) || consecutiveLowDiffs >= 2 {
                                print("[WatchShorts] \(labelSingular) \(index) finished via Tier 3 VisualLoop (elapsed=\(String(format: "%.1f", elapsed))s, diff=\(String(format: "%.3f", minAnchorDiff)))")
                                finishedNaturally = true
                                break
                            }

                            // Non-looping / ended video check: require elapsed >= 25.0s AND fresh capture generation.
                            if let prev = lastVisualThumb {
                                let stepDiff = ScreenCaptureManager.thumbnailDiff(curThumb, prev)
                                if !jsAllowed && stepDiff < 0.0005 {
                                    consecutiveIdenticalFrames += 1
                                    if consecutiveIdenticalFrames >= 3 && !warnedCaptureStall {
                                        warnedCaptureStall = true
                                        print("[WatchShorts] Warning: identical frame diff=0.000 (possible capture/crop stall)")
                                    }
                                } else {
                                    consecutiveIdenticalFrames = 0
                                    warnedCaptureStall = false
                                }

                                if elapsed >= 25.0 && frameIsFresh && stepDiff < 0.004 && consecutiveIdenticalFrames < 3 {
                                    if let since = stillFrameSince {
                                        if (CFAbsoluteTimeGetCurrent() - since) >= 2.5 {
                                            print("[WatchShorts] \(labelSingular) \(index) finished via Tier 3 VisualLoop-Frozen (elapsed=\(String(format: "%.1f", elapsed))s, diff=\(String(format: "%.3f", stepDiff)))")
                                            finishedNaturally = true
                                            break
                                        }
                                    } else {
                                        stillFrameSince = CFAbsoluteTimeGetCurrent()
                                    }
                                } else {
                                    stillFrameSince = nil
                                }
                            }
                            lastVisualThumb = curThumb
                            if frameIsFresh {
                                lastCaptureGen = curGen
                            }
                        }
                    }

                    if !everHadDetectorSignal && anchorThumbs.isEmpty && elapsed >= startupWaitSeconds {
                        let msg = "Can't detect Short end — enable JS from Apple Events in browser"
                        print("[WatchShorts] ERROR: \(msg)")
                        return msg
                    }
                }

                let ok = await sleepInterruptible(ms: 300, session: session, breakOnSkip: true)
                if !ok {
                    print("[WatchShorts] Cancelled during \(labelSingular) \(index)")
                    return nil
                }
            }

            if session.isCancelled { return nil }
            if hitDurationEnd { break }

            if !skippedThisVideo && !finishedNaturally {
                print("[WatchShorts] \(labelSingular) \(index)/\(totalLabel) hit 95s cap — advancing")
            }

            watchedCount += 1
            let nextIndex = index + 1
            let hasMore = (targetCount.map { nextIndex <= $0 } ?? true) && (endTime.map { Date() < $0 } ?? true)

            if skippedThisVideo {
                if hasMore {
                    let msg = bingeToast(
                        index: nextIndex,
                        targetCount: targetCount,
                        endTime: endTime,
                        labelSingular: labelSingular,
                        labelPlural: labelPlural,
                        prefix: "Skipped -> "
                    )
                    stateModel.showBanner(msg, duration: 1.8)
                    lastURLChanged = await advanceToNextShort(
                        session: session,
                        family: family,
                        browserBundleID: browserBundleID,
                        jsAllowed: jsAllowed,
                        labelSingular: labelSingular,
                        nextIndex: nextIndex,
                        totalLabel: totalLabel
                    )
                    if session.isCancelled { return nil }
                    stateModel.setPersistentBanner(
                        bingeToast(index: nextIndex, targetCount: targetCount, endTime: endTime, labelSingular: labelSingular, labelPlural: labelPlural, prefix: "Watching ")
                    )
                    index = nextIndex
                } else {
                    _ = await pressKey(key: "down", modifiers: nil)
                    print("[WatchShorts] Skipped final \(labelSingular) \(index)/\(totalLabel)")
                    break
                }
                continue
            }

            if hasMore {
                lastURLChanged = await advanceToNextShort(
                    session: session,
                    family: family,
                    browserBundleID: browserBundleID,
                    jsAllowed: jsAllowed,
                    labelSingular: labelSingular,
                    nextIndex: nextIndex,
                    totalLabel: totalLabel
                )
                if session.isCancelled { return nil }
                stateModel.setPersistentBanner(
                    bingeToast(index: nextIndex, targetCount: targetCount, endTime: endTime, labelSingular: labelSingular, labelPlural: labelPlural, prefix: "Watching ")
                )
                index = nextIndex
            } else {
                break
            }
        }

        guard !session.isCancelled else { return nil }
        let doneMsg = "Finished \(watchedCount) \(watchedCount == 1 ? labelSingular : labelPlural)"
        print("[WatchShorts] \(doneMsg)")
        return doneMsg
    }

    // MARK: - Helpers

    private func normalizedToScreenPoint(x: Double, y: Double) -> CGPoint {
        let screenSize = NSScreen.screens.first?.frame.size
            ?? NSScreen.main?.frame.size
            ?? CGSize(width: 1440, height: 900)
        let normX = min(max(x, 0.0), 1000.0) / 1000.0
        let normY = min(max(y, 0.0), 1000.0) / 1000.0
        return CGPoint(x: normX * screenSize.width, y: normY * screenSize.height)
    }

    private func ensureAccessibilityPromptIfNeeded() {
        if !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    }

    private func moveCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if let move = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            tagAndPost(move)
        }
    }

    private func postMouseButton(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int64
    ) {
        if let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
            tagAndPost(event)
        }
    }

    private func tagAndPost(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private func postKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func modifierFlags(from modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in modifiers {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                break
            }
        }
        return flags
    }

    private static func virtualKeyCode(for key: String) -> CGKeyCode? {
        switch key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "enter", "return": return 36
        case "escape", "esc": return 53
        case "tab": return 48
        case "space": return 49
        case "backspace", "delete": return 51
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        case "[": return 33
        case "]": return 30
        case "=", "+": return 24
        case "-": return 27
        case "a": return 0
        case "b": return 11
        case "c": return 8
        case "d": return 2
        case "e": return 14
        case "f": return 3
        case "g": return 5
        case "h": return 4
        case "i": return 34
        case "j": return 38
        case "k": return 40
        case "l": return 37
        case "m": return 46
        case "n": return 45
        case "o": return 31
        case "p": return 35
        case "q": return 12
        case "r": return 15
        case "s": return 1
        case "t": return 17
        case "u": return 32
        case "v": return 9
        case "w": return 13
        case "x": return 7
        case "y": return 16
        case "z": return 6
        case "0": return 29
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "5": return 23
        case "6": return 22
        case "7": return 26
        case "8": return 28
        case "9": return 25
        default: return nil
        }
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }

        func snapshot() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// Runs a subprocess while continuously draining stdout/stderr (no pipe deadlock) with a hard wall-clock timeout.
    nonisolated static func runProcess(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 5.0
    ) async -> (exitCode: Int32, output: String) {
        final class ProcessState: @unchecked Sendable {
            private let lock = NSLock()
            var finished = false
            var timedOut = false

            func markFinished() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if finished { return false }
                finished = true
                return true
            }

            func markTimedOut() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if finished { return false }
                finished = true
                timedOut = true
                return true
            }
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            let outputBox = OutputBox()
            let state = ProcessState()
            let readHandle = pipe.fileHandleForReading

            readHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    outputBox.append(chunk)
                }
            }

            process.terminationHandler = { proc in
                guard state.markFinished() else { return }
                readHandle.readabilityHandler = nil
                let tail = readHandle.readDataToEndOfFile()
                outputBox.append(tail)
                try? readHandle.close()

                let output = String(data: outputBox.snapshot(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (proc.terminationStatus, output))
            }

            do {
                try process.run()
            } catch {
                readHandle.readabilityHandler = nil
                try? readHandle.close()
                guard state.markFinished() else { return }
                continuation.resume(returning: (-1, error.localizedDescription))
                return
            }

            let clampedTimeout = max(0.1, timeout)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + clampedTimeout) {
                guard state.markTimedOut() else { return }
                let pid = process.processIdentifier
                process.terminate()
                readHandle.readabilityHandler = nil
                try? readHandle.close()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                    if process.isRunning && pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
                continuation.resume(returning: (-2, "Process timed out after \(String(format: "%.1f", clampedTimeout))s"))
            }
        }
    }
}
