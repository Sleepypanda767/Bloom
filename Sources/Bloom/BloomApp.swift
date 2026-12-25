import AppKit
import UserNotifications

@main
@MainActor
final class BloomAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let stateModel = BloomStateModel()
    private var hudWindow: HUDWindow?
    private var controlWindow: BloomControlWindow?
    private var aiCursorWindow: AICursorWindow?
    private var guideOverlayWindow: GuideOverlayWindow?
    private var hotkeyManager: HotkeyManager?
    private var voiceManager: VoiceManager?
    private var macExecutor: MacExecutor?
    private var geminiBrain: GeminiBrain?

    private var statusItem: NSStatusItem?
    private var listenNowItem: NSMenuItem?
    private var handsFreeItem: NSMenuItem?
    private var echoCancelItem: NSMenuItem?
    private var muteMicItem: NSMenuItem?
    private var toggleWakeItem: NSMenuItem?
    private var accessibilityItem: NSMenuItem?
    private var openControlItem: NSMenuItem?
    private var confirmCloseQuitItem: NSMenuItem?
    private var apiKeyItem: NSMenuItem?
    private var modeItems: [ExecutionMode: NSMenuItem] = [:]
    private var dynamicTimerItems: [NSMenuItem] = []

    private var activeTask: Task<Void, Never>?
    private var commandGeneration: UInt64 = 0
    private var activeTaskID: UInt64 = 0
    private var activeTaskQueue: [PlannedTask] = []
    private var isQueueCancelled = false
    private var didBargeInDuringWorking = false
    private var bingeSession: BingeWatchSession?

    private static let bargeInStopPhrases: Set<String> = [
        "stop", "stop it", "stop that", "cancel", "never mind", "nevermind",
        "abort", "halt", "ruk", "ruko", "stop scrolling", "stop watching"
    ]
    private var isProcessingCommand = false
    private var isManualListening = false
    private var pendingConfirmation: CheckedContinuation<(allowed: Bool, reason: String), Never>?
    private var confirmationTimeoutTask: Task<Void, Never>?
    private var stateWatchdogTask: Task<Void, Never>?
    private var confirmationGeneration: UInt64 = 0
    private var previousAppBeforeConfirm: NSRunningApplication?
    private static let confirmationTimeoutSeconds: TimeInterval = 30.0

    static func main() {
        let app = NSApplication.shared
        let delegate = BloomAppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setbuf(stdout, nil)
        setupMainMenu()
        NSApp.setActivationPolicy(.accessory)
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
        TimerManager.shared.onTimersChanged = { [weak self] remaining, _ in
            self?.updateMenuBarTimer(remaining)
        }
        TimerManager.shared.onBanner = { [weak self] msg, dur in
            self?.stateModel.showBanner(msg, duration: dur)
        }
        let axGranted = HotkeyManager.isAccessibilityGranted()
        let cfg = ModelConfig.shared
        let activeKeySet: Bool = {
            if cfg.routingProfile == .fullyLocal { return false }
            if let p = cfg.cloudProvider { return KeychainStore.hasKey(for: p.rawValue) }
            return false
        }()
        print("[Bloom] App launched (initial state: \(stateModel.state), mode: \(stateModel.executionMode.displayName), profile: \(cfg.routingProfile.rawValue))")
        print("[Bloom] Diagnostics -> Accessibility: \(axGranted), Cloud Key set: \(activeKeySet)")
        if cfg.routingProfile != .fullAPIMCP {
            print("[Bloom] Local backend -> baseURL=\(cfg.baseURL), model=\(cfg.model ?? "auto"), auth=\(cfg.localAPIKey != nil ? "set" : "none")")
        }
        // Silent check only — never call AXIsProcessTrustedWithOptions(prompt: true) on launch.

        stateModel.onConfirmAllow = { [weak self] in
            self?.resolveConfirmation(allowed: true, reason: "user allowed (clicked Allow)")
        }
        stateModel.onConfirmCancel = { [weak self] in
            self?.resolveConfirmation(allowed: false, reason: "user denied (clicked Cancel)")
        }

        let hud = HUDWindow(stateModel: stateModel)
        hud.onWindowClosed = { [weak self] in
            self?.resolveConfirmation(allowed: false, reason: "window closed")
        }
        hud.updateVisibility(for: stateModel.state)
        self.hudWindow = hud

        let cursorWindow = AICursorWindow()
        self.aiCursorWindow = cursorWindow

        let guideOverlay = GuideOverlayWindow()
        self.guideOverlayWindow = guideOverlay

        let executor = MacExecutor(
            cursorWindow: cursorWindow,
            guideOverlay: guideOverlay,
            stateModel: stateModel
        )
        executor.onCursorDrivingChanged = { [weak self] active in
            self?.hotkeyManager?.isCursorDriving = active
        }
        executor.onBingeSessionChanged = { [weak self] session in
            self?.bingeSession = session
        }
        executor.onBingeSessionEnded = { [weak self] message in
            guard let self else { return }
            self.bingeSession = nil
            self.stateModel.setPersistentBanner(nil)
            self.stateModel.showBanner(message, duration: 3.0)
            if !self.isProcessingCommand && !self.stateModel.state.isSleeping && !self.stateModel.state.isConfirming {
                self.setState(.standby)
                print("[BingeWatch] Session ended -> .standby (\(message))")
            }
        }
        executor.onConfirmLastTabClose = { [weak self] prompt in
            guard let self else { return false }
            let result = await self.requestConfirmation(prompt: prompt)
            return result.allowed
        }
        executor.onRequestDryRunConfirm = { [weak self] payload in
            guard let self else { return false }
            let result = await self.requestConfirmation(prompt: payload, isDryRun: true)
            return result.allowed
        }
        self.macExecutor = executor

        let brain = GeminiBrain(executor: executor, stateModel: stateModel)
        brain.onRequestConfirmation = { [weak self] prompt in
            guard let self else { return (false, "window closed (delegate unavailable)") }
            return await self.requestConfirmation(prompt: prompt)
        }
        self.geminiBrain = brain

        AutomationStore.shared.isBusy = { [weak self] in
            guard let self else { return false }
            return self.stateModel.state.isHearingVoice
                || self.stateModel.state.isWorking
                || self.stateModel.state.isConfirming
                || self.isProcessingCommand
                || (self.macExecutor?.isBingeWatchActive ?? false)
        }
        AutomationStore.shared.onTriggerAutomation = { [weak self] entry in
            guard let self else { return }
            self.stateModel.showBanner("Automation: \(entry.name)", duration: 2.5)
            self.handleFinalTranscript(entry.prompt)
        }
        AutomationStore.shared.start()

        let voice = VoiceManager()
        stateModel.activationMode = voice.isHandsFreeEnabled ? .handsFree : .pushToTalk
        voice.onAudioLevel = { [weak self] level in
            self?.stateModel.audioLevel = level
        }
        voice.onSpeechDetected = { [weak self] in
            guard let self, !self.stateModel.state.isWorking, !self.stateModel.state.isConfirming else { return }
            self.setState(.hearingVoice)
        }
        voice.onWakeTriggered = { [weak self] in
            guard let self, !self.stateModel.state.isSleeping, !self.stateModel.state.isConfirming else { return }
            if self.stateModel.state.isWorking || self.isProcessingCommand || (self.macExecutor?.isBingeWatchActive ?? false) {
                print("[Wake] Barge-in during .working -> cancelling active task and listening")
                self.didBargeInDuringWorking = true
                self.cancelActiveExecution()
            } else {
                self.didBargeInDuringWorking = false
            }
            self.geminiBrain?.prefetchContext()
            self.setState(.hearingVoice)
        }
        voice.onWakeDismissed = { [weak self] in
            guard let self else { return }
            self.didBargeInDuringWorking = false
            guard !self.isProcessingCommand, !self.stateModel.state.isSleeping, !self.stateModel.state.isConfirming else { return }
            self.stateModel.audioLevel = 0.0
            self.setState((self.macExecutor?.isBingeWatchActive ?? false) ? .working : .standby)
        }
        voice.onFinalTranscript = { [weak self] transcript in
            self?.handleFinalTranscript(transcript)
        }
        voice.onNoCommandCaptured = { [weak self] in
            guard let self, !self.isProcessingCommand else { return }
            self.isManualListening = false
            self.stateModel.audioLevel = 0.0
            if !self.stateModel.state.isSleeping && !self.stateModel.state.isConfirming {
                self.setState((self.macExecutor?.isBingeWatchActive ?? false) ? .working : .standby)
            }
        }
        self.voiceManager = voice

        let hotkeys = HotkeyManager(
            onPushToTalkStart: { [weak self] in
                self?.beginPushToTalk()
            },
            onPushToTalkEnd: { [weak self] in
                self?.endPushToTalk()
            },
            onPushToTalkCancel: { [weak self] in
                self?.cancelPushToTalk()
            },
            onToggleWake: { [weak self] in
                self?.toggleWake()
            },
            onEscape: { [weak self] in
                self?.handleEscape()
            },
            onConfirmReturn: { [weak self] in
                self?.resolveConfirmation(allowed: true, reason: "user allowed (pressed Return)")
            },
            onConfirmCancel: { [weak self] in
                self?.resolveConfirmation(allowed: false, reason: "user denied (pressed Esc)")
            },
            onHumanTakeover: { [weak self] in
                self?.handleHumanTakeover()
            }
        )
        hotkeys.start()
        self.hotkeyManager = hotkeys

        setupStatusItem()

        let control = BloomControlWindow(stateModel: stateModel)
        control.model.onAccessibilityGrantedLive = { [weak self] in
            guard let self else { return }
            print("[Hotkey] Live Accessibility grant detected -> installing CGEventTap")
            self.hotkeyManager?.stop()
            self.hotkeyManager?.start()
        }
        control.model.onActivationModeChanged = { [weak self] mode in
            self?.applyActivationMode(mode)
        }
        control.model.onEnterTryStep = { [weak self] in
            guard let self else { return }
            self.controlWindow?.model.refreshPermissionsSilently()
            if self.stateModel.activationMode == .handsFree,
               let voice = self.voiceManager,
               !voice.isMicMuted && self.stateModel.state.isStandby,
               self.controlWindow?.model.micGranted == true && self.controlWindow?.model.speechGranted == true {
                voice.startPassiveWakeMonitoring()
            }
        }
        control.model.onFinishOnboarding = { [weak self] in
            guard let self else { return }
            self.controlWindow?.model.refreshPermissionsSilently()
            self.applyActivationMode(self.stateModel.activationMode)
        }
        control.model.onRunExamplePrompt = { [weak self] prompt in
            guard let self else { return }
            self.controlWindow?.model.finishOnboarding()
            self.controlWindow?.hideToMenuBar()
            self.handleFinalTranscript(prompt)
        }
        self.controlWindow = control

        if control.model.needsMoveToApps || !control.model.hasCompletedOnboarding {
            control.showAndFocus()
        }

        Task { [weak self] in
            guard let self else { return }
            let granted = control.model.hasCompletedOnboarding ? await voice.requestPermissions() : (control.model.micGranted && control.model.speechGranted)
            await executor.refreshInstalledAppsIndex()
            print("[Bloom] Permissions checked -> mic+speech granted: \(granted) (Push-to-Talk ready: hold Ctrl+Space or Right Command)")
            if control.model.hasCompletedOnboarding && granted && voice.isHandsFreeEnabled && !voice.isMicMuted && self.stateModel.state.isStandby {
                voice.startPassiveWakeMonitoring()
            }
            if ModelConfig.shared.routingProfile == .fullAPIMCP {
                await MCPManager.shared.connectEnabledServersIfNeeded()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPendingConfirmation(reason: "window closed (app terminating)")
        macExecutor?.stopBingeWatch()
        bingeSession = nil
        activeTask?.cancel()
        voiceManager?.stopListening()
        hotkeyManager?.stop()
        guideOverlayWindow?.hide()
        ScheduleTool.shared.cancelAllTimers()
        SystemControlTool.shared.shutdown()
        CaptureClipboardTool.shared.shutdown()
        AutomationStore.shared.shutdown()
        LocalModelManager.shared.stopManagedServer()
        MCPManager.shared.disconnectAll()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Bloom", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - State Helper

    /// Cooperatively cancels active tasks, planner queues, timed scrolls, draw_path, and binge-watch loops.
    private func cancelActiveExecution() {
        commandGeneration &+= 1
        activeTaskID &+= 1
        isQueueCancelled = true
        activeTaskQueue = []
        activeTask?.cancel()
        activeTask = nil
        macExecutor?.cancelActiveExecution()
        bingeSession = nil
        isProcessingCommand = false
        hotkeyManager?.isCursorDriving = false
        stateModel.setPersistentBanner(nil)
        aiCursorWindow?.hide()
    }

    private func setState(_ newState: AgentState) {
        stateModel.state = newState
        hotkeyManager?.isWorking = newState.isWorking
        hotkeyManager?.isConfirming = newState.isConfirming
        hudWindow?.updateVisibility(for: newState)

        // Keep passive "Hey Bloom" wake-word gateway alive during .working so hands-free barge-in works seamlessly.
        stateWatchdogTask?.cancel()
        stateWatchdogTask = nil

        switch newState {
        case .sleeping:
            voiceManager?.pausePassiveWakeMonitoring()
        case .standby:
            if !isProcessingCommand && !(macExecutor?.isBingeWatchActive ?? false) {
                voiceManager?.schedulePassiveWakeResume(delayMs: 400)
                AutomationStore.shared.flushPendingIfIdle()
            }
        case .hearingVoice:
            stateWatchdogTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                guard !Task.isCancelled, let self, self.stateModel.state.isHearingVoice else { return }
                self.isManualListening = false
                self.voiceManager?.stopListening()
                self.stateModel.audioLevel = 0.0
                print("[Watchdog] Recovered from stuck state -> .standby")
                self.setState(self.stateModel.activationMode == .handsFree ? .standby : .sleeping)
            }
        case .working:
            stateWatchdogTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled, let self, self.stateModel.state.isWorking else { return }
                self.cancelActiveExecution()
                self.voiceManager?.stopListening()
                self.stateModel.audioLevel = 0.0
                print("[Watchdog] Recovered from stuck state -> .standby")
                self.setState(self.stateModel.activationMode == .handsFree ? .standby : .sleeping)
            }
        case .confirming:
            break
        }
    }

    // MARK: - SafetyGate Confirmation

    private func requestConfirmation(prompt: String, isDryRun: Bool = false) async -> (allowed: Bool, reason: String) {
        cancelPendingConfirmation(reason: "replaced by new confirmation")
        confirmationGeneration &+= 1
        let gen = confirmationGeneration

        let currentFront = NSWorkspace.shared.frontmostApplication
        if currentFront?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousAppBeforeConfirm = currentFront
        }

        return await withCheckedContinuation { continuation in
            self.pendingConfirmation = continuation
            self.stateModel.isDryRunConfirmation = isDryRun
            self.setState(.confirming(prompt))
            print("[\(isDryRun ? "DryRun" : "SafetyGate")] HUD elevated to .statusBar (non-activating, timeout: \(Int(Self.confirmationTimeoutSeconds))s)")

            self.confirmationTimeoutTask?.cancel()
            self.confirmationTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.confirmationTimeoutSeconds))
                guard !Task.isCancelled, let self, self.confirmationGeneration == gen else { return }
                self.resolveConfirmation(allowed: false, reason: "timeout (\(Int(Self.confirmationTimeoutSeconds))s elapsed)")
            }
        }
    }

    private func resolveConfirmation(allowed: Bool, reason: String) {
        guard let continuation = pendingConfirmation else { return }
        pendingConfirmation = nil
        confirmationTimeoutTask?.cancel()
        confirmationTimeoutTask = nil
        stateModel.isDryRunConfirmation = false

        let appToRestore = previousAppBeforeConfirm
        previousAppBeforeConfirm = nil
        setState((allowed || isProcessingCommand) ? .working : .standby)
        if allowed, let appToRestore {
            appToRestore.activate(options: [])
        }
        continuation.resume(returning: (allowed, reason))
    }

    private func cancelPendingConfirmation(reason: String = "window closed / interrupted") {
        guard let continuation = pendingConfirmation else { return }
        pendingConfirmation = nil
        confirmationTimeoutTask?.cancel()
        confirmationTimeoutTask = nil
        stateModel.isDryRunConfirmation = false
        let appToRestore = previousAppBeforeConfirm
        previousAppBeforeConfirm = nil
        hudWindow?.setInteractive(false)
        hotkeyManager?.isConfirming = false
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier,
           let appToRestore {
            appToRestore.activate(options: [])
        }
        continuation.resume(returning: (false, reason))
    }

    // MARK: - Menu Bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "camera.macro", accessibilityDescription: "Bloom")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Bloom"
        }

        let menu = NSMenu()
        menu.delegate = self

        let listenItem = NSMenuItem(
            title: "Listen Now",
            action: #selector(handleListenNow),
            keyEquivalent: ""
        )
        listenItem.target = self
        menu.addItem(listenItem)
        self.listenNowItem = listenItem

        let controlItem = NSMenuItem(
            title: "Open Bloom Control…",
            action: #selector(handleOpenControl),
            keyEquivalent: ","
        )
        controlItem.keyEquivalentModifierMask = [.command]
        controlItem.target = self
        menu.addItem(controlItem)
        self.openControlItem = controlItem

        menu.addItem(.separator())

        let wakeItem = NSMenuItem(
            title: "Toggle Standby / Sleep",
            action: #selector(handleToggleWake),
            keyEquivalent: ""
        )
        wakeItem.target = self
        menu.addItem(wakeItem)
        self.toggleWakeItem = wakeItem

        let hfItem = NSMenuItem(
            title: "Hands-Free (\"Hey Bloom\")",
            action: #selector(handleToggleHandsFree),
            keyEquivalent: ""
        )
        hfItem.target = self
        menu.addItem(hfItem)
        self.handsFreeItem = hfItem

        let aecItem = NSMenuItem(
            title: "Echo Cancellation (May Lower Volume)",
            action: #selector(handleToggleEchoCancellation),
            keyEquivalent: ""
        )
        aecItem.target = self
        menu.addItem(aecItem)
        self.echoCancelItem = aecItem

        let muteItem = NSMenuItem(
            title: "Mute Microphone",
            action: #selector(handleToggleMuteMic),
            keyEquivalent: "M"
        )
        muteItem.keyEquivalentModifierMask = [.command, .shift]
        muteItem.target = self
        menu.addItem(muteItem)
        self.muteMicItem = muteItem

        let modeMenuItem = NSMenuItem(title: "Execution Mode", action: nil, keyEquivalent: "")
        let modeSubmenu = NSMenu()
        for mode in ExecutionMode.allCases {
            let mItem = NSMenuItem(
                title: mode.displayName,
                action: #selector(handleSelectMode(_:)),
                keyEquivalent: ""
            )
            mItem.target = self
            mItem.representedObject = mode.rawValue
            modeSubmenu.addItem(mItem)
            modeItems[mode] = mItem
        }
        modeMenuItem.submenu = modeSubmenu
        menu.addItem(modeMenuItem)

        let glideItem = NSMenuItem(
            title: "Test AI Cursor Glide",
            action: #selector(handleTestCursorGlide),
            keyEquivalent: ""
        )
        glideItem.target = self
        menu.addItem(glideItem)

        let confirmItem = NSMenuItem(
            title: "Confirm Tab/Window Close & Quit",
            action: #selector(handleToggleConfirmCloseQuit),
            keyEquivalent: ""
        )
        confirmItem.target = self
        menu.addItem(confirmItem)
        self.confirmCloseQuitItem = confirmItem

        menu.addItem(.separator())

        let apiItem = NSMenuItem(
            title: "Set API Key…",
            action: #selector(handleSetAPIKey),
            keyEquivalent: ""
        )
        apiItem.target = self
        menu.addItem(apiItem)
        self.apiKeyItem = apiItem

        let axItem = NSMenuItem(
            title: "Accessibility Permission Status",
            action: #selector(handleAccessibilityStatus),
            keyEquivalent: ""
        )
        axItem.target = self
        menu.addItem(axItem)
        self.accessibilityItem = axItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        listenNowItem?.title = isManualListening
            ? "Stop Listening (Send)"
            : "Listen Now"
        listenNowItem?.state = isManualListening ? .on : .off

        toggleWakeItem?.title = stateModel.state.isSleeping
            ? "Wake Bloom (Standby)"
            : "Sleep Bloom"

        handsFreeItem?.state = (voiceManager?.isHandsFreeEnabled ?? false) ? .on : .off
        echoCancelItem?.state = (voiceManager?.useEchoCancellation ?? false) ? .on : .off
        muteMicItem?.state = (voiceManager?.isMicMuted ?? false) ? .on : .off

        for (mode, mItem) in modeItems {
            mItem.state = (mode == stateModel.executionMode) ? .on : .off
        }

        let cfg = ModelConfig.shared
        let hasKey: Bool = {
            if cfg.routingProfile == .fullyLocal { return false }
            if let p = cfg.cloudProvider { return KeychainStore.hasKey(for: p.rawValue) }
            return false
        }()
        apiKeyItem?.title = hasKey ? "API & MCP… (Key Saved)" : "API & MCP…"

        let granted = HotkeyManager.isAccessibilityGranted()
        accessibilityItem?.title = granted
            ? "Accessibility Permission Status: Granted"
            : "Accessibility Permission Status: Not Granted"
        confirmCloseQuitItem?.state = SafetyGate.confirmCloseAndQuit ? .on : .off

        rebuildTimerMenuItems(in: menu)
    }

    private func updateMenuBarTimer(_ remaining: String?) {
        guard let item = statusItem, let button = item.button else { return }
        if let remaining, !remaining.isEmpty {
            let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            button.attributedTitle = NSAttributedString(string: " \(remaining)", attributes: attrs)
            item.length = NSStatusItem.variableLength
        } else {
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            item.length = NSStatusItem.squareLength
        }
    }

    private func rebuildTimerMenuItems(in menu: NSMenu) {
        for old in dynamicTimerItems {
            menu.removeItem(old)
        }
        dynamicTimerItems.removeAll()

        let timers = TimerManager.shared.activeTimers
        guard !timers.isEmpty else { return }

        var insertIdx = 1
        let sepTop = NSMenuItem.separator()
        menu.insertItem(sepTop, at: insertIdx)
        dynamicTimerItems.append(sepTop)
        insertIdx += 1

        let header = NSMenuItem(title: "Active Timers", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.insertItem(header, at: insertIdx)
        dynamicTimerItems.append(header)
        insertIdx += 1

        for timer in timers {
            let row = NSMenuItem(
                title: "⏱ \(timer.label) — \(timer.remainingFormatted)   (Cancel)",
                action: #selector(handleCancelTimer(_:)),
                keyEquivalent: ""
            )
            row.target = self
            row.representedObject = timer.id
            menu.insertItem(row, at: insertIdx)
            dynamicTimerItems.append(row)
            insertIdx += 1
        }
    }

    @objc private func handleCancelTimer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        _ = TimerManager.shared.cancelTimer(id: id)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Actions

    @objc private func handleOpenControl() {
        controlWindow?.showAndFocus()
    }

    @objc private func handleListenNow() {
        if isManualListening {
            isManualListening = false
            endPushToTalk()
        } else {
            isManualListening = true
            beginPushToTalk()
        }
    }

    @objc private func handleSelectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ExecutionMode(rawValue: raw) else {
            return
        }
        stateModel.executionMode = mode
        stateModel.showBanner("Mode: \(mode.displayName)")
        print("[Bloom] Execution mode changed -> \(mode.displayName)")
    }

    @objc private func handleToggleWake() {
        toggleWake()
    }

    private func applyActivationMode(_ mode: VoiceActivationMode) {
        guard let voiceManager else { return }
        let enableHandsFree = (mode == .handsFree)
        stateModel.activationMode = mode
        voiceManager.isHandsFreeEnabled = enableHandsFree
        if enableHandsFree {
            stateModel.showBanner("Hands-Free: On")
            if stateModel.state.isStandby && !voiceManager.isMicMuted && !isProcessingCommand {
                voiceManager.startPassiveWakeMonitoring()
            }
        } else {
            voiceManager.pausePassiveWakeMonitoring()
            if !isProcessingCommand && !stateModel.state.isHearingVoice && !stateModel.state.isWorking {
                hudWindow?.updateVisibility(for: .standby)
            }
            stateModel.showBanner("Push-to-Talk only")
        }
        print("[Bloom] Activation mode -> \(mode.displayName)")
    }

    @objc private func handleToggleHandsFree() {
        let next: VoiceActivationMode = (stateModel.activationMode == .handsFree) ? .pushToTalk : .handsFree
        applyActivationMode(next)
    }

    @objc private func handleToggleEchoCancellation() {
        guard let voiceManager else { return }
        voiceManager.useEchoCancellation.toggle()
        let enabled = voiceManager.useEchoCancellation
        stateModel.showBanner("Echo Cancellation: \(enabled ? "On" : "Off")")
        // Cleanly restart passive tap so the new audio processing setting takes effect immediately.
        voiceManager.pausePassiveWakeMonitoring()
        if stateModel.state.isStandby && voiceManager.isHandsFreeEnabled && !voiceManager.isMicMuted && !isProcessingCommand {
            voiceManager.startPassiveWakeMonitoring()
        }
        print("[Bloom] Echo Cancellation -> \(enabled)")
    }

    @objc private func handleToggleMuteMic() {
        guard let voiceManager else { return }
        voiceManager.isMicMuted.toggle()
        stateModel.isMicMuted = voiceManager.isMicMuted
        if voiceManager.isMicMuted {
            stateModel.showBanner("Mic muted")
        } else {
            stateModel.showBanner("Mic unmuted")
            if stateModel.state.isStandby && voiceManager.isHandsFreeEnabled && !isProcessingCommand {
                voiceManager.startPassiveWakeMonitoring()
            }
        }
        print("[Bloom] Mic muted -> \(voiceManager.isMicMuted)")
    }

    @objc private func handleTestCursorGlide() {
        runCursorGlideDemo()
    }

    @objc private func handleSetAPIKey() {
        controlWindow?.model.showOnboarding = false
        controlWindow?.model.selectedTab = .apiMCP
        controlWindow?.showAndFocus()
    }

    @objc private func handleToggleConfirmCloseQuit() {
        SafetyGate.confirmCloseAndQuit.toggle()
        print("[Bloom] Confirm Tab/Window Close & Quit -> \(SafetyGate.confirmCloseAndQuit)")
    }

    @objc private func handleAccessibilityStatus() {
        if !HotkeyManager.isAccessibilityGranted() {
            HotkeyManager.promptAccessibilityIfNeeded()
        }
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - State Transitions

    private func beginPushToTalk() {
        cancelPendingConfirmation()
        // Keep an active BingeWatchSession alive while the user speaks (enables live "skip this one").
        if !(bingeSession?.isActive ?? false) {
            cancelActiveExecution()
        }
        aiCursorWindow?.hide()
        guideOverlayWindow?.hide()
        stateModel.audioLevel = 0.0
        setState(.hearingVoice)
        print("[Bloom] PTT keyDown -> .hearingVoice")

        // Prefetch AX tree + browser URL context while the user speaks (~150-300ms latency savings).
        geminiBrain?.prefetchContext()
        voiceManager?.startPushToTalk()
    }

    private func endPushToTalk() {
        isManualListening = false
        voiceManager?.finishPushToTalk()
    }

    private func cancelPushToTalk() {
        isManualListening = false
        voiceManager?.stopListening()
        stateModel.audioLevel = 0.0
        if !stateModel.state.isSleeping && !isProcessingCommand {
            setState((macExecutor?.isBingeWatchActive ?? false) ? .working : .standby)
        }
        print("[Bloom] PTT canceled (another key pressed)")
    }

    private func toggleWake() {
        if stateModel.state.isSleeping {
            enterStandby()
        } else {
            enterSleeping()
        }
        print("[Bloom] Command toggle -> \(stateModel.state)")
    }

    private func enterSleeping() {
        cancelPendingConfirmation()
        cancelActiveExecution()
        isManualListening = false
        voiceManager?.stopListening()
        guideOverlayWindow?.hide()
        stateModel.audioLevel = 0.0
        setState(.sleeping)
    }

    private func enterStandby() {
        cancelPendingConfirmation()
        cancelActiveExecution()
        isManualListening = false
        stateModel.audioLevel = 0.0
        setState(.standby)
    }

    private func handleHumanTakeover() {
        cancelPendingConfirmation()
        cancelActiveExecution()
        isManualListening = false
        voiceManager?.stopListening()
        guideOverlayWindow?.hide()
        stateModel.audioLevel = 0.0
        setState(.standby)
        stateModel.showBanner("Stopped by user")
        print("[Bloom] Human takeover -> .standby")
    }

    private func handleEscape() {
        cancelPendingConfirmation()
        cancelActiveExecution()
        isManualListening = false
        voiceManager?.stopListening()
        guideOverlayWindow?.hide()
        AnswerOverlayPanel.shared.close()
        stateModel.audioLevel = 0.0

        switch stateModel.state {
        case .sleeping:
            break
        case .standby:
            enterSleeping()
        case .hearingVoice, .working, .confirming:
            if stateModel.activationMode == .handsFree {
                enterStandby()
            } else {
                enterSleeping()
            }
            stateModel.showBanner("Stopped by user")
        }
        print("[Bloom] Escape pressed -> \(stateModel.state)")
    }

    private static let bingeSkipIntents: Set<String> = [
        "skip", "skip this", "skip this one", "next", "next one",
        "next short", "next reel", "next tiktok", "next video", "pass"
    ]

    private static let bingeStopIntents: Set<String> = [
        "stop", "stop me", "stop it", "stop this", "stop watching", "stop scrolling",
        "cancel", "end", "quit watching", "never mind"
    ]

    private static let bingeStopPhraseRegex = try? NSRegularExpression(
        pattern: #"\b(?:stop|cancel|end\s+this|stop\s+watching|stop\s+scrolling|quit\s+watching|never\s+mind)\b"#,
        options: [.caseInsensitive]
    )

    private static func isBingeStopIntent(_ cleaned: String) -> Bool {
        if bingeStopIntents.contains(cleaned) { return true }
        let words = cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= 7 else { return false }
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        return bingeStopPhraseRegex?.firstMatch(in: cleaned, options: [], range: range) != nil
    }

    private static let bingeExplicitCommandVerbs: Set<String> = [
        "open", "close", "search", "message", "send", "dm", "set", "create",
        "scroll", "watch", "play", "pause", "skip", "next", "stop", "cancel"
    ]

    private static func normalizeBingeInterrupt(_ transcript: String) -> String {
        transcript
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
            .replacingOccurrences(
                of: #"^(?:(?:(?:hey|hi|okay|ok)\s+)?bloom[\s,]+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?(?:just\s+)?"#,
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(of: #"\s+please$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private func handleFinalTranscript(_ transcript: String) {
        // Intercept live voice commands while an autonomous BingeWatchSession is running (0 LLM calls).
        if let binge = bingeSession, binge.isActive {
            let cleaned = Self.normalizeBingeInterrupt(transcript)
            if Self.bingeSkipIntents.contains(cleaned) {
                isManualListening = false
                stateModel.audioLevel = 0.0
                setState(.working)
                print("[BingeWatch] Live skip requested: \"\(transcript)\"")
                binge.skipCurrent()
                return
            }
            if Self.isBingeStopIntent(cleaned) {
                isManualListening = false
                stateModel.audioLevel = 0.0
                print("[BingeWatch] Live stop requested: \"\(transcript)\"")
                macExecutor?.stopBingeWatch(notifyEnded: false)
                bingeSession = nil
                enterStandby()
                stateModel.showBanner("Stopped")
                return
            }
            let cleanedWords = cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            if cleanedWords.count <= 4 && !cleanedWords.contains(where: { Self.bingeExplicitCommandVerbs.contains($0) }) {
                isManualListening = false
                stateModel.audioLevel = 0.0
                setState(.working)
                print("[BingeWatch] Ignored stray chatter: \"\(transcript)\"")
                return
            }
            // Any other command cancels binge-watching first, then executes normally.
            print("[BingeWatch] Stopping active session for new command: \"\(transcript)\"")
            macExecutor?.stopBingeWatch(notifyEnded: false)
            bingeSession = nil
        }

        guard let geminiBrain else { return }

        // Handle stop/cancel phrases spoken immediately after a hands-free barge-in with 0 LLM calls.
        let wasBargeIn = didBargeInDuringWorking
        didBargeInDuringWorking = false
        let normalizedForStop = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        if wasBargeIn && Self.bargeInStopPhrases.contains(normalizedForStop) {
            isManualListening = false
            stateModel.audioLevel = 0.0
            setState(.standby)
            stateModel.showBanner("Stopped")
            print("[Wake] Barge-in stop confirmed -> .standby")
            return
        }

        if isProcessingCommand {
            cancelActiveExecution()
        }

        // Support inline mode switching inside compound commands (e.g. "switch to guide mode, open YouTube and show me...").
        var effectiveTranscript = transcript
        if let inline = FastCommandParser.extractInlineModeSwitch(from: transcript) {
            stateModel.executionMode = inline.mode
            stateModel.showBanner("Mode: \(inline.mode.displayName)")
            print("[Mode] Switched inline -> .\(inline.mode.rawValue) (remainder: \"\(inline.remainder)\")")
            effectiveTranscript = inline.remainder
        }

        isManualListening = false
        isQueueCancelled = false
        activeTaskQueue = []
        activeTask?.cancel()
        commandGeneration &+= 1
        let myGeneration = commandGeneration
        activeTaskID &+= 1
        let taskID = activeTaskID
        isProcessingCommand = true
        stateModel.audioLevel = 0.0
        setState(.working)
        print("[Bloom] Processing command -> .working")

        let runner = Task { [weak self] in
            guard let self else { return }
            defer {
                // Only clean up and return to .standby if we were NOT preempted by a barge-in or newer command.
                if myGeneration == self.commandGeneration && self.activeTaskID == taskID {
                    self.isProcessingCommand = false
                    self.activeTaskQueue = []
                    if self.macExecutor?.isBingeWatchActive ?? false {
                        // Keep Bloom visibly active while Ctrl+Space / "Hey Bloom" stays free for live interrupts.
                        self.setState(.working)
                        print("[Bloom] Command launched binge session -> keeping .working")
                    } else if !self.stateModel.state.isSleeping && !self.stateModel.state.isHearingVoice {
                        self.stateModel.setPersistentBanner(nil)
                        self.enterStandby()
                        print("[Bloom] Command finished -> .standby")
                    }
                }
            }

            if TaskPlanner.mightBeMultiTask(effectiveTranscript) {
                self.stateModel.setPersistentBanner("Planning tasks...")
                let plannedSteps = await TaskPlanner.planTasks(from: effectiveTranscript)
                if Task.isCancelled || self.isQueueCancelled {
                    self.stateModel.setPersistentBanner(nil)
                    return
                }

                if plannedSteps.count > 1 {
                    self.activeTaskQueue = plannedSteps.enumerated().map { idx, text in
                        PlannedTask(id: idx + 1, text: text, status: .pending)
                    }
                    print("[TaskQueue] Planned \(plannedSteps.count) tasks: \(plannedSteps)")

                    var doneCount = 0
                    var skippedCount = 0
                    var failedCount = 0

                    for index in self.activeTaskQueue.indices {
                        if Task.isCancelled || self.isQueueCancelled {
                            print("[TaskQueue] Cancelled at step \(index + 1)/\(plannedSteps.count)")
                            self.stateModel.setPersistentBanner(nil)
                            return
                        }

                        let stepText = self.activeTaskQueue[index].text
                        self.activeTaskQueue[index].status = .running
                        self.setState(.working)
                        let banner = TaskPlanner.formatCompactBanner(index: index + 1, total: plannedSteps.count, stepText: stepText)
                        self.stateModel.setPersistentBanner(banner)
                        print("[TaskQueue] Start \(index + 1)/\(plannedSteps.count): \"\(stepText)\"")

                        do {
                            // Pass the full original voice transcript so chained commands pass Voice-Intent Locking cleanly.
                            try await geminiBrain.processCommand(stepText, originalVoiceTranscript: transcript)
                            if Task.isCancelled || self.isQueueCancelled {
                                print("[TaskQueue] Cancelled at step \(index + 1)/\(plannedSteps.count)")
                                self.stateModel.setPersistentBanner(nil)
                                return
                            }
                            switch geminiBrain.lastCommandOutcome {
                            case .done:
                                self.activeTaskQueue[index].status = .done
                                doneCount += 1
                                print("[TaskQueue] Done \(index + 1)/\(plannedSteps.count)")
                            case .skipped:
                                self.activeTaskQueue[index].status = .skipped
                                skippedCount += 1
                                print("[TaskQueue] Skipped \(index + 1)/\(plannedSteps.count) (SafetyGate cancelled)")
                            case .failed:
                                self.activeTaskQueue[index].status = .failed
                                failedCount += 1
                                print("[TaskQueue] Failed \(index + 1)/\(plannedSteps.count)")
                            }
                        } catch {
                            self.activeTaskQueue[index].status = .failed
                            failedCount += 1
                            print("[TaskQueue] Error on \(index + 1)/\(plannedSteps.count): \(error)")
                        }

                        if index + 1 < self.activeTaskQueue.count {
                            try? await Task.sleep(for: .milliseconds(450))
                        }
                    }

                    let total = plannedSteps.count
                    var extras: [String] = []
                    if skippedCount > 0 { extras.append("\(skippedCount) skipped") }
                    if failedCount > 0 { extras.append("\(failedCount) failed") }
                    let summary = extras.isEmpty
                        ? "Done: \(doneCount)/\(total) tasks"
                        : "Done: \(doneCount)/\(total) (\(extras.joined(separator: ", ")))"
                    print("[TaskQueue] \(summary)")
                    if !(self.macExecutor?.isBingeWatchActive ?? false) {
                        self.stateModel.setPersistentBanner(nil)
                    }
                    self.stateModel.showBanner(summary, duration: 3.0)
                    return
                }

                // Only 1 planned task — clear planner banner and execute normally.
                self.stateModel.setPersistentBanner(nil)
            }

            do {
                try await geminiBrain.processCommand(effectiveTranscript, originalVoiceTranscript: transcript)
            } catch {
                print("[Bloom Error] \(error)")
                self.stateModel.showBanner("Command error")
            }
        }
        activeTask = runner
    }

    private func runCursorGlideDemo() {
        guard let cursorWindow = aiCursorWindow,
              let screen = NSScreen.main ?? NSScreen.screens.first else {
            return
        }

        cancelPendingConfirmation()
        activeTask?.cancel()
        activeTaskID &+= 1
        let taskID = activeTaskID
        voiceManager?.stopListening()
        stateModel.audioLevel = 0.0
        setState(.working)

        let visible = screen.visibleFrame
        let waypoints: [CGPoint] = [
            CGPoint(x: visible.minX + visible.width * 0.25, y: visible.minY + visible.height * 0.65),
            CGPoint(x: visible.minX + visible.width * 0.68, y: visible.minY + visible.height * 0.52),
            CGPoint(x: visible.minX + visible.width * 0.48, y: visible.minY + visible.height * 0.28)
        ]

        activeTask = Task { [weak self] in
            guard let self else { return }
            for point in waypoints {
                if Task.isCancelled { return }
                await cursorWindow.glide(to: point, label: "", duration: 0.75)
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(300))
            }

            guard !Task.isCancelled, self.activeTaskID == taskID else { return }
            cursorWindow.hide()
            if !self.stateModel.state.isSleeping {
                self.enterStandby()
            }
        }
    }
}
