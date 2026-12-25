import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
private final class AnswerCardState {
    var didCopy = false
}

/// Non-blocking floating Siri Light Liquid Glass answer card positioned centered below the menu bar.
@MainActor
final class AnswerOverlayPanel {
    static let shared = AnswerOverlayPanel()

    private var panel: NSPanel?
    var isVisible: Bool { panel?.isVisible ?? false }

    private init() {}

    func show(query: String, answer rawAnswer: String) {
        let cleaned = Self.stripTrailingDone(rawAnswer)
        guard !cleaned.isEmpty else { return }

        close()

        let maxWidth: CGFloat = 520
        let panelWidth: CGFloat = maxWidth
        let estimatedHeight = Self.estimateHeight(for: cleaned)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: estimatedHeight),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true

        let hosting = NSHostingView(
            rootView: AnswerCardGlassView(
                query: query,
                answer: cleaned,
                onCopy: {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(cleaned, forType: .string)
                },
                onClose: { [weak self] in
                    self?.close()
                }
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: panelWidth, height: estimatedHeight)
        panel.contentView = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.midX - panelWidth / 2
            let y = vf.maxY - estimatedHeight - 16
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        self.panel = panel
        panel.orderFrontRegardless()
        print("[AnswerOverlay] Presented (\(cleaned.count) chars)")
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }

    static func stripTrailingDone(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.uppercased() == "DONE" { return "" }
        let patterns = [
            #"\s*\n+\s*DONE[.!]?\s*$"#,
            #"\s+\bDONE[.!]?\s*$"#
        ]
        for pattern in patterns {
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = rx.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func estimateHeight(for text: String) -> CGFloat {
        let lines = text.components(separatedBy: .newlines).reduce(0) { acc, line in
            acc + max(1, Int(ceil(Double(line.count) / 68.0)))
        }
        let bodyHeight = CGFloat(lines) * 19.0 + 24.0
        let total = 54.0 + bodyHeight
        return min(max(total, 110.0), 360.0)
    }
}

private struct AnswerCardGlassView: View {
    let query: String
    let answer: String
    let onCopy: () -> Void
    let onClose: () -> Void

    let cardState = AnswerCardState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "camera.macro")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                Text(query.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.84))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    onCopy()
                    cardState.didCopy = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        cardState.didCopy = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: cardState.didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(cardState.didCopy ? "Copied" : "Copy")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09).opacity(cardState.didCopy ? 1.0 : 0.78))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.06)))
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.6))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.black.opacity(0.06)))
                }
                .buttonStyle(.plain)
            }

            Divider().opacity(0.35)

            // Scrollable Answer Body
            ScrollView(.vertical, showsIndicators: true) {
                Text(answer)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.black.opacity(0.88))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 280)
        }
        .padding(14)
        .frame(maxWidth: 520, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.78))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.10), lineWidth: 1.0)
                )
        )
        .environment(\.colorScheme, .light)
    }
}
