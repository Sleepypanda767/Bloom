import AppKit
import Observation
import SwiftUI

/// Pure monochrome crisp-white palette: white, neutral stone, hairline borders, and charcoal ink only.
/// Zero red, rose, pink, green, sage, blue, or amber accents anywhere in Bloom Control.
enum RB {
    static let canvas          = Color(hex: 0xFFFFFF)
    static let sidebarBg       = Color(hex: 0xF5F5F7)
    static let sidebarSelected = Color(hex: 0xE6E6EB)
    static let container       = Color(hex: 0xF5F5F7)
    static let card            = Color(hex: 0xFAFAFB)
    static let cardHover       = Color(hex: 0xF4F4F6)
    static let cardSelected    = Color(hex: 0xFAFAFB)
    static let border          = Color(hex: 0xE6E6EA)
    static let borderHover     = Color(hex: 0xD8D8DF)
    static let borderSelected  = Color(hex: 0xE2E2E7)
    static let divider         = Color(hex: 0xE7E7EB)
    static let badgeFill       = Color(hex: 0xF0F0F3)
    static let badgeBorder     = Color(hex: 0xDFDFE5)
    static let badgeText       = Color(hex: 0x3F3F46)
    static let accent          = Color(hex: 0x141416)
    static let accentHover     = Color(hex: 0x27272B)
    static let accentInk       = Color.white
    static let roseAccent      = Color(hex: 0x141416)
    static let roseTint        = Color(hex: 0xF0F0F3)
    static let inputFill       = Color(hex: 0xF1F1F4)
    static let stepDoneFill    = Color(hex: 0xF0F0F3)
    static let stepTrack       = Color(hex: 0xE6E6EA)
    static let stepFill        = Color(hex: 0x141416)
    static let spotlight       = Color.white
    static let inkPrimary      = Color(hex: 0x141416)
    static let inkSecondary    = Color(hex: 0x63636B)
    static let inkMuted        = Color(hex: 0x8E8E96)
    static let positive        = Color(hex: 0x141416)
    static let warning         = Color(hex: 0x63636B)
    static let danger          = Color(hex: 0x141416)

    static let display     = Font.system(size: 24, weight: .semibold)
    static let groupHeader = Font.system(size: 12, weight: .semibold)
    static let section     = Font.system(size: 15, weight: .medium)
    static let body        = Font.system(size: 12.5, weight: .regular)
    static let meta        = Font.system(size: 11, weight: .regular).monospacedDigit()
    static let mono        = Font.system(size: 11, weight: .medium, design: .monospaced)
}

/// Opaque neutral stone sidebar background (no translucent vibrancy).
struct RBSidebarMaterialView: View {
    var body: some View {
        RB.sidebarBg
    }
}

struct RBCanvasBackground: View {
    var body: some View {
        RB.canvas.ignoresSafeArea()
    }
}

@MainActor
@Observable
final class RBHoverState {
    var isHovering: Bool = false
    var point: CGPoint = CGPoint(x: 120, y: 100)
}

struct RBSpotlightCard<Content: View>: View {
    let isSelected: Bool
    let hover: RBHoverState
    let onTap: (() -> Void)?
    @ViewBuilder let content: () -> Content

    init(
        isSelected: Bool = false,
        hover: RBHoverState,
        onTap: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isSelected = isSelected
        self.hover = hover
        self.onTap = onTap
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let borderColor = isSelected ? RB.borderSelected : (hover.isHovering ? RB.borderHover : RB.border)

        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(hover.isHovering ? RB.cardHover : RB.card))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1.0))
            .shadow(color: Color.black.opacity(isSelected ? 0.04 : 0.02), radius: isSelected ? 8 : 3, x: 0, y: 2)
            .contentShape(shape)
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    hover.isHovering = true
                    hover.point = pt
                case .ended:
                    hover.isHovering = false
                }
            }
            .onTapGesture { onTap?() }
            .animation(.easeOut(duration: 0.14), value: isSelected)
            .animation(.easeOut(duration: 0.14), value: hover.isHovering)
    }
}

struct RBPrimaryButton: View {
    let title: String
    let isDisabled: Bool
    let action: () -> Void
    @Bindable var hover: RBHoverState

    init(_ title: String, isDisabled: Bool = false, hover: RBHoverState, action: @escaping () -> Void) {
        self.title = title
        self.isDisabled = isDisabled
        self.hover = hover
        self.action = action
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(RB.accentInk.opacity(isDisabled ? 0.65 : 1.0))
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(shape.fill(hover.isHovering && !isDisabled ? RB.accentHover : RB.accent.opacity(isDisabled ? 0.45 : 1.0)))
                .shadow(color: Color.black.opacity(isDisabled ? 0.0 : 0.10), radius: 3, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(isDisabled)
        .onContinuousHover { phase in
            hover.isHovering = (phase != .ended)
        }
    }
}

struct RBGhostButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        let shape = Capsule()
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(RB.inkPrimary)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(shape.fill(Color.white))
                .overlay(shape.strokeBorder(RB.badgeBorder, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.04), radius: 2, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .contentShape(shape)
        .focusEffectDisabled()
    }
}

struct RBSegmentPicker<Item: Identifiable & Equatable>: View {
    let items: [Item]
    let selection: Item?
    let label: (Item) -> String
    let onSelect: (Item) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items) { item in
                let active = selection == item
                Button { onSelect(item) } label: {
                    Text(label(item))
                        .font(.system(size: 11.5, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? RB.inkPrimary : RB.inkSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.white)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color(hex: 0xDCDCE2), lineWidth: 0.75)
                                    )
                                    .shadow(color: Color.black.opacity(0.06), radius: 3, x: 0, y: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(3)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(RB.inputFill)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(RB.border, lineWidth: 1))
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: selection?.id)
    }
}

struct RBTextInput: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(RB.inkMuted))
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .font(RB.mono)
            .foregroundStyle(RB.inkPrimary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RB.inputFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isFocused ? RB.inkPrimary : RB.border, lineWidth: 1)
                    )
            }
    }
}

struct RBSecureInput: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        SecureField("", text: $text, prompt: Text(placeholder).foregroundStyle(RB.inkMuted))
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .font(RB.mono)
            .foregroundStyle(RB.inkPrimary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RB.inputFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isFocused ? RB.inkPrimary : RB.border, lineWidth: 1)
                    )
            }
    }
}

struct RBStepperHeader: View {
    let currentStep: Int
    private let labels = ["Engine", "Setup", "Access", "Activate", "Ready"]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<labels.count, id: \.self) { idx in
                let isDone = idx < currentStep
                let isActive = idx == currentStep

                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(isActive ? RB.accent : (isDone ? RB.stepDoneFill : RB.inputFill))
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .strokeBorder(isActive ? RB.accent : (isDone ? RB.borderHover : RB.border), lineWidth: 1)
                            )
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(RB.inkPrimary)
                        } else {
                            Text("\(idx + 1)")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(isActive ? Color.white : RB.inkMuted)
                        }
                    }
                    Text(labels[idx])
                        .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? RB.inkPrimary : RB.inkMuted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if idx < labels.count - 1 {
                    ZStack(alignment: .leading) {
                        Capsule().fill(RB.stepTrack).frame(width: 18, height: 2)
                        Capsule().fill(RB.accent).frame(width: idx < currentStep ? 18 : 0, height: 2)
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: currentStep)
    }
}

@MainActor
@Observable
final class RBRevealModel {
    var visible: Bool = false
}

struct RBBlurReveal<Content: View>: View {
    let model: RBRevealModel
    let trigger: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .blur(radius: model.visible ? 0 : 6)
            .opacity(model.visible ? 1 : 0)
            .offset(y: model.visible ? 0 : 5)
            .animation(.easeOut(duration: 0.26), value: model.visible)
            .task(id: trigger) {
                model.visible = false
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled else { return }
                model.visible = true
            }
    }
}
