import Foundation

/// Periodic windows, the form meant for spectral analysis.
public enum WindowFunction: String, CaseIterable, Sendable {
    case hann
    case blackmanHarris

    public func coefficients(_ size: Int) -> [Float] {
        let terms: [Double]
        switch self {
        case .hann: terms = [0.5, -0.5]
        case .blackmanHarris: terms = [0.35875, -0.48829, 0.14128, -0.01168]
        }
        return (0..<size).map { i in
            let angle = 2 * Double.pi * Double(i) / Double(size)
            return Float(terms.enumerated().reduce(0) { $0 + $1.element * cos(Double($1.offset) * angle) })
        }
    }
}

/// Tables for an in-place radix-2 decimation-in-time transform. Complex values are (real, imaginary).
public struct FFTPlan: Sendable {
    public let size: Int
    public let stageCount: Int
    /// exp(-2πik/size) for the first half of the circle, rounded from double precision.
    let twiddles: [SIMD2<Float>]
    let bitReversed: [Int]

    /// - Precondition: `size` is a power of two, at least 2.
    public init(size: Int) {
        precondition(size >= 2 && size & (size - 1) == 0, "The FFT size must be a power of two")
        self.size = size
        let stages = size.trailingZeroBitCount
        stageCount = stages
        twiddles = (0..<size / 2).map { k in
            let angle = -2 * Double.pi * Double(k) / Double(size)
            return SIMD2(Float(cos(angle)), Float(sin(angle)))
        }
        var reversed = [Int](repeating: 0, count: size)
        for i in 1..<size { reversed[i] = reversed[i >> 1] >> 1 | (i & 1) << (stages - 1) }
        bitReversed = reversed
    }

    /// The transform of a real signal: X[k] = Σ x[n] exp(-2πikn/size), without scaling.
    public func forward(_ samples: [Float]) -> [SIMD2<Float>] {
        precondition(samples.count == size)
        var values = [SIMD2<Float>](repeating: .zero, count: size)
        for i in 0..<size { values[bitReversed[i]].x = samples[i] }
        values.withUnsafeMutableBufferPointer { runStages(stageCount, on: $0) }
        return values
    }

    /// Runs the first `count` butterfly stages on bit-reversed input.
    func runStages(_ count: Int, on values: UnsafeMutableBufferPointer<SIMD2<Float>>) {
        twiddles.withUnsafeBufferPointer { twiddles in
            for stage in 0..<count {
                let half = 1 << stage, twiddleShift = stageCount - 1 - stage
                for butterfly in 0..<size / 2 {
                    let k = butterfly & (half - 1)
                    let upper = (butterfly >> stage) << (stage + 1) + k
                    let w = twiddles[k << twiddleShift], a = values[upper], b = values[upper + half]
                    let t = SIMD2(w.x * b.x - w.y * b.y, w.x * b.y + w.y * b.x)
                    values[upper] = a + t
                    values[upper + half] = a - t
                }
            }
        }
    }
}

/// Everything the spectrum kernels need to know about one FFT size and sample rate.
///
/// Levels are in dBFS: a full-scale sine centred on a bin reads 0 dB.
public struct SpectrumPlan: Sendable {
    public static let melCount = 40
    public static let chromaCount = 12
    static let bandCount = melCount + chromaCount
    /// Lowest power that is distinguished from silence.
    static let powerFloor: Float = 1e-14
    public static let floorDecibels: Float = -140

    public let sampleRate: Double
    public let fft: FFTPlan
    public let window: [Float]
    /// Bins from DC to the Nyquist frequency.
    public var binCount: Int { fft.size / 2 + 1 }
    /// |X|² times this is the squared amplitude of a sine.
    let powerScale: Float

    /// The mel and chroma filters as a sparse matrix: row `r` owns entries `rowStart[r]..<rowStart[r + 1]`.
    let rowStart: [UInt32]
    let filterBins: [UInt32]
    let filterWeights: [Float]

    public init(size: Int = 2048, sampleRate: Double, window function: WindowFunction = .hann) {
        fft = FFTPlan(size: size)
        self.sampleRate = sampleRate
        window = function.coefficients(size)
        let sum = window.reduce(0.0) { $0 + Double($1) }
        powerScale = Float(4 / (sum * sum))

        let bins = size / 2 + 1, binWidth = sampleRate / Double(size)
        var rows = Self.melRows(bins: bins, binWidth: binWidth)
        rows += Self.chromaRows(bins: bins, binWidth: binWidth)
        var starts: [UInt32] = [0]
        for row in rows { starts.append(starts.last! + UInt32(row.count)) }
        rowStart = starts
        filterBins = rows.joined().map { UInt32($0.0) }
        filterWeights = rows.joined().map { $0.1 }
    }

    public func frequency(ofBin bin: Int) -> Double { Double(bin) * sampleRate / Double(fft.size) }

    /// Triangular filters with a peak of 1, evenly spaced on the mel scale from 30 Hz to 16 kHz.
    private static func melRows(bins: Int, binWidth: Double) -> [[(Int, Float)]] {
        func mel(_ hertz: Double) -> Double { 2595 * log10(1 + hertz / 700) }
        func hertz(_ mel: Double) -> Double { 700 * (pow(10, mel / 2595) - 1) }
        let low = mel(30), high = mel(min(16_000, Double(bins - 1) * binWidth))
        let edges = (0..<melCount + 2).map { hertz(low + (high - low) * Double($0) / Double(melCount + 1)) }
        return (0..<melCount).map { band in
            let (left, center, right) = (edges[band], edges[band + 1], edges[band + 2])
            let row: [(Int, Float)] = (Int(left / binWidth)...min(Int(right / binWidth) + 1, bins - 1)).compactMap { bin in
                let f = Double(bin) * binWidth
                let weight = min((f - left) / (center - left), (right - f) / (right - center))
                return weight > 0 ? (bin, Float(weight)) : nil
            }
            // Short transforms have no bin inside the narrowest filters.
            return row.isEmpty ? [(Int((center / binWidth).rounded()), Float(1))] : row
        }
    }

    /// One row per pitch class, C first, tuned to A4 = 440 Hz. Bins between two semitones count less.
    /// The range starts just below C2, so that bass notes count alike for all pitch classes.
    private static func chromaRows(bins: Int, binWidth: Double) -> [[(Int, Float)]] {
        var rows = [[(Int, Float)]](repeating: [], count: chromaCount)
        for bin in 1..<bins {
            let f = Double(bin) * binWidth
            guard (63...5000).contains(f) else { continue }
            let note = 69 + 12 * log2(f / 440), nearest = note.rounded()
            let distance = (note - nearest) / 0.25
            rows[Int(nearest) % 12].append((bin, Float(exp(-0.5 * distance * distance))))
        }
        return rows
    }
}

/// The spectra of consecutive frames.
public struct SpectrumFrames: Sendable {
    public let count: Int
    public let binCount: Int
    /// `count` rows of `binCount` levels in dBFS.
    public let decibels: [Float]
    /// `count` rows of mel levels in dB followed by chroma powers.
    let bands: [Float]

    public func decibels(frame: Int) -> ArraySlice<Float> {
        decibels[frame * binCount..<(frame + 1) * binCount]
    }

    /// Log-mel band levels in dB.
    public func mel(frame: Int) -> ArraySlice<Float> {
        let start = frame * SpectrumPlan.bandCount
        return bands[start..<start + SpectrumPlan.melCount]
    }

    /// Power per pitch class, C first.
    public func chroma(frame: Int) -> ArraySlice<Float> {
        let start = frame * SpectrumPlan.bandCount + SpectrumPlan.melCount
        return bands[start..<start + SpectrumPlan.chromaCount]
    }
}

/// Short-time Fourier analysis, on the CPU or the GPU.
public protocol SpectrumEngine: Sendable {
    /// Analyses every whole frame, starting `hop` samples apart. Too short a signal has no frames.
    func analyze(_ samples: [Float], hop: Int, plan: SpectrumPlan) throws -> SpectrumFrames
}

extension SpectrumPlan {
    func frameCount(samples: Int, hop: Int) -> Int {
        precondition(hop > 0)
        return samples < fft.size ? 0 : (samples - fft.size) / hop + 1
    }
}

/// The reference for the Metal kernels: the same single-precision operations in the same order.
public struct CPUSpectrum: SpectrumEngine {
    public init() {}

    public func analyze(_ samples: [Float], hop: Int, plan: SpectrumPlan) -> SpectrumFrames {
        let spectra = transform(samples, hop: hop, plan: plan, stages: plan.fft.stageCount)
        let size = plan.fft.size, bins = plan.binCount, count = spectra.count / size
        var decibels = [Float](repeating: 0, count: count * bins)
        var bands = [Float](repeating: 0, count: count * SpectrumPlan.bandCount)
        var power = [Float](repeating: 0, count: bins)
        for frame in 0..<count {
            for bin in 0..<bins {
                let x = spectra[frame * size + bin]
                // DC and the Nyquist bin have no mirror image.
                let scale = bin == 0 || bin == bins - 1 ? plan.powerScale * 0.25 : plan.powerScale
                power[bin] = (x.x * x.x + x.y * x.y) * scale
                decibels[frame * bins + bin] = Self.decibels(power[bin])
            }
            for row in 0..<SpectrumPlan.bandCount {
                var sum: Float = 0
                for entry in Int(plan.rowStart[row])..<Int(plan.rowStart[row + 1]) {
                    sum += power[Int(plan.filterBins[entry])] * plan.filterWeights[entry]
                }
                bands[frame * SpectrumPlan.bandCount + row] = row < SpectrumPlan.melCount ? Self.decibels(sum) : sum
            }
        }
        return SpectrumFrames(count: count, binCount: bins, decibels: decibels, bands: bands)
    }

    private static func decibels(_ power: Float) -> Float { 10 * log10(max(power, SpectrumPlan.powerFloor)) }

    /// Windows every frame into bit-reversed order, then runs the first `stages` butterfly stages.
    func transform(_ samples: [Float], hop: Int, plan: SpectrumPlan, stages: Int) -> [SIMD2<Float>] {
        let size = plan.fft.size, count = plan.frameCount(samples: samples.count, hop: hop)
        var values = [SIMD2<Float>](repeating: .zero, count: count * size)
        values.withUnsafeMutableBufferPointer { values in
            for frame in 0..<count {
                let output = UnsafeMutableBufferPointer(rebasing: values[frame * size..<(frame + 1) * size])
                for i in 0..<size { output[plan.fft.bitReversed[i]].x = samples[frame * hop + i] * plan.window[i] }
                plan.fft.runStages(stages, on: output)
            }
        }
        return values
    }
}
