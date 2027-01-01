import SonicLensCore
import SwiftUI

/// The newest spectrum as a curve over a logarithmic frequency axis.
struct AnalyzerCurve: View {
    let model: StudioModel

    private static let marks: [(Double, String)] = [(50, "50"), (100, "100"), (200, "200"), (500, "500"), (1000, "1k"),
                                                    (2000, "2k"), (5000, "5k"), (10_000, "10k")]

    var body: some View {
        Canvas { context, size in
            func y(_ level: Double) -> Double { size.height * min(max(level / -90, 0), 1) }
            for level in stride(from: -18.0, through: -72, by: -18) {
                line(&context, from: CGPoint(x: 0, y: y(level)), to: CGPoint(x: size.width, y: y(level)))
                context.draw(Text("\(Int(level))").font(.caption2).foregroundStyle(.secondary),
                             at: CGPoint(x: size.width - 4, y: y(level) - 7), anchor: .trailing)
            }
            for (frequency, label) in Self.marks {
                let x = size.width * DisplayAxis.position(of: frequency)
                line(&context, from: CGPoint(x: x, y: 0), to: CGPoint(x: x, y: size.height))
                context.draw(Text(label).font(.caption2).foregroundStyle(.secondary),
                             at: CGPoint(x: x + 3, y: size.height - 8), anchor: .leading)
            }

            let levels = model.history.newest
            var curve = Path()
            curve.addLines(levels.enumerated().map { i, level in
                CGPoint(x: size.width * Double(i) / Double(levels.count - 1), y: y(Double(level)))
            })
            var area = curve
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            context.fill(area, with: .linearGradient(Gradient(colors: [.orange.opacity(0.5), .cyan.opacity(0.08)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(curve, with: .color(.cyan), lineWidth: 1.5)
        }
        .accessibilityElement()
        .accessibilityLabel("Frequency analyzer")
        .accessibilityIdentifier("analyzer")
    }

    private func line(_ context: inout GraphicsContext, from start: CGPoint, to end: CGPoint) {
        var path = Path()
        path.addLines([start, end])
        context.stroke(path, with: .color(.white.opacity(0.08)))
    }
}

/// Lissajous figure turned by 45 degrees: mono is a vertical line, out of phase a horizontal one.
struct Vectorscope: View {
    let model: StudioModel

    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) / 2, center = CGPoint(x: size.width / 2, y: size.height / 2)
            func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: center.x + x * radius, y: center.y - y * radius) }

            var frame = Path()
            frame.addLines([point(0, 1), point(1, 0), point(0, -1), point(-1, 0)])
            frame.closeSubpath()
            for (start, end) in [(point(-0.5, 0.5), point(0.5, -0.5)), (point(0.5, 0.5), point(-0.5, -0.5)),
                                 (point(0, 1), point(0, -1)), (point(-1, 0), point(1, 0))] {
                frame.move(to: start)
                frame.addLine(to: end)
            }
            context.stroke(frame, with: .color(.white.opacity(0.12)))

            let scope = model.reading.scope
            guard scope.count > 1 else { return }
            // Quiet signals are enlarged, up to 12 dB.
            let loudest = scope.reduce(0.0) { max($0, Double(abs($1.x)), Double(abs($1.y))) }
            let gain = min(0.95 / max(loudest, 0.001), 4)
            var trace = Path()
            trace.addLines(scope.map { point(gain * Double($0.y - $0.x) / 2, gain * Double($0.x + $0.y) / 2) })
            context.stroke(trace, with: .color(.cyan.opacity(0.85)), lineWidth: 1)
        }
        .accessibilityElement()
        .accessibilityLabel("Stereo vectorscope")
        .accessibilityIdentifier("vectorscope")
    }
}

struct CorrelationBar: View {
    let correlation: Double?

    private var color: Color {
        guard let correlation else { return .gray }
        return correlation < -0.2 ? .red : correlation < 0.2 ? .yellow : .green
    }

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.08))
                    Rectangle().fill(.white.opacity(0.3)).frame(width: 1).offset(x: geometry.size.width / 2)
                    Capsule().fill(color).frame(width: 8)
                        .offset(x: (geometry.size.width - 8) * ((correlation ?? 0) + 1) / 2)
                }
            }
            .frame(height: 10)
            HStack {
                Text("-1")
                Spacer()
                Text(correlation.map { String(format: "%+.2f", $0) } ?? "silent").foregroundStyle(color)
                Spacer()
                Text("+1")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel("Phase correlation")
        .accessibilityValue(correlation.map { String(format: "%+.2f", $0) } ?? "silent")
        .accessibilityIdentifier("correlation")
    }
}

/// A bar from -48 to +3 with its reading.
struct LevelMeter: View {
    let title: String
    let unit: String
    let value: Double
    let identifier: String
    /// Readings above this are red.
    let limit: Double

    private static let range = -48.0...3.0
    private var text: String { value < -99.9 ? "-∞" : String(format: "%.1f", value) }
    private var fraction: Double {
        (min(max(value, Self.range.lowerBound), Self.range.upperBound) - Self.range.lowerBound)
            / (Self.range.upperBound - Self.range.lowerBound)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(text).font(.title3.monospacedDigit().weight(.semibold)).foregroundStyle(value > limit ? .red : .primary)
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(stops: [.init(color: .cyan, location: 0), .init(color: .green, location: 0.55),
                                                     .init(color: .yellow, location: 0.8), .init(color: .red, location: 1)],
                                             startPoint: .leading, endPoint: .trailing))
                        .mask(alignment: .leading) { Rectangle().frame(width: geometry.size.width * fraction) }
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityValue("\(text) \(unit)")
        .accessibilityIdentifier(identifier)
    }
}
