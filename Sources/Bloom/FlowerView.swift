import SwiftUI

/// Native SwiftUI 6-petal organic flower with continuous TimelineView motion and zero text.
struct FlowerView: View {
    let state: AgentState
    let audioLevel: CGFloat

    private static let ivory = Color(hex: 0xFFFDF9)
    private static let warmPeach = Color(hex: 0xE8A87C)
    private static let warmGold = Color(hex: 0xE9B44C)

    private var rotationSpeedDegreesPerSecond: Double {
        switch state {
        case .sleeping:
            return 10.0
        case .standby:
            return 18.0
        case .hearingVoice:
            return 42.0
        case .working:
            return 140.0
        case .confirming:
            return 24.0
        }
    }

    private var petalGradient: LinearGradient {
        switch state {
        case .sleeping, .standby:
            return LinearGradient(
                colors: [Self.ivory, Self.warmPeach.opacity(0.85), BloomTheme.warmSage.opacity(0.75)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .hearingVoice, .working, .confirming:
            return LinearGradient(
                colors: [Self.ivory.opacity(0.95), BloomTheme.terracotta, BloomTheme.terracotta],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: state.isSleeping)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let rotation = (t * rotationSpeedDegreesPerSecond).truncatingRemainder(dividingBy: 360.0)
            let clampedLevel = min(max(audioLevel, 0.0), 1.0)

            let pulse: CGFloat = {
                switch state {
                case .sleeping:
                    return 0.85
                case .standby:
                    let wave = (sin(t * 1.8) + 1.0) * 0.5
                    return 0.92 + CGFloat(wave) * 0.08
                case .hearingVoice:
                    let wave = (sin(t * 5.2) + 1.0) * 0.5
                    return 0.96 + CGFloat(wave) * 0.06 + clampedLevel * 0.24
                case .working:
                    let wave = (sin(t * 6.0) + 1.0) * 0.5
                    return 1.0 + CGFloat(wave) * 0.08
                case .confirming:
                    let wave = (sin(t * 3.0) + 1.0) * 0.5
                    return 0.96 + CGFloat(wave) * 0.07
                }
            }()

            let petalOffset: CGFloat = {
                switch state {
                case .sleeping:
                    return -7.5
                case .standby:
                    return -8.5
                case .hearingVoice:
                    return -9.5 - clampedLevel * 3.0
                case .working:
                    return -10.0
                case .confirming:
                    return -9.5
                }
            }()

            let petalOpacity: Double = {
                switch state {
                case .sleeping, .standby:
                    return 0.78
                case .hearingVoice:
                    return 0.85 + Double(clampedLevel) * 0.15
                case .working, .confirming:
                    return 0.92
                }
            }()

            ZStack {
                ForEach(0..<6, id: \.self) { index in
                    Capsule()
                        .fill(petalGradient)
                        .opacity(petalOpacity)
                        .frame(width: 14, height: 28)
                        .offset(y: petalOffset)
                        .rotationEffect(.degrees(Double(index) * 60.0))
                }

                Circle()
                    .fill(Self.warmGold)
                    .frame(width: 8, height: 8)
                    .shadow(color: Self.warmGold.opacity(0.45), radius: 2, x: 0, y: 0)
            }
            .scaleEffect(pulse)
            .rotationEffect(.degrees(rotation))
            .frame(width: 48, height: 48)
            .animation(.spring(response: 0.35, dampingFraction: 0.75), value: state)
        }
    }
}
