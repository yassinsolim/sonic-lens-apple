@testable import SonicLensCore
import XCTest

final class SpectrumTests: XCTestCase {
    private func noise(_ count: Int) -> [Float] {
        var state: UInt32 = 1
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state)) / 2_147_483_648
        }
    }

    func testTransformMatchesTheDefinition() {
        for size in [2, 8, 256, 1024] {
            let samples = noise(size), fast = FFTPlan(size: size).forward(samples)
            for k in 0..<size {
                var re = 0.0, im = 0.0
                for (n, x) in samples.enumerated() {
                    let angle = -2 * Double.pi * Double(k * n % size) / Double(size)
                    re += Double(x) * cos(angle)
                    im += Double(x) * sin(angle)
                }
                XCTAssertEqual(Double(fast[k].x), re, accuracy: 1e-4, "size \(size), bin \(k)")
                XCTAssertEqual(Double(fast[k].y), im, accuracy: 1e-4, "size \(size), bin \(k)")
            }
        }
    }

    func testParseval() {
        for size in [1024, 2048, 4096] {
            let samples = noise(size)
            let time = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            let frequency = FFTPlan(size: size).forward(samples).reduce(0.0) {
                $0 + Double($1.x) * Double($1.x) + Double($1.y) * Double($1.y)
            } / Double(size)
            XCTAssertEqual(frequency / time, 1, accuracy: 1e-6)
        }
    }

    func testSineOnABinReadsItsLevel() {
        for window in WindowFunction.allCases {
            let plan = SpectrumPlan(size: 2048, sampleRate: 48_000, window: window)
            for (bin, level) in [(64, 0.0), (300, -18.0), (700, -60.0)] {
                let signal = StereoSignal.sine(frequency: plan.frequency(ofBin: bin), decibels: level, duration: 0.1)
                let spectrum = CPUSpectrum().analyze(signal.left, hop: 2048, plan: plan).decibels(frame: 0)
                XCTAssertEqual(Double(spectrum[bin]), level, accuracy: 0.01)
                XCTAssertEqual(spectrum.max(), spectrum[bin])
                XCTAssertLessThan(Double(spectrum[bin + 20]), level - 60)
            }
            let constant = CPUSpectrum().analyze([Float](repeating: 0.5, count: 2048), hop: 1, plan: plan)
            XCTAssertEqual(constant.decibels[0], -6.0206, accuracy: 0.01)
        }
    }

    func testFramesAndSilence() {
        let plan = SpectrumPlan(size: 1024, sampleRate: 48_000)
        XCTAssertEqual(CPUSpectrum().analyze([Float](repeating: 0, count: 1023), hop: 256, plan: plan).count, 0)
        let silence = CPUSpectrum().analyze([Float](repeating: 0, count: 1024 + 511), hop: 256, plan: plan)
        XCTAssertEqual(silence.count, 2)
        XCTAssertTrue(silence.decibels.allSatisfy { $0 == SpectrumPlan.floorDecibels })
    }

    func testChromaFindsEveryPitchClass() throws {
        for note in 60..<72 {
            let signal = StereoSignal.sine(frequency: Groove.frequency(ofNote: note), decibels: -6, duration: 1)
            let chroma = try KeyEstimator.chroma(signal)
            XCTAssertEqual(chroma.firstIndex(of: chroma.max()!), note % 12)
        }
    }

    func testMelBandsRiseWithFrequencyAndAreNeverEmpty() {
        for size in [1024, 2048, 4096] {
            let plan = SpectrumPlan(size: size, sampleRate: 48_000)
            for row in 0..<SpectrumPlan.melCount { XCTAssertLessThan(plan.rowStart[row], plan.rowStart[row + 1]) }
            let peaks = [100.0, 400, 1500, 6000, 14_000].map { frequency -> Int in
                let signal = StereoSignal.sine(frequency: frequency, decibels: 0, duration: 0.1)
                let mel = Array(CPUSpectrum().analyze(signal.left, hop: size, plan: plan).mel(frame: 0))
                return mel.firstIndex(of: mel.max()!)!
            }
            XCTAssertEqual(peaks, Array(Set(peaks)).sorted())
        }
    }

    func testDisplayAxisPutsASineWhereItBelongs() {
        let plan = SpectrumPlan(size: 2048, sampleRate: 48_000), axis = DisplayAxis(plan: plan)
        for frequency in [200.0, 1000, 10_000] {
            let signal = StereoSignal.sine(frequency: frequency, decibels: 0, duration: 0.1)
            let bands = axis.reduce(CPUSpectrum().analyze(signal.left, hop: 2048, plan: plan).decibels(frame: 0))
            let peak = Double(bands.firstIndex(of: bands.max()!)!) / Double(DisplayAxis.bandCount)
            XCTAssertEqual(peak, DisplayAxis.position(of: frequency), accuracy: 0.02)
        }
    }

    /// Chunk sizes come from the audio hardware and must not change the picture or the meters.
    func testLiveAnalysisDoesNotDependOnChunkSize() throws {
        let signal = SignalPreset.synthwave.render()
        func run(_ chunk: Int) throws -> ([[Float]], LiveAnalyzer.Reading) {
            var analyzer = LiveAnalyzer(sampleRate: 48_000, engine: CPUSpectrum()), spectra: [[Float]] = []
            for start in stride(from: 0, to: 48_000, by: chunk) {
                let range = start..<min(start + chunk, 48_000)
                spectra += try analyzer.process(left: Array(signal.left[range]), right: Array(signal.right[range]))
            }
            return (spectra, analyzer.reading)
        }
        let (small, smallReading) = try run(441), (large, largeReading) = try run(4800)
        XCTAssertEqual(small.count, 60)
        XCTAssertEqual(small, large)
        XCTAssertEqual(smallReading.integrated, largeReading.integrated)
        XCTAssertEqual(smallReading.truePeak, largeReading.truePeak)
        XCTAssertEqual(smallReading.scope, largeReading.scope)
    }

    func testOutOfPhaseMaterialStaysVisible() throws {
        let history = try SpectrumHistory(SignalPreset.antiphase.render(), engine: CPUSpectrum())
        XCTAssertGreaterThan(history.newest.max()!, -40)
    }
}
