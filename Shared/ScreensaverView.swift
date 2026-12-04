// Compiled into Mac sender, Mac receiver (macOS 12+), and iOS targets.
// Ultra-low-power, burn-in-safe screensaver overlay: pure black background
// with soft-luminance drifting clock driven by a 1 Hz tick + CoreAnimation
// linear interpolation (~0% CPU, zero static pixels).

import Foundation
import SwiftUI

/// Pure math for the burn-in-safe Lissajous drift path, kept separate from
/// SwiftUI so unit tests can assert bounds and continuous movement.
enum ScreensaverOrbit {
    /// Incommensurate angular speeds (rad/s) so the path covers the screen
    /// smoothly without retracing the exact same pixels.
    static let omegaX: Double = 0.029
    static let omegaY: Double = 0.019

    /// Compute the center offset inside `container` keeping `contentSize`
    /// inset by `margin` from every edge.
    static func offset(at elapsedSeconds: Double,
                       in container: CGSize,
                       contentSize: CGSize = CGSize(width: 340, height: 180),
                       margin: CGFloat = 48) -> CGSize {
        let maxX = max(0, (container.width - contentSize.width) / 2 - margin)
        let maxY = max(0, (container.height - contentSize.height) / 2 - margin)
        let x = CGFloat(sin(elapsedSeconds * omegaX)) * maxX
        let y = CGFloat(sin(elapsedSeconds * omegaY + 0.7)) * maxY
        return CGSize(width: x, height: y)
    }
}

struct ScreensaverView: View {
    let mode: ScreensaverMode

    @State private var startedAt = Date()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMM d"
        return f
    }()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                let now = context.date
                let elapsed = max(0, now.timeIntervalSince(startedAt))
                // Drift even slower when waiting on the password lock screen,
                // still moving gently so long lock durations never burn in.
                let speed = mode == .locked ? 0.5 : 1.0
                let offset = ScreensaverOrbit.offset(at: elapsed * speed, in: geo.size)
                // Gentle 0.45..0.62 breathing luminance keeps pixels dim and easy
                // on OLED/LCD panels in a dark room.
                let pulse = 0.52 + 0.08 * sin(elapsed * 0.4)

                ZStack {
                    Color.black
                        .ignoresSafeArea()

                    VStack(spacing: 10) {
                        if mode == .locked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 24, weight: .light))
                                .foregroundColor(.white.opacity(0.55))
                                .padding(.bottom, 4)
                        }

                        Text(Self.timeFormatter.string(from: now))
                            .font(.system(size: 88, weight: .ultraLight, design: .rounded)
                                .monospacedDigit())
                            .foregroundColor(.white.opacity(pulse))

                        Text(Self.dateFormatter.string(from: now))
                            .font(.system(size: 18, weight: .light))
                            .foregroundColor(.white.opacity(0.42))

                        Text(mode == .locked
                             ? "Locked — unlock on main Mac"
                             : "Move mouse or press any key to wake")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(.white.opacity(0.24))
                            .padding(.top, 8)
                    }
                    .frame(width: 340)
                    .offset(offset)
                    .animation(.linear(duration: 1.0), value: Int(elapsed))
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
    }
}
