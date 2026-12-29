import SwiftUI

/// Night-sky backdrop with softly drifting snowflakes: the calm "floating
/// leaves" feel, with snowflakes instead of leaves. Purely decorative and
/// non-interactive; freezes to a still frame when Reduce Motion is on.
struct SnowfallBackground: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Flake {
        let x: Double
        let phase: Double
        let speed: Double
        let sway: Double
        let swaySpeed: Double
        let radius: Double
        let opacity: Double
        let spin: Double
        let branches: Bool
    }

    private struct Generator {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 33) & 0x7fffffff) / Double(0x7fffffff)
        }
    }

    private static let flakes: [Flake] = {
        var gen = Generator(state: 0x5EED_5EED)
        return (0..<52).map { _ in
            Flake(
                x: gen.next(),
                phase: gen.next() * 6.2831853,
                speed: 0.014 + gen.next() * 0.030,
                sway: 0.015 + gen.next() * 0.045,
                swaySpeed: 0.35 + gen.next() * 0.85,
                radius: 1.6 + gen.next() * 3.6,
                opacity: 0.22 + gen.next() * 0.55,
                spin: (gen.next() - 0.5) * 0.9,
                branches: gen.next() > 0.30)
        }
    }()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.050, green: 0.075, blue: 0.170),
                    Color(red: 0.085, green: 0.110, blue: 0.250),
                    Color(red: 0.020, green: 0.025, blue: 0.070)
                ],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            if reduceMotion {
                Canvas { context, size in
                    SnowfallBackground.draw(&context, size: size, time: 4.0)
                }
                .ignoresSafeArea()
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { timeline in
                    Canvas { context, size in
                        SnowfallBackground.draw(&context, size: size,
                                                time: timeline.date.timeIntervalSinceReferenceDate)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
    }

    private static func draw(_ context: inout GraphicsContext, size: CGSize,
                             time: Double) {
        let w = Double(size.width)
        let h = Double(size.height)
        guard w > 0, h > 0 else { return }

        for flake in flakes {
            // Fall slowly from top to bottom, wrapping around seamlessly.
            let fallen = time * flake.speed + flake.phase * 0.37
            let yFrac = fallen - floor(fallen)
            // Side-to-side drift, like a leaf riding the air.
            let drift = flake.x + sin(time * flake.swaySpeed + flake.phase) * flake.sway
            let xFrac = drift - floor(drift)

            let x = xFrac * w
            let y = (yFrac * 1.12 - 0.06) * h
            // Fade in at the top and out at the bottom so flakes never pop.
            let edge = min(1.0, yFrac / 0.08) * min(1.0, (1.0 - yFrac) / 0.08)
            let alpha = flake.opacity * max(0.0, edge)
            guard alpha > 0.01 else { continue }

            let r = flake.radius
            let rotation = flake.spin * time + flake.phase
            var path = Path()
            for arm in 0..<3 {
                let a = rotation + Double(arm) * .pi / 3.0
                let dx = cos(a) * r, dy = sin(a) * r
                path.move(to: CGPoint(x: x - dx, y: y - dy))
                path.addLine(to: CGPoint(x: x + dx, y: y + dy))
            }
            if flake.branches && r > 2.4 {
                for arm in 0..<6 {
                    let a = rotation + Double(arm) * .pi / 3.0
                    let bx = x + cos(a) * r * 0.62
                    let by = y + sin(a) * r * 0.62
                    for side in [-1.0, 1.0] {
                        let b = a + side * 0.95
                        path.move(to: CGPoint(x: bx, y: by))
                        path.addLine(to: CGPoint(x: bx + cos(b) * r * 0.34,
                                                 y: by + sin(b) * r * 0.34))
                    }
                }
            }
            context.stroke(
                path,
                with: .color(.white.opacity(alpha)),
                style: StrokeStyle(lineWidth: max(0.8, r * 0.26), lineCap: .round))
        }
    }
}
