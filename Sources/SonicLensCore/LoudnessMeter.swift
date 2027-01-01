import Foundation

/// A second-order filter with a[0] = 1, in transposed direct form II.
struct Biquad: Sendable {
    let b0, b1, b2, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        (self.b0, self.b1, self.b2, self.a1, self.a2) = (b0, b1, b2, a1, a2)
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// The K-weighting of ITU-R BS.1770-4: a high shelf for the head, then a high-pass ("RLB").
///
/// The recommendation tabulates 48 kHz only. Both stages are bilinear transforms of analogue
/// prototypes, so evaluating those at another rate gives the same response there.
struct KWeighting: Sendable {
    var shelf: Biquad
    var highPass: Biquad

    init(sampleRate: Double) {
        do {
            let k = tan(.pi * 1681.974450955533 / sampleRate), q = 0.7071752369554196
            let high = pow(10, 3.999843853973347 / 20), band = pow(high, 0.4996667741545416)
            let a0 = 1 + k / q + k * k
            shelf = Biquad(b0: (high + band * k / q + k * k) / a0, b1: 2 * (k * k - high) / a0,
                           b2: (high - band * k / q + k * k) / a0,
                           a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        }
        let k = tan(.pi * 38.13547087602444 / sampleRate), q = 0.5003270373238773
        let a0 = 1 + k / q + k * k
        highPass = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    mutating func process(_ x: Double) -> Double { highPass.process(shelf.process(x)) }
}

/// Finds peaks between the samples by 4x oversampling with a windowed-sinc interpolator.
struct TruePeakDetector: Sendable {
    private static let taps = 32
    /// The three fractional positions; the fourth phase is the sample itself.
    private static let phases: [[Float]] = [0.25, 0.5, 0.75].map { fraction in
        let raw = (0..<taps).map { i -> Double in
            let x = Double(i - taps / 2) + fraction
            let window = 0.5 + 0.5 * cos(.pi * x / Double(taps / 2))
            return sin(.pi * x) / (.pi * x) * window
        }
        let sum = raw.reduce(0, +)
        return raw.map { Float($0 / sum) }
    }

    private(set) var peak: Float = 0
    /// Written twice, so that the last `taps` samples are always contiguous.
    private var history = [Float](repeating: 0, count: 2 * taps)
    private var position = 0

    mutating func process(_ sample: Float) {
        history[position] = sample
        history[position + Self.taps] = sample
        position = (position + 1) % Self.taps
        peak = max(peak, abs(sample))
        history.withUnsafeBufferPointer { history in
            for phase in Self.phases {
                phase.withUnsafeBufferPointer { phase in
                    var sum: Float = 0
                    for i in 0..<Self.taps { sum += phase[i] * history[position + i] }
                    peak = max(peak, abs(sum))
                }
            }
        }
    }
}

/// Loudness and true peak of a stereo programme, after ITU-R BS.1770-4 and EBU Tech 3341.
///
/// Loudness sums the channels: a 0 dBFS 1 kHz sine reads -3.01 LUFS in one channel and 0.00 LUFS in both.
public struct LoudnessMeter: Sendable {
    /// Loudness of digital silence.
    public static let silence = -Double.infinity

    public let sampleRate: Double
    private var filters: (KWeighting, KWeighting)
    private var peaks = (TruePeakDetector(), TruePeakDetector())
    private let stepLength: Int
    private var stepEnergy = 0.0
    private var stepPosition = 0
    /// Mean square, summed over the channels, of every completed 100 ms step.
    private var steps: [Double] = []

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        filters = (KWeighting(sampleRate: sampleRate), KWeighting(sampleRate: sampleRate))
        stepLength = Int((sampleRate / 10).rounded())
    }

    public mutating func process(left: [Float], right: [Float]) {
        precondition(left.count == right.count)
        for i in left.indices {
            peaks.0.process(left[i])
            peaks.1.process(right[i])
            let l = filters.0.process(Double(left[i])), r = filters.1.process(Double(right[i]))
            stepEnergy += l * l + r * r
            stepPosition += 1
            if stepPosition == stepLength {
                steps.append(stepEnergy / Double(stepLength))
                stepEnergy = 0
                stepPosition = 0
            }
        }
    }

    /// Loudness of the last 400 ms in LUFS.
    public var momentary: Double { recent(4) }
    /// Loudness of the last 3 s in LUFS.
    public var shortTerm: Double { recent(30) }

    /// Loudness since the start in LUFS, from 400 ms blocks with 75% overlap that pass both gates.
    public var integrated: Double {
        guard steps.count >= 4 else { return Self.silence }
        let blocks = (4...steps.count).map { steps[$0 - 4..<$0].reduce(0, +) / 4 }
        let absolute = blocks.filter { Self.loudness($0) > -70 }
        guard !absolute.isEmpty else { return Self.silence }
        let threshold = Self.loudness(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let gated = absolute.filter { Self.loudness($0) > threshold }
        return Self.loudness(gated.reduce(0, +) / Double(gated.count))
    }

    /// Highest true peak of either channel since the start, in dBTP.
    public var truePeak: Double { 20 * log10(Double(max(peaks.0.peak, peaks.1.peak))) }

    private func recent(_ count: Int) -> Double {
        guard steps.count >= count else { return Self.silence }
        return Self.loudness(steps.suffix(count).reduce(0, +) / Double(count))
    }

    private static func loudness(_ meanSquare: Double) -> Double { -0.691 + 10 * log10(meanSquare) }
}

public enum StereoPhase {
    /// Correlation of the two channels: +1 mono, 0 unrelated, -1 out of phase. Nil if a channel is silent.
    public static func correlation(left: [Float], right: [Float]) -> Double? {
        precondition(left.count == right.count)
        var cross = 0.0, l2 = 0.0, r2 = 0.0
        for i in left.indices {
            let l = Double(left[i]), r = Double(right[i])
            cross += l * r
            l2 += l * l
            r2 += r * r
        }
        guard l2 > 0, r2 > 0 else { return nil }
        return min(max(cross / (l2.squareRoot() * r2.squareRoot()), -1), 1)
    }
}
