import Foundation

/// Bands of equal width in octaves from 20 Hz to 20 kHz, for drawing.
public struct DisplayAxis: Sendable {
    public static let bandCount = 256
    public static let range = 20.0...20_000.0

    private enum Source {
        /// Several bins: show the strongest.
        case bins(ClosedRange<Int>)
        /// Less than one bin: interpolate.
        case between(Int, Float)
        case outside
    }
    private let sources: [Source]

    public init(plan: SpectrumPlan) {
        let binWidth = plan.sampleRate / Double(plan.fft.size), last = plan.binCount - 1
        sources = (0..<Self.bandCount).map { band in
            let low = Self.frequency(at: Double(band) / Double(Self.bandCount)) / binWidth
            let high = Self.frequency(at: Double(band + 1) / Double(Self.bandCount)) / binWidth
            let bins = (Int(low.rounded(.up)), min(Int(high.rounded(.up)) - 1, last))
            if bins.0 <= bins.1 { return .bins(bins.0...bins.1) }
            let center = (low + high) / 2
            return center < Double(last) ? .between(Int(center), Float(center - center.rounded(.down))) : .outside
        }
    }

    /// The frequency at a position from 0 (20 Hz) to 1 (20 kHz).
    public static func frequency(at position: Double) -> Double {
        range.lowerBound * pow(range.upperBound / range.lowerBound, position)
    }

    /// Where a frequency lies on the axis, from 0 to 1.
    public static func position(of frequency: Double) -> Double {
        log(frequency / range.lowerBound) / log(range.upperBound / range.lowerBound)
    }

    public func reduce(_ decibels: ArraySlice<Float>) -> [Float] {
        let start = decibels.startIndex
        return sources.map { source in
            switch source {
            case .bins(let bins): decibels[start + bins.lowerBound...start + bins.upperBound].max()!
            case .between(let bin, let fraction):
                decibels[start + bin] + (decibels[start + bin + 1] - decibels[start + bin]) * fraction
            case .outside: SpectrumPlan.floorDecibels
            }
        }
    }
}

/// The most recent spectra in a ring.
public struct SpectrumHistory: Sendable {
    public static let rowCount = 256

    /// `rowCount` rows of `DisplayAxis.bandCount` levels in dBFS.
    public private(set) var levels: [Float]
    public private(set) var newestRow = 0
    /// Rows appended since the start.
    public private(set) var total = 0

    public init() {
        levels = [Float](repeating: SpectrumPlan.floorDecibels, count: Self.rowCount * DisplayAxis.bandCount)
    }

    public mutating func append(_ bands: [Float]) {
        precondition(bands.count == DisplayAxis.bandCount)
        newestRow = (newestRow + 1) % Self.rowCount
        total += 1
        levels.replaceSubrange(newestRow * bands.count..<(newestRow + 1) * bands.count, with: bands)
    }

    public var newest: ArraySlice<Float> {
        levels[newestRow * DisplayAxis.bandCount..<(newestRow + 1) * DisplayAxis.bandCount]
    }
}

public enum ColorGradient: String, CaseIterable, Sendable {
    case inferno = "Inferno"
    case cyanAmber = "Cyan-Amber"

    /// Evenly spaced sRGB stops from silence to the loudest level.
    public var stops: [SIMD3<Float>] {
        switch self {
        case .inferno:
            [SIMD3(0.001, 0.000, 0.014), SIMD3(0.122, 0.047, 0.283), SIMD3(0.341, 0.062, 0.429),
             SIMD3(0.550, 0.134, 0.394), SIMD3(0.736, 0.216, 0.330), SIMD3(0.888, 0.350, 0.198),
             SIMD3(0.978, 0.558, 0.035), SIMD3(0.964, 0.790, 0.215), SIMD3(0.988, 0.998, 0.645)]
        case .cyanAmber:
            [SIMD3(0.004, 0.008, 0.020), SIMD3(0.010, 0.070, 0.130), SIMD3(0.015, 0.210, 0.310),
             SIMD3(0.030, 0.430, 0.540), SIMD3(0.180, 0.720, 0.760), SIMD3(0.620, 0.780, 0.600),
             SIMD3(0.950, 0.690, 0.260), SIMD3(1.000, 0.800, 0.420), SIMD3(1.000, 0.950, 0.820)]
        }
    }
}

public struct WaterfallStyle: Sendable, Equatable {
    public enum View: String, CaseIterable, Sendable {
        case spectrogram = "Spectrogram"
        case waterfall = "3D Waterfall"
    }

    public var view: View
    public var gradient: ColorGradient
    /// Levels shown as the darkest and the brightest colour, in dBFS.
    public var floor: Float
    public var ceiling: Float
    /// How far the loudest levels exceed SDR white: 1 doubles them. Needs a floating-point target.
    public var highlightGain: Float

    public init(view: View = .spectrogram, gradient: ColorGradient = .inferno, floor: Float = -90,
                ceiling: Float = -10, highlightGain: Float = 0) {
        precondition(ceiling > floor)
        self.view = view
        self.gradient = gradient
        self.floor = floor
        self.ceiling = ceiling
        self.highlightGain = highlightGain
    }

    static let ridgeCount = 64
    var inverseRange: Float { 1 / (ceiling - floor) }
}

/// The reference for the `spectrogram_waterfall_color` kernel: the same operations in the same order.
struct WaterfallReference {
    let history: SpectrumHistory
    let style: WaterfallStyle

    func render(width: Int, height: Int) -> [SIMD4<Float>] {
        let stops = style.gradient.stops
        return (0..<width * height).map { i in
            let x = i % width, y = i / width
            let uv = SIMD2((Float(x) + 0.5) / Float(width), (Float(height - 1 - y) + 0.5) / Float(height))
            let color = style.view == .spectrogram
                ? gradient(level(band: uv.y * Float(DisplayAxis.bandCount - 1),
                                 age: (width - 1 - x) * SpectrumHistory.rowCount / width), stops)
                : waterfall(uv, stops)
            return SIMD4(color, 1)
        }
    }

    private func level(band: Float, age: Int) -> Float {
        let bands = DisplayAxis.bandCount, rows = SpectrumHistory.rowCount
        let first = min(Int(band), bands - 1), second = min(first + 1, bands - 1)
        let row = (history.newestRow + rows - age) % rows
        let a = history.levels[row * bands + first], b = history.levels[row * bands + second]
        let level = a + (b - a) * (band - Float(first))
        return min(max((level - style.floor) * style.inverseRange, 0), 1)
    }

    private func gradient(_ level: Float, _ stops: [SIMD3<Float>]) -> SIMD3<Float> {
        let position = level * Float(stops.count - 1)
        let i = min(Int(position), stops.count - 2)
        let color = stops[i] + (stops[i + 1] - stops[i]) * (position - Float(i))
        return color * (1 + style.highlightGain * (max(level - 0.8, 0) * 5))
    }

    private func waterfall(_ uv: SIMD2<Float>, _ stops: [SIMD3<Float>]) -> SIMD3<Float> {
        let ridges = WaterfallStyle.ridgeCount
        for ridge in 0..<ridges {
            let depth = Float(ridge) / Float(ridges)
            let scale = 1 / (1 + 1.2 * depth)
            let base = 0.05 + 1.1 * (1 - scale)
            if uv.y < base { break }
            let across = (uv.x - 0.5) / (scale * 0.96) + 0.5
            if across < 0 || across > 1 { continue }
            let level = level(band: across * Float(DisplayAxis.bandCount - 1), age: ridge * (SpectrumHistory.rowCount / ridges))
            let height = level * 0.36 * scale
            let below = base + height - uv.y
            if below < 0 { continue }
            let light: Float = below < 0.007 * scale ? 1 : 0.4
            return gradient(level, stops) * (light * (1 - 0.6 * depth))
        }
        return SIMD3(0.008, 0.010, 0.016)
    }
}
