import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
@Observable
final class CursorModel {
    var label: String = ""
}

/// Crisp geometric pointer shape for the AI cursor.
struct CursorPointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY * 0.88))
        path.addLine(to: CGPoint(x: rect.maxX * 0.34, y: rect.maxY * 0.66))
        path.addLine(to: CGPoint(x: rect.maxX * 0.60, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX * 0.76, y: rect.maxY * 0.92))
        path.addLine(to: CGPoint(x: rect.maxX * 0.50, y: rect.maxY * 0.58))
        path.addLine(to: CGPoint(x: rect.maxX * 0.92, y: rect.maxY * 0.54))
        path.closeSubpath()
        return path
    }
}

struct AICursorView: View {
    var model: CursorModel

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            CursorPointerShape()
                .fill(BloomTheme.terracotta)
                .overlay(
                    CursorPointerShape()
                        .stroke(BloomTheme.warmAlabaster, lineWidth: 1.5)
                )
                .frame(width: 18, height: 22)
                .shadow(color: Color.black.opacity(0.16), radius: 4, x: 0, y: 2)

            if !model.label.isEmpty {
                Text(model.label)
                    .font(BloomTheme.labelFont(size: 12, weight: .medium))
                    .foregroundStyle(BloomTheme.deepCharcoal)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(BloomTheme.warmAlabaster.opacity(0.95))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(BloomTheme.warmStone, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 3)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .padding(.top, 8)
        .padding(.leading, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: model.label)
    }
}

/// Transparent, click-through, always-on-top window that renders the Terracotta AI cursor and label pill.
@MainActor
final class AICursorWindow: NSWindow {
    private static let windowWidth: CGFloat = 280
    private static let windowHeight: CGFloat = 76
    private static let tipInsetX: CGFloat = 8
    private static let tipInsetY: CGFloat = 8

    private let model = CursorModel()
    private var glideGeneration: Int = 0

    init() {
        let initialFrame = NSRect(x: 0, y: 0, width: Self.windowWidth, height: Self.windowHeight)
        super.init(
            contentRect: initialFrame,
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

        let hostingView = NSHostingView(rootView: AICursorView(model: model))
        hostingView.frame = initialFrame
        hostingView.autoresizingMask = [.width, .height]
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Animates the custom cursor smoothly to the given AppKit screen point using ease-in-out motion.
    func glide(to point: CGPoint, label: String = "", duration: TimeInterval = 0.85) {
        glide(to: point, label: label, duration: duration, completion: nil)
    }

    /// Async variant of glide(to:label:) that awaits completion of the ease-in-out animation.
    func glide(to point: CGPoint, label: String = "", duration: TimeInterval = 0.85) async {
        await withCheckedContinuation { continuation in
            glide(to: point, label: label, duration: duration) {
                continuation.resume()
            }
        }
    }

    /// Glides to a CGEvent top-left display coordinate (with no text pill by default).
    func glideTopLeft(to topLeftPoint: CGPoint, label: String = "", duration: TimeInterval = 0.55) async {
        let mainHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let appKitPoint = CGPoint(x: topLeftPoint.x, y: mainHeight - topLeftPoint.y)
        await glide(to: appKitPoint, label: label, duration: duration)
    }

    private func glide(
        to point: CGPoint,
        label: String,
        duration: TimeInterval,
        completion: (() -> Void)?
    ) {
        glideGeneration += 1
        let currentGen = glideGeneration

        model.label = label
        let targetOrigin = windowOrigin(forTipAt: point)

        if !isVisible {
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                let startPoint = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - 64)
                setFrameOrigin(windowOrigin(forTipAt: startPoint))
            } else {
                setFrameOrigin(targetOrigin)
            }
            alphaValue = 0
            orderFrontRegardless()
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            self.animator().alphaValue = 1.0
            self.animator().setFrameOrigin(targetOrigin)
        }, completionHandler: {
            Task { @MainActor in
                guard currentGen == self.glideGeneration else {
                    completion?()
                    return
                }
                completion?()
            }
        })
    }

    func hide() {
        glideGeneration += 1
        guard isVisible else { return }

        let currentGen = glideGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                guard currentGen == self.glideGeneration else { return }
                self.orderOut(nil)
                self.model.label = ""
            }
        })
    }

    private func windowOrigin(forTipAt point: CGPoint) -> NSPoint {
        NSPoint(
            x: point.x - Self.tipInsetX,
            y: point.y - (Self.windowHeight - Self.tipInsetY)
        )
    }
}
