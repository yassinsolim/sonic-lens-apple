#if canImport(Metal)
import Metal
@testable import SonicLensCore
import XCTest

/// These tests need a GPU. Set SONIC_REQUIRE_GPU=1 to fail instead of skipping without one.
final class MetalTests: XCTestCase {
    private func makeEngine(_ library: ShaderLibrary = .source) throws -> MetalSpectrum {
        if MTLCreateSystemDefaultDevice() == nil, ProcessInfo.processInfo.environment["SONIC_REQUIRE_GPU"] != "1" {
            throw XCTSkip("no Metal device")
        }
        return try MetalSpectrum(library: library)
    }

    private func assertParity(_ engine: MetalSpectrum) throws {
        let results = try ParityCheck.run(engine)
        for kernel in ["hann_window_complex", "fft_radix2_stage", "spectrum_mag_db_and_mel", "spectrogram_waterfall_color"] {
            XCTAssertTrue(results.contains { $0.name.hasPrefix(kernel) })
        }
        for result in results { XCTAssertTrue(result.passed, "\(result.name): \(result.detail)") }
    }

    func testRuntimeCompiledKernelsMatchTheReference() throws {
        try assertParity(makeEngine())
    }

    func testPrecompiledKernelsMatchTheReference() throws {
        guard let path = ProcessInfo.processInfo.environment["SONIC_METALLIB"] else { throw XCTSkip("SONIC_METALLIB is not set") }
        try assertParity(makeEngine(.metallib(URL(fileURLWithPath: path))))
    }

    /// Independent of the CPU reference.
    func testGPUReadsTheLevelOfASine() throws {
        let plan = SpectrumPlan(size: 4096, sampleRate: 48_000)
        let signal = StereoSignal.sine(frequency: plan.frequency(ofBin: 500), decibels: -18, duration: 0.1)
        let spectrum = try makeEngine().analyze(signal.left, hop: 4096, plan: plan).decibels(frame: 0)
        XCTAssertEqual(spectrum[500], -18, accuracy: 0.01)
        XCTAssertEqual(spectrum.max(), spectrum[500])
    }

    func testMusicAnalysisOnTheGPU() throws {
        let music = try MusicAnalysis(SignalPreset.synthwave.render(), engine: makeEngine())
        XCTAssertEqual(try XCTUnwrap(music.tempo).beatsPerMinute, 120, accuracy: 0.5)
        XCTAssertEqual(music.key?.key.description, "C Major")
    }

    func testTooShortASignalHasNoFrames() throws {
        let plan = SpectrumPlan(size: 1024, sampleRate: 48_000)
        XCTAssertEqual(try makeEngine().analyze([Float](repeating: 1, count: 1023), hop: 1, plan: plan).count, 0)
    }

    /// The comparison itself must notice wrong, missing and invalid values.
    func testComparisonDetectsDifferences() {
        XCTAssertTrue(ParityCheck.compare("", [0, 1], [0, 1]).passed)
        XCTAssertFalse(ParityCheck.compare("", [0, 1.001], [0, 1]).passed)
        XCTAssertFalse(ParityCheck.compare("", [0, .nan], [0, 1]).passed)
        XCTAssertFalse(ParityCheck.compare("", [0], [0, 1]).passed)
        XCTAssertFalse(ParityCheck.compare("", [0, 0], [0, 0]).passed)
    }
}
#endif
