import SwiftUI

/// Bars that scroll right to left while speaking, so pauses stay visible as a flat stretch.
/// Height follows the mic only: no random jitter, or silence would look like speech.
struct WaveformView: View {
    let recorder: AudioRecorder   // read every frame, so no need to observe it
    @State private var trace = LevelTrace()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { timeline in
            Canvas { context, size in
                trace.advance(to: timeline.date, level: CGFloat(recorder.level))
                context.fill(
                    trace.path(in: size),
                    with: .linearGradient(
                        Gradient(colors: [.cyan, .blue]),
                        startPoint: CGPoint(x: 0, y: size.height * 0.2),
                        endPoint: CGPoint(x: 0, y: size.height * 0.8)
                    )
                )
            }
        }
        // Bars fade in and out at the ends instead of popping at the edge
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.12),
                    .init(color: .black, location: 0.9),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading, endPoint: .trailing
            )
        )
        .frame(width: 248, height: 60)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }
}

/// The level history behind the bars. Not observable on purpose: it changes every frame,
/// and the timeline already redraws every frame.
final class LevelTrace {
    static let barWidth: CGFloat = 3
    static let pitch: CGFloat = 6            // points from one bar to the next
    static let secondsPerBar = 0.06          // scrolls pitch / secondsPerBar = 100 pt/s
    static let attack = 0.05                 // seconds to rise toward a louder level
    static let release = 0.14                // seconds to fall toward a quieter one

    private(set) var bars = [CGFloat](repeating: 0, count: 44)   // newest last; wider than the view
    private(set) var smoothed: CGFloat = 0
    private var phase = 0.0                  // 0..<1, progress of the newest bar into the view
    private var last: Date?

    func advance(to now: Date, level: CGFloat) {
        // A long stall (or the first frame) must not scroll the whole trace away at once
        let dt = min(max(0, now.timeIntervalSince(last ?? now)), 0.1)
        last = now
        // Mic levels only arrive about 11 times a second; this turns those steps into a curve
        let tau = level > smoothed ? Self.attack : Self.release
        smoothed += (level - smoothed) * CGFloat(1 - exp(-dt / tau))

        bars[bars.count - 1] = max(bars[bars.count - 1], smoothed)   // keep the peak of this bar
        phase += dt / Self.secondsPerBar
        while phase >= 1 {
            phase -= 1
            bars.removeFirst()
            bars.append(smoothed)
        }
    }

    func path(in size: CGSize) -> Path {
        var path = Path()
        for (i, value) in bars.enumerated() {
            let age = CGFloat(bars.count - 1 - i) + CGFloat(phase)
            let x = size.width - age * Self.pitch
            guard x > -Self.barWidth else { continue }
            let h = Self.height(value, max: size.height - 16)
            path.addRoundedRect(
                in: CGRect(x: x, y: (size.height - h) / 2, width: Self.barWidth, height: h),
                cornerSize: CGSize(width: Self.barWidth / 2, height: Self.barWidth / 2)
            )
        }
        return path
    }

    /// The curve lifts soft speech while room noise stays on the floor: the speech gate
    /// (rms 0.006) draws about 5 pt at full size, noise at rms 0.002 stays at the 3 pt dot.
    static func height(_ level: CGFloat, max maxHeight: CGFloat) -> CGFloat {
        Swift.max(barWidth, pow(min(1, level), 0.7) * maxHeight)
    }

    // WHISPER_SELFCHECK=1 Aloud.app/Contents/MacOS/Aloud
    static func selfCheck() {
        let t = LevelTrace()
        var now = Date()
        func run(_ seconds: Double, level: CGFloat) {
            for _ in 0..<Int(seconds * 60) { now += 1.0 / 60; t.advance(to: now, level: level) }
        }
        func lastLoud() -> Int { t.bars.lastIndex { $0 > 0.4 } ?? -1 }

        run(1, level: 0)
        precondition(t.bars.allSatisfy { $0 == 0 }, "silence must stay flat")

        run(0.5, level: 0.8)
        precondition(abs(t.smoothed - 0.8) < 0.02, "level must catch up within half a second")
        run(1, level: 0)
        precondition(t.smoothed < 0.01, "level must fall back after speech")
        let loud = t.bars.filter { $0 > 0.4 }.count
        precondition((8...11).contains(loud), "0.5 s of speech is about 8 bars, got \(loud)")
        precondition(t.bars.suffix(5).allSatisfy { $0 < 0.05 }, "a pause must show as a flat stretch")

        let before = lastLoud()
        now += 30
        t.advance(to: now, level: 0)
        precondition(before - lastLoud() <= 2, "a stalled frame must not scroll the trace away")

        precondition(height(0.002 * 8, max: 44) == barWidth, "room noise stays a dot")
        precondition(height(0.006 * 8, max: 44) > barWidth, "soft speech rises above the dot")
        print("✅ LevelTrace self-check passed")
    }
}
