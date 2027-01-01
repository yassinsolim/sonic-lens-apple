import Foundation

public struct CheckResult: Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
}

/// Loudness readings of sines whose level follows from BS.1770-4.
public enum CalibrationCheck {
    public static func run() -> [CheckResult] {
        let cases: [(String, Double, Bool, Double)] = [
            ("1 kHz, 0 dBFS, one channel", 0, false, -3.01), ("1 kHz, 0 dBFS, both channels", 0, true, 0),
            ("1 kHz, -18 dBFS, one channel", -18, false, -21.01), ("1 kHz, -18 dBFS, both channels", -18, true, -18),
        ]
        return cases.flatMap { name, level, isStereo, expected in
            [48_000.0, 44_100.0].map { rate in
                var signal = StereoSignal.sine(frequency: 1000, decibels: level, duration: 5, sampleRate: rate)
                if !isStereo { signal.right = [Float](repeating: 0, count: signal.count) }
                var meter = LoudnessMeter(sampleRate: rate)
                meter.process(left: signal.left, right: signal.right)
                return CheckResult(name: "\(name), \(Int(rate)) Hz", passed: abs(meter.integrated - expected) <= 0.1,
                                   detail: String(format: "%.3f LUFS, expected %.2f", meter.integrated, expected))
            }
        }
    }
}

#if canImport(Metal)
/// Compares every kernel with its CPU reference.
public enum ParityCheck {
    /// Largest accepted absolute difference, in the unit of each output.
    public static let tolerance: Float = 1e-4

    public static func run(_ gpu: MetalSpectrum) throws -> [CheckResult] {
        let cpu = CPUSpectrum(), music = SignalPreset.synthwave.render(), chirp = SignalPreset.chirp.render()
        var results: [CheckResult] = []
        for size in [1024, 2048, 4096] {
            for window in WindowFunction.allCases {
                let plan = SpectrumPlan(size: size, sampleRate: music.sampleRate, window: window)
                for (name, signal) in [("synthwave", music), ("chirp", chirp)] {
                    let samples = Array(signal.mid[24_000..<24_000 + 16 * size]), hop = size / 4 + 1
                    let label = "\(size) points, \(window.rawValue), \(name)"

                    let windowed = try gpu.transform(samples, hop: hop, plan: plan, stages: 0)
                    results.append(compare("hann_window_complex, \(label)", flat(windowed),
                                           flat(cpu.transform(samples, hop: hop, plan: plan, stages: 0))))
                    var gpuStages: [Float] = [], cpuStages: [Float] = []
                    for stages in 1...plan.fft.stageCount {
                        gpuStages += flat(try gpu.transform(samples, hop: hop, plan: plan, stages: stages))
                        cpuStages += flat(cpu.transform(samples, hop: hop, plan: plan, stages: stages))
                    }
                    results.append(compare("fft_radix2_stage, all stages, \(label)", gpuStages, cpuStages))

                    let a = try gpu.analyze(samples, hop: hop, plan: plan), b = cpu.analyze(samples, hop: hop, plan: plan)
                    results.append(compare("spectrum_mag_db_and_mel, dB, \(label)", a.decibels, b.decibels))
                    results.append(compare("spectrum_mag_db_and_mel, mel and chroma, \(label)", a.bands, b.bands))
                }
            }
        }

        let history = try SpectrumHistory(music, engine: cpu)
        for view in WaterfallStyle.View.allCases {
            for gradient in ColorGradient.allCases {
                let style = WaterfallStyle(view: view, gradient: gradient, highlightGain: 1)
                let a = try gpu.renderWaterfall(history, style: style, width: 333, height: 217)
                let b = WaterfallReference(history: history, style: style).render(width: 333, height: 217)
                results.append(compare("spectrogram_waterfall_color, \(view.rawValue), \(gradient.rawValue)", flat(a), flat(b)))
            }
        }
        return results
    }

    static func compare(_ name: String, _ gpu: [Float], _ cpu: [Float]) -> CheckResult {
        guard gpu.count == cpu.count, !cpu.isEmpty else {
            return CheckResult(name: name, passed: false, detail: "\(gpu.count) values from the GPU, \(cpu.count) from the CPU")
        }
        var largest: Float = 0, identical = 0, isFinite = true
        for (a, b) in zip(gpu, cpu) {
            largest = max(largest, abs(a - b))
            if a.bitPattern == b.bitPattern { identical += 1 }
            isFinite = isFinite && a.isFinite && b.isFinite
        }
        // All-zero output would match itself.
        let hasContent = cpu.contains { $0 != cpu[0] }
        return CheckResult(name: name, passed: isFinite && hasContent && largest < tolerance,
                           detail: String(format: "maxAbsErr %.3g, %d of %d values bit-identical", Double(largest), identical, cpu.count))
    }

    private static func flat<V: SIMD>(_ values: [V]) -> [Float] where V.Scalar == Float {
        values.flatMap { value in value.indices.map { value[$0] } }
    }
}
#endif

public extension SpectrumHistory {
    /// The last spectra of a whole recording, 60 per second.
    init(_ signal: StereoSignal, engine: SpectrumEngine) throws {
        self.init()
        var analyzer = LiveAnalyzer(sampleRate: signal.sampleRate, engine: engine)
        for bands in try analyzer.process(left: signal.left, right: signal.right) { append(bands) }
    }
}
