import CoreGraphics
import Foundation
import Observation

enum VoiceActivationMode: String, CaseIterable, Identifiable, Sendable {
    case pushToTalk
    case handsFree

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .pushToTalk: return "Push-to-Talk"
        case .handsFree: return "Hands-Free"
        }
    }
}

enum ExecutionMode: String, CaseIterable, Sendable {
    case drive
    case background
    case guide
    case dryRun

    var displayName: String {
        switch self {
        case .drive: return "Drive"
        case .background: return "Background"
        case .guide: return "Guide"
        case .dryRun: return "Dry Run"
        }
    }
}

enum AgentState: Equatable {
    case sleeping
    case standby
    case hearingVoice
    case working
    case confirming(String)

    var isSleeping: Bool {
        if case .sleeping = self { return true }
        return false
    }

    var isStandby: Bool {
        if case .standby = self { return true }
        return false
    }

    var isHearingVoice: Bool {
        if case .hearingVoice = self { return true }
        return false
    }

    var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    var isConfirming: Bool {
        if case .confirming = self { return true }
        return false
    }

    var confirmPrompt: String? {
        if case .confirming(let prompt) = self { return prompt }
        return nil
    }

    /// True only when the floating HUD should be visible and animating on screen.
    var isHUDActive: Bool {
        switch self {
        case .hearingVoice, .working, .confirming:
            return true
        case .standby, .sleeping:
            return false
        }
    }
}

@MainActor
@Observable
final class BloomStateModel {
    var state: AgentState = .standby
    var audioLevel: CGFloat = 0.0
    var activationMode: VoiceActivationMode = .handsFree
    var executionMode: ExecutionMode = .background
    var statusBanner: String? = nil
    var persistentBanner: String? = nil
    var isDryRunConfirmation: Bool = false
    var isMicMuted: Bool = false
    /// Kept true while HUD is visible or fading out; false when ordered out so render loop is 0% idle.
    var isHUDRendering: Bool = false

    var onConfirmAllow: (() -> Void)?
    var onConfirmCancel: (() -> Void)?

    private var bannerTask: Task<Void, Never>?

    func setPersistentBanner(_ message: String?) {
        persistentBanner = message
    }

    func showBanner(_ message: String, duration: TimeInterval = 2.5) {
        bannerTask?.cancel()
        statusBanner = message
        let millis = Int(max(0.5, duration) * 1000.0)
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(millis))
            guard !Task.isCancelled, let self else { return }
            if self.statusBanner == message {
                self.statusBanner = nil
            }
        }
    }

    func clearBanner() {
        bannerTask?.cancel()
        bannerTask = nil
        statusBanner = nil
    }
}
