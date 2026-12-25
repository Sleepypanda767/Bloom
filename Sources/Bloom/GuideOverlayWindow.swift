import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
@Observable
final class GuideOverlayModel {
    var highlightFrame: CGRect? = nil
    var label: String = ""
    var isPulsing: Bool = false
    var pulsePhase: Bool = false
}

struct GuideOverlayView: View {
    var model: GuideOverlayModel

    var body: some View {
        GeometryReader { geo in
            if let rect = model.highlightFrame {
                let strokeColor = model.isPulsing ? BloomTheme.terracotta : BloomTheme.terracotta
                let ringScale: CGFloat = (model.isPulsing && model.pulsePhase) ? 1.07 : 1.0
                let ringOpacity: Double = (model.isPulsing && model.pulsePhase) ? 0.55 : 0.98
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(strokeColor.opacity(model.isPulsing ? 0.16 : 0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(strokeColor.opacity(ringOpacity), lineWidth: model.isPulsing ? 3.0 : 2.5)
                        )
                        .shadow(color: strokeColor.opacity(model.isPulsing ? 0.50 : 0.35), radius: model.isPulsing ? 14 : 10, x: 0, y: 0)
                        .frame(width: max(rect.width + 10, 26), height: max(rect.height + 10, 26))
                        .scaleEffect(ringScale)
                        .position(x: rect.midX, y: rect.midY)

                    if !model.label.isEmpty {
                        let pillY = rect.minY > 42 ? rect.minY - 24 : rect.maxY + 24
                        let pillX = max(120, min(rect.midX, max(geo.size.width - 120, 120)))
                        Text(model.label)
                            .font(BloomTheme.labelFont(size: 12, weight: .semibold))
                            .foregroundStyle(BloomTheme.deepCharcoal)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(BloomTheme.warmAlabaster.opacity(0.96))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(strokeColor.opacity(0.60), lineWidth: 1)
                            )
                            .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
                            .position(x: pillX, y: pillY)
                    }
                }
                .transition(.opacity)
                .onAppear {
                    if model.isPulsing {
                        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                            model.pulsePhase = true
                        }
                    } else {
                        model.pulsePhase = false
                    }
                }
                .onChange(of: model.isPulsing) { _, pulsing in
                    if pulsing {
                        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                            model.pulsePhase = true
                        }
                    } else {
                        withAnimation(.easeOut(duration: 0.15)) {
                            model.pulsePhase = false
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.2), value: model.highlightFrame)
    }
}

/// Click-through full-screen transparent overlay for Guide Mode & Dry-Run Mode highlight boxes.
@MainActor
final class GuideOverlayWindow: NSWindow {
    private let model = GuideOverlayModel()
    private var hideTask: Task<Void, Never>?

    init() {
        let frame = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none

        let hostingView = NSHostingView(rootView: GuideOverlayView(model: model))
        hostingView.frame = frame
        hostingView.autoresizingMask = [.width, .height]
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Displays a glowing bounding box (or pulsing Dry-Run ring) around a top-left global screen frame.
    func showHighlight(
        topLeftFrame: CGRect,
        label: String,
        duration: TimeInterval = 6.0,
        isPulsing: Bool = false
    ) {
        let mainScreen = NSScreen.screens.first
        let primaryHeight = mainScreen?.frame.height ?? 900
        let targetScreen = NSScreen.screens.first { screen in
            let topLeftScreenY = primaryHeight - screen.frame.maxY
            let topLeftScreenRect = CGRect(x: screen.frame.minX, y: topLeftScreenY, width: screen.frame.width, height: screen.frame.height)
            return topLeftScreenRect.contains(CGPoint(x: topLeftFrame.midX, y: topLeftFrame.midY))
        } ?? mainScreen

        let screenFrame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        setFrame(screenFrame, display: false)

        let screenTopLeftY = primaryHeight - screenFrame.maxY
        let localRect = CGRect(
            x: topLeftFrame.minX - screenFrame.minX,
            y: topLeftFrame.minY - screenTopLeftY,
            width: topLeftFrame.width,
            height: topLeftFrame.height
        )

        model.pulsePhase = false
        model.isPulsing = isPulsing
        model.highlightFrame = localRect
        model.label = label
        alphaValue = 1.0
        orderFrontRegardless()

        hideTask?.cancel()
        if duration > 0 {
            let millis = Int(max(0.5, duration) * 1000.0)
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(millis))
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    /// Displays a highlight from normalized (0.0...1.0) coordinates on the primary display.
    func showNormalizedHighlight(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        label: String,
        duration: TimeInterval = 6.0,
        isPulsing: Bool = false
    ) {
        let screenFrame = NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let nx = max(0.0, min(1.0, x))
        let ny = max(0.0, min(1.0, y))
        let nw = max(0.02, min(1.0 - nx, width))
        let nh = max(0.02, min(1.0 - ny, height))
        let rect = CGRect(
            x: screenFrame.minX + nx * screenFrame.width,
            y: ny * screenFrame.height,
            width: nw * screenFrame.width,
            height: nh * screenFrame.height
        )
        showHighlight(topLeftFrame: rect, label: label, duration: duration, isPulsing: isPulsing)
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        model.highlightFrame = nil
        model.label = ""
        model.isPulsing = false
        model.pulsePhase = false
        orderOut(nil)
    }
}
