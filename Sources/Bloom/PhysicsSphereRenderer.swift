import SwiftUI
import MetalKit
import AppKit
import CoreText
import simd

public enum SphereVisualMode: Equatable {
    case idle
    case listening
    case working
    case confirming
}

private struct GlyphInstance {
    var posSize: SIMD4<Float>    // x, y (NDC), halfW, halfH (NDC)
    var colorAlpha: SIMD4<Float> // r, g, b, alpha
    var uvRect: SIMD4<Float>     // u0, v0, du, dv
}

private struct ASCIIParticle {
    var basePos: SIMD3<Float>    // Unit-sphere direction
    var baseRadius: Float        // Slight shell thickness (0.88...1.04)
    var radialOffset: Float      // Dynamic spring displacement
    var radialVel: Float         // Dynamic spring velocity
    var swirlOffset: Float       // Tangential physics jitter
    var swirlVel: Float
    var springK: Float           // Per-particle stiffness for organic wave lag
    var damping: Float
    var glyphIndex: Int          // 0...63 in 8x8 atlas
    var phase: Float
    var sizeJitter: Float
}

public struct PhysicsSphereView: NSViewRepresentable {
    public var mode: SphereVisualMode
    public var micLevel: Double
    public var isPaused: Bool

    public init(mode: SphereVisualMode, micLevel: Double = 0.0, isPaused: Bool = false) {
        self.mode = mode
        self.micLevel = micLevel
        self.isPaused = isPaused
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.wantsLayer = true
        view.layer?.isOpaque = false
        (view.layer as? CAMetalLayer)?.isOpaque = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = isPaused
        view.delegate = context.coordinator

        context.coordinator.setup(device: view.device)
        context.coordinator.update(mode: mode, micLevel: Float(micLevel), isPaused: isPaused)
        return view
    }

    public func updateNSView(_ nsView: MTKView, context: Context) {
        nsView.layer?.isOpaque = false
        (nsView.layer as? CAMetalLayer)?.isOpaque = false
        nsView.isPaused = isPaused
        context.coordinator.update(mode: mode, micLevel: Float(micLevel), isPaused: isPaused)
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        private static let particleCount = 300
        private static let gridCols = 8
        private static let atlasSize = 1024
        private static let bufferRingCount = 3

        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var glyphAtlas: MTLTexture?
        private var instanceBuffers: [MTLBuffer] = []
        private var bufferIndex = 0

        private var particles: [ASCIIParticle] = []
        private var sortedWork: [(idx: Int, px: Float, py: Float, pz: Float, persp: Float)] = []

        // External state
        private var mode: SphereVisualMode = .idle
        private var targetMicLevel: Float = 0.0
        private var prevMicLevel: Float = 0.0
        private var wasPaused: Bool = true

        // Global dynamic physics state
        private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
        private var elapsedTime: Float = 0.0
        private var wavePhase: Float = 0.0

        private var scale: Float = 0.05
        private var scaleVel: Float = 0.0
        private var voiceEnergy: Float = 0.0
        private var voiceVel: Float = 0.0

        private var rot = SIMD3<Float>(0.22, 0.0, 0.0)
        private var angVel = SIMD3<Float>(0.12, 0.45, 0.04)

        private var stateMix: Float = 0.0 // 0 = white, 1 = luminous blue
        private var opacity: Float = 0.0

        // Deterministic lightweight RNG for smooth organic variety
        private var rngState: UInt64 = 0x9E3779B97F4A7C15

        private func nextUnitFloat() -> Float {
            rngState ^= rngState >> 12
            rngState ^= rngState << 25
            rngState ^= rngState >> 27
            let val = rngState &* 2685821657736338717
            return Float(val & 0xFFFFFF) / Float(0x1000000)
        }

        func setup(device: MTLDevice?) {
            guard let device else { return }
            self.commandQueue = device.makeCommandQueue()
            self.glyphAtlas = buildGlyphAtlas(device: device)
            buildParticles()

            let stride = MemoryLayout<GlyphInstance>.stride
            let byteCount = Self.particleCount * stride
            self.instanceBuffers = (0..<Self.bufferRingCount).compactMap { _ in
                device.makeBuffer(length: byteCount, options: .storageModeShared)
            }

            do {
                let library = try device.makeLibrary(source: Self.metalShaderSource, options: nil)
                guard let vFunc = library.makeFunction(name: "glyphVertex"),
                      let fFunc = library.makeFunction(name: "glyphFragment") else {
                    return
                }

                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vFunc
                desc.fragmentFunction = fFunc
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                desc.colorAttachments[0].isBlendingEnabled = true
                // Premultiplied alpha blending (zero muddy halos over desktop)
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

                self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                print("[PhysicsSphere ERROR] Metal shader compile failed: \(error)")
            }
        }

        private func buildParticles() {
            particles.removeAll(keepingCapacity: true)
            particles.reserveCapacity(Self.particleCount)
            sortedWork.reserveCapacity(Self.particleCount)

            let goldenAngle: Float = .pi * (3.0 - sqrt(5.0))
            let n = Float(Self.particleCount)

            for i in 0..<Self.particleCount {
                // Fibonacci sphere distribution for an even, crisp 3D spherical shell
                let y = 1.0 - (Float(i) / (n - 1.0)) * 2.0
                let radiusAtY = sqrt(max(0.0, 1.0 - y * y))
                let theta = goldenAngle * Float(i)

                let dir = normalize(SIMD3<Float>(
                    cos(theta) * radiusAtY,
                    y,
                    sin(theta) * radiusAtY
                ))

                let shellR = 0.89 + nextUnitFloat() * 0.14
                let p = ASCIIParticle(
                    basePos: dir,
                    baseRadius: shellR,
                    radialOffset: 0.0,
                    radialVel: 0.0,
                    swirlOffset: 0.0,
                    swirlVel: 0.0,
                    springK: 115.0 + nextUnitFloat() * 65.0,
                    damping: 9.5 + nextUnitFloat() * 3.5,
                    glyphIndex: Int(nextUnitFloat() * 64.0) % 64,
                    phase: nextUnitFloat() * .pi * 2.0,
                    sizeJitter: 0.88 + nextUnitFloat() * 0.24
                )
                particles.append(p)
            }
        }

        private func buildGlyphAtlas(device: MTLDevice) -> MTLTexture? {
            // 64 crisp alphanumeric + minimal technical ASCII characters
            let charset = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ09")
            let size = Self.atlasSize
            let cols = Self.gridCols
            let cellSize = CGFloat(size / cols) // 128 px per cell

            var fillBytes = [UInt8](repeating: 0, count: size * size)
            var strokeBytes = [UInt8](repeating: 0, count: size * size)

            let colorSpace = CGColorSpaceCreateDeviceGray()
            let font = NSFont.monospacedSystemFont(ofSize: 74, weight: .bold)

            let drawPass: (inout [UInt8], CGTextDrawingMode, CGFloat) -> Void = { buffer, drawMode, lineWidth in
                buffer.withUnsafeMutableBytes { rawPtr in
                    guard let baseAddr = rawPtr.baseAddress,
                          let ctx = CGContext(
                            data: baseAddr,
                            width: size,
                            height: size,
                            bitsPerComponent: 8,
                            bytesPerRow: size,
                            space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.none.rawValue
                          ) else { return }

                    ctx.setAllowsAntialiasing(true)
                    ctx.setShouldAntialias(true)
                    ctx.setAllowsFontSmoothing(true)
                    ctx.setFillColor(gray: 1.0, alpha: 1.0)
                    ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
                    ctx.setLineWidth(lineWidth)
                    ctx.setLineJoin(.round)
                    ctx.setLineCap(.round)
                    ctx.setTextDrawingMode(drawMode)
                    ctx.textMatrix = .identity

                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): kCFBooleanTrue!
                    ]

                    for idx in 0..<64 {
                        let col = idx % cols
                        let row = idx / cols
                        // CG y=0 is bottom; map row 0 to top of texture (v=0)
                        let cellX = CGFloat(col) * cellSize
                        let cellY = CGFloat(cols - 1 - row) * cellSize

                        let str = String(charset[idx % charset.count])
                        let attrStr = NSAttributedString(string: str, attributes: attrs)
                        let line = CTLineCreateWithAttributedString(attrStr)
                        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

                        let drawX = cellX + (cellSize - bounds.width) * 0.5 - bounds.origin.x
                        let drawY = cellY + (cellSize - bounds.height) * 0.5 - bounds.origin.y

                        ctx.textPosition = CGPoint(x: drawX, y: drawY)
                        CTLineDraw(line, ctx)
                    }
                }
            }

            // Pass 1: crisp letter fill; Pass 2: tight micro-outline for legibility on white pages
            drawPass(&fillBytes, .fill, 0)
            drawPass(&strokeBytes, .stroke, 12.0)

            // Pack R = fill, G = max(fill, stroke) into single RGBA8Unorm texture
            var rgbaBytes = [UInt8](repeating: 0, count: size * size * 4)
            for i in 0..<(size * size) {
                let f = fillBytes[i]
                let s = max(f, strokeBytes[i])
                let o = i * 4
                rgbaBytes[o + 0] = f
                rgbaBytes[o + 1] = s
                rgbaBytes[o + 2] = 0
                rgbaBytes[o + 3] = 255
            }

            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: size,
                height: size,
                mipmapped: false
            )
            texDesc.usage = [.shaderRead]
            guard let texture = device.makeTexture(descriptor: texDesc) else { return nil }

            rgbaBytes.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    texture.replace(
                        region: MTLRegionMake2D(0, 0, size, size),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: size * 4
                    )
                }
            }
            return texture
        }

        func update(mode newMode: SphereVisualMode, micLevel: Float, isPaused: Bool) {
            let clampedMic = min(max(micLevel, 0.0), 1.0)

            // Elastic pop-in impulse when waking from hidden/paused
            if wasPaused && !isPaused {
                lastFrameTime = CACurrentMediaTime()
                scale = 0.12
                scaleVel = 3.4
                opacity = 0.0
                for i in 0..<particles.count {
                    particles[i].radialOffset = -0.22
                    particles[i].radialVel = 1.6 + nextUnitFloat() * 1.4
                }
            }

            // Physical state-transition impulse
            if newMode != self.mode {
                if newMode == .working {
                    scaleVel += 1.0
                    for i in 0..<particles.count {
                        particles[i].radialVel += 0.9 * sin(particles[i].phase + elapsedTime)
                        particles[i].swirlVel += 0.65
                    }
                } else if newMode == .listening {
                    scaleVel += 1.2
                }
            }

            // Voice onset sends an acoustic impulse through the particle springs
            let micRise = max(0.0, clampedMic - prevMicLevel)
            if micRise > 0.035 && newMode == .listening {
                voiceVel += micRise * 7.0
                let impulse = micRise * 2.8
                for i in 0..<particles.count {
                    let wave = 0.55 + 0.45 * sin(particles[i].basePos.y * 4.2 + wavePhase * 2.0)
                    particles[i].radialVel += impulse * wave
                }
            }

            self.prevMicLevel = clampedMic
            self.targetMicLevel = clampedMic
            self.mode = newMode
            self.wasPaused = isPaused
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let pipelineState,
                  let commandQueue,
                  let glyphAtlas,
                  !instanceBuffers.isEmpty,
                  let descriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return
            }

            let now = CACurrentMediaTime()
            let dt = Float(min(max(now - lastFrameTime, 1.0 / 240.0), 1.0 / 30.0))
            lastFrameTime = now
            elapsedTime += dt

            stepPhysics(dt: dt)

            let aspect = Float(max(view.drawableSize.width, 1.0) / max(view.drawableSize.height, 1.0))
            let invAspect: Float = 1.0 / max(aspect, 0.001)

            // Zero-G subtle float
            let floatX = sin(elapsedTime * 1.15) * 0.020
            let floatY = cos(elapsedTime * 0.90) * 0.024

            let cameraDist: Float = 3.25
            let focal: Float = 1.98

            // Transform particles into 3D view space and sort back-to-front
            sortedWork.removeAll(keepingCapacity: true)
            for i in 0..<particles.count {
                let p = particles[i]
                let r = max(0.25, (p.baseRadius + p.radialOffset) * max(scale, 0.01))

                // Apply subtle per-particle swirl around Y before global 3D sphere rotation
                let cs = cos(p.swirlOffset)
                let sn = sin(p.swirlOffset)
                let localPos = SIMD3<Float>(
                    p.basePos.x * cs - p.basePos.z * sn,
                    p.basePos.y,
                    p.basePos.x * sn + p.basePos.z * cs
                ) * r

                let rotated = rotate3D(localPos, angles: rot)
                let denom = max(0.5, cameraDist - rotated.z)
                let persp = focal / denom

                let ndcX = (rotated.x * persp) * invAspect + floatX
                let ndcY = (rotated.y * persp) + floatY

                sortedWork.append((idx: i, px: ndcX, py: ndcY, pz: rotated.z, persp: persp))
            }

            // Painter's algorithm: farthest (-z) first, closest (+z) last
            sortedWork.sort { $0.pz < $1.pz }

            // Write into current ring buffer
            bufferIndex = (bufferIndex + 1) % instanceBuffers.count
            let activeBuffer = instanceBuffers[bufferIndex]
            let dst = activeBuffer.contents().bindMemory(to: GlyphInstance.self, capacity: Self.particleCount)

            let cellUV: Float = 1.0 / Float(Self.gridCols)
            let uvPad: Float = 0.004

            // State colors: Listening = crisp pure white, Working = luminous electric blue
            let whiteFront = SIMD3<Float>(1.00, 1.00, 1.00)
            let whiteBack  = SIMD3<Float>(0.76, 0.80, 0.88)

            let blueFront  = SIMD3<Float>(0.55, 0.88, 1.00)
            let blueBack   = SIMD3<Float>(0.18, 0.56, 1.00)

            let frontCol = mix3(whiteFront, blueFront, stateMix)
            let backCol  = mix3(whiteBack,  blueBack,  stateMix)

            var visibleCount = 0
            if scale > 0.02 && opacity > 0.01 {
                for item in sortedWork {
                    let p = particles[item.idx]

                    // Depth factor: 0.0 at back of sphere, 1.0 at front of sphere
                    let depth01 = clamp((item.pz + 1.05) / 2.10, 0.0, 1.0)

                    // Smooth glyph swap only when tucked on the back half so front letters stay readable
                    if item.pz < -0.55 && nextUnitFloat() < (dt * 0.45) {
                        particles[item.idx].glyphIndex = Int(nextUnitFloat() * 64.0) % 64
                    }

                    // Crisp readable glyph size scaled by real 3D perspective
                    let baseHalf: Float = 0.078 * p.sizeJitter * (0.72 + 0.44 * depth01) * (item.persp / 0.62)
                    let halfW = baseHalf * invAspect
                    let halfH = baseHalf

                    // Front letters crisp & bright; back letters softer for clear 3D depth
                    let depthAlpha = 0.24 + 0.76 * pow(depth01, 1.25)
                    let alpha = depthAlpha * opacity
                    let col = mix3(backCol, frontCol, pow(depth01, 0.85))

                    let colIdx = p.glyphIndex % Self.gridCols
                    let rowIdx = p.glyphIndex / Self.gridCols
                    let u0 = Float(colIdx) * cellUV + uvPad
                    let v0 = Float(rowIdx) * cellUV + uvPad
                    let du = cellUV - uvPad * 2.0
                    let dv = cellUV - uvPad * 2.0

                    dst[visibleCount] = GlyphInstance(
                        posSize: SIMD4<Float>(item.px, item.py, halfW, halfH),
                        colorAlpha: SIMD4<Float>(col.x, col.y, col.z, alpha),
                        uvRect: SIMD4<Float>(u0, v0, du, dv)
                    )
                    visibleCount += 1
                }
            }

            if visibleCount > 0 {
                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBuffer(activeBuffer, offset: 0, index: 0)
                encoder.setFragmentTexture(glyphAtlas, index: 0)
                encoder.drawPrimitives(
                    type: .triangleStrip,
                    vertexStart: 0,
                    vertexCount: 4,
                    instanceCount: visibleCount
                )
            }

            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private func stepPhysics(dt: Float) {
            // Global scale spring
            let targetScale: Float = (mode == .idle) ? 0.0 : (1.0 + voiceEnergy * 0.08)
            let scaleForce = (targetScale - scale) * 210.0 - scaleVel * 16.0
            scaleVel += scaleForce * dt
            scale += scaleVel * dt

            // Voice energy damped oscillator
            let desiredVoice: Float = (mode == .listening) ? targetMicLevel : 0.0
            let voiceForce = (desiredVoice - voiceEnergy) * 85.0 - voiceVel * 11.5
            voiceVel += voiceForce * dt
            voiceEnergy = clamp(voiceEnergy + voiceVel * dt, 0.0, 1.25)

            // Readable slow 3D revolve with smooth rotational inertia
            let targetAngVel: SIMD3<Float>
            let targetStateMix: Float
            let targetOpacity: Float
            let waveSpeed: Float
            let waveAmp: Float

            switch mode {
            case .listening:
                targetAngVel = SIMD3<Float>(0.14, 0.52 + voiceEnergy * 0.45, 0.05)
                targetStateMix = 0.0
                targetOpacity = 1.0
                waveSpeed = 2.6 + voiceEnergy * 3.0
                waveAmp = 0.025 + voiceEnergy * 0.13
            case .working:
                targetAngVel = SIMD3<Float>(0.26, 0.82, -0.10)
                targetStateMix = 1.0
                targetOpacity = 1.0
                waveSpeed = 3.4
                waveAmp = 0.055
            case .confirming:
                targetAngVel = SIMD3<Float>(0.08, 0.28, 0.02)
                targetStateMix = 0.20
                targetOpacity = 1.0
                waveSpeed = 1.6
                waveAmp = 0.018
            case .idle:
                targetAngVel = SIMD3<Float>(0.05, 0.22, 0.02)
                targetStateMix = 0.0
                targetOpacity = 0.0
                waveSpeed = 1.2
                waveAmp = 0.01
            }

            let rotLerp = 1.0 - exp(-4.5 * dt)
            angVel += (targetAngVel - angVel) * rotLerp
            rot += angVel * dt

            stateMix += (targetStateMix - stateMix) * (1.0 - exp(-6.0 * dt))
            opacity += (targetOpacity - opacity) * (1.0 - exp(-9.0 * dt))
            wavePhase += waveSpeed * dt

            // Per-particle 3D spring-damper physics (organic AI ripple & breathing)
            for i in 0..<particles.count {
                let bp = particles[i].basePos
                let harmonic = sin(bp.y * 3.6 + wavePhase) * cos(bp.x * 2.8 - wavePhase * 0.7)
                let targetRadial = harmonic * waveAmp

                let k = particles[i].springK
                let c = particles[i].damping
                let rForce = (targetRadial - particles[i].radialOffset) * k - particles[i].radialVel * c
                particles[i].radialVel += rForce * dt
                particles[i].radialOffset = clamp(particles[i].radialOffset + particles[i].radialVel * dt, -0.25, 0.30)

                // Subtle tangential elastic swirl damping back to 0
                let sForce = -particles[i].swirlOffset * 28.0 - particles[i].swirlVel * 5.0
                particles[i].swirlVel += sForce * dt
                particles[i].swirlOffset += particles[i].swirlVel * dt
            }
        }

        private func rotate3D(_ v: SIMD3<Float>, angles a: SIMD3<Float>) -> SIMD3<Float> {
            // Rotate X
            let cx = cos(a.x), sx = sin(a.x)
            let y1 = v.y * cx - v.z * sx
            let z1 = v.y * sx + v.z * cx
            // Rotate Y
            let cy = cos(a.y), sy = sin(a.y)
            let x2 = v.x * cy + z1 * sy
            let z2 = -v.x * sy + z1 * cy
            // Rotate Z
            let cz = cos(a.z), sz = sin(a.z)
            let x3 = x2 * cz - y1 * sz
            let y3 = x2 * sz + y1 * cz
            return SIMD3<Float>(x3, y3, z2)
        }

        private func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
            a + (b - a) * t
        }

        private func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float {
            min(max(x, lo), hi)
        }

        private static let metalShaderSource: String = """
        #include <metal_stdlib>
        using namespace metal;

        struct GlyphInstance {
            float4 posSize;    // x, y (NDC), halfW, halfH (NDC)
            float4 colorAlpha; // r, g, b, alpha
            float4 uvRect;     // u0, v0, du, dv
        };

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
            float4 color;
        };

        vertex VertexOut glyphVertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant GlyphInstance* instances [[buffer(0)]]) {
            const float2 corners[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 localUVs[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };

            GlyphInstance inst = instances[iid];
            float2 pos = inst.posSize.xy + corners[vid] * inst.posSize.zw;

            VertexOut out;
            out.position = float4(pos, 0.0, 1.0);
            out.uv = inst.uvRect.xy + localUVs[vid] * inst.uvRect.zw;
            out.color = inst.colorAlpha;
            return out;
        }

        fragment float4 glyphFragment(VertexOut in [[stage_in]],
                                      texture2d<float> atlas [[texture(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 sample = atlas.sample(s, in.uv).rg;

            float core = smoothstep(0.24, 0.72, sample.r);
            float halo = smoothstep(0.18, 0.72, sample.g) * 0.78;
            float a = max(core, halo) * in.color.a;

            if (a < 0.005) {
                discard_fragment();
            }

            // Crisp dark micro-contour right behind the glyph stroke only (no background disc)
            float3 outlineCol = float3(0.03, 0.05, 0.09);
            float3 rgb = mix(outlineCol, in.color.rgb, core);

            // Premultiplied alpha output
            return float4(rgb * a, a);
        }
        """
    }
}
