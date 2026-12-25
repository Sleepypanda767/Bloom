import Combine
import CoreGraphics
import CoreText
import SwiftUI

public enum RoseVisualState: Equatable {
    case sleeping
    case standby
    case listening
    case working
}

/// Persisted via @StateObject so live mic updates never reset bloom progress or cause blinking.
private final class RoseAnimState: ObservableObject {
    var lastDate: Date = Date()
    var elapsed: Double = 0
    var bloom: Double = 0.14          // 0.06 sleeping bud -> 0.14 standby sprout -> 1.0 full rose
    var workEnergy: Double = 0.0      // 0 -> 1 smooth blend into harmonic ripple + golden sheen
    var smoothAudio: Double = 0.0
    var holdFullUntil: Double = 0
    var prevState: RoseVisualState = .standby
    var isHovering: Bool = false

    // High-contrast 42x34 ASCII grid sampled from 5x supersampled 210x170 rose field
    let cols = 42
    let rows = 34
    let fieldW = 210
    let fieldH = 170
    let outW = 320    // 160pt @ 2x Retina
    let outH = 264    // 132pt @ 2x Retina

    let cs = CGColorSpaceCreateDeviceRGB()
    var fieldPixels: [UInt8]
    var velvetPixels: [UInt8]
    var outPixels: [UInt8]
    var cellHash: [Double]
    var shimmerMask: [Double]

    let ctFont: CTFont
    let ctFontBold: CTFont
    let fontSizePx: CGFloat = 8.4
    var glyphsReg: [CGGlyph]
    var glyphsBold: [CGGlyph]
    var glyphAdvance: CGFloat = 5.0
    var sparkGlyphs: [CGGlyph]

    struct Ember {
        var xNorm: Double
        var life: Double
        var speed: Double
        var swayFreq: Double
        var swayAmp: Double
        var phase: Double
        var glyphIdx: Int
        var isGold: Bool
    }
    var embers: [Ember]

    // Crisp generative terminal ramp: airy shadow dots -> clean mid petals -> glowing dense rims
    private static let rampChars: [UniChar] = Array(" .:-=+*vxoO#@W".utf16)
    private static let sparkChars: [UniChar] = Array(".'*+`".utf16)

    init() {
        self.fieldPixels = [UInt8](repeating: 0, count: 210 * 170 * 4)
        self.velvetPixels = [UInt8](repeating: 0, count: 210 * 170 * 4)
        self.outPixels = [UInt8](repeating: 0, count: 320 * 264 * 4)

        let reg = CTFontCreateWithName("Menlo-Regular" as CFString, 8.4, nil)
        let bold = CTFontCreateWithName("Menlo-Bold" as CFString, 8.4, nil)
        self.ctFont = reg
        self.ctFontBold = bold

        var gReg = [CGGlyph](repeating: 0, count: Self.rampChars.count)
        var gBold = [CGGlyph](repeating: 0, count: Self.rampChars.count)
        CTFontGetGlyphsForCharacters(reg, Self.rampChars, &gReg, Self.rampChars.count)
        CTFontGetGlyphsForCharacters(bold, Self.rampChars, &gBold, Self.rampChars.count)
        self.glyphsReg = gReg
        self.glyphsBold = gBold

        var adv = CGSize.zero
        if gBold.count > 10 {
            var sample = gBold[10]
            CTFontGetAdvancesForGlyphs(bold, .horizontal, &sample, &adv, 1)
            self.glyphAdvance = adv.width
        }

        var gSpark = [CGGlyph](repeating: 0, count: Self.sparkChars.count)
        CTFontGetGlyphsForCharacters(bold, Self.sparkChars, &gSpark, Self.sparkChars.count)
        self.sparkGlyphs = gSpark

        var s: UInt64 = 20261225
        func nextRand() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double((s >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }

        let total = 42 * 34
        self.cellHash = (0..<total).map { _ in nextRand() }
        self.shimmerMask = (0..<total).map { _ in nextRand() }

        self.embers = (0..<18).map { i in
            Ember(
                xNorm: (nextRand() - 0.5) * 0.72,
                life: nextRand(),
                speed: 0.14 + nextRand() * 0.22,
                swayFreq: 1.4 + nextRand() * 2.0,
                swayAmp: 0.02 + nextRand() * 0.035,
                phase: nextRand() * .pi * 2.0,
                glyphIdx: i % Self.sparkChars.count,
                isGold: nextRand() < 0.62
            )
        }
    }

    func step(now: Date, state: RoseVisualState, audioLevel: Double) {
        let dt = min(max(now.timeIntervalSince(lastDate), 0.0), 0.06)
        lastDate = now
        elapsed += dt

        if prevState == .working && state == .standby {
            holdFullUntil = elapsed + 1.05
        }
        prevState = state

        let clampedAudio = min(max(audioLevel, 0.0), 1.0)
        smoothAudio += (clampedAudio - smoothAudio) * min(1.0, dt * 8.0)

        let targetBloom: Double
        let targetWork: Double

        switch state {
        case .sleeping:
            targetBloom = isHovering ? 0.34 : 0.06
            targetWork = 0.0
        case .standby:
            if elapsed < holdFullUntil {
                targetBloom = 1.0
                targetWork = 0.25
            } else {
                targetBloom = isHovering ? 0.64 : 0.14
                targetWork = 0.0
            }
        case .listening:
            targetBloom = 1.0 + smoothAudio * 0.06
            targetWork = 0.20
        case .working:
            targetBloom = 1.0
            targetWork = 1.0
        }

        let bloomRate = targetBloom > bloom ? 5.2 : 2.6
        bloom += (targetBloom - bloom) * min(1.0, dt * bloomRate)
        workEnergy += (targetWork - workEnergy) * min(1.0, dt * 3.6)

        let emberMul = 0.40 + workEnergy * 1.45 + (state == .listening ? 0.55 : 0.0)
        for i in 0..<embers.count {
            embers[i].life += dt * embers[i].speed * emberMul
            if embers[i].life >= 1.0 {
                embers[i].life -= 1.0
            }
        }
    }

    func renderFrame(state: RoseVisualState) -> CGImage? {
        renderRoseField(state: state)
        return renderAsciiBitmap(state: state)
    }

    /// Pass 1: Crisp 5x-supersampled open-rose anatomy (flared outer wings, sculpted dark crevices,
    /// luminous cream-gold curled rims, glowing heart spiral, distinct emerald leaves & stem).
    private func renderRoseField(state: RoseVisualState) {
        fieldPixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let cg = CGContext(
                    data: base,
                    width: fieldW,
                    height: fieldH,
                    bitsPerComponent: 8,
                    bytesPerRow: fieldW * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }

            cg.clear(CGRect(x: 0, y: 0, width: fieldW, height: fieldH))
            cg.translateBy(x: 0, y: CGFloat(fieldH))
            cg.scaleBy(x: 1, y: -1)
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)

            let w = CGFloat(fieldW)
            let h = CGFloat(fieldH)
            let cx = w * 0.5
            let b = CGFloat(min(max(bloom, 0.02), 1.12))
            let bClamp = min(b, 1.0)
            let wE = CGFloat(workEnergy)
            let sway = CGFloat(sin(elapsed * 1.05)) * (0.045 - 0.015 * wE)

            let stemBottomY = h * 0.94
            let headCenterY = lerpCG(h * 0.62, h * 0.40, easeOutCubic(bClamp))
            let stemTopY = headCenterY + lerpCG(8.0, 32.0, bClamp)

            // 1. Clean vertical emerald stem
            cg.saveGState()
            cg.beginPath()
            cg.move(to: CGPoint(x: cx, y: stemBottomY))
            cg.addQuadCurve(
                to: CGPoint(x: cx + sway * 14.0, y: stemTopY),
                control: CGPoint(x: cx + sway * 34.0, y: (stemBottomY + stemTopY) * 0.52)
            )
            cg.setLineCap(.round)
            cg.setLineWidth(lerpCG(5.5, 6.5, bClamp))
            cg.setStrokeColor(CGColor(red: 0.24, green: 0.72, blue: 0.36, alpha: 1.0))
            cg.strokePath()
            cg.restoreGState()

            // 2. Twin angled emerald leaves (cleanly separated below the rose bowl)
            let leafScale = lerpCG(0.45, 1.0, easeOutCubic(bClamp))
            let leafAnchorY = lerpCG(stemTopY + 12.0, headCenterY + 46.0, bClamp)
            let leafSpanX = lerpCG(28.0, 62.0, leafScale)
            let leafTipDY = lerpCG(-18.0, 12.0, bClamp)
            let leafW = lerpCG(11.0, 18.0, leafScale)

            drawLeaf(cg: cg, from: CGPoint(x: cx - 3.0, y: leafAnchorY), to: CGPoint(x: cx - leafSpanX, y: leafAnchorY + leafTipDY), width: leafW)
            drawLeaf(cg: cg, from: CGPoint(x: cx + 3.0, y: leafAnchorY), to: CGPoint(x: cx + leafSpanX, y: leafAnchorY + leafTipDY), width: leafW)

            // 3. Sculpted Open Rose Head (true distinct petals with dark crevices between folds!)
            cg.saveGState()
            cg.translateBy(x: cx + sway * 14.0, y: headCenterY)
            cg.rotate(by: sway * 0.40)

            let scaleX: CGFloat = lerpCG(0.84, 1.14, easeOutCubic(bClamp))
            let scaleY: CGFloat = lerpCG(1.06, 0.88, easeOutCubic(bClamp))
            cg.scaleBy(x: scaleX, y: scaleY)

            let R = lerpCG(17.0, 56.0, easeOutBack(bClamp)) * (1.0 + max(0, b - 1.0) * 0.42)
            let voiceLift = CGFloat(smoothAudio) * (state == .listening ? 0.14 : 0.0)

            func tierAnim(_ tier: Int, angle: CGFloat) -> (breath: CGFloat, twist: CGFloat, sheen: CGFloat) {
                let wave = 0.5 + 0.5 * CGFloat(sin(elapsed * 3.1 - Double(3 - tier) * 0.95))
                let breath = 1.0 + (wave - 0.5) * 0.10 * wE
                let dir: CGFloat = (tier % 2 == 0) ? 1.0 : -1.0
                let twist = CGFloat(sin(elapsed * 1.45 + Double(tier) * 1.25)) * 0.14 * dir * wE
                let sheenWave = 0.5 + 0.5 * cos(angle - CGFloat(elapsed * 2.1))
                let sheen = 0.90 + 0.18 * sheenWave * wE + 0.08 * wave * wE + voiceLift
                return (breath, twist, sheen)
            }

            // TIER 0: Wide outer flared guard petals
            let t0Open = easeOutCubic(clampCG((bClamp - 0.28) / 0.72))
            if t0Open > 0.02 {
                let outerAngles: [CGFloat] = [-2.42, -1.32, 0.0, 1.32, 2.42]
                for (idx, baseA) in outerAngles.enumerated() {
                    let a0 = tierAnim(0, angle: baseA)
                    let flutter = CGFloat(sin(elapsed * 1.6 + Double(idx) * 1.5)) * 0.03
                    let ang = baseA + a0.twist + flutter
                    let dist = R * 0.62 * lerpCG(0.32, 1.0, t0Open) * a0.breath
                    let pw = R * 0.76 * lerpCG(0.55, 1.0, t0Open)
                    let ph = R * 0.62 * lerpCG(0.55, 1.0, t0Open)
                    drawCrevicedPetal(cg: cg, dist: dist, angle: ang, width: pw, height: ph, sheen: a0.sheen, tier: 0)
                }
            }

            // TIER 1: Mid-outer cupped petals
            let t1Open = easeOutCubic(clampCG((bClamp - 0.16) / 0.84))
            if t1Open > 0.02 {
                let midAngles: [CGFloat] = [-1.92, -0.66, 0.66, 1.92, 3.14]
                for (idx, baseA) in midAngles.enumerated() {
                    let a1 = tierAnim(1, angle: baseA)
                    let flutter = CGFloat(sin(elapsed * 1.8 + Double(idx) * 1.3 + 2.0)) * 0.03
                    let ang = baseA + a1.twist + flutter
                    let dist = R * 0.44 * lerpCG(0.32, 1.0, t1Open) * a1.breath
                    let pw = R * 0.62 * lerpCG(0.55, 1.0, t1Open)
                    let ph = R * 0.52 * lerpCG(0.55, 1.0, t1Open)
                    drawCrevicedPetal(cg: cg, dist: dist, angle: ang, width: pw, height: ph, sheen: a1.sheen, tier: 1)
                }
            }

            // TIER 2: Inner bowl petals
            let t2Open = easeOutCubic(clampCG((bClamp - 0.05) / 0.95))
            if t2Open > 0.02 {
                let innerAngles: [CGFloat] = [-2.35, -0.78, 0.78, 2.35]
                for (idx, baseA) in innerAngles.enumerated() {
                    let a2 = tierAnim(2, angle: baseA)
                    let ang = baseA + a2.twist + CGFloat(sin(elapsed * 2.0 + Double(idx))) * 0.025
                    let dist = R * 0.27 * lerpCG(0.34, 1.0, t2Open) * a2.breath
                    let pw = R * 0.46 * lerpCG(0.58, 1.0, t2Open)
                    let ph = R * 0.40 * lerpCG(0.58, 1.0, t2Open)
                    drawCrevicedPetal(cg: cg, dist: dist, angle: ang, width: pw, height: ph, sheen: a2.sheen, tier: 2)
                }
            }

            // TIER 3: Deep velvet heart throat + crisp luminous cream-gold rose spiral
            let throatR = R * lerpCG(0.38, 0.26, bClamp)
            cg.setFillColor(CGColor(red: 0.04, green: 0.004, blue: 0.015, alpha: 0.96))
            cg.fillEllipse(in: CGRect(x: -throatR, y: -throatR * 0.92, width: throatR * 2, height: throatR * 1.84))

            let spiralR = R * lerpCG(0.34, 0.25, bClamp) * (1.0 + CGFloat(sin(elapsed * 3.0)) * 0.07 * wE)
            cg.saveGState()
            cg.rotate(by: CGFloat(elapsed * (0.22 + 1.15 * Double(wE))))
            cg.beginPath()
            let steps = 54
            for s in 0...steps {
                let p = CGFloat(s) / CGFloat(steps)
                let a = p * .pi * 4.4
                let r = spiralR * (1.0 - p * 0.86)
                let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
                if s == 0 { cg.move(to: pt) } else { cg.addLine(to: pt) }
            }
            cg.setLineWidth(3.6)
            cg.setLineCap(.round)
            cg.setStrokeColor(CGColor(red: 1.0, green: 0.92, blue: 0.78, alpha: 1.0))
            cg.strokePath()
            cg.restoreGState()

            cg.restoreGState()
        }
    }

    private func drawLeaf(cg: CGContext, from p0: CGPoint, to p1: CGPoint, width: CGFloat) {
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = max(1.0, hypot(dx, dy))
        let nx = -dy / len * width, ny = dx / len * width

        let path = CGMutablePath()
        path.move(to: p0)
        path.addCurve(to: p1, control1: CGPoint(x: p0.x + dx * 0.26 + nx, y: p0.y + dy * 0.26 + ny), control2: CGPoint(x: p0.x + dx * 0.74 + nx * 0.72, y: p0.y + dy * 0.74 + ny * 0.72))
        path.addCurve(to: p0, control1: CGPoint(x: p0.x + dx * 0.74 - nx * 0.72, y: p0.y + dy * 0.74 - ny * 0.72), control2: CGPoint(x: p0.x + dx * 0.26 - nx, y: p0.y + dy * 0.26 - ny))
        path.closeSubpath()

        cg.saveGState()
        cg.addPath(path)
        cg.clip()
        let colors = [
            CGColor(red: 0.08, green: 0.32, blue: 0.16, alpha: 1.0),
            CGColor(red: 0.26, green: 0.78, blue: 0.42, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
            cg.drawLinearGradient(grad, start: p0, end: p1, options: [])
        }
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(path)
        cg.setLineWidth(3.0)
        cg.setStrokeColor(CGColor(red: 0.62, green: 0.98, blue: 0.64, alpha: 0.96))
        cg.strokePath()
        cg.restoreGState()
    }

    private func drawCrevicedPetal(
        cg: CGContext,
        dist: CGFloat,
        angle: CGFloat,
        width: CGFloat,
        height: CGFloat,
        sheen: CGFloat,
        tier: Int
    ) {
        cg.saveGState()
        cg.rotate(by: angle)
        cg.translateBy(x: 0, y: -dist)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: height * 0.44))
        path.addCurve(
            to: CGPoint(x: -width * 0.56, y: -height * 0.14),
            control1: CGPoint(x: -width * 0.46, y: height * 0.36),
            control2: CGPoint(x: -width * 0.64, y: height * 0.10)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: -height * 0.54),
            control1: CGPoint(x: -width * 0.46, y: -height * 0.56),
            control2: CGPoint(x: -width * 0.16, y: -height * 0.62)
        )
        path.addCurve(
            to: CGPoint(x: width * 0.56, y: -height * 0.14),
            control1: CGPoint(x: width * 0.16, y: -height * 0.62),
            control2: CGPoint(x: width * 0.46, y: -height * 0.56)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: height * 0.44),
            control1: CGPoint(x: width * 0.64, y: height * 0.10),
            control2: CGPoint(x: width * 0.46, y: height * 0.36)
        )
        path.closeSubpath()

        // Step A: Wide deep dark crevice UNDER the outer edge of this petal
        cg.saveGState()
        cg.addPath(path)
        cg.setLineWidth(6.8)
        cg.setLineJoin(.round)
        cg.setStrokeColor(CGColor(red: 0.02, green: 0.002, blue: 0.01, alpha: 0.98))
        cg.strokePath()
        cg.restoreGState()

        // Step B: Vivid jewel-crimson to glowing coral gradient
        cg.saveGState()
        cg.addPath(path)
        cg.clip()
        let baseR: CGFloat = tier == 0 ? 0.18 : 0.24
        let midR: CGFloat = min(1.0, 0.86 * sheen)
        let midG: CGFloat = min(1.0, 0.14 * sheen)
        let midB: CGFloat = min(1.0, 0.26 * sheen)
        let topR: CGFloat = 1.0
        let topG: CGFloat = min(1.0, 0.48 * sheen)
        let topB: CGFloat = min(1.0, 0.46 * sheen)

        let colors = [
            CGColor(red: baseR, green: 0.015, blue: 0.055, alpha: 1.0),
            CGColor(red: midR, green: midG, blue: midB, alpha: 1.0),
            CGColor(red: topR, green: topG, blue: topB, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.56, 1.0]) {
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: 0, y: height * 0.44),
                end: CGPoint(x: 0, y: -height * 0.56),
                options: []
            )
        }
        cg.restoreGState()

        // Step C: Crisp luminous warm cream-gold curled rim along upper petal edge ONLY
        let rim = CGMutablePath()
        rim.move(to: CGPoint(x: -width * 0.52, y: -height * 0.14))
        rim.addCurve(
            to: CGPoint(x: 0, y: -height * 0.53),
            control1: CGPoint(x: -width * 0.42, y: -height * 0.54),
            control2: CGPoint(x: -width * 0.16, y: -height * 0.60)
        )
        rim.addCurve(
            to: CGPoint(x: width * 0.52, y: -height * 0.14),
            control1: CGPoint(x: width * 0.16, y: -height * 0.60),
            control2: CGPoint(x: width * 0.42, y: -height * 0.54)
        )
        cg.addPath(rim)
        cg.setLineCap(.round)
        cg.setLineWidth(3.4)
        cg.setStrokeColor(CGColor(
            red: 1.0,
            green: min(1.0, 0.90 * sheen),
            blue: min(1.0, 0.74 * sheen),
            alpha: 1.0
        ))
        cg.strokePath()

        cg.restoreGState()
    }

    /// Pass 2: Render crisp floating Retina ASCII with per-glyph velvet shadow & warm rim bloom
    private func renderAsciiBitmap(state: RoseVisualState) -> CGImage? {
        var result: CGImage?
        outPixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let cg = CGContext(
                    data: base,
                    width: outW,
                    height: outH,
                    bitsPerComponent: 8,
                    bytesPerRow: outW * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }

            let w = CGFloat(outW)
            let h = CGFloat(outH)
            cg.clear(CGRect(x: 0, y: 0, width: w, height: h))
            cg.textMatrix = .identity
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setAllowsFontSmoothing(true)

            let cellW = w / CGFloat(cols)
            let cellH = h / CGFloat(rows)
            let bNorm = CGFloat(min(max(bloom, 0.05), 1.0))
            let wE = CGFloat(workEnergy)
            let auraCenter = CGPoint(x: w * 0.5, y: lerpCG(h * 0.38, h * 0.56, bNorm))
            let auraR = lerpCG(w * 0.22, w * 0.46, bNorm)

            // 1. Subtle, feather-soft warm atmospheric rose-gold aura
            let glowAlpha: CGFloat = 0.10 + 0.10 * wE + (state == .listening ? 0.06 : 0.0)
            let glowColors = [
                CGColor(red: 1.0, green: 0.38, blue: 0.34, alpha: glowAlpha),
                CGColor(red: 0.88, green: 0.12, blue: 0.24, alpha: glowAlpha * 0.32),
                CGColor(red: 0.88, green: 0.12, blue: 0.24, alpha: 0.0)
            ] as CFArray
            if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 0.48, 1.0]) {
                cg.drawRadialGradient(glow, startCenter: auraCenter, startRadius: 2, endCenter: auraCenter, endRadius: auraR, options: [])
            }

            // 1b. Exact-fit smooth dark-velvet flower silhouette behind the ASCII glyphs.
            //     Invisible on dark apps, stops bright white pages from bleeding through character gaps.
            let totalFieldBytes = fieldW * fieldH * 4
            var i = 0
            while i < totalFieldBytes {
                let a = fieldPixels[i + 3]
                if a == 0 {
                    velvetPixels[i] = 0
                    velvetPixels[i + 1] = 0
                    velvetPixels[i + 2] = 0
                    velvetPixels[i + 3] = 0
                } else {
                    // Preserve petal/leaf hue in deep velvet dark (premultiplied invariant strictly preserved)
                    velvetPixels[i]     = UInt8(min(255.0, Double(fieldPixels[i]) * 0.16))
                    velvetPixels[i + 1] = UInt8(min(255.0, Double(fieldPixels[i + 1]) * 0.16))
                    velvetPixels[i + 2] = UInt8(min(255.0, Double(fieldPixels[i + 2]) * 0.16))
                    velvetPixels[i + 3] = UInt8(min(255.0, Double(a) * 0.86))
                }
                i += 4
            }

            velvetPixels.withUnsafeMutableBytes { vBuf in
                if let vBase = vBuf.baseAddress,
                   let vCtx = CGContext(
                    data: vBase,
                    width: fieldW,
                    height: fieldH,
                    bitsPerComponent: 8,
                    bytesPerRow: fieldW * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                   ),
                   let velvetImg = vCtx.makeImage() {
                    cg.saveGState()
                    cg.interpolationQuality = .high
                    cg.setShadow(
                        offset: CGSize(width: 0, height: -1.5),
                        blur: 5.0,
                        color: CGColor(red: 0.05, green: 0.005, blue: 0.015, alpha: 0.36)
                    )
                    cg.draw(velvetImg, in: CGRect(x: 0, y: 0, width: w, height: h))
                    cg.restoreGState()
                }
            }

            struct CellDraw {
                var pos: CGPoint
                var glyph: CGGlyph
                var isBold: Bool
                var r: CGFloat
                var g: CGFloat
                var b: CGFloat
                var a: CGFloat
                var lum: Double
            }
            var cells: [CellDraw] = []
            cells.reserveCapacity(680)

            let rampCount = Self.rampChars.count
            let tNow = elapsed

            for r in 0..<rows {
                let qy = h - (CGFloat(r) + 0.5) * cellH - fontSizePx * 0.32
                let by0 = r * 5 + 1
                for c in 0..<cols {
                    let bx0 = c * 5 + 1
                    var sr = 0.0, sg = 0.0, sb = 0.0, sa = 0.0
                    for dy in 0..<3 {
                        let rowOff = (by0 + dy) * fieldW
                        for dx in 0..<3 {
                            let idx = (rowOff + bx0 + dx) * 4
                            sr += Double(fieldPixels[idx])
                            sg += Double(fieldPixels[idx + 1])
                            sb += Double(fieldPixels[idx + 2])
                            sa += Double(fieldPixels[idx + 3])
                        }
                    }
                    let alpha = sa / (9.0 * 255.0)
                    if alpha < 0.14 { continue }

                    let R = (sr / (9.0 * 255.0)) / alpha
                    let G = (sg / (9.0 * 255.0)) / alpha
                    let B = (sb / (9.0 * 255.0)) / alpha

                    let lum = min(1.0, max(R, max(G, B)) * (0.42 + 0.58 * alpha))
                    if lum < 0.11 { continue }

                    let cellIdx = r * cols + c
                    let shimmer = shimmerMask[cellIdx] < (0.04 + 0.055 * workEnergy)
                        ? Int(floor(tNow * (3.4 + 2.6 * workEnergy) + cellHash[cellIdx] * 12.0)) % 2
                        : 0

                    let mapped = pow(lum, 1.15) * Double(rampCount - 1)
                    let level = min(rampCount - 1, max(1, Int(mapped) + shimmer))

                    let isBold = lum > 0.56
                    let glyph = isBold ? glyphsBold[level] : glyphsReg[level]
                    let pos = CGPoint(x: (CGFloat(c) + 0.5) * cellW - glyphAdvance * 0.5, y: qy)

                    cells.append(CellDraw(
                        pos: pos,
                        glyph: glyph,
                        isBold: isBold,
                        r: CGFloat(min(1.0, R * 1.08)),
                        g: CGFloat(min(1.0, G * 1.06)),
                        b: CGFloat(min(1.0, B * 1.06)),
                        a: CGFloat(min(1.0, alpha * (0.90 + 0.15 * lum))),
                        lum: lum
                    ))
                }
            }

            // 2. Main crisp ASCII pass with tight per-glyph dark-crimson micro-shadow
            cg.saveGState()
            cg.setShadow(
                offset: .zero,
                blur: 3.4,
                color: CGColor(red: 0.07, green: 0.008, blue: 0.025, alpha: 0.90)
            )
            for item in cells {
                cg.setFillColor(red: item.r, green: item.g, blue: item.b, alpha: item.a)
                var g = item.glyph
                var p = item.pos
                CTFontDrawGlyphs(item.isBold ? ctFontBold : ctFont, &g, &p, 1, cg)
            }
            cg.restoreGState()

            // 3. Soft warm neon bloom pass ONLY on glowing curled petal rims & heart spiral
            cg.saveGState()
            cg.setShadow(
                offset: .zero,
                blur: 6.0,
                color: CGColor(red: 1.0, green: 0.48, blue: 0.36, alpha: 0.68)
            )
            for item in cells where item.lum > 0.78 {
                cg.setFillColor(red: item.r, green: item.g, blue: item.b, alpha: 0.95)
                var g = item.glyph
                var p = item.pos
                CTFontDrawGlyphs(ctFontBold, &g, &p, 1, cg)
            }
            cg.restoreGState()

            // 4. Delicate rising ASCII pollen embers around the bloom
            cg.saveGState()
            cg.setShadow(
                offset: .zero,
                blur: 2.5,
                color: CGColor(red: 0.12, green: 0.02, blue: 0.04, alpha: 0.75)
            )
            let emberAlphaBase = state == .sleeping ? 0.18 : (state == .standby ? 0.38 : 0.92)
            for em in embers {
                let p = em.life
                let fadeIn = min(1.0, p / 0.18)
                let fadeOut = max(0.0, 1.0 - max(0.0, (p - 0.65) / 0.35))
                let twinkle = 0.55 + 0.45 * sin(tNow * 4.2 + em.phase)
                let a = CGFloat(fadeIn * fadeOut * twinkle * emberAlphaBase)
                if a < 0.06 { continue }

                let spread = Double(lerpCG(0.42, 0.96, bNorm))
                let ex = w * 0.5 + CGFloat((em.xNorm * spread + sin(tNow * em.swayFreq + em.phase) * em.swayAmp)) * w
                let ey = auraCenter.y - auraR * 0.18 + CGFloat(p) * (auraR * 1.18)

                if em.isGold {
                    cg.setFillColor(red: 1.0, green: 0.92, blue: 0.72, alpha: a)
                } else {
                    cg.setFillColor(red: 1.0, green: 0.52, blue: 0.56, alpha: a)
                }
                var g = sparkGlyphs[em.glyphIdx]
                var pos = CGPoint(x: ex, y: ey)
                CTFontDrawGlyphs(ctFontBold, &g, &pos, 1, cg)
            }
            cg.restoreGState()

            result = cg.makeImage()
        }
        return result
    }
}

private func clampCG(_ v: CGFloat, _ a: CGFloat = 0, _ b: CGFloat = 1) -> CGFloat {
    min(max(v, a), b)
}
private func lerpCG(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    a + (b - a) * t
}
private func easeOutCubic(_ t: CGFloat) -> CGFloat {
    let x = 1.0 - clampCG(t)
    return 1.0 - x * x * x
}
private func easeOutBack(_ t: CGFloat) -> CGFloat {
    let x = clampCG(t) - 1.0
    let c1: CGFloat = 1.25
    let c3 = c1 + 1.0
    return 1.0 + c3 * x * x * x + c1 * x * x
}

public struct AsciiRoseView: View {
    public let state: RoseVisualState
    public let audioLevel: Double
    public var width: CGFloat
    public var height: CGFloat

    @StateObject private var animator = RoseAnimState()

    public init(
        state: RoseVisualState,
        audioLevel: Double = 0,
        width: CGFloat = 160,
        height: CGFloat = 132
    ) {
        self.state = state
        self.audioLevel = audioLevel
        self.width = width
        self.height = height
    }

    public var body: some View {
        let fpsInterval: Double = (state == .listening || state == .working) ? (1.0 / 24.0) : (1.0 / 12.0)

        TimelineView(.animation(minimumInterval: fpsInterval)) { timeline in
            Canvas(opaque: false, rendersAsynchronously: false) { ctx, size in
                animator.step(now: timeline.date, state: state, audioLevel: audioLevel)
                if let img = animator.renderFrame(state: state) {
                    ctx.draw(Image(decorative: img, scale: 2.0), in: CGRect(origin: .zero, size: size))
                }
            }
            .frame(width: width, height: height)
        }
        .onHover { hovering in
            animator.isHovering = hovering
        }
        .accessibilityLabel("Bloom Assistant")
    }
}
