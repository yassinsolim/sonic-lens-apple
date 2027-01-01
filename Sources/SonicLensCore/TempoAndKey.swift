import Foundation

public struct TempoEstimate: Sendable, Equatable {
    public let beatsPerMinute: Double
    /// Autocorrelation of the onsets one beat apart, at most 1.
    public let confidence: Double
}

public enum TempoEstimator {
    /// Onset values per second.
    private static let envelopeRate = 100.0
    private static let range = 60.0...200.0

    /// Spectral flux: the mean rise of the log-mel bands from one 10 ms step to the next, in dB.
    static func onsetEnvelope(_ signal: StereoSignal, engine: SpectrumEngine) throws -> [Double] {
        let hop = Int((signal.sampleRate / envelopeRate).rounded())
        let frames = try engine.analyze(signal.mid, hop: hop, plan: SpectrumPlan(size: 1024, sampleRate: signal.sampleRate))
        guard frames.count > 1 else { return [] }
        return (1..<frames.count).map { meanRise(from: frames.mel(frame: $0 - 1), to: frames.mel(frame: $0)) }
    }

    /// Nil when the signal has no clear pulse. Needs about four seconds.
    public static func estimate(_ signal: StereoSignal, engine: SpectrumEngine = CPUSpectrum()) throws -> TempoEstimate? {
        let onsets = try onsetEnvelope(signal, engine: engine)
        // Fades and beating partials rise slowly; a played onset lifts all bands by several dB at once.
        guard onsets.count >= 300, onsets.max()! > 1.5 else { return nil }
        let mean = onsets.reduce(0, +) / Double(onsets.count)
        let centered = onsets.map { $0 - mean }
        let energy = centered.reduce(0) { $0 + $1 * $1 } / Double(centered.count)

        /// Per overlapping value, so that long lags are not at a disadvantage.
        func correlation(_ lag: Int) -> Double {
            var sum = 0.0
            for i in lag..<centered.count { sum += centered[i] * centered[i - lag] }
            return sum / Double(centered.count - lag) / energy
        }
        /// Autocorrelation does not tell a beat from half or two beats, so moderate tempi are preferred.
        func preference(_ lag: Int) -> Double {
            let octaves = log2(60 * envelopeRate / Double(lag) / 120)
            return exp(-0.5 * octaves * octaves)
        }

        let rate = signal.sampleRate / (signal.sampleRate / envelopeRate).rounded()
        let lags = Int(60 * rate / range.upperBound)...Int(60 * rate / range.lowerBound)
        var best = lags.lowerBound, bestScore = -Double.infinity
        for lag in lags {
            // One step of tolerance, for beats that do not fall on whole steps.
            let score = preference(lag) * max(correlation(lag), correlation(lag + 1))
            if score > bestScore { (best, bestScore) = (lag, score) }
        }
        let confidence = max(correlation(best), correlation(best + 1))
        guard confidence > 0.2 else { return nil }

        // Several beats apart, the same one-step resolution divides into a finer one.
        var period = refine(Double(best), within: 1.5, correlation)
        for beats in [2.0, 4.0, 8.0] where Int(beats * period) + 4 < centered.count / 2 {
            period = refine(beats * period, within: 2, correlation) / beats
        }
        return TempoEstimate(beatsPerMinute: 60 * rate / period, confidence: min(confidence, 1))
    }

    /// The local maximum near `lag`, interpolated with a parabola.
    private static func refine(_ lag: Double, within radius: Double, _ correlation: (Int) -> Double) -> Double {
        let candidates = Int((lag - radius).rounded(.up))...Int((lag + radius).rounded(.down))
        let peak = candidates.max { correlation($0) < correlation($1) }!
        let (left, center, right) = (correlation(peak - 1), correlation(peak), correlation(peak + 1))
        let curvature = left - 2 * center + right
        guard curvature < 0 else { return Double(peak) }
        return Double(peak) + min(max(0.5 * (left - right) / curvature, -0.5), 0.5)
    }
}

/// Mean increase over the bands, ignoring everything below -80 dB.
func meanRise(from old: ArraySlice<Float>, to new: ArraySlice<Float>) -> Double {
    zip(old, new).reduce(0.0) { $0 + Double(max(max($1.1, -80) - max($1.0, -80), 0)) } / Double(old.count)
}

public struct MusicalKey: Sendable, Hashable, CustomStringConvertible {
    public enum Mode: String, Sendable, CaseIterable { case major = "Major", minor = "Minor" }

    static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    /// Pitch class of the tonic, 0 for C to 11 for B.
    public let tonic: Int
    public let mode: Mode

    public init(tonic: Int, mode: Mode) {
        precondition((0..<12).contains(tonic))
        self.tonic = tonic
        self.mode = mode
    }

    public var description: String { "\(Self.names[tonic]) \(mode.rawValue)" }
}

public struct KeyEstimate: Sendable, Equatable {
    public let key: MusicalKey
    /// Correlation with the key's profile, at most 1.
    public let correlation: Double
}

/// The Krumhansl-Schmuckler algorithm: the key whose probe-tone profile correlates best with the chroma.
public enum KeyEstimator {
    private static let major = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    /// Mean strength of the 12 pitch classes as amplitudes, C first.
    ///
    /// Uses 16384-point frames at 48 kHz: 4096 points cannot separate semitones below about 800 Hz.
    public static func chroma(_ signal: StereoSignal, engine: SpectrumEngine = CPUSpectrum()) throws -> [Double] {
        let size = signal.sampleRate > 64_000 ? 32768 : 16384
        let frames = try engine.analyze(signal.mid, hop: size / 2, plan: SpectrumPlan(size: size, sampleRate: signal.sampleRate))
        var sum = [Double](repeating: 0, count: SpectrumPlan.chromaCount)
        for frame in 0..<frames.count {
            for (i, power) in frames.chroma(frame: frame).enumerated() { sum[i] += Double(power) }
        }
        return sum.map { ($0 / Double(max(frames.count, 1))).squareRoot() }
    }

    /// Nil when fewer than three pitch classes sound or no key fits.
    public static func estimate(chroma: [Double]) -> KeyEstimate? {
        precondition(chroma.count == 12)
        let strongest = chroma.max()!
        guard strongest > 1e-5, chroma.filter({ $0 > 0.1 * strongest }).count >= 3 else { return nil }
        var best: KeyEstimate?
        for mode in MusicalKey.Mode.allCases {
            for tonic in 0..<12 {
                let rotated = (0..<12).map { chroma[($0 + tonic) % 12] }
                let r = pearson(rotated, mode == .major ? major : minor)
                if r > best?.correlation ?? 0.5 {
                    best = KeyEstimate(key: MusicalKey(tonic: tonic, mode: mode), correlation: r)
                }
            }
        }
        return best
    }

    private static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        let mx = x.reduce(0, +) / Double(x.count), my = y.reduce(0, +) / Double(y.count)
        var xy = 0.0, xx = 0.0, yy = 0.0
        for (a, b) in zip(x, y) {
            xy += (a - mx) * (b - my)
            xx += (a - mx) * (a - mx)
            yy += (b - my) * (b - my)
        }
        return xx > 0 ? xy / (xx * yy).squareRoot() : 0
    }
}
