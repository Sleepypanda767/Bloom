import AppKit
import Combine
import SwiftUI

struct OnboardingStep1EngineView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Choose how Bloom runs")
                    .font(RB.display)
                    .tracking(-0.7)
                    .foregroundStyle(RB.inkPrimary)
                Text("Pick an execution profile. Switch anytime in Bloom Control.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            HStack(spacing: 12) {
                ForEach(RoutingProfile.allCases) { profile in
                    let selected = vm.routingProfile == profile
                    let hover = vm.cardHover(for: profile)
                    let specs = engineSpecs(for: profile)

                    RBSpotlightCard(isSelected: selected, hover: hover, onTap: {
                        vm.selectProfile(profile)
                    }) {
                        VStack(alignment: .leading, spacing: 0) {
                            // Top: Icon + title (+ DEFAULT badge) + concise 2-line description
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Image(systemName: profile.icon)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(selected ? RB.accent : RB.inkSecondary)
                                    Spacer()
                                    if profile == .hybrid {
                                        Text("DEFAULT")
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.badgeText)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .fill(RB.badgeFill)
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                            .strokeBorder(RB.badgeBorder, lineWidth: 1)
                                                    )
                                            )
                                    }
                                }

                                VStack(alignment: .leading, spacing: 5) {
                                    Text(profile.title)
                                        .font(RB.section)
                                        .foregroundStyle(RB.inkPrimary)
                                    Text(profile.subtitle)
                                        .font(RB.body)
                                        .foregroundStyle(RB.inkSecondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(16)

                            // Middle hairline divider
                            Rectangle()
                                .fill(RB.divider)
                                .frame(height: 1)

                            // Bottom: 2 compact aligned monospace spec rows
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(specs.row1Key)
                                        .foregroundStyle(RB.inkMuted)
                                        .frame(width: 58, alignment: .leading)
                                    Text(specs.row1Value)
                                        .foregroundStyle(RB.inkPrimary)
                                }
                                HStack(spacing: 8) {
                                    Text(specs.row2Key)
                                        .foregroundStyle(RB.inkMuted)
                                        .frame(width: 58, alignment: .leading)
                                    Text(specs.row2Value)
                                        .foregroundStyle(RB.inkPrimary)
                                }
                            }
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }

            HStack(spacing: 16) {
                Label("\(vm.modelManager.physicalRAMGB) GB unified memory", systemImage: "memorychip")
                if let name = vm.modelManager.detectedRuntimeName {
                    Label("\(name) detected", systemImage: "checkmark.circle")
                        .foregroundStyle(RB.positive)
                }
            }
            .font(RB.mono)
            .foregroundStyle(RB.inkMuted)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .padding(.top, 26)
    }

    private func engineSpecs(for profile: RoutingProfile) -> (row1Key: String, row1Value: String, row2Key: String, row2Value: String) {
        switch profile {
        case .fullyLocal:
            return ("RUNTIME", LocalModelChoice.recommended.title, "CLOUD", "0 calls")
        case .hybrid:
            return ("RUNTIME", "Local + BYOK", "FALLBACK", "Auto")
        case .fullAPIMCP:
            return ("RUNTIME", "Cloud Vision", "TOOLS", "MCP Servers")
        }
    }
}

struct OnboardingStep2SetupView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Configure \(vm.routingProfile.title)")
                    .font(RB.display)
                    .tracking(-0.7)
                    .foregroundStyle(RB.inkPrimary)
                Text(vm.routingProfile == .fullAPIMCP
                     ? "Continuous Skydive requests use your own API key."
                     : "Set up local weights and optional cloud fallback.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            switch vm.routingProfile {
            case .fullyLocal:
                if vm.hasExistingLocalModel && !vm.showStep2DownloadPicker {
                    existingDetectedCard
                } else {
                    LocalModelsCompactView(vm: vm)
                }
            case .hybrid:
                if vm.hasExistingLocalModel && !vm.showStep2DownloadPicker {
                    existingDetectedCard
                } else {
                    LocalModelsSingleRowView(vm: vm)
                }
                BYOKCompactView(vm: vm)
            case .fullAPIMCP:
                BYOKCompactView(vm: vm)
                MCPCompactView(vm: vm)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .padding(.top, 20)
    }

    private var existingDetectedCard: some View {
        let label: String = {
            if let name = vm.modelManager.detectedRuntimeName, let url = vm.modelManager.detectedRuntimeURL {
                return "\(name) · \(url)"
            }
            if let path = ModelConfig.shared.localModelFilePath {
                return URL(fileURLWithPath: path).lastPathComponent
            }
            if let first = vm.modelManager.discoveredLocalGGUFs.first {
                return first.lastPathComponent
            }
            return "Local runtime"
        }()

        return HStack(spacing: 12) {
            Circle().fill(RB.positive).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text("Using existing local model — no download needed")
                    .font(RB.section)
                    .foregroundStyle(RB.inkPrimary)
                Text(label)
                    .font(RB.mono)
                    .foregroundStyle(RB.inkSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Download another model") {
                vm.showStep2DownloadPicker = true
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .font(RB.mono)
            .foregroundStyle(RB.accent)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(RB.card)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.positive.opacity(0.35), lineWidth: 1))
        )
    }
}

struct OnboardingStep3AccessView: View {
    @Bindable var vm: BloomControlModel
    var embedded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Grant macOS access")
                    .font(RB.display)
                    .tracking(-0.7)
                    .foregroundStyle(RB.inkPrimary)
                Text("Checked live every 0.8s — no restart needed after enabling in System Settings.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            VStack(spacing: 8) {
                AccessRow(
                    icon: "hand.raised",
                    title: "Accessibility",
                    subtitle: "Control windows, menus, and UI.",
                    granted: vm.axGranted,
                    actionTitle: "Open Settings"
                ) {
                    vm.openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                }

                AccessRow(
                    icon: "mic",
                    title: "Microphone",
                    subtitle: "Capture your voice locally.",
                    granted: vm.micGranted,
                    actionTitle: "Open Settings"
                ) {
                    vm.openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                }

                AccessRow(
                    icon: "waveform",
                    title: "Speech Recognition",
                    subtitle: "On-device transcription with zero cloud audio.",
                    granted: vm.speechGranted,
                    actionTitle: "Open Settings"
                ) {
                    vm.openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
                }

                AccessRow(
                    icon: "rectangle.dashed.badge.record",
                    title: "Screen Recording (Optional)",
                    subtitle: "Recommended for visual apps like Instagram & YouTube.",
                    granted: vm.screenRecordingGranted,
                    actionTitle: "Enable"
                ) {
                    vm.requestScreenRecording()
                }
            }

            HStack(spacing: 10) {
                RBGhostButton("Request Mic & Speech") {
                    Task { await vm.requestMicAndSpeech() }
                }
                Spacer()
                if vm.axGranted && vm.micGranted && vm.speechGranted {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(RB.inkPrimary)
                        Text(vm.screenRecordingGranted ? "All Granted" : "Core Ready")
                            .font(RB.mono)
                            .foregroundStyle(RB.inkPrimary)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, embedded ? 0 : 32)
        .padding(.top, embedded ? 0 : 18)
    }
}

// MARK: - Compact Reusable Panels (Zero Scroll, Zero Native Form Controls)

struct LocalExistingView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(vm.modelManager.detectedRuntimeURL != nil ? RB.positive : RB.inkMuted)
                    .frame(width: 8, height: 8)
                Text(vm.modelManager.detectedRuntimeName.map { "\($0) active · \(vm.modelManager.detectedRuntimeURL ?? "")" } ?? "No local server running")
                    .font(RB.mono)
                    .foregroundStyle(vm.modelManager.detectedRuntimeURL != nil ? RB.inkPrimary : RB.inkSecondary)
                    .lineLimit(1)
                Spacer()
                RBGhostButton("Refresh") {
                    Task {
                        await vm.modelManager.detectLocalRuntime()
                        vm.modelManager.scanExistingLocalGGUFs()
                    }
                }
            }

            HStack(spacing: 8) {
                RBTextInput(placeholder: "http://127.0.0.1:1234/v1", text: $vm.localServerURLInput)
                    .onSubmit {
                        vm.applyLocalServerSettings()
                    }
                RBGhostButton("Apply") {
                    vm.applyLocalServerSettings()
                }
            }
            if let statusMsg = vm.localServerStatusMessage {
                Text(statusMsg)
                    .font(RB.mono)
                    .foregroundStyle(
                        vm.localServerStatusOK == true
                            ? RB.positive
                            : (vm.localServerStatusOK == false ? RB.danger : RB.inkSecondary)
                    )
            }

            if !vm.modelManager.detectedModels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        modelChip(title: "Auto", selected: vm.selectedLocalServerModel == nil) {
                            vm.selectedLocalServerModel = nil
                            vm.applyLocalServerSettings()
                        }
                        ForEach(vm.modelManager.detectedModels, id: \.self) { id in
                            modelChip(title: id, selected: vm.selectedLocalServerModel == id) {
                                vm.selectedLocalServerModel = id
                                vm.applyLocalServerSettings()
                            }
                        }
                    }
                }
            }

            Rectangle().fill(RB.divider).frame(height: 1)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Or use a .gguf file already on disk")
                        .font(RB.body)
                        .foregroundStyle(RB.inkPrimary)
                    if let chosen = ModelConfig.shared.localModelFilePath {
                        Text(URL(fileURLWithPath: chosen).lastPathComponent)
                            .font(RB.mono)
                            .foregroundStyle(RB.positive)
                            .lineLimit(1)
                    } else if let note = vm.modelManager.runtimeNote {
                        Text(note)
                            .font(RB.mono)
                            .foregroundStyle(RB.inkMuted)
                            .lineLimit(1)
                    }
                }
                Spacer()
                RBGhostButton("Choose .gguf…") {
                    vm.chooseLocalGGUFPanel()
                }
            }

            if !vm.modelManager.discoveredLocalGGUFs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(vm.modelManager.discoveredLocalGGUFs, id: \.path) { url in
                            let sizeStr = LocalModelManager.formatGB(LocalModelManager.fileSizeBytes(at: url))
                            let isChosen = ModelConfig.shared.localModelFilePath == url.path
                            modelChip(title: "\(url.lastPathComponent) · \(sizeStr)", selected: isChosen) {
                                vm.modelManager.selectCustomGGUF(url: url)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(RB.card)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
        )
    }

    private func modelChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium, design: .monospaced))
                .foregroundStyle(selected ? Color.white : RB.inkPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(selected ? RB.accent : RB.container)
                        .overlay(Capsule().strokeBorder(selected ? RB.accent : RB.border, lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

struct LocalModelsCompactView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        VStack(spacing: 12) {
            ForEach(LocalModelChoice.allCases) { choice in
                let st = vm.modelManager.status(for: choice)
                let hover = choice == .qwen8B ? vm.model8BHover : vm.model4BHover
                RBSpotlightCard(isSelected: choice == LocalModelChoice.recommended, hover: hover) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(choice.title)
                                        .font(RB.section)
                                        .foregroundStyle(RB.inkPrimary)
                                    Text(choice.sizeLabel)
                                        .font(RB.mono)
                                        .foregroundStyle(RB.inkMuted)
                                    if choice == LocalModelChoice.recommended {
                                        Text("RECOMMENDED")
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(RB.badgeText)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .fill(RB.badgeFill)
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                            .strokeBorder(RB.badgeBorder, lineWidth: 1)
                                                    )
                                            )
                                    }
                                }
                                Text(choice.rawValue)
                                    .font(RB.mono)
                                    .foregroundStyle(RB.inkMuted)
                            }
                            Spacer()
                            modelButtons(choice: choice, status: st)
                        }
                        modelProgressBar(status: st)
                    }
                    .padding(16)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "externaldrive")
                    .foregroundStyle(RB.inkMuted)
                Text("~/Library/Application Support/Bloom/Models/")
                    .font(RB.mono)
                    .foregroundStyle(RB.inkMuted)
                Spacer()
                if let url = vm.modelManager.detectedRuntimeURL, let name = vm.modelManager.detectedRuntimeName {
                    Text("\(name) active (\(url))")
                        .font(RB.mono)
                        .foregroundStyle(RB.positive)
                } else if let note = vm.modelManager.runtimeNote {
                    Text(note)
                        .font(RB.mono)
                        .foregroundStyle(RB.inkSecondary)
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func modelButtons(choice: LocalModelChoice, status: ModelDownloadStatus) -> some View {
        HStack(spacing: 8) {
            switch status {
            case .idle, .failed:
                RBPrimaryButton("Download", hover: choice == .qwen8B ? vm.dl8BHover : vm.dl4BHover) {
                    vm.modelManager.startDownload(choice)
                }
            case .resolving:
                RBGhostButton("Cancel") { vm.modelManager.cancelDownload(choice) }
            case .downloading:
                RBGhostButton("Pause") { vm.modelManager.pauseDownload(choice) }
                RBGhostButton("Cancel") { vm.modelManager.cancelDownload(choice) }
            case .paused:
                RBPrimaryButton("Resume", hover: choice == .qwen8B ? vm.dl8BHover : vm.dl4BHover) {
                    vm.modelManager.startDownload(choice)
                }
                RBGhostButton("Cancel") { vm.modelManager.cancelDownload(choice) }
            case .ready:
                RBGhostButton("Delete") { vm.modelManager.deleteModel(choice) }
            }
        }
    }

    @ViewBuilder
    private func modelProgressBar(status: ModelDownloadStatus) -> some View {
        switch status {
        case .idle:
            EmptyView()
        case .resolving:
            Text("Fetching Hugging Face manifest…")
                .font(RB.mono)
                .foregroundStyle(RB.inkSecondary)
        case .downloading(let progress, let done, let total, let speed):
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(RB.border).frame(height: 5)
                        Capsule().fill(RB.accent).frame(width: max(4, geo.size.width * progress), height: 5)
                    }
                }
                .frame(height: 5)
                Text("\(LocalModelManager.formatGB(done)) / \(LocalModelManager.formatGB(total)) · \(String(format: "%.1f MB/s", speed))")
                    .font(RB.mono)
                    .foregroundStyle(RB.inkSecondary)
            }
        case .paused(let progress, let done, let total):
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(RB.border).frame(height: 5)
                        Capsule().fill(RB.warning).frame(width: max(4, geo.size.width * progress), height: 5)
                    }
                }
                .frame(height: 5)
                Text("Paused · \(LocalModelManager.formatGB(done)) / \(LocalModelManager.formatGB(total))")
                    .font(RB.mono)
                    .foregroundStyle(RB.warning)
            }
        case .ready(let bytes):
            Text("Downloaded · \(LocalModelManager.formatGB(bytes))")
                .font(RB.mono)
                .foregroundStyle(RB.positive)
        case .failed(let msg):
            Text(msg)
                .font(RB.mono)
                .foregroundStyle(RB.danger)
        }
    }
}

struct LocalModelsSingleRowView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        let rec = LocalModelChoice.recommended
        let st = vm.modelManager.status(for: rec)
        let btnHover = rec == .qwen8B ? vm.dl8BHover : vm.dl4BHover

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(rec.title) · \(rec.sizeLabel)")
                        .font(RB.section)
                        .foregroundStyle(RB.inkPrimary)
                    Text(statusText(st))
                        .font(RB.mono)
                        .foregroundStyle(statusColor(st))
                }
                Spacer()
                if let name = vm.modelManager.detectedRuntimeName {
                    Text(name)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(RB.positive)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(RB.container).overlay(Capsule().strokeBorder(RB.border, lineWidth: 1)))
                }
                switch st {
                case .downloading:
                    RBGhostButton("Pause") { vm.modelManager.pauseDownload(rec) }
                    RBGhostButton("Cancel") { vm.modelManager.cancelDownload(rec) }
                case .paused:
                    RBPrimaryButton("Resume", hover: btnHover) { vm.modelManager.startDownload(rec) }
                    RBGhostButton("Cancel") { vm.modelManager.cancelDownload(rec) }
                case .resolving:
                    RBGhostButton("Cancel") { vm.modelManager.cancelDownload(rec) }
                case .ready:
                    RBGhostButton("Delete") { vm.modelManager.deleteModel(rec) }
                case .idle, .failed:
                    RBPrimaryButton("Download", hover: btnHover) { vm.modelManager.startDownload(rec) }
                }
            }

            if case .downloading(let p, _, _, _) = st {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(RB.border).frame(height: 4)
                        Capsule().fill(RB.accent).frame(width: max(4, geo.size.width * p), height: 4)
                    }
                }.frame(height: 4)
            } else if case .paused(let p, _, _) = st {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(RB.border).frame(height: 4)
                        Capsule().fill(RB.warning).frame(width: max(4, geo.size.width * p), height: 4)
                    }
                }.frame(height: 4)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(RB.card).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(RB.border, lineWidth: 1)))
    }

    private func statusText(_ st: ModelDownloadStatus) -> String {
        switch st {
        case .idle: return "Not downloaded"
        case .resolving: return "Resolving manifest…"
        case .downloading(_, let d, let t, let s): return "\(LocalModelManager.formatGB(d))/\(LocalModelManager.formatGB(t)) · \(String(format: "%.1f MB/s", s))"
        case .paused(_, let d, let t): return "Paused · \(LocalModelManager.formatGB(d))/\(LocalModelManager.formatGB(t))"
        case .ready(let b): return "Ready · \(LocalModelManager.formatGB(b))"
        case .failed(let e): return e
        }
    }

    private func statusColor(_ st: ModelDownloadStatus) -> Color {
        switch st {
        case .ready: return RB.positive
        case .paused: return RB.warning
        case .failed: return RB.danger
        default: return RB.inkMuted
        }
    }
}

struct BYOKCompactView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Cloud Provider (BYOK)")
                    .font(RB.section)
                    .foregroundStyle(RB.inkPrimary)
                Spacer()
                Text(vm.hasSavedKey ? "Key Saved" : "Not Set")
                    .font(RB.mono)
                    .foregroundStyle(vm.hasSavedKey ? RB.positive : RB.inkMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(RB.container).overlay(Capsule().strokeBorder(RB.border, lineWidth: 1)))
            }

            RBSegmentPicker(
                items: CloudProvider.allCases,
                selection: vm.selectedProvider,
                label: { $0.title },
                onSelect: { vm.selectProvider($0) }
            )

            HStack(spacing: 10) {
                if vm.selectedProvider == .custom {
                    RBTextInput(placeholder: "Base URL", text: $vm.cloudBaseURL)
                        .frame(width: 220)
                }
                RBTextInput(placeholder: "Model ID", text: $vm.cloudModel)
                    .frame(width: vm.selectedProvider == .custom ? 170 : 220)

                RBSecureInput(placeholder: "Paste API key...", text: $vm.apiKeyInput)
            }

            HStack(spacing: 8) {
                RBPrimaryButton("Save", isDisabled: vm.selectedProvider == nil, hover: vm.saveKeyHover) {
                    vm.saveCloudConfig()
                }
                RBGhostButton("Test") { vm.testConnection() }
                if vm.hasSavedKey {
                    RBGhostButton("Clear") { vm.clearAPIKey() }
                }
                if let msg = vm.testMessage {
                    Text(msg)
                        .font(RB.mono)
                        .foregroundStyle(vm.testOK == false ? RB.danger : (vm.testOK == true ? RB.positive : RB.inkSecondary))
                        .lineLimit(1)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(RB.card).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(RB.border, lineWidth: 1)))
    }
}

struct MCPCompactView: View {
    @Bindable var vm: BloomControlModel
    var showPresets: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MCP Servers")
                    .font(RB.section)
                    .foregroundStyle(RB.inkPrimary)
                Spacer()
                Text("Application Support/Bloom/mcp.json")
                    .font(RB.mono)
                    .foregroundStyle(RB.inkMuted)
            }
            HStack(spacing: 8) {
                RBTextInput(placeholder: "Name", text: $vm.newMCPName)
                    .frame(width: 120)
                RBTextInput(placeholder: "Command or http://.../mcp", text: $vm.newMCPCommand)
                RBGhostButton("Add") { vm.addMCP() }
            }
            if showPresets {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("PRESETS")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(RB.inkMuted)
                        mcpPresetChip(title: "Filesystem (~/Desktop)") {
                            vm.addPresetMCP(name: "filesystem", command: "npx -y @modelcontextprotocol/server-filesystem ~/Desktop")
                        }
                        mcpPresetChip(title: "Fetch") {
                            vm.addPresetMCP(name: "fetch", command: "uvx mcp-server-fetch")
                        }
                        mcpPresetChip(title: "Playwright (Browser)") {
                            vm.addPresetMCP(name: "playwright", command: "npx -y @playwright/mcp@latest")
                        }
                        mcpPresetChip(title: "Gmail") {
                            vm.newMCPName = "gmail"
                            vm.newMCPCommand = "npx -y @gongrzhe/server-gmail-autoauth-mcp"
                        }
                        mcpPresetChip(title: "Google Workspace") {
                            vm.newMCPName = "google-workspace"
                            vm.newMCPCommand = "uvx workspace-mcp"
                        }
                    }
                }
            }
            if !vm.mcpServers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(vm.mcpServers) { s in
                            let st = vm.mcpManager.state(for: s.id)
                            let dotColor: Color = {
                                if !s.enabled { return RB.inkMuted }
                                switch st {
                                case .connected: return RB.positive
                                case .connecting: return RB.warning
                                case .failed: return RB.danger
                                case .disconnected: return RB.inkMuted
                                }
                            }()
                            let statusLabel: String = {
                                switch st {
                                case .connected(let count): return "\(count)t"
                                case .connecting: return "…"
                                case .failed: return "err"
                                case .disconnected: return ""
                                }
                            }()
                            let tooltip: String = {
                                if case .failed(let msg) = st { return msg }
                                return "\(s.transport.rawValue.uppercased()): \(s.command)"
                            }()

                            HStack(spacing: 6) {
                                Button { vm.toggleMCP(s) } label: {
                                    Circle().fill(dotColor).frame(width: 7, height: 7)
                                }
                                .buttonStyle(.plain).focusEffectDisabled()

                                Text(s.name)
                                    .font(RB.mono)
                                    .foregroundStyle(s.enabled ? RB.inkPrimary : RB.inkMuted)

                                if !statusLabel.isEmpty {
                                    Text(statusLabel)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(dotColor)
                                }

                                Button { vm.reconnectMCP(s) } label: {
                                    Image(systemName: "arrow.clockwise").font(.system(size: 8.5)).foregroundStyle(RB.inkMuted)
                                }
                                .buttonStyle(.plain).focusEffectDisabled()

                                Button { vm.removeMCP(s) } label: {
                                    Image(systemName: "xmark").font(.system(size: 8.5)).foregroundStyle(RB.inkMuted)
                                }
                                .buttonStyle(.plain).focusEffectDisabled()
                            }
                            .help(tooltip)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(RB.container).overlay(Capsule().strokeBorder(RB.border, lineWidth: 1)))
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(RB.card).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(RB.border, lineWidth: 1)))
    }

    private func mcpPresetChip(title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(RB.badgeText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(RB.badgeFill).overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 1)))
    }
}

struct OnboardingStep4ActivateView: View {
    @Bindable var vm: BloomControlModel

    var body: some View {
        let isHandsFree = vm.stateModel.activationMode == .handsFree
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Choose how you activate Bloom")
                    .font(RB.display)
                    .tracking(-0.7)
                    .foregroundStyle(RB.inkPrimary)
                Text("You can switch anytime from the top menu bar icon or Bloom Control → Overview.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            HStack(spacing: 16) {
                activationCard(
                    selected: isHandsFree,
                    hover: vm.hfCardHover,
                    icon: "waveform.circle",
                    title: "Hands-Free (\"Hey Bloom\")",
                    subtitle: "Always ready in the background. Say \"Hey Bloom\" anytime and the floating flower blooms to listen.",
                    badge: "ON-DEVICE WAKE"
                ) {
                    vm.setActivationMode(.handsFree)
                }

                activationCard(
                    selected: !isHandsFree,
                    hover: vm.pttCardHover,
                    icon: "menubar.arrow.up.rectangle",
                    title: "Push-to-Talk (Menu Bar & Hotkey)",
                    subtitle: "Zero background listening. Open & trigger Bloom only when you want from the top menu bar icon (or hold ⌃Space / Right ⌘).",
                    badge: "ZERO IDLE MIC"
                ) {
                    vm.setActivationMode(.pushToTalk)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .padding(.top, 28)
    }

    private func activationCard(
        selected: Bool,
        hover: RBHoverState,
        icon: String,
        title: String,
        subtitle: String,
        badge: String,
        onTap: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(selected ? RB.roseAccent : RB.inkSecondary)
                Spacer()
                Text(badge)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(RB.badgeText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(RB.badgeFill).overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 0.75)))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(RB.inkPrimary)
                Text(subtitle)
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? RB.inkPrimary : RB.inkMuted)
                Text(selected ? "Selected" : "Select")
                    .font(RB.mono)
                    .foregroundStyle(selected ? RB.inkPrimary : RB.inkSecondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        .background(shape.fill(hover.isHovering ? RB.cardHover : RB.card))
        .overlay(shape.strokeBorder(selected ? RB.inkPrimary : (hover.isHovering ? RB.borderHover : RB.border), lineWidth: selected ? 1.5 : 1.0))
        .shadow(color: Color.black.opacity(selected ? 0.05 : 0.02), radius: selected ? 8 : 3, x: 0, y: 2)
        .contentShape(shape)
        .onContinuousHover { hover.isHovering = ($0 != .ended) }
        .onTapGesture { onTap() }
    }
}

private final class ReadyWalkthroughState: ObservableObject {
    @Published var currentIndex: Int = 0
    @Published var completedIndices: Set<Int> = []
    @Published var lastHandledEntryID: UUID? = nil
    @Published var showSuccessFlash: Bool = false
    @Published var allDone: Bool = false
    @Published var pulseOn: Bool = false
    private var advanceTask: Task<Void, Never>?

    func markCompletedAndAdvance(entryID: UUID, total: Int) {
        guard lastHandledEntryID != entryID else { return }
        lastHandledEntryID = entryID
        completedIndices.insert(currentIndex)
        showSuccessFlash = true
        advanceTask?.cancel()
        advanceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.showSuccessFlash = false
            if self.currentIndex < total - 1 {
                self.currentIndex += 1
            } else {
                self.allDone = true
            }
        }
    }

    func jump(to index: Int, total: Int) {
        advanceTask?.cancel()
        showSuccessFlash = false
        allDone = false
        currentIndex = max(0, min(index, total - 1))
    }

    func skip(total: Int) {
        advanceTask?.cancel()
        showSuccessFlash = false
        if currentIndex < total - 1 {
            currentIndex += 1
        } else {
            allDone = true
        }
    }
}

struct OnboardingStep5ReadyView: View {
    @Bindable var vm: BloomControlModel
    @StateObject private var walkthrough = ReadyWalkthroughState()

    private struct CapabilityExample: Identifiable {
        let id: Int
        let category: String
        let prompt: String
        let hint: String
    }

    private let examples: [CapabilityExample] = [
        .init(id: 1, category: "AUTONOMOUS MEDIA", prompt: "Open YouTube and scroll 5 Shorts until each one is finished", hint: "Opens Shorts, watches each video to completion, then advances automatically."),
        .init(id: 2, category: "SPLIT VIEW", prompt: "Split Safari on the left and Notes on the right", hint: "Arranges both apps side by side in macOS Split View or a locked pair."),
        .init(id: 3, category: "AUTOMATIONS", prompt: "Every day at 8 AM summarise my calendar", hint: "Saves a recurring daily automation that runs automatically in the background."),
        .init(id: 4, category: "VIDEO CONTROL", prompt: "Play the second video on my screen and make the video full screen", hint: "Finds the video tile, starts playback, and enters player full screen."),
        .init(id: 5, category: "FOCUS & SYSTEM", prompt: "Set a 15-minute timer and lower volume by 20 percent", hint: "Starts a native Apple Clock timer and adjusts system output volume relatively."),
        .init(id: 6, category: "MESSAGING", prompt: "Message [Contact] on WhatsApp that I'll be there in 10 minutes", hint: "Opens WhatsApp, locates the contact, and confirms via SafetyGate before sending."),
        .init(id: 7, category: "SCREEN Q&A", prompt: "What's on my screen right now? Give me the key takeaways", hint: "Reads your current screen and displays a concise summary card.")
    ]

    var body: some View {
        let isHandsFree = vm.stateModel.activationMode == .handsFree
        if isHandsFree {
            handsFreeWalkthroughBody
        } else {
            pushToTalkListBody
        }
    }

    private var pushToTalkListBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("You're ready. Click Bloom in the top menu bar or hold ⌃Space.")
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.5)
                    .foregroundStyle(RB.inkPrimary)
                Text("Click Try to test any capability live, or open Bloom anytime from the top menu bar.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 7) {
                    ForEach(examples) { item in
                        HStack(spacing: 12) {
                            Text(item.category)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(RB.badgeText)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .frame(width: 128)
                                .background(
                                    Capsule()
                                        .fill(RB.badgeFill)
                                        .overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 0.75))
                                )

                            Text("\"\(item.prompt)\"")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(RB.inkPrimary)
                                .lineLimit(1)

                            Spacer()

                            Button {
                                vm.onRunExamplePrompt?(item.prompt)
                            } label: {
                                Text("Try")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(RB.inkPrimary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.white))
                                    .overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(RB.card)
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                        )
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
    }

    private var handsFreeWalkthroughBody: some View {
        let item = examples[walkthrough.currentIndex]
        let agentState = vm.stateModel.state
        let micLevel = min(max(Double(vm.stateModel.audioLevel), 0.0), 1.0)
        let latestEntry = CommandHistoryStore.shared.latestEntry

        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("You're ready. Just say \"Hey Bloom\".")
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.5)
                    .foregroundStyle(RB.inkPrimary)
                Text("Try these capabilities hands-free, one at a time — no clicking required.")
                    .font(RB.body)
                    .foregroundStyle(RB.inkSecondary)
            }

            HStack(spacing: 14) {
                // Left: Current Prompt Card
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(item.category)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(RB.badgeText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(RB.badgeFill)
                                    .overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 0.75))
                            )
                        Spacer()
                        Text("\(walkthrough.currentIndex + 1) / \(examples.count)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(RB.inkMuted)
                    }

                    (Text("\"Hey Bloom, ")
                        .foregroundColor(RB.roseAccent)
                        .fontWeight(.semibold)
                     + Text("\(item.prompt)\"")
                        .foregroundColor(RB.inkPrimary)
                        .fontWeight(.semibold))
                    .font(.system(size: 19))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    Text(item.hint)
                        .font(.system(size: 12))
                        .foregroundStyle(RB.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: 210, maxHeight: 210, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(RB.card)
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                )

                // Right: Live Interactive "H E Y  B L O O M" Cue Panel
                VStack(spacing: 12) {
                    if walkthrough.showSuccessFlash {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(RB.positive)
                        Text(walkthrough.currentIndex < examples.count - 1 ? "Nice! Moving to next…" : "All set!")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(RB.inkPrimary)
                    } else if walkthrough.allDone {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(RB.positive)
                        Text("All set!")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(RB.inkPrimary)
                        Text("Click Start Using Bloom below.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(RB.inkSecondary)
                            .multilineTextAlignment(.center)
                    } else if agentState.isHearingVoice {
                        Circle()
                            .fill(RB.roseAccent)
                            .frame(width: 9, height: 9)
                        Text("Listening…")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(RB.roseAccent)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(RB.border).frame(height: 5)
                                Capsule().fill(RB.roseAccent).frame(width: max(8, geo.size.width * micLevel), height: 5)
                            }
                        }
                        .frame(height: 5)
                        .padding(.horizontal, 12)
                        Text(vm.stateModel.statusBanner ?? "Speak the command on the left…")
                            .font(.system(size: 11))
                            .foregroundStyle(RB.inkSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    } else if agentState.isWorking {
                        ProgressView().controlSize(.small)
                        Text("Running command…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(RB.inkPrimary)
                    } else {
                        Text("H E Y   B L O O M")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .tracking(3)
                            .foregroundStyle(RB.inkPrimary)
                        Circle()
                            .fill(RB.roseAccent.opacity(walkthrough.pulseOn ? 0.9 : 0.3))
                            .frame(width: 7, height: 7)
                            .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: walkthrough.pulseOn)
                        Text("Say 'Hey Bloom' then speak the command")
                            .font(.system(size: 11.5))
                            .foregroundStyle(RB.inkSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(18)
                .frame(width: 248, height: 210)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(walkthrough.showSuccessFlash ? RB.positive.opacity(0.06) : RB.card)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    agentState.isHearingVoice ? RB.roseAccent : (walkthrough.showSuccessFlash ? RB.positive.opacity(0.5) : RB.border),
                                    lineWidth: agentState.isHearingVoice ? 1.5 : 1.0
                                )
                        )
                )
            }

            // Bottom progress dots + Skip / Next controls
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    ForEach(0..<examples.count, id: \.self) { idx in
                        let isCurrent = idx == walkthrough.currentIndex && !walkthrough.allDone
                        let isDone = walkthrough.completedIndices.contains(idx)
                        Button {
                            walkthrough.jump(to: idx, total: examples.count)
                        } label: {
                            Capsule()
                                .fill(isCurrent ? RB.inkPrimary : (isDone ? RB.positive : RB.borderHover))
                                .frame(width: isCurrent ? 22 : 8, height: 8)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
                Spacer()
                Button {
                    walkthrough.skip(total: examples.count)
                } label: {
                    HStack(spacing: 4) {
                        Text(walkthrough.currentIndex < examples.count - 1 ? "Skip" : "Done")
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(RB.inkSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white))
                    .overlay(Capsule().strokeBorder(RB.badgeBorder, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .padding(.top, 20)
        .onAppear {
            walkthrough.pulseOn = true
            vm.onEnterTryStep?()
        }
        .onChange(of: latestEntry?.id) { _, newID in
            guard let newID,
                  let entry = CommandHistoryStore.shared.latestEntry,
                  let entered = vm.tryStepEnteredAt,
                  entry.timestamp >= entered else { return }
            walkthrough.markCompletedAndAdvance(entryID: newID, total: examples.count)
        }
    }
}

enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, local, api, mcp
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All"
        case .local: return "Local"
        case .api: return "API"
        case .mcp: return "MCP"
        }
    }
}

struct HistoryEngineBadgePill: View {
    let engine: CommandEngineBadge

    var body: some View {
        Text(engine.label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(RB.badgeText)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(RB.badgeFill))
    }
}

struct HistoryTabView: View {
    @Bindable var vm: BloomControlModel

    private var filteredEntries: [CommandHistoryEntry] {
        let all = CommandHistoryStore.shared.entries
        switch vm.historyFilter {
        case .all: return all
        case .local: return all.filter { $0.engine == .localLLM || $0.engine == .fastGrammar }
        case .api: return all.filter { $0.engine == .cloudAPI || $0.engine == .hybrid }
        case .mcp: return all.filter { $0.engine == .cloudMCP || !$0.mcpTools.isEmpty }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("History").font(RB.display).tracking(-0.7).foregroundStyle(RB.inkPrimary)
                Spacer()
                RBSegmentPicker(items: HistoryFilter.allCases, selection: vm.historyFilter, label: { $0.title }) {
                    vm.historyFilter = $0
                }
                RBGhostButton("Clear") {
                    CommandHistoryStore.shared.clearAll()
                }
            }

            if filteredEntries.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(RB.inkMuted)
                    Text("No commands yet. Say \"Hey Bloom\" or hold Ctrl+Space to get started.")
                        .font(RB.body)
                        .foregroundStyle(RB.inkSecondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 8) {
                        ForEach(filteredEntries) { entry in
                            let isExpanded = vm.expandedHistoryID == entry.id
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    if entry.status == .done {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(RB.inkPrimary)
                                    } else {
                                        Text(entry.status == .skipped ? "Skipped" : "Failed")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(RB.inkSecondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(RB.badgeFill))
                                    }
                                    Text(entry.transcript)
                                        .font(RB.section)
                                        .foregroundStyle(RB.inkPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    HistoryEngineBadgePill(engine: entry.engine)
                                }
                                HStack(spacing: 10) {
                                    Text(entry.providerLabel)
                                        .font(RB.mono).foregroundStyle(RB.inkMuted).lineLimit(1)
                                    Spacer()
                                    Text(String(format: "%.1fs", Double(entry.durationMs) / 1000.0))
                                        .font(RB.meta).foregroundStyle(RB.inkSecondary)
                                    Text(Self.relativeTime(entry.timestamp))
                                        .font(RB.meta).foregroundStyle(RB.inkMuted)
                                }
                                if isExpanded && !entry.steps.isEmpty {
                                    Rectangle().fill(RB.divider).frame(height: 1)
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(entry.steps) { st in
                                            HStack(spacing: 8) {
                                                Text(st.engine.uppercased())
                                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(RB.inkMuted)
                                                    .frame(width: 44, alignment: .leading)
                                                Text(st.tool)
                                                    .font(RB.mono).foregroundStyle(RB.inkPrimary)
                                                Text(st.summary)
                                                    .font(RB.mono).foregroundStyle(RB.inkSecondary).lineLimit(1)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(RB.card)
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .onTapGesture {
                                vm.expandedHistoryID = isExpanded ? nil : entry.id
                            }
                        }
                    }
                }
            }
        }
    }

    private static func relativeTime(_ date: Date) -> String {
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 60 { return "\(max(1, secs))s ago" }
        if secs < 3600 { return "\(secs / 60)m ago" }
        if secs < 86400 { return "\(secs / 3600)h ago" }
        return "\(secs / 86400)d ago"
    }
}

struct AccessRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(granted ? RB.positive : RB.inkSecondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(RB.section).foregroundStyle(RB.inkPrimary)
                Text(subtitle).font(RB.body).foregroundStyle(RB.inkSecondary)
            }
            Spacer()
            if granted {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(RB.inkPrimary)
                    Text("Granted").font(RB.mono).foregroundStyle(RB.inkPrimary)
                }
            } else {
                RBGhostButton(actionTitle, action: action)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(RB.card).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(RB.border, lineWidth: 1)))
    }
}
