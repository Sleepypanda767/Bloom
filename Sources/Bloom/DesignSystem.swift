import SwiftUI
import AppKit

enum BloomTheme {
    // Palette
    static let warmAlabaster = Color(hex: 0xFAF7F2)
    static let warmStone = Color(hex: 0xE6DFD3)
    static let deepCharcoal = Color(hex: 0x1C1917)
    static let terracotta = Color(hex: 0xD97757)
    static let warmSage = Color(hex: 0x6B8E78)

    static let warmAlabasterNS = NSColor(srgbRed: 250 / 255, green: 247 / 255, blue: 242 / 255, alpha: 0.88)
    static let warmStoneNS = NSColor(srgbRed: 230 / 255, green: 223 / 255, blue: 211 / 255, alpha: 1.0)
    static let deepCharcoalNS = NSColor(srgbRed: 28 / 255, green: 25 / 255, blue: 23 / 255, alpha: 1.0)
    static let terracottaNS = NSColor(srgbRed: 217 / 255, green: 119 / 255, blue: 87 / 255, alpha: 1.0)
    static let warmSageNS = NSColor(srgbRed: 107 / 255, green: 142 / 255, blue: 120 / 255, alpha: 1.0)

    // Typography
    static func labelFont(size: CGFloat = 13, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
