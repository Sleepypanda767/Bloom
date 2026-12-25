import AppKit
import SwiftUI

/// 100% transparent floating 3D AI Sphere HUD.
/// Zero SwiftUI background, zero border, zero shadow behind the sphere.
struct HUDView: View {
    var stateModel: BloomStateModel

    private var state: AgentState { stateModel.state }

    private var roseVisualState: RoseVisualState {
        switch state {
        case .sleeping:
            return .sleeping
        case .standby:
            return .standby
        case .hearingVoice:
            return .listening
        case .working, .confirming:
            return .working
        }
    }

    private var isPaused: Bool {
        !stateModel.isHUDRendering
    }

    private var modeBadgeText: String? {
        switch stateModel.executionMode {
        case .dryRun: return "DRY RUN"
        case .guide: return "GUIDE"
        case .drive, .background: return nil
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .bottom) {
                AsciiRoseView(
                    state: roseVisualState,
                    audioLevel: Double(stateModel.audioLevel),
                    width: 164,
                    height: 148
                )
                .id("bloom-ascii-rose")
                .allowsHitTesting(false)

                if let badge = modeBadgeText, stateModel.isHUDRendering {
                    Text(badge)
                        .font(BloomTheme.labelFont(size: 8.5, weight: .bold))
                        .foregroundStyle(BloomTheme.warmAlabaster)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(BloomTheme.terracotta))
                        .offset(y: -4)
                        .transition(.opacity)
                }

                if stateModel.isMicMuted && stateModel.isHUDRendering {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(BloomTheme.warmAlabaster)
                        .padding(3.5)
                        .background(Circle().fill(BloomTheme.deepCharcoal.opacity(0.92)))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 1))
                        .offset(x: 34, y: -26)
                        .transition(.opacity)
                }
            }

            if let prompt = state.confirmPrompt {
                VStack(spacing: 8) {
                    Text(prompt)
                        .font(BloomTheme.labelFont(size: 11.5, weight: .semibold))
                        .foregroundStyle(BloomTheme.deepCharcoal)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button(action: { stateModel.onConfirmAllow?() }) {
                            Text(stateModel.isDryRunConfirmation ? "Run" : "Allow (Return)")
                                .font(BloomTheme.labelFont(size: 11, weight: .semibold))
                                .foregroundStyle(BloomTheme.warmAlabaster)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(BloomTheme.terracotta))
                        }
                        .buttonStyle(.plain)

                        Button(action: { stateModel.onConfirmCancel?() }) {
                            Text(stateModel.isDryRunConfirmation ? "Cancel" : "Cancel (Esc)")
                                .font(BloomTheme.labelFont(size: 11, weight: .medium))
                                .foregroundStyle(BloomTheme.deepCharcoal)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(BloomTheme.warmStone))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background {
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial)
                        BloomTheme.warmAlabaster.opacity(0.95)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(BloomTheme.terracotta.opacity(0.45), lineWidth: 1)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if stateModel.isHUDRendering, let banner = stateModel.statusBanner ?? stateModel.persistentBanner {
                Text(banner)
                    .font(BloomTheme.labelFont(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.76)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.20), value: stateModel.statusBanner)
        .animation(.easeInOut(duration: 0.20), value: stateModel.persistentBanner)
        .padding(.top, 4)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Borderless, 100% transparent, non-activating floating NSPanel docked at top-center.
/// Completely hidden (`orderOut`) with `isPaused = true` when `.standby` or `.sleeping`.
@MainActor
final class HUDWindow: NSPanel {
    private static let panelWidth: CGFloat = 380
    private static let panelHeight: CGFloat = 268
    private static let menuBarGap: CGFloat = 8

    private let stateModel: BloomStateModel
    private var screenObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    private var lastRenderedState: AgentState = .standby
    private var hideGeneration: UInt64 = 0
    private var settleTask: Task<Void, Never>?

    var onWindowClosed: (() -> Void)?

    init(stateModel: BloomStateModel) {
        self.stateModel = stateModel
        let initialFrame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        animationBehavior = .none
        alphaValue = 1.0

        let hostingView = NSHostingView(rootView: HUDView(stateModel: stateModel))
        hostingView.frame = initialFrame
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.isOpaque = false
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hostingView

        positionAtTopCenter()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.positionAtTopCenter()
            }
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onWindowClosed?()
            }
        }
    }

    deinit {
        settleTask?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updateVisibility(for state: AgentState) {
        let wasWorking = lastRenderedState.isWorking
        lastRenderedState = state

        if state.isHUDActive {
            settleTask?.cancel()
            settleTask = nil
            hideGeneration &+= 1

            let interactive = state.isConfirming
            ignoresMouseEvents = !interactive
            if interactive {
                level = .statusBar
                collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            } else {
                level = .floating
                collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            }

            stateModel.isHUDRendering = true
            positionAtTopCenter()
            alphaValue = 1.0
            if !isVisible {
                orderFrontRegardless()
            }
            return
        }

        // Entering .standby or .sleeping
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        guard isVisible else {
            settleTask?.cancel()
            settleTask = nil
            stateModel.isHUDRendering = false
            orderOut(nil)
            return
        }

        settleTask?.cancel()
        hideGeneration &+= 1
        let myGen = hideGeneration

        // Brief ~0.4s settle when coming from .working before hiding & pausing
        let settleMs: Int = (wasWorking && state.isStandby) ? 400 : 180
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(settleMs))
            guard !Task.isCancelled, let self, self.hideGeneration == myGen, !self.stateModel.state.isHUDActive else {
                return
            }
            self.orderOut(nil)
            self.stateModel.isHUDRendering = false
        }
    }

    func setInteractive(_ interactive: Bool) {
        ignoresMouseEvents = !interactive
        if interactive {
            settleTask?.cancel()
            settleTask = nil
            level = .statusBar
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            stateModel.isHUDRendering = true
            positionAtTopCenter()
            alphaValue = 1.0
            orderFrontRegardless()
        } else if !stateModel.state.isHUDActive {
            updateVisibility(for: stateModel.state)
        } else {
            level = .floating
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
    }

    func positionAtTopCenter() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let x = visible.midX - (Self.panelWidth / 2.0)
        let y = visible.maxY - Self.menuBarGap - Self.panelHeight
        setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }
}
