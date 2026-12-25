import AppKit
@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

@MainActor
final class VoiceManager {
    private enum CaptureMode: Equatable {
        case idle
        case passiveVAD
        case checkingWake
        case capturingHandsFree
        case pushToTalk
    }

    /// Thread-safe 1.2s rolling mono Float32 PCM ring buffer held entirely in RAM for zero-clip wake detection.
    private final class PreRollRingBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [(buffer: AVAudioPCMBuffer, frames: AVAudioFrameCount)] = []
        private var totalFrames: AVAudioFrameCount = 0
        private var maxFrames: AVAudioFrameCount = 19200 // Updated dynamically from sampleRate * 1.2

        func configure(sampleRate: Double, seconds: Double = 1.2) {
            lock.lock()
            maxFrames = AVAudioFrameCount(max(1, (sampleRate * seconds).rounded()))
            chunks.removeAll()
            totalFrames = 0
            lock.unlock()
        }

        /// Deep-copies a mono Float32 PCM buffer (never stores references to the tap's transient buffer).
        func appendMonoCopy(_ buffer: AVAudioPCMBuffer) {
            guard buffer.frameLength > 0, let copy = Self.deepCopyMonoFloat32(buffer) else { return }
            lock.lock()
            chunks.append((copy, copy.frameLength))
            totalFrames &+= copy.frameLength
            while totalFrames > maxFrames, let first = chunks.first {
                chunks.removeFirst()
                totalFrames &-= first.frames
            }
            lock.unlock()
        }

        func drain() -> [AVAudioPCMBuffer] {
            lock.lock()
            let snapshot = chunks.map(\.buffer)
            chunks.removeAll()
            totalFrames = 0
            lock.unlock()
            return snapshot
        }

        func clear() {
            lock.lock()
            chunks.removeAll()
            totalFrames = 0
            lock.unlock()
        }

        /// Extracts channel 0 into a brand-new 1-channel Float32 AVAudioPCMBuffer via memcpy.
        static func deepCopyMonoFloat32(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            let frames = Int(source.frameLength)
            guard frames > 0,
                  let monoFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: source.format.sampleRate,
                    channels: 1,
                    interleaved: false
                  ),
                  let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: source.frameLength),
                  let dst = mono.floatChannelData?[0] else {
                return nil
            }
            mono.frameLength = source.frameLength

            let channels = Int(source.format.channelCount)
            let isInterleaved = source.format.isInterleaved

            if let srcChannels = source.floatChannelData {
                if !isInterleaved || channels == 1 {
                    memcpy(dst, srcChannels[0], frames * MemoryLayout<Float>.size)
                } else {
                    let interleaved = srcChannels[0]
                    for i in 0..<frames {
                        dst[i] = interleaved[i * channels]
                    }
                }
                return mono
            }
            if let srcChannels = source.int16ChannelData {
                if !isInterleaved || channels == 1 {
                    let src = srcChannels[0]
                    for i in 0..<frames {
                        dst[i] = Float(src[i]) / 32768.0
                    }
                } else {
                    let interleaved = srcChannels[0]
                    for i in 0..<frames {
                        dst[i] = Float(interleaved[i * channels]) / 32768.0
                    }
                }
                return mono
            }
            return nil
        }
    }

    /// Thread-safe audio stream forwarder so passive VAD can attach/detach SFSpeechRecognizer without restarting AVAudioEngine.
    private final class PassiveAudioBridge: @unchecked Sendable {
        private let lock = NSLock()
        private var activeRequest: SFSpeechAudioBufferRecognitionRequest?
        private var noiseFloor: Float = 0.002
        private var speechStreak: Int = 0
        private var isCheckingWake: Bool = false
        private var loggedFirstNonZeroFrame: Bool = false
        private var peakRMS: Float = 0.0
        private var backoffUntil: CFAbsoluteTime = 0.0

        func setBackoff(seconds: TimeInterval) {
            lock.lock()
            backoffUntil = CFAbsoluteTimeGetCurrent() + seconds
            speechStreak = 0
            lock.unlock()
        }

        func clearBackoff() {
            lock.lock()
            backoffUntil = 0.0
            lock.unlock()
        }

        func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?, checkingWake: Bool) {
            lock.lock()
            activeRequest = request
            isCheckingWake = checkingWake
            if request == nil {
                speechStreak = 0
            }
            lock.unlock()
        }

        func currentRequest() -> SFSpeechAudioBufferRecognitionRequest? {
            lock.lock()
            defer { lock.unlock() }
            return activeRequest
        }

        func currentPeakRMS() -> Float {
            lock.lock()
            defer { lock.unlock() }
            return peakRMS
        }

        /// Processes mono RMS for adaptive noise floor, diagnostic logging, and wake onset detection.
        func evaluateRMS(_ rms: Float) -> (isSpeech: Bool, triggeredOnset: Bool, floor: Float, firstAudio: Bool) {
            lock.lock()
            defer { lock.unlock() }

            if rms > peakRMS { peakRMS = rms }
            var firstAudio = false
            if rms > 0.0 && !loggedFirstNonZeroFrame {
                loggedFirstNonZeroFrame = true
                firstAudio = true
            }

            let threshold = max(noiseFloor * 2.5, 0.004)
            let isSpeech = rms > threshold

            if !isSpeech {
                // Track quiet MacBook Air room noise floor adaptively within [0.0005, 0.015].
                let alpha: Float = rms < noiseFloor ? 0.12 : 0.02
                noiseFloor = min(max(noiseFloor * (1.0 - alpha) + rms * alpha, 0.0005), 0.015)
                speechStreak = 0
                return (false, false, noiseFloor, firstAudio)
            }

            speechStreak += 1
            if activeRequest == nil && !isCheckingWake && speechStreak >= 2 {
                if CFAbsoluteTimeGetCurrent() < backoffUntil {
                    return (true, false, noiseFloor, firstAudio)
                }
                isCheckingWake = true
                return (true, true, noiseFloor, firstAudio)
            }
            return (true, false, noiseFloor, firstAudio)
        }

        func reset() {
            lock.lock()
            activeRequest = nil
            isCheckingWake = false
            speechStreak = 0
            loggedFirstNonZeroFrame = false
            peakRMS = 0.0
            noiseFloor = 0.002
            backoffUntil = 0.0
            lock.unlock()
        }
    }

    /// Serialized cancellation flag shared safely with the background audio queue.
    private final class SessionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _isCancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _isCancelled
        }

        func cancel() {
            lock.lock()
            _isCancelled = true
            lock.unlock()
        }
    }

    private let audioEngine = AVAudioEngine()
    private let audioQueue = DispatchQueue(label: "com.bloom.audio", qos: .userInitiated)
    private let speechRecognizer: SFSpeechRecognizer? = {
        if let enIN = SFSpeechRecognizer(locale: Locale(identifier: "en-IN")) {
            return enIN
        }
        return SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer()
    }()

    private static let maxContextualStrings = 95

    private static let vocabFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".bloom_vocab.txt")

    private static let handsFreeDefaultsKey = "BLOOM_HANDS_FREE_ENABLED"
    private static let echoCancellationDefaultsKey = "BLOOM_USE_ECHO_CANCELLATION"
    private static let debugVADLogging = false

    /// Persisted toggle for hardware Acoustic Echo Cancellation (defaults to false to prevent speaker ducking and mic gain drop).
    var useEchoCancellation: Bool {
        get {
            UserDefaults.standard.bool(forKey: Self.echoCancellationDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.echoCancellationDefaultsKey)
            print("[Wake] Echo Cancellation -> \(newValue)")
        }
    }

    /// Persisted toggle for passive "Hey Bloom" hands-free wake-word detection (defaults to true).
    var isHandsFreeEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.handsFreeDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.handsFreeDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.handsFreeDefaultsKey)
            if !newValue {
                stopAllAudioEngineAndTasks()
                print("[Wake] Hands-Free disabled — AVAudioEngine released")
            }
        }
    }

    /// Mutes all passive microphone listening and releases AVAudioEngine immediately.
    var isMicMuted: Bool = false {
        didSet {
            if isMicMuted {
                stopAllAudioEngineAndTasks()
                print("[Wake] Microphone muted — AVAudioEngine released")
            }
        }
    }

    private static let builtInContextualVocab: [String] = [
        // Wake phrases
        "Hey Bloom", "Okay Bloom", "Hi Bloom", "Bloom",
        // Scroll / timing terms (helps en-IN avoid mishearing "scroll" as "school")
        "scroll", "scroll down", "scroll up", "scroll slowly", "seconds",
        // Core macOS / web apps
        "Browser", "WhatsApp", "Instagram", "TextEdit", "Notes",
        "Reminders", "Clock", "YouTube", "Finder", "VS Code",
        // Common Hinglish / messaging words
        "kya", "kar", "raha", "hai", "bhai", "kaisa", "bhej",
        "message", "yaar", "theek", "accha", "haan", "nahi", "karo", "kholo"
    ]

    private static let wakePhraseRegex: NSRegularExpression? = {
        let pattern = #"^(?:hey|hi|okay|ok)\s+(?:bloom|blume|bluum|blum)\b"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let trailingConjunctions: Set<String> = [
        "and", "then", "to", "on", "in", "for", "with", "saying", "or", "but", "at"
    ]

    init() {
        Self.ensureVocabFileExists()
        if let recognizer = speechRecognizer {
            print("[Mic] SpeechRecognizer locale=\(recognizer.locale.identifier), supportsOnDevice=\(recognizer.supportsOnDeviceRecognition)")
        } else {
            print("[Mic ERROR] No SFSpeechRecognizer available")
        }
    }

    private static func ensureVocabFileExists() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: vocabFileURL.path) else { return }
        let starter = """
        # Bloom personal speech vocabulary (~/.bloom_vocab.txt)
        # Add one name, nickname, or phrase per line — reloaded automatically on each Push-to-Talk.
        # Lines starting with # are ignored.
        # Example:
        # ContactOne
        # ContactTwo
        """
        try? starter.write(to: vocabFileURL, atomically: true, encoding: .utf8)
    }

    private static func loadPersonalVocab() -> [String] {
        ensureVocabFileExists()
        guard let contents = try? String(contentsOf: vocabFileURL, encoding: .utf8) else {
            return []
        }
        return contents
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    private static func buildContextualStrings() -> (combined: [String], personalCount: Int, appsCount: Int, tabsCount: Int, screenCount: Int) {
        let personal = loadPersonalVocab()
        let installedApps = MacExecutor.cachedInstalledAppNames()
        let tabTitles = MacExecutor.cachedOpenBrowserTabTitles()
        // When ~/.bloom_vocab.txt is populated, avoid injecting random unrelated on-screen contacts that drown it out.
        let screen = personal.isEmpty ? AccessibilityTreeManager.recentScreenLabels(limit: 10) : []
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(maxContextualStrings)
        var addedApps = 0
        var addedTabs = 0

        @discardableResult
        func appendUnique(_ item: String) -> Bool {
            guard result.count < maxContextualStrings else { return false }
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60 else { return false }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            result.append(trimmed)
            return true
        }

        // Priority: ~/.bloom_vocab.txt -> built-in apps & Hinglish -> indexed installed apps -> open browser tab titles -> limited screen labels.
        for word in personal { appendUnique(word) }
        for word in builtInContextualVocab { appendUnique(word) }
        for appName in installedApps {
            if appendUnique(appName) { addedApps += 1 }
        }
        for title in tabTitles {
            if appendUnique(title) { addedTabs += 1 }
        }
        for name in screen { appendUnique(name) }

        return (result, personal.count, addedApps, addedTabs, screen.count)
    }

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeGate: SessionGate?

    private var captureMode: CaptureMode = .idle
    private let preRollBuffer = PreRollRingBuffer()
    private let passiveBridge = PassiveAudioBridge()
    private var passiveEngineRunning = false
    private var passiveVoiceProcessingEnabled = false
    private var wakeSilenceTask: Task<Void, Never>?
    private var wakeMaxTask: Task<Void, Never>?
    private var aecWatchdogTask: Task<Void, Never>?
    private var lastWakePartialLogged: String = ""
    private var recentNonWakeTimestamps: [CFAbsoluteTime] = []
    private var passiveResumeTask: Task<Void, Never>?
    private var handsFreeSilenceTask: Task<Void, Never>?
    private var handsFreeMaxCapTask: Task<Void, Never>?
    private var handsFreeCommandPrefix: String = ""
    private var handsFreeHasCommandWord: Bool = false
    private var handsFreeSessionID: UInt64 = 0
    private var lastHandsFreeSilenceTimeout: TimeInterval = 1.5

    private var finishFallbackTask: Task<Void, Never>?
    private var trailingCaptureTask: Task<Void, Never>?
    private var unchangedFinalizeTask: Task<Void, Never>?
    private var sessionID: UInt64 = 0
    private var accumulatedTranscript: String = ""
    private var latestSegment: String = ""
    private var bestTrailingTranscript: String = ""
    private var lastPartialTimestamp: CFAbsoluteTime = 0
    private var hasDetectedSpeech: Bool = false

    private var fullTranscript: String {
        switch (accumulatedTranscript.isEmpty, latestSegment.isEmpty) {
        case (true, true): return ""
        case (true, false): return latestSegment
        case (false, true): return accumulatedTranscript
        case (false, false): return "\(accumulatedTranscript) \(latestSegment)"
        }
    }
    private var hasDispatchedTranscript: Bool = false
    private var didReceiveFinalResult: Bool = false
    private var isListeningActive: Bool = false
    private var isFinalizingPTT: Bool = false
    private var smoothedLevel: CGFloat = 0.0

    var onAudioLevel: ((CGFloat) -> Void)?
    var onSpeechDetected: (() -> Void)?
    var onWakeTriggered: (() -> Void)?
    var onWakeDismissed: (() -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onNoCommandCaptured: (() -> Void)?

    private static let allowedSingleWords: Set<String> = [
        "stop", "pause", "play", "scroll", "back", "forward", "resume",
        "mute", "unmute", "refresh", "reload", "copy", "paste", "cut",
        "undo", "redo", "hide", "fullscreen", "again", "more", "repeat",
        "louder", "quieter", "softer", "skip", "next", "pass", "cancel", "end"
    ]

    private static let chatterExactPhrases: Set<String> = [
        "achha hai", "accha hai", "acha hai", "achha", "accha", "acha",
        "theek hai", "thik hai", "theek", "thik", "sahi hai", "badiya hai",
        "kya haal hai", "kya hal hai", "kaise ho", "kaisa hai", "kaisi ho",
        "kuch nahi", "kuch nhi", "koi baat nahi", "chhod do", "rehne do",
        "haan bhai", "ha bhai", "arey yaar", "are yaar", "chalo yaar",
        "baad mein", "sun raha hai", "suno na", "han ji", "haan ji",
        "hello", "hi", "hey", "hello there", "hi there", "hey there",
        "thanks", "thank you", "thank you so much", "thanks a lot",
        "okay", "ok", "okay cool", "ok cool", "sounds good", "got it",
        "never mind", "nevermind", "sorry", "my bad", "excuse me",
        "how are you", "what's up", "whats up", "good morning",
        "good night", "good evening", "good afternoon", "bye", "goodbye",
        "see you", "hm", "hmm", "hmmm", "um", "umm", "uh", "uhh",
        "ah", "oh", "yeah", "yep", "yes", "nope", "nah", "alright",
        "nice", "cool", "great", "awesome", "wow", "really", "fine",
        "just testing", "testing", "testing testing", "one two", "one two three",
        "what", "huh", "wait", "wait a second", "hold on", "bro", "dude"
    ]

    private static let hindiChatterMarkers: Set<String> = [
        "achha", "accha", "acha", "theek", "thik", "yaar", "bhai",
        "nahi", "nhi", "kaise", "kaisa", "kaisi", "kya", "hai", "hain",
        "hoon", "hun", "tha", "thi", "the", "raha", "rahi", "baat",
        "bohot", "bahut", "matlab", "arre", "arey", "chalo", "suno",
        "haan", "ha", "kuch", "koi", "kyun", "kyu", "abhi", "phir",
        "fir", "wala", "wali", "mera", "meri", "tera", "teri", "uska",
        "iska", "badiya", "mast", "sahi", "chhod", "rehne", "dekh"
    ]

    private static let fillerWords: Set<String> = [
        "um", "umm", "uh", "uhh", "ah", "eh", "oh", "hm", "hmm", "hmmm",
        "er", "like", "yeah", "yep", "ok", "okay", "hey", "hi", "hello",
        "so", "well", "just", "bro", "dude", "man", "yaar", "bhai"
    ]

    private static let commandActionKeywords: Set<String> = [
        "open", "launch", "start", "close", "quit", "exit", "search", "google",
        "youtube", "brave", "safari", "chrome", "finder", "terminal", "notes",
        "spotify", "music", "mail", "slack", "discord", "app", "url", "website",
        "site", "click", "tap", "select", "press", "hit", "type", "write",
        "enter", "scroll", "pause", "play", "stop", "resume", "mute", "unmute",
        "volume", "louder", "quieter", "brighter", "darker", "brightness",
        "next", "previous", "prev", "new", "tab", "tabs", "window", "back",
        "forward", "refresh", "reload", "copy", "paste", "cut", "undo", "redo",
        "find", "go", "navigate", "visit", "show", "hide", "switch", "focus",
        "minimize", "maximize", "fullscreen", "screenshot", "send", "post",
        "like", "subscribe", "comment", "reply", "save", "download", "video",
        "watch", "read", "email", "message", "tweet", "share", "sleep",
        "whatsapp", "instagram", "textedit", "reminders", "clock",
        "kholo", "bhej", "bhejo", "call", "remind", "alarm", "timer",
        "skip", "pass", "cancel", "end",
        "draw", "sketch", "paint", "trace", "erase", "drag", "move",
        "hover", "highlight", "resize", "zoom", "crop", "force", "kill",
        "pen", "brush", "circle", "square", "line", "shape"
    ]

    func requestPermissions() async -> Bool {
        let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"

        let micGranted: Bool = await withCheckedContinuation { continuation in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                continuation.resume(returning: true)
            case .notDetermined where isAppBundle:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            default:
                continuation.resume(returning: false)
            }
        }

        let speechGranted: Bool = await withCheckedContinuation { continuation in
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized:
                continuation.resume(returning: true)
            case .notDetermined where isAppBundle:
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            default:
                continuation.resume(returning: false)
            }
        }

        return micGranted && speechGranted
    }

    /// Starts Freefall-style Push-to-Talk listening while Right Command / Ctrl+Space is held.
    /// Immediately preempts any passive wake-word or hands-free listening session.
    func startPushToTalk() {
        passiveResumeTask?.cancel()
        passiveResumeTask = nil
        if captureMode == .passiveVAD || captureMode == .checkingWake || captureMode == .capturingHandsFree {
            stopAllAudioEngineAndTasks()
        }
        guard !isListeningActive else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              let speechRecognizer,
              speechRecognizer.isAvailable else {
            print("[Bloom] Push-to-Talk unavailable (mic/speech unauthorized or unavailable)")
            onNoCommandCaptured?()
            return
        }

        finishFallbackTask?.cancel()
        finishFallbackTask = nil

        captureMode = .pushToTalk
        isListeningActive = true
        isFinalizingPTT = false
        accumulatedTranscript = ""
        latestSegment = ""
        bestTrailingTranscript = ""
        lastPartialTimestamp = 0
        hasDetectedSpeech = false
        hasDispatchedTranscript = false
        didReceiveFinalResult = false
        smoothedLevel = 0.0

        startRecognitionSession(with: speechRecognizer)
    }

    /// Stops mic capture 220ms after keyUp, then finalizes after 320ms of no change (max 650ms).
    func finishPushToTalk() {
        guard isListeningActive, !isFinalizingPTT else { return }
        isFinalizingPTT = true

        let currentSessionID = sessionID
        print("[Bloom] PTT keyUp -> capturing trailing 220ms audio...")

        trailingCaptureTask?.cancel()
        trailingCaptureTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled,
                  let self,
                  self.sessionID == currentSessionID,
                  self.isFinalizingPTT,
                  !self.hasDispatchedTranscript else {
                return
            }

            self.isListeningActive = false
            self.activeGate?.cancel()
            self.activeGate = nil

            let engine = self.audioEngine
            self.audioQueue.async {
                if engine.isRunning {
                    engine.stop()
                    print("[Mic] AudioEngine stopped")
                }
                engine.inputNode.removeTap(onBus: 0)
            }

            self.recognitionRequest?.endAudio()
            self.onAudioLevel?(0.0)

            if self.didReceiveFinalResult {
                self.finalizeAfterRelease(sessionID: currentSessionID)
                return
            }

            // Finalize early if transcript stays unchanged for 320ms post-release.
            self.scheduleUnchangedFinalize(sessionID: currentSessionID)

            // Hard cap fallback at 650ms.
            self.finishFallbackTask?.cancel()
            self.finishFallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { return }
                self?.finalizeAfterRelease(sessionID: currentSessionID)
            }
        }
    }

    private func scheduleUnchangedFinalize(sessionID currentSessionID: UInt64) {
        unchangedFinalizeTask?.cancel()
        unchangedFinalizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            self?.finalizeAfterRelease(sessionID: currentSessionID)
        }
    }

    /// Immediately cancels active capture, wake checking, or finalization and releases AVAudioEngine.
    func stopListening() {
        stopAllAudioEngineAndTasks()
    }

    // MARK: - Hands-Free Wake Word Engine ("Hey Bloom")

    /// Schedules passive wake-word monitoring to resume after returning to .standby.
    func schedulePassiveWakeResume(delayMs: Int = 400) {
        passiveResumeTask?.cancel()
        guard isHandsFreeEnabled && !isMicMuted else { return }
        passiveResumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
            guard !Task.isCancelled, let self else { return }
            self.startPassiveWakeMonitoring()
        }
    }

    /// Immediately pauses passive wake-word listening and releases AVAudioEngine.
    func pausePassiveWakeMonitoring() {
        passiveResumeTask?.cancel()
        passiveResumeTask = nil
        if captureMode == .passiveVAD || captureMode == .checkingWake || captureMode == .capturingHandsFree {
            stopAllAudioEngineAndTasks()
        }
    }

    /// Starts low-power passive AVAudioEngine tap with a 1.2s mono Float32 pre-roll ring buffer and adaptive VAD gate.
    func startPassiveWakeMonitoring(tryAEC: Bool? = nil) {
        guard isHandsFreeEnabled else {
            print("[Wake] Skipped passive start: handsFree=false")
            return
        }
        guard !isMicMuted else {
            print("[Wake] Skipped passive start: microphone muted")
            return
        }
        guard captureMode == .idle else {
            return
        }
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        let speechAuth = SFSpeechRecognizer.authorizationStatus()
        guard micAuth == .authorized, speechAuth == .authorized else {
            print("[Wake] Skipped passive start: permissions missing (mic=\(micAuth.rawValue), speech=\(speechAuth.rawValue))")
            return
        }
        guard let speechRecognizer, speechRecognizer.isAvailable else {
            print("[Wake] Skipped passive start: speech recognizer unavailable")
            return
        }
        print("[Wake] Passive monitoring started (handsFree=\(isHandsFreeEnabled), locale=\(speechRecognizer.locale.identifier), onDevice=\(speechRecognizer.supportsOnDeviceRecognition))")

        let shouldTryAEC = tryAEC ?? useEchoCancellation
        passiveResumeTask?.cancel()
        passiveResumeTask = nil
        aecWatchdogTask?.cancel()
        aecWatchdogTask = nil
        activeGate?.cancel()
        let gate = SessionGate()
        activeGate = gate
        captureMode = .passiveVAD
        passiveBridge.reset()
        preRollBuffer.clear()

        let engine = audioEngine
        let ring = preRollBuffer
        let bridge = passiveBridge
        audioQueue.async { [weak self] in
            guard !gate.isCancelled else { return }
            let inputNode = engine.inputNode
            inputNode.removeTap(onBus: 0)

            // Only enable hardware AEC when explicitly toggled ON (minimizes speaker ducking & disables AGC).
            var aecEnabled = false
            if shouldTryAEC {
                do {
                    try inputNode.setVoiceProcessingEnabled(true)
                    inputNode.isVoiceProcessingInputMuted = false
                    inputNode.isVoiceProcessingAGCEnabled = false
                    if #available(macOS 14.0, *) {
                        inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                                enableAdvancedDucking: false,
                                duckingLevel: .min
                            )
                    }
                    aecEnabled = true
                } catch {
                    try? inputNode.setVoiceProcessingEnabled(false)
                    aecEnabled = false
                }
            } else {
                try? inputNode.setVoiceProcessingEnabled(false)
            }

            let format = inputNode.outputFormat(forBus: 0)
            print("[Wake] Tap format: sampleRate=\(Int(format.sampleRate)) channels=\(format.channelCount) interleaved=\(format.isInterleaved) aec=\(aecEnabled)")
            guard format.sampleRate > 0, format.channelCount > 0 else {
                Task { @MainActor [weak self] in
                    guard let self, self.captureMode == .passiveVAD else { return }
                    self.captureMode = .idle
                }
                return
            }

            ring.configure(sampleRate: format.sampleRate, seconds: 1.2)

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard !gate.isCancelled else { return }
                // Always extract channel 0 into a fresh mono Float32 buffer before RMS, pre-roll, or SFSpeechRecognizer.
                guard let mono = PreRollRingBuffer.deepCopyMonoFloat32(buffer) else { return }
                let rms = Float(Self.computeRMS(buffer: mono))
                let vad = bridge.evaluateRMS(rms)

                if vad.firstAudio {
                    print("[Wake] Audio flowing (rms=\(String(format: "%.5f", rms)), floor=\(String(format: "%.5f", vad.floor)))")
                }

                if let req = bridge.currentRequest() {
                    req.append(mono)
                    if vad.isSpeech {
                        Task { @MainActor [weak self] in
                            guard let self, !gate.isCancelled else { return }
                            self.handlePassiveSpeechEnergy(rms: CGFloat(rms))
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self, !gate.isCancelled, self.captureMode == .capturingHandsFree else { return }
                            self.handleAudioLevel(CGFloat(rms))
                        }
                    }
                } else {
                    ring.appendMonoCopy(mono)
                    if vad.triggeredOnset {
                        let onsetRMS = rms
                        let onsetFloor = vad.floor
                        Task { @MainActor [weak self] in
                            guard let self, !gate.isCancelled, self.captureMode == .passiveVAD else { return }
                            self.beginWakeRecognitionCheck(with: speechRecognizer, onsetRMS: onsetRMS, onsetFloor: onsetFloor)
                        }
                    }
                }
            }

            engine.prepare()
            guard !gate.isCancelled else {
                inputNode.removeTap(onBus: 0)
                return
            }

            do {
                try engine.start()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.passiveEngineRunning = true
                    self.passiveVoiceProcessingEnabled = aecEnabled
                    print("[Wake] Passive VAD started (AEC=\(aecEnabled), preRoll=1.2s, onDevice=\(speechRecognizer.supportsOnDeviceRecognition))")
                    if aecEnabled {
                        // Self-heal watchdog: if 3s elapse with strictly 0.0 peak RMS, restart without VoiceProcessing.
                        self.aecWatchdogTask?.cancel()
                        self.aecWatchdogTask = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(3.0))
                            guard !Task.isCancelled,
                                  let self,
                                  self.captureMode == .passiveVAD || self.captureMode == .checkingWake,
                                  self.passiveVoiceProcessingEnabled else { return }
                            if self.passiveBridge.currentPeakRMS() == 0.0 {
                                print("[Wake] AEC produced silent stream -> fell back to AEC=false")
                                self.stopAllAudioEngineAndTasks()
                                self.startPassiveWakeMonitoring(tryAEC: false)
                            }
                        }
                    }
                }
            } catch {
                print("[Wake ERROR] Passive AudioEngine start failed: \(error.localizedDescription)")
                inputNode.removeTap(onBus: 0)
                try? inputNode.setVoiceProcessingEnabled(false)
                Task { @MainActor [weak self] in
                    guard let self, self.captureMode == .passiveVAD else { return }
                    self.captureMode = .idle
                }
            }
        }
    }

    private func beginWakeRecognitionCheck(with recognizer: SFSpeechRecognizer, onsetRMS: Float, onsetFloor: Float) {
        guard captureMode == .passiveVAD, isHandsFreeEnabled, !isMicMuted else { return }
        captureMode = .checkingWake
        handsFreeSessionID &+= 1
        let currentHFID = handsFreeSessionID
        handsFreeCommandPrefix = ""
        handsFreeHasCommandWord = false
        lastWakePartialLogged = ""
        accumulatedTranscript = ""
        latestSegment = ""
        bestTrailingTranscript = ""
        lastPartialTimestamp = 0

        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let wakeStrings = ["Hey Bloom", "Hi Bloom", "Okay Bloom", "OK Bloom", "Bloom"]
        let vocab = Self.buildContextualStrings()
        var merged = wakeStrings
        for s in vocab.combined where !merged.contains(s) {
            merged.append(s)
        }
        request.contextualStrings = merged

        // Replay 1.2s mono Float32 pre-roll buffer immediately so "Hey Bloom" is never clipped.
        let preRoll = preRollBuffer.drain()
        for buf in preRoll {
            request.append(buf)
        }
        if Self.debugVADLogging {
            print("[Wake] VAD speech onset (rms=\(String(format: "%.5f", onsetRMS)), floor=\(String(format: "%.5f", onsetFloor))) -> starting wake STT (replayed \(preRoll.count) pre-roll buffers)")
        }
        self.recognitionRequest = request
        passiveBridge.setRequest(request, checkingWake: true)

        // Strict silent gateway: at most 1.8s window to hear the wake phrase before tearing down STT.
        scheduleWakeSilenceReturn(hfID: currentHFID, seconds: 1.8)
        wakeMaxTask?.cancel()
        wakeMaxTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled, let self, self.handsFreeSessionID == currentHFID, self.captureMode == .checkingWake else { return }
            self.recordNonWakeAndReturnToPassiveVAD(reason: "1.8s wake gate cutoff")
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorCode = (error as NSError?)?.code
            let errorMessage = error?.localizedDescription

            Task { @MainActor [weak self] in
                guard let self, self.handsFreeSessionID == currentHFID else { return }
                guard self.captureMode == .checkingWake || self.captureMode == .capturingHandsFree else { return }

                if let text {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        if self.captureMode == .checkingWake {
                            // Never log passive pre-wake transcripts.
                            if let match = Self.extractCommandAfterWakePhrase(trimmed) {
                                print("[Wake] Partial matched wake phrase -> .hearingVoice")
                                self.recentNonWakeTimestamps.removeAll()
                                self.passiveBridge.clearBackoff()
                                self.onWakePhraseDetected(initialRemainder: match.remainder, hfID: currentHFID)
                            } else {
                                let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace }).count
                                if wordCount >= 4 {
                                    self.recordNonWakeAndReturnToPassiveVAD(reason: "4-word wake gate cutoff")
                                    return
                                }
                            }
                        } else if self.captureMode == .capturingHandsFree {
                            let remainder = Self.extractCommandAfterWakePhrase(trimmed)?.remainder
                                ?? Self.stripLeadingGreetingPrefix(trimmed)
                            self.updateHandsFreeCommandTranscript(remainder, hfID: currentHFID)
                        }
                    }
                }

                if isFinal {
                    if self.captureMode == .capturingHandsFree {
                        if self.handsFreeHasCommandWord {
                            self.finalizeHandsFreeCommand(hfID: currentHFID, reason: "final result")
                        } else {
                            self.dismissHandsFreeWake(hfID: currentHFID)
                        }
                    } else if self.captureMode == .checkingWake {
                        self.recordNonWakeAndReturnToPassiveVAD(reason: "no wake phrase (final)")
                    }
                } else if let errorMessage {
                    if errorCode == 1110 || errorCode == 203 || errorCode == 216 || errorCode == 301 {
                        if self.captureMode == .checkingWake {
                            print("[Wake] Task recycled cleanly (code=\(errorCode ?? -1))")
                            self.returnToPassiveVAD(reason: "task recycled")
                        }
                        return
                    }
                    if self.captureMode == .capturingHandsFree {
                        print("[Wake] STT error: \(errorMessage)")
                        if self.handsFreeHasCommandWord {
                            self.finalizeHandsFreeCommand(hfID: currentHFID, reason: "stream ended")
                        } else {
                            self.dismissHandsFreeWake(hfID: currentHFID)
                        }
                    } else {
                        self.returnToPassiveVAD(reason: "recognition ended")
                    }
                }
            }
        }
    }

    private func recordNonWakeAndReturnToPassiveVAD(reason: String) {
        let now = CFAbsoluteTimeGetCurrent()
        recentNonWakeTimestamps.append(now)
        recentNonWakeTimestamps = recentNonWakeTimestamps.filter { now - $0 <= 5.0 }
        if recentNonWakeTimestamps.count >= 2 {
            recentNonWakeTimestamps.removeAll()
            passiveBridge.setBackoff(seconds: 2.5)
        }
        returnToPassiveVAD(reason: reason)
    }

    private func onWakePhraseDetected(initialRemainder: String, hfID: UInt64) {
        guard captureMode == .checkingWake, handsFreeSessionID == hfID else { return }
        captureMode = .capturingHandsFree
        wakeSilenceTask?.cancel()
        wakeSilenceTask = nil
        wakeMaxTask?.cancel()
        wakeMaxTask = nil
        aecWatchdogTask?.cancel()
        aecWatchdogTask = nil

        // Subtle low-volume wake chime.
        if let sound = NSSound(named: "Tink") {
            sound.volume = 0.25
            sound.play()
        }

        print("[Wake] Triggered (\"Hey Bloom\") → capturing command...")
        onWakeTriggered?()

        // Hard 25-second safety cap per hands-free utterance.
        handsFreeMaxCapTask?.cancel()
        handsFreeMaxCapTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25.0))
            guard !Task.isCancelled, let self, self.handsFreeSessionID == hfID, self.captureMode == .capturingHandsFree else { return }
            if self.handsFreeHasCommandWord {
                self.finalizeHandsFreeCommand(hfID: hfID, reason: "25s safety cap")
            } else {
                self.dismissHandsFreeWake(hfID: hfID)
            }
        }

        let cleaned = initialRemainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            updateHandsFreeCommandTranscript(cleaned, hfID: hfID)
        } else {
            // Two-part pattern: wait up to 5.0 seconds for the first command word.
            handsFreeSilenceTask?.cancel()
            handsFreeSilenceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5.0))
                guard !Task.isCancelled, let self, self.handsFreeSessionID == hfID, self.captureMode == .capturingHandsFree, !self.handsFreeHasCommandWord else { return }
                self.dismissHandsFreeWake(hfID: hfID)
            }
        }
    }

    private func updateHandsFreeCommandTranscript(_ commandText: String, hfID: UInt64) {
        let cleaned = Self.stripLeadingWakePunctuation(commandText)
        guard !cleaned.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let pause = lastPartialTimestamp > 0 ? (now - lastPartialTimestamp) : 0
        lastPartialTimestamp = now

        if !latestSegment.isEmpty && Self.isNewSpeechSegment(previous: latestSegment, current: cleaned, pauseSeconds: pause) {
            accumulatedTranscript = accumulatedTranscript.isEmpty
                ? latestSegment
                : Self.joinSegmentsCleanly(accumulatedTranscript, latestSegment)
        }
        latestSegment = cleaned
        if fullTranscript.count >= bestTrailingTranscript.count {
            bestTrailingTranscript = fullTranscript
        }
        handsFreeHasCommandWord = true
        resetHandsFreeSilenceTimer(hfID: hfID)
    }

    private func handlePassiveSpeechEnergy(rms: CGFloat) {
        if captureMode == .checkingWake {
            // Do not keep extending the strict 1.8s passive wake check window.
            return
        } else if captureMode == .capturingHandsFree {
            handleAudioLevel(rms)
            if handsFreeHasCommandWord {
                resetHandsFreeSilenceTimer(hfID: handsFreeSessionID)
            }
        }
    }

    private func scheduleWakeSilenceReturn(hfID: UInt64, seconds: TimeInterval) {
        wakeSilenceTask?.cancel()
        let ms = Int(seconds * 1000.0)
        wakeSilenceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, self.handsFreeSessionID == hfID, self.captureMode == .checkingWake else { return }
            self.returnToPassiveVAD(reason: "3.5s silence")
        }
    }

    private func resetHandsFreeSilenceTimer(hfID: UInt64) {
        let current = fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastWord = current.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .last(where: { !$0.isEmpty }) ?? ""
        let waitSeconds: TimeInterval = Self.trailingConjunctions.contains(lastWord) ? 2.6 : 1.5
        lastHandsFreeSilenceTimeout = waitSeconds

        handsFreeSilenceTask?.cancel()
        let ms = Int((waitSeconds * 1000.0).rounded())
        handsFreeSilenceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, self.handsFreeSessionID == hfID, self.captureMode == .capturingHandsFree else { return }
            self.finalizeHandsFreeCommand(hfID: hfID, reason: String(format: "%.1fs", waitSeconds))
        }
    }

    private func finalizeHandsFreeCommand(hfID: UInt64, reason: String) {
        guard handsFreeSessionID == hfID, captureMode == .capturingHandsFree else { return }
        let currentFull = fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let bestTrailing = bestTrailingTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = Self.isStrictWordPrefixTruncation(shorter: currentFull, longer: bestTrailing) ? bestTrailing : currentFull
        let transcript = Self.stripLeadingWakePunctuation(chosen)

        // Keep AVAudioEngine running in silent passive wake-word standby so "Hey Bloom" can barge in while .working.
        returnToPassiveVAD(reason: "command dispatched")

        guard !transcript.isEmpty else {
            onWakeDismissed?()
            return
        }

        if Self.isNonCommandChatter(transcript, isPostWake: true) {
            print("[Wake] Ignored non-command chatter: \"\(transcript)\"")
            onWakeDismissed?()
            return
        }

        print("[Wake] Silence auto-stop (\(reason)) → finalized: \"\(transcript)\"")
        onFinalTranscript?(transcript)
    }

    private func dismissHandsFreeWake(hfID: UInt64) {
        guard handsFreeSessionID == hfID, captureMode == .capturingHandsFree else { return }
        if let sound = NSSound(named: "Pop") {
            sound.volume = 0.12
            sound.play()
        }
        print("[Wake] Dismissed (no command spoken within 5.0s)")
        returnToPassiveVAD(reason: "5.0s command timeout")
        onWakeDismissed?()
    }

    private func returnToPassiveVAD(reason: String) {
        wakeSilenceTask?.cancel()
        wakeSilenceTask = nil
        wakeMaxTask?.cancel()
        wakeMaxTask = nil
        aecWatchdogTask?.cancel()
        aecWatchdogTask = nil
        handsFreeSilenceTask?.cancel()
        handsFreeSilenceTask = nil
        handsFreeMaxCapTask?.cancel()
        handsFreeMaxCapTask = nil
        handsFreeHasCommandWord = false
        accumulatedTranscript = ""
        latestSegment = ""
        bestTrailingTranscript = ""
        lastPartialTimestamp = 0

        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        passiveBridge.setRequest(nil, checkingWake: false)
        onAudioLevel?(0.0)

        if isHandsFreeEnabled && !isMicMuted && passiveEngineRunning {
            captureMode = .passiveVAD
        } else {
            stopAllAudioEngineAndTasks()
        }
    }

    private func stopAllAudioEngineAndTasks() {
        isListeningActive = false
        isFinalizingPTT = false
        captureMode = .idle
        sessionID &+= 1
        handsFreeSessionID &+= 1
        handsFreeHasCommandWord = false

        activeGate?.cancel()
        activeGate = nil
        passiveBridge.reset()
        preRollBuffer.clear()

        wakeSilenceTask?.cancel()
        wakeSilenceTask = nil
        wakeMaxTask?.cancel()
        wakeMaxTask = nil
        aecWatchdogTask?.cancel()
        aecWatchdogTask = nil
        handsFreeSilenceTask?.cancel()
        handsFreeSilenceTask = nil
        handsFreeMaxCapTask?.cancel()
        handsFreeMaxCapTask = nil
        trailingCaptureTask?.cancel()
        trailingCaptureTask = nil
        unchangedFinalizeTask?.cancel()
        unchangedFinalizeTask = nil
        finishFallbackTask?.cancel()
        finishFallbackTask = nil

        let wasVoiceProcessing = passiveVoiceProcessingEnabled
        passiveEngineRunning = false
        passiveVoiceProcessingEnabled = false
        let engine = audioEngine
        audioQueue.async {
            if engine.isRunning {
                engine.stop()
                print("[Mic] AudioEngine stopped")
            }
            engine.inputNode.removeTap(onBus: 0)
            if wasVoiceProcessing {
                try? engine.inputNode.setVoiceProcessingEnabled(false)
            }
        }

        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        accumulatedTranscript = ""
        latestSegment = ""
        bestTrailingTranscript = ""
        lastPartialTimestamp = 0
        hasDetectedSpeech = false
        smoothedLevel = 0.0
        onAudioLevel?(0.0)
    }

    /// Strictly matches a 2-word wake phrase at the start of the passive window:
    /// "hey/hi/okay/ok bloom" (or tight en-IN phonetic twin "blume"). Never matches bare "bloom" or mid-sentence text.
    static func extractCommandAfterWakePhrase(_ transcript: String) -> (matched: String, remainder: String)? {
        guard let regex = wakePhraseRegex else { return nil }
        let cleaned = stripLeadingWakePunctuation(transcript)
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, options: [], range: range),
              match.range.location == 0,
              let swiftRange = Range(match.range, in: cleaned) else {
            return nil
        }
        let matched = String(cleaned[swiftRange])
        let rawRemainder = String(cleaned[swiftRange.upperBound...])
        return (matched, stripLeadingWakePunctuation(rawRemainder))
    }

    private static let leadingGreetingPrefixRegex = try? NSRegularExpression(
        pattern: #"^(?:hey|hi|okay|ok)\s+[a-z]+\b[\s,.;:!?-—]*"#,
        options: [.caseInsensitive]
    )

    /// Once wake has triggered, strips any revised 2-word greeting prefix (e.g. "Hey bro ...") so it never leaks into LocalBrain.
    private static func stripLeadingGreetingPrefix(_ text: String) -> String {
        let cleaned = stripLeadingWakePunctuation(text)
        guard let regex = leadingGreetingPrefixRegex else { return cleaned }
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        if let match = regex.firstMatch(in: cleaned, options: [], range: range),
           match.range.location == 0,
           let swiftRange = Range(match.range, in: cleaned) {
            return stripLeadingWakePunctuation(String(cleaned[swiftRange.upperBound...]))
        }
        return cleaned
    }

    private static func stripLeadingWakePunctuation(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.;:!?-—")))
    }

    private func startRecognitionSession(with recognizer: SFSpeechRecognizer) {
        activeGate?.cancel()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        sessionID &+= 1
        let currentSessionID = sessionID
        let gate = SessionGate()
        activeGate = gate

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = false
        let supportsOnDevice = recognizer.supportsOnDeviceRecognition
        if supportsOnDevice {
            request.requiresOnDeviceRecognition = true
        }
        let wakeStrings = ["Hey Bloom", "Hi Bloom", "Okay Bloom", "OK Bloom", "Bloom"]
        let vocab = Self.buildContextualStrings()
        var merged = wakeStrings
        for s in vocab.combined where !merged.contains(s) {
            merged.append(s)
        }
        request.contextualStrings = merged
        MacExecutor.refreshOpenBrowserTabTitles()
        print("[Mic] Session locale=\(recognizer.locale.identifier), onDevice=\(supportsOnDevice), contextualStrings=\(vocab.combined.count) (personal=\(vocab.personalCount), apps=\(vocab.appsCount), tabs=\(vocab.tabsCount), screen=\(vocab.screenCount), core=\(Self.builtInContextualVocab.count))")
        self.recognitionRequest = request

        let engine = audioEngine
        audioQueue.async { [weak self] in
            guard !gate.isCancelled else { return }

            let inputNode = engine.inputNode
            inputNode.removeTap(onBus: 0)
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == currentSessionID else { return }
                    self.stopListening()
                    self.onNoCommandCaptured?()
                }
                return
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self, request] buffer, _ in
                guard !gate.isCancelled else { return }
                request.append(buffer)
                let rms = Self.computeRMS(buffer: buffer)
                Task { @MainActor [weak self] in
                    guard let self, self.isListeningActive, self.sessionID == currentSessionID else { return }
                    self.handleAudioLevel(rms)
                }
            }

            engine.prepare()
            guard !gate.isCancelled else {
                inputNode.removeTap(onBus: 0)
                return
            }

            do {
                try engine.start()
                print("[Mic] AudioEngine started (onDevice: \(recognizer.supportsOnDeviceRecognition))")
            } catch {
                print("[Bloom] AudioEngine start failed: \(error.localizedDescription)")
                inputNode.removeTap(onBus: 0)
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == currentSessionID else { return }
                    self.stopListening()
                    self.onNoCommandCaptured?()
                }
            }
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorMessage = error?.localizedDescription
            let errorCode = (error as NSError?)?.code

            Task { @MainActor [weak self] in
                guard let self,
                      (self.isListeningActive || self.isFinalizingPTT),
                      self.sessionID == currentSessionID,
                      !self.hasDispatchedTranscript else {
                    return
                }

                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let now = CFAbsoluteTimeGetCurrent()
                    let pauseSinceLast = self.lastPartialTimestamp > 0 ? (now - self.lastPartialTimestamp) : 0
                    self.lastPartialTimestamp = now

                    if trimmed != self.latestSegment {
                        // Only guard against a strict word-prefix truncation (e.g. "open that" vs earlier "open that video")
                        // so a cleaner final revision (like "dry mode" vs earlier garbled "dragon mode") always wins.
                        if self.isFinalizingPTT && !self.bestTrailingTranscript.isEmpty {
                            let candidateFull = self.accumulatedTranscript.isEmpty
                                ? trimmed
                                : "\(self.accumulatedTranscript) \(trimmed)"
                            if Self.isStrictWordPrefixTruncation(shorter: candidateFull, longer: self.bestTrailingTranscript) {
                                print("[Mic] Kept untruncated trailing hypothesis: \"\(self.bestTrailingTranscript)\" (ignored truncated \"\(candidateFull)\")")
                                if self.isFinalizingPTT && !self.isListeningActive {
                                    self.scheduleUnchangedFinalize(sessionID: currentSessionID)
                                }
                                if isFinal {
                                    self.didReceiveFinalResult = true
                                    self.finalizeAfterRelease(sessionID: currentSessionID)
                                }
                                return
                            }
                        }

                        if !self.isFinalizingPTT && Self.isNewSpeechSegment(previous: self.latestSegment, current: trimmed, pauseSeconds: pauseSinceLast) {
                            let prev = self.latestSegment
                            if self.accumulatedTranscript.isEmpty {
                                self.accumulatedTranscript = prev
                            } else if !self.accumulatedTranscript.lowercased().hasSuffix(prev.lowercased()) {
                                self.accumulatedTranscript = Self.joinSegmentsCleanly(self.accumulatedTranscript, prev)
                            }
                            self.latestSegment = trimmed
                            print("[Mic] Preserved segment -> \"\(self.fullTranscript)\"")
                        } else {
                            self.latestSegment = trimmed
                            print("[Mic] Heard: \"\(self.fullTranscript)\"")
                        }

                        if self.fullTranscript.count >= self.bestTrailingTranscript.count {
                            self.bestTrailingTranscript = self.fullTranscript
                        }

                        if !self.hasDetectedSpeech {
                            self.hasDetectedSpeech = true
                            self.onSpeechDetected?()
                        }
                        if self.isFinalizingPTT && !self.isListeningActive {
                            self.scheduleUnchangedFinalize(sessionID: currentSessionID)
                        }
                    }
                }

                if isFinal {
                    self.didReceiveFinalResult = true
                    if self.isFinalizingPTT {
                        self.finalizeAfterRelease(sessionID: currentSessionID)
                    }
                } else if let errorMessage {
                    if errorCode == 216 || errorCode == 301 {
                        return
                    }
                    print("[Bloom] PTT speech ended (\(errorCode ?? -1)): \(errorMessage)")
                    if self.isFinalizingPTT {
                        self.finalizeAfterRelease(sessionID: currentSessionID)
                    }
                }
            }
        }
    }

    private func handleAudioLevel(_ rms: CGFloat) {
        guard isListeningActive || captureMode == .capturingHandsFree else { return }
        let normalized = min(max((rms - 0.004) / 0.10, 0.0), 1.0)
        smoothedLevel = smoothedLevel * 0.65 + normalized * 0.35
        onAudioLevel?(smoothedLevel)
    }

    private func finalizeAfterRelease(sessionID expectedSessionID: UInt64) {
        guard sessionID == expectedSessionID,
              isFinalizingPTT,
              !hasDispatchedTranscript else {
            return
        }

        let currentFull = fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let bestTrailing = bestTrailingTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcript = Self.isStrictWordPrefixTruncation(shorter: currentFull, longer: bestTrailing)
            ? bestTrailing
            : currentFull
        hasDispatchedTranscript = true
        stopListening()

        guard !transcript.isEmpty else {
            print("[Mic] PTT released with no speech captured")
            onNoCommandCaptured?()
            return
        }

        if Self.isNonCommandChatter(transcript) {
            print("[Mic] Ignored non-command chatter: \"\(transcript)\"")
            onNoCommandCaptured?()
            return
        }

        print("[Bloom] PTT finalized command: \"\(transcript)\"")
        onFinalTranscript?(transcript)
    }

    /// Returns true when the finalized transcript looks like casual Hindi/English chatter or noise.
    /// When `isPostWake` is true ("Hey Bloom" has explicitly triggered), only drop empty transcripts
    /// or obvious 1–2 word filler fragments — never drop full multi-word requests.
    static func isNonCommandChatter(_ transcript: String, isPostWake: Bool = false) -> Bool {
        let stripped = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()

        if stripped.isEmpty {
            return true
        }

        // Normalize internal punctuation and spacing for matching.
        let cleanedWords = stripped
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .filter { !$0.isEmpty }

        if cleanedWords.isEmpty {
            return true
        }

        let normalizedPhrase = cleanedWords.joined(separator: " ")

        if isPostWake {
            // Pure filler words (e.g., "um", "uh okay", "um yeah ok").
            if cleanedWords.allSatisfy({ fillerWords.contains($0) }) {
                return true
            }
            // Drop obvious 1–2 word filler/chatter fragments only; keep all multi-word requests.
            if cleanedWords.count <= 2 {
                if chatterExactPhrases.contains(normalizedPhrase) {
                    return true
                }
                if cleanedWords.count < 2 {
                    return !allowedSingleWords.contains(cleanedWords[0])
                }
            }
            return false
        }

        if chatterExactPhrases.contains(normalizedPhrase) {
            return true
        }

        // Single stray word unless it is an explicit instant command.
        if cleanedWords.count < 2 {
            return !allowedSingleWords.contains(cleanedWords[0])
        }

        // Pure filler words (e.g., "um yeah ok hey").
        if cleanedWords.allSatisfy({ fillerWords.contains($0) }) {
            return true
        }

        let hasActionKeyword = cleanedWords.contains(where: { commandActionKeywords.contains($0) })

        // Devanagari script without any explicit command verb is treated as casual conversation.
        let hasDevanagari = transcript.unicodeScalars.contains { scalar in
            (0x0900...0x097F).contains(scalar.value)
        }
        if hasDevanagari && !hasActionKeyword {
            return true
        }

        // Casual Hinglish / Hindi phrases (e.g., "achha hai", "theek hai yaar", "kya haal hai").
        let hasHindiMarker = cleanedWords.contains(where: { hindiChatterMarkers.contains($0) })
        if hasHindiMarker && !hasActionKeyword {
            return true
        }

        return false
    }

    /// Returns true strictly when `shorter` is a whole-word prefix truncation of `longer`
    /// (e.g. "open that" vs "open that video"), never when words differ ("dry mode" vs "dragon mode").
    private static func isStrictWordPrefixTruncation(shorter: String, longer: String) -> Bool {
        let sWords = shorter.lowercased().split(whereSeparator: { $0.isWhitespace })
        let lWords = longer.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !sWords.isEmpty, lWords.count > sWords.count else { return false }
        return Array(lWords.prefix(sWords.count)) == sWords
    }

    /// Joins two transcript segments on clean word boundaries without gluing partial fragments.
    private static func joinSegmentsCleanly(_ base: String, _ addition: String) -> String {
        let lhs = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        let lhsWords = lhs.split(whereSeparator: { $0.isWhitespace })
        let rhsWords = rhs.split(whereSeparator: { $0.isWhitespace })
        if let lastWord = lhsWords.last?.lowercased(),
           let firstWord = rhsWords.first?.lowercased(),
           lastWord.count < firstWord.count,
           firstWord.hasPrefix(lastWord) {
            // Avoid stitching a partial word fragment onto the start of the completed word.
            return (lhsWords.dropLast().map(String.init) + rhsWords.map(String.init)).joined(separator: " ")
        }
        return "\(lhs) \(rhs)"
    }

    /// Detects when SFSpeechRecognizer genuinely restarts formattedString after a real pause.
    private static func isNewSpeechSegment(previous: String, current: String, pauseSeconds: CFAbsoluteTime) -> Bool {
        guard !previous.isEmpty, !current.isEmpty else { return false }
        // Only lock in a prior segment after a real speech pause.
        guard pauseSeconds >= 0.45 else { return false }

        let prevLower = previous.lowercased()
        let curLower = current.lowercased()
        if curLower.hasPrefix(prevLower) || prevLower.hasPrefix(curLower) {
            return false
        }

        let prevWords = prevLower.split(whereSeparator: { $0.isWhitespace })
        let curWords = curLower.split(whereSeparator: { $0.isWhitespace })
        guard prevWords.count >= 2, !curWords.isEmpty else { return false }

        // Compute how much of the previous word prefix survived in the new hypothesis.
        var commonPrefixWords = 0
        let limit = min(prevWords.count, curWords.count)
        for i in 0..<limit {
            if prevWords[i] == curWords[i] {
                commonPrefixWords += 1
            } else {
                break
            }
        }

        let retainedRatio = Double(commonPrefixWords) / Double(prevWords.count)
        // Lock in only when the new hypothesis drops more than 40% of the previous prefix.
        return retainedRatio < 0.60
    }

    nonisolated private static func computeRMS(buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        var sumSquares: Float = 0
        for i in 0..<frameCount {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        return CGFloat(sqrt(sumSquares / Float(frameCount)))
    }
}
