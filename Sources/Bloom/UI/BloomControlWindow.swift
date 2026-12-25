import AppKit
import ApplicationServices
import AVFoundation
import Observation
import Speech
import SwiftUI

enum EngineLocalMode: String, CaseIterable, Identifiable {
    case useExisting
    case download

    var id: String { rawValue }
    var title: String {
        switch self {
        case .useExisting: return "Use Existing"
        case .download: return "Download"
        }
    }
}

enum ControlSidebarTab: String, CaseIterable, Identifiable {
    case overview, automations, history, engine, apiMCP, access
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "Overview"
        case .automations: return "Automations"
        case .history: return "History"
        case .engine: return "Engine"
        case .apiMCP: return "API & MCP"
        case .access: return "Access"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .automations: return "bolt.badge.clock"
        case .history: return "clock.arrow.circlepath"
        case .engine: return "cpu"
        case .apiMCP: return "key"
        case .access: return "hand.raised"
        }
    }
}

@MainActor
@Observable
final class BloomControlModel {
    private static let onboardingKey = "BLOOM_HAS_COMPLETED_ONBOARDING"

    var showOnboarding: Bool
    var onboardingStep: Int = 0
    var tryStepEnteredAt: Date? = nil
    var historyFilter: HistoryFilter = .all
    var expandedHistoryID: UUID? = nil
    var selectedTab: ControlSidebarTab = .overview

    var routingProfile: RoutingProfile
    var engineLocalMode: EngineLocalMode = .useExisting
    var showStep2DownloadPicker: Bool = false
    var localServerURLInput: String = ModelConfig.defaultBaseURL
    var selectedLocalServerModel: String? = nil
    var localServerStatusMessage: String? = nil
    var localServerStatusOK: Bool? = nil
    var selectedProvider: CloudProvider?
    var cloudModel: String
    var cloudBaseURL: String
    var apiKeyInput: String = ""
    var hasSavedKey: Bool = false
    var testMessage: String? = nil
    var testOK: Bool? = nil
    var moveErrorMessage: String? = nil

    var mcpServers: [MCPServerEntry] = []
    var newMCPName: String = ""
    var newMCPCommand: String = ""

    var axGranted: Bool = false
    var micGranted: Bool = false
    var speechGranted: Bool = false
    var screenRecordingGranted: Bool = false
    var needsMoveToApps: Bool = false

    // Dedicated per-control hover / reveal objects (CLT-safe, no shared bleed)
    let reveal = RBRevealModel()
    let localCardHover = RBHoverState()
    let hybridCardHover = RBHoverState()
    let cloudCardHover = RBHoverState()
    let pttCardHover = RBHoverState()
    let hfCardHover = RBHoverState()
    let overviewCardHover = RBHoverState()
    let engineCloudCardHover = RBHoverState()
    let engineCloudBtnHover = RBHoverState()
    let moveBtnHover = RBHoverState()
    let primaryContinueHover = RBHoverState()
    let primaryFinishHover = RBHoverState()
    let dl8BHover = RBHoverState()
    let dl4BHover = RBHoverState()
    let dlRowHover = RBHoverState()
    let saveKeyHover = RBHoverState()
    let model8BHover = RBHoverState()
    let model4BHover = RBHoverState()
    let setupWizardHover = RBHoverState()
    let viewAllHover = RBHoverState()

    let modelManager = LocalModelManager.shared
    let mcpManager = MCPManager.shared
    let stateModel: BloomStateModel
    var onAccessibilityGrantedLive: (() -> Void)?
    var onActivationModeChanged: ((VoiceActivationMode) -> Void)?
    var onEnterTryStep: (() -> Void)?
    var onFinishOnboarding: (() -> Void)?
    var onRunExamplePrompt: ((String) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?
    private var testGeneration: UInt64 = 0

    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: Self.onboardingKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.onboardingKey) }
    }

    init(stateModel: BloomStateModel) {
        self.stateModel = stateModel
        let cfg = ModelConfig.shared
        self.routingProfile = cfg.routingProfile
        self.localServerURLInput = cfg.baseURL
        self.selectedLocalServerModel = cfg.model
        self.selectedProvider = cfg.cloudProvider
        self.cloudModel = cfg.cloudModel
        self.cloudBaseURL = cfg.cloudBaseURL
        self.hasSavedKey = cfg.cloudProvider.map { ModelConfig.hasCloudAPIKey(for: $0) } ?? false
        self.mcpServers = ModelConfig.loadMCPServers()
        self.showOnboarding = !UserDefaults.standard.bool(forKey: Self.onboardingKey)
        self.needsMoveToApps = Self.detectNeedsMove()
        refreshPermissionsSilently()
        syncDefaultEngineLocalMode()
    }

    var hasExistingLocalModel: Bool {
        if modelManager.detectedRuntimeURL != nil { return true }
        if let p = ModelConfig.shared.localModelFilePath, FileManager.default.fileExists(atPath: p) { return true }
        return !modelManager.discoveredLocalGGUFs.isEmpty
    }

    func syncDefaultEngineLocalMode() {
        engineLocalMode = hasExistingLocalModel ? .useExisting : .download
    }

    func applyLocalServerSettings() {
        let trimmed = localServerURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let parsed = URL(string: normalized),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host?.isEmpty == false else {
            localServerStatusMessage = "Invalid URL"
            localServerStatusOK = false
            return
        }

        localServerURLInput = normalized
        NSApp.keyWindow?.makeFirstResponder(nil)
        localServerStatusMessage = "Testing…"
        localServerStatusOK = nil

        modelManager.applyLocalServer(baseURL: normalized, model: selectedLocalServerModel)
        Task { [weak self] in
            guard let self else { return }
            await self.modelManager.detectLocalRuntime()
            if self.modelManager.detectedRuntimeURL == normalized {
                self.localServerStatusMessage = "Saved · Connected"
                self.localServerStatusOK = true
            } else {
                self.localServerStatusMessage = "Saved · Server unreachable"
                self.localServerStatusOK = false
            }
        }
    }

    func chooseLocalGGUFPanel() {
        let panel = NSOpenPanel()
        panel.title = "Select Local GGUF Model"
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, url.pathExtension.lowercased() == "gguf" {
            modelManager.selectCustomGGUF(url: url)
            engineLocalMode = .useExisting
        }
    }

    func cardHover(for profile: RoutingProfile) -> RBHoverState {
        switch profile {
        case .fullyLocal: return localCardHover
        case .hybrid: return hybridCardHover
        case .fullAPIMCP: return cloudCardHover
        }
    }

    func setActivationMode(_ mode: VoiceActivationMode) {
        stateModel.activationMode = mode
        onActivationModeChanged?(mode)
    }

    func selectProfile(_ p: RoutingProfile) {
        routingProfile = p
        ModelConfig.update { $0.routingProfile = p }
        if p == .fullAPIMCP {
            Task { await mcpManager.connectEnabledServersIfNeeded() }
        }
    }

    func selectProvider(_ p: CloudProvider) {
        selectedProvider = p
        let disk = ModelConfig.loadDiskConfig()
        let perProvider = disk.providerModels?[p.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines)
        cloudModel = (perProvider?.isEmpty == false) ? perProvider! : p.suggestedModel
        cloudBaseURL = (p == .custom)
            ? (disk.cloudBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? disk.cloudBaseURL! : p.defaultBaseURL)
            : p.defaultBaseURL
        apiKeyInput = ""
        testGeneration &+= 1
        testTask?.cancel()
        testMessage = nil
        testOK = nil
        hasSavedKey = ModelConfig.hasCloudAPIKey(for: p)
        ModelConfig.update {
            $0.cloudProvider = p
            $0.cloudModel = cloudModel
            $0.cloudBaseURL = (p == .custom) ? cloudBaseURL : nil
            var map = $0.providerModels ?? [:]
            map[p.rawValue] = cloudModel
            $0.providerModels = map
        }
    }

    func saveCloudConfig() {
        guard let p = selectedProvider else { return }
        let trimmedModel = cloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = cloudBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        var savedKeyOK = true
        if !trimmedKey.isEmpty {
            savedKeyOK = KeychainStore.saveKey(trimmedKey, for: p.rawValue)
            apiKeyInput = ""
            hasSavedKey = ModelConfig.hasCloudAPIKey(for: p)
        }

        ModelConfig.update {
            $0.cloudProvider = p
            $0.cloudModel = trimmedModel
            $0.cloudBaseURL = (p == .custom && !trimmedBase.isEmpty) ? trimmedBase : nil
            var map = $0.providerModels ?? [:]
            map[p.rawValue] = trimmedModel
            $0.providerModels = map
        }

        if !trimmedKey.isEmpty {
            testMessage = savedKeyOK ? "Key Saved" : "Save failed"
            testOK = savedKeyOK
        } else {
            testMessage = "Config Saved"
            testOK = true
        }
    }

    func clearAPIKey() {
        guard let p = selectedProvider else { return }
        KeychainStore.deleteKey(for: p.rawValue)
        apiKeyInput = ""
        hasSavedKey = false
        _ = ModelConfig.reload()
        testMessage = "Not Set"
        testOK = nil
    }

    func testConnection() {
        guard let p = selectedProvider else {
            testMessage = "Select a provider"
            testOK = false
            return
        }
        guard let key = ModelConfig.cloudAPIKey(for: p) else {
            testMessage = "Not Set"
            testOK = false
            return
        }

        let rawBase = (p == .custom ? cloudBaseURL : p.defaultBaseURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = rawBase.hasSuffix("/") ? String(rawBase.dropLast()) : rawBase
        let endpoint = (p == .google) ? "\(base)/v1beta/models" : "\(base)/models"
        guard let url = URL(string: endpoint) else {
            testMessage = "Invalid Base URL"
            testOK = false
            return
        }

        testTask?.cancel()
        testGeneration &+= 1
        let myGen = testGeneration
        testMessage = "Testing…"
        testOK = nil

        testTask = Task { [weak self] in
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            if p == .google {
                req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            } else if p == .anthropic {
                req.setValue(key, forHTTPHeaderField: "x-api-key")
                req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            } else {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                guard !Task.isCancelled, let self, self.testGeneration == myGen else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                self.testOK = (200...299).contains(code)
                self.testMessage = (200...299).contains(code) ? "Connected" : "HTTP \(code)"
            } catch {
                guard !Task.isCancelled, let self, self.testGeneration == myGen else { return }
                self.testOK = false
                self.testMessage = "Connection failed"
            }
        }
    }

    func addMCP() {
        let n = newMCPName.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = newMCPCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !c.isEmpty else { return }
        let entry = MCPServerEntry(name: n, command: c)
        mcpServers.append(entry)
        ModelConfig.saveMCPServers(mcpServers)
        newMCPName = ""
        newMCPCommand = ""
        if routingProfile == .fullAPIMCP {
            Task { await mcpManager.connect(server: entry) }
        }
    }

    func addPresetMCP(name: String, command: String) {
        guard !mcpServers.contains(where: { $0.name.lowercased() == name.lowercased() }) else { return }
        let entry = MCPServerEntry(name: name, command: command)
        mcpServers.append(entry)
        ModelConfig.saveMCPServers(mcpServers)
        if routingProfile == .fullAPIMCP {
            Task { await mcpManager.connect(server: entry) }
        }
    }

    func toggleMCP(_ entry: MCPServerEntry) {
        if let idx = mcpServers.firstIndex(where: { $0.id == entry.id }) {
            mcpServers[idx].enabled.toggle()
            let updated = mcpServers[idx]
            ModelConfig.saveMCPServers(mcpServers)
            Task {
                if updated.enabled {
                    await mcpManager.connect(server: updated)
                } else {
                    await mcpManager.disconnect(serverID: updated.id)
                }
            }
        }
    }

    func reconnectMCP(_ entry: MCPServerEntry) {
        Task { await mcpManager.reconnect(server: entry) }
    }

    func removeMCP(_ entry: MCPServerEntry) {
        mcpServers.removeAll { $0.id == entry.id }
        ModelConfig.saveMCPServers(mcpServers)
        Task { await mcpManager.disconnect(serverID: entry.id) }
    }

    func refreshPermissionsSilently() {
        let prevAX = axGranted
        axGranted = AXIsProcessTrusted()
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        if !prevAX && axGranted {
            onAccessibilityGrantedLive?()
        }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        refreshPermissionsSilently()
    }

    func startPolling() {
        guard pollTask == nil else { return }
        refreshPermissionsSilently()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, let self else { return }
                self.refreshPermissionsSilently()
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func openSettings(_ urlString: String) {
        if let url = URL(string: urlString) { NSWorkspace.shared.open(url) }
    }

    func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
    }

    func requestMicAndSpeech() async {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .denied || micStatus == .restricted {
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        } else if micStatus == .notDetermined {
            _ = await withCheckedContinuation { c in
                AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
            }
        }

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        if speechStatus == .denied || speechStatus == .restricted {
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        } else if speechStatus == .notDetermined {
            _ = await withCheckedContinuation { c in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
            }
        }
        refreshPermissionsSilently()
    }

    func finishOnboarding() {
        hasCompletedOnboarding = true
        showOnboarding = false
        selectedTab = .overview
        onFinishOnboarding?()
    }

    /// Non-destructive move: copy to staging first, verify success, then atomically replace /Applications/Bloom.app.
    func moveToApplicationsAndRelaunch() {
        let fm = FileManager.default
        let dest = URL(fileURLWithPath: "/Applications/Bloom.app")
        let staging = URL(fileURLWithPath: "/Applications/Bloom.app.staging")
        moveErrorMessage = nil

        do {
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: Bundle.main.bundleURL, to: staging)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-n", dest.path]
            try p.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
        } catch {
            try? fm.removeItem(at: staging)
            moveErrorMessage = error.localizedDescription
        }
    }

    static func detectNeedsMove() -> Bool {
        let path = (Bundle.main.bundlePath as NSString).standardizingPath
        guard path.hasSuffix(".app") else { return false }
        let dl = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
        return path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") || path.hasPrefix(dl)
    }
}

struct BloomControlRootView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        ZStack {
            RBCanvasBackground()
            if vm.needsMoveToApps {
                VStack(spacing: 16) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(RB.accent)
                    Text("Move Bloom to Applications")
                        .font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                    Text("Keep Bloom in Applications so macOS remembers your permissions.")
                        .font(RB.body).foregroundStyle(RB.inkSecondary)
                    if let err = vm.moveErrorMessage {
                        Text(err).font(RB.mono).foregroundStyle(RB.danger)
                            .frame(maxWidth: 460).multilineTextAlignment(.center)
                    }
                    HStack(spacing: 10) {
                        RBPrimaryButton("Move to Applications & Relaunch", hover: vm.moveBtnHover) {
                            vm.moveToApplicationsAndRelaunch()
                        }
                        if vm.moveErrorMessage != nil {
                            RBGhostButton("Open Applications Folder") {
                                vm.openApplicationsFolder()
                            }
                        }
                    }
                }
            } else if vm.showOnboarding {
                onboardingBody
            } else {
                controlCenterBody
            }
        }
        .frame(width: 820, height: 540)
        .tint(Color(red: 0.08, green: 0.08, blue: 0.09))
        .preferredColorScheme(.light)
        .onAppear { vm.startPolling() }
    }

    private var onboardingBody: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "camera.macro").font(.system(size: 13, weight: .semibold)).foregroundStyle(RB.inkPrimary)
                    Text("Bloom Control").font(RB.section).foregroundStyle(RB.inkPrimary)
                }
                Spacer()
                RBStepperHeader(currentStep: vm.onboardingStep)
                Spacer()
                Color.clear.frame(width: 96, height: 1)
            }
            .padding(.horizontal, 32)
            .padding(.top, 26)
            .padding(.bottom, 16)
            .background(RB.sidebarBg)

            Rectangle().fill(RB.divider).frame(height: 1)

            RBBlurReveal(model: vm.reveal, trigger: vm.onboardingStep) {
                switch vm.onboardingStep {
                case 0: OnboardingStep1EngineView(vm: vm)
                case 1: OnboardingStep2SetupView(vm: vm)
                case 2: OnboardingStep3AccessView(vm: vm)
                case 3: OnboardingStep4ActivateView(vm: vm)
                default: OnboardingStep5ReadyView(vm: vm)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(RB.divider).frame(height: 1)

            HStack {
                if vm.onboardingStep > 0 {
                    RBGhostButton("Back") { vm.onboardingStep -= 1 }
                }
                Spacer()
                if vm.onboardingStep < 4 {
                    RBPrimaryButton("Continue", hover: vm.primaryContinueHover) {
                        let next = vm.onboardingStep + 1
                        vm.onboardingStep = next
                        if next == 4 {
                            vm.tryStepEnteredAt = Date()
                            vm.onEnterTryStep?()
                        }
                    }
                } else {
                    RBPrimaryButton("Start Using Bloom", hover: vm.primaryFinishHover) {
                        vm.finishOnboarding()
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 14)
        }
    }

    private var controlCenterBody: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: "camera.macro")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(RB.inkPrimary)
                    Text("Bloom Control")
                        .font(RB.section)
                        .foregroundStyle(RB.inkPrimary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 30)
                .padding(.bottom, 16)

                ForEach(ControlSidebarTab.allCases) { tab in
                    let active = vm.selectedTab == tab
                    Button { vm.selectedTab = tab } label: {
                        HStack(spacing: 9) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(active ? RB.inkPrimary : RB.inkSecondary)
                                .frame(width: 16)
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? RB.inkPrimary : RB.inkSecondary)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(active ? RB.sidebarSelected : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                Spacer()
                Button("Setup Wizard") { vm.showOnboarding = true; vm.onboardingStep = 0 }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .font(RB.mono)
                    .foregroundStyle(vm.setupWizardHover.isHovering ? RB.inkPrimary : RB.inkSecondary)
                    .onContinuousHover { vm.setupWizardHover.isHovering = ($0 != .ended) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 14)
            }
            .frame(width: 184)
            .padding(.horizontal, 10)
            .background(RB.sidebarBg)

            Rectangle().fill(RB.divider).frame(width: 1)

            VStack(alignment: .leading, spacing: 16) {
                switch vm.selectedTab {
                case .overview:
                    Text("Overview").font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                    RBSpotlightCard(isSelected: true, hover: vm.overviewCardHover) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(vm.routingProfile.title).font(RB.section).foregroundStyle(RB.inkPrimary)
                                Spacer()
                                Text(vm.routingProfile.specTag)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(RB.badgeText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(RB.badgeFill))
                            }
                            Text(vm.routingProfile.subtitle).font(RB.body).foregroundStyle(RB.inkSecondary)
                            Rectangle().fill(RB.divider).frame(height: 1)
                            HStack(spacing: 24) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("LOCAL RUNTIME").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(RB.inkMuted)
                                    Text(vm.modelManager.detectedRuntimeName ?? "Not running")
                                        .font(RB.mono)
                                        .foregroundStyle(vm.modelManager.detectedRuntimeName != nil ? RB.inkPrimary : RB.inkSecondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("CLOUD PROVIDER").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(RB.inkMuted)
                                    Text(vm.selectedProvider?.title ?? "None")
                                        .font(RB.mono)
                                        .foregroundStyle(RB.inkPrimary)
                                }
                                if vm.routingProfile == .fullAPIMCP {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("MCP SERVERS").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(RB.inkMuted)
                                        Text("\(vm.mcpManager.connectedServerCount) connected · \(vm.mcpManager.totalToolCount) tools")
                                            .font(RB.mono)
                                            .foregroundStyle(vm.mcpManager.connectedServerCount > 0 ? RB.inkPrimary : RB.inkSecondary)
                                    }
                                }
                            }
                        }
                        .padding(18)
                    }
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Execution Mode").font(RB.section).foregroundStyle(RB.inkPrimary)
                            RBSegmentPicker(
                                items: [ExecutionMode.background, .drive, .dryRun, .guide],
                                selection: vm.stateModel.executionMode,
                                label: { $0.displayName }
                            ) { mode in
                                vm.stateModel.executionMode = mode
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Activation").font(RB.section).foregroundStyle(RB.inkPrimary)
                            RBSegmentPicker(
                                items: VoiceActivationMode.allCases,
                                selection: vm.stateModel.activationMode,
                                label: { $0.displayName }
                            ) { mode in
                                vm.setActivationMode(mode)
                            }
                        }
                    }
                    // Compact Recent Activity (latest 3 commands)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Recent Activity").font(RB.section).foregroundStyle(RB.inkPrimary)
                            Spacer()
                            Button("View all") { vm.selectedTab = .history }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()
                                .font(RB.mono)
                                .foregroundStyle(vm.viewAllHover.isHovering ? RB.inkPrimary : RB.inkSecondary)
                                .onContinuousHover { vm.viewAllHover.isHovering = ($0 != .ended) }
                        }
                        let recent = Array(CommandHistoryStore.shared.entries.prefix(3))
                        if recent.isEmpty {
                            Text("No commands yet. Say \"Hey Bloom\" or hold Ctrl+Space.")
                                .font(RB.body)
                                .foregroundStyle(RB.inkMuted)
                        } else {
                            ForEach(recent) { item in
                                HStack(spacing: 8) {
                                    Text(item.transcript).font(RB.body).foregroundStyle(RB.inkPrimary).lineLimit(1)
                                    Spacer()
                                    HistoryEngineBadgePill(engine: item.engine)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(RB.card)
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                    )
                    Spacer()
                case .automations:
                    AutomationsTabView()
                case .history:
                    HistoryTabView(vm: vm)
                case .engine:
                    Text("Engine").font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                    RBSegmentPicker(items: RoutingProfile.allCases, selection: vm.routingProfile, label: { $0.title }) {
                        vm.selectProfile($0)
                    }
                    switch vm.routingProfile {
                    case .fullyLocal:
                        RBSegmentPicker(items: EngineLocalMode.allCases, selection: vm.engineLocalMode, label: { $0.title }) {
                            vm.engineLocalMode = $0
                        }
                        if vm.engineLocalMode == .useExisting {
                            LocalExistingView(vm: vm)
                        } else {
                            LocalModelsCompactView(vm: vm)
                        }
                    case .hybrid:
                        RBSegmentPicker(items: EngineLocalMode.allCases, selection: vm.engineLocalMode, label: { $0.title }) {
                            vm.engineLocalMode = $0
                        }
                        if vm.engineLocalMode == .useExisting {
                            LocalExistingView(vm: vm)
                        } else {
                            LocalModelsCompactView(vm: vm)
                        }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("CLOUD FALLBACK")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(RB.inkMuted)
                                Text(vm.selectedProvider.map { "\($0.title) · \(vm.hasSavedKey ? "Key Saved" : "Not Set")" } ?? "Not configured")
                                    .font(RB.mono)
                                    .foregroundStyle(vm.hasSavedKey ? RB.inkPrimary : RB.inkSecondary)
                            }
                            Spacer()
                            RBGhostButton("Configure API & MCP") {
                                vm.selectedTab = .apiMCP
                            }
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(RB.card).overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1)))
                    case .fullAPIMCP:
                        RBSpotlightCard(isSelected: true, hover: vm.engineCloudCardHover) {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("Cloud Engine Active")
                                        .font(RB.section)
                                        .foregroundStyle(RB.inkPrimary)
                                    Spacer()
                                    Text("SKYDIVE + MCP")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(RB.badgeText)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(RB.badgeFill).overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 1)))
                                }
                                Rectangle().fill(RB.divider).frame(height: 1)
                                HStack(spacing: 28) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("CLOUD PROVIDER & MODEL")
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.inkMuted)
                                        Text(vm.selectedProvider.map { p in
                                            let m = vm.cloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
                                            return m.isEmpty ? p.title : "\(p.title) · \(m)"
                                        } ?? "Not configured")
                                        .font(RB.mono)
                                        .foregroundStyle(RB.inkPrimary)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("API KEY")
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.inkMuted)
                                        Text(vm.hasSavedKey ? "Key Saved" : "Not Set")
                                            .font(RB.mono)
                                            .foregroundStyle(vm.hasSavedKey ? RB.inkPrimary : RB.inkSecondary)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("MCP SERVERS")
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.inkMuted)
                                        Text("\(vm.mcpManager.connectedServerCount) connected · \(vm.mcpManager.totalToolCount) tools")
                                            .font(RB.mono)
                                            .foregroundStyle(vm.mcpManager.connectedServerCount > 0 ? RB.inkPrimary : RB.inkSecondary)
                                    }
                                }
                                RBPrimaryButton("Configure API & MCP", hover: vm.engineCloudBtnHover) {
                                    vm.selectedTab = .apiMCP
                                }
                            }
                            .padding(18)
                        }
                    }
                    Spacer()
                case .apiMCP:
                    Text("API & MCP").font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                    BYOKCompactView(vm: vm)
                    MCPCompactView(vm: vm, showPresets: true)
                    Spacer()
                case .access:
                    OnboardingStep3AccessView(vm: vm, embedded: true)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

@MainActor
private struct AutomationsTabView: View {
    private let store = AutomationStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Automations").font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                Spacer()
                Text("Application Support/Bloom/automations.json")
                    .font(RB.mono).foregroundStyle(RB.inkMuted)
            }
            Text("Saved schedules, folder watchers, and interval checks. Background runs still obey SafetyGate.")
                .font(RB.body).foregroundStyle(RB.inkSecondary)

            if store.automations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No automations saved yet.")
                        .font(RB.section).foregroundStyle(RB.inkPrimary)
                    Text("Say \"Hey Bloom, every day at 8 AM summarize my calendar\" or \"Whenever a file hits Downloads, organize it.\"")
                        .font(RB.body).foregroundStyle(RB.inkMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(RB.card)
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                )
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(store.automations) { entry in
                            HStack(spacing: 12) {
                                Button {
                                    store.toggle(id: entry.id)
                                } label: {
                                    Image(systemName: entry.enabled ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 16))
                                        .foregroundStyle(entry.enabled ? RB.positive : RB.inkMuted)
                                }
                                .buttonStyle(.plain).focusEffectDisabled()

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(entry.name)
                                            .font(RB.section)
                                            .foregroundStyle(entry.enabled ? RB.inkPrimary : RB.inkMuted)
                                        Text(entry.triggerType.displayName.uppercased())
                                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.badgeText)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Capsule().fill(RB.badgeFill).overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 1)))
                                        Text(entry.summaryLabel)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(RB.inkMuted)
                                    }
                                    Text(entry.prompt)
                                        .font(RB.body).foregroundStyle(RB.inkSecondary).lineLimit(1)
                                }
                                Spacer()
                                RBGhostButton("Run Now") {
                                    store.runNow(id: entry.id)
                                }
                                Button {
                                    store.delete(id: entry.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(RB.danger)
                                        .padding(6)
                                }
                                .buttonStyle(.plain).focusEffectDisabled()
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(RB.card)
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                            )
                        }
                    }
                }
            }
            Spacer()
        }
    }
}

extension ExecutionMode: Identifiable {
    public var id: String { rawValue }
}

@MainActor
final class BloomControlWindow: NSWindow, NSWindowDelegate {
    let model: BloomControlModel

    init(stateModel: BloomStateModel) {
        self.model = BloomControlModel(stateModel: stateModel)
        let rect = NSRect(x: 0, y: 0, width: 820, height: 540)
        super.init(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "Bloom Control"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .aqua)
        backgroundColor = .white
        isOpaque = true
        isReleasedWhenClosed = false
        delegate = self
        contentView = NSHostingView(rootView: BloomControlRootView(vm: model))
        center()
    }

    func showAndFocus() {
        model.startPolling()
        Task {
            await model.modelManager.detectLocalRuntime()
            model.modelManager.scanExistingLocalGGUFs()
            model.syncDefaultEngineLocalMode()
        }
        NSApp.setActivationPolicy(.regular)
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideToMenuBar() {
        model.stopPolling()
        orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        NSApp.setActivationPolicy(.accessory)
    }
}
