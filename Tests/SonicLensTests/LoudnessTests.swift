@testable import SonicLensCore
import XCTest

final class LoudnessTests: XCTestCase {
    private func measure(_ signals: StereoSignal...) -> LoudnessMeter {
        var meter = LoudnessMeter(sampleRate: signals[0].sampleRate)
        for signal in signals { meter.process(left: signal.left, right: signal.right) }
        return meter
    }

    private func sine(_ level: Double, _ duration: Double, rate: Double = 48_000) -> StereoSignal {
        .sine(frequency: 1000, decibels: level, duration: duration, sampleRate: rate)
    }

    /// Table 1 and table 2 of ITU-R BS.1770-4.
    func testCoefficientsMatchTheRecommendation() {
        let k = KWeighting(sampleRate: 48_000)
        let shelf = [k.shelf.b0, k.shelf.b1, k.shelf.b2, k.shelf.a1, k.shelf.a2]
        let table1 = [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585]
        for (value, expected) in zip(shelf, table1) { XCTAssertEqual(value, expected, accuracy: 1e-8) }
        XCTAssertEqual([k.highPass.b0, k.highPass.b1, k.highPass.b2], [1, -2, 1])
        XCTAssertEqual(k.highPass.a1, -1.99004745483398, accuracy: 1e-8)
        XCTAssertEqual(k.highPass.a2, 0.99007225036621, accuracy: 1e-8)
    }

    /// "If a 0 dB FS 1 kHz sine wave is applied to the left, centre, or right channel input, the
    /// indicated loudness will equal -3.01 LKFS." Two channels add up to 3.01 dB more.
    func testCalibration() {
        for rate in [44_100.0, 48_000, 96_000] {
            for (level, isStereo, expected) in [(0.0, false, -3.01), (-18, false, -21.01), (0, true, 0), (-18, true, -18)] {
                var signal = sine(level, 4, rate: rate)
                if !isStereo { signal.right = [Float](repeating: 0, count: signal.count) }
                let meter = measure(signal)
                for reading in [meter.momentary, meter.shortTerm, meter.integrated] {
                    XCTAssertEqual(reading, expected, accuracy: 0.1, "\(level) dBFS at \(rate) Hz")
                }
            }
        }
    }

    /// EBU Tech 3341, test 3: the quiet ends fall below the relative gate.
    func testRelativeGate() {
        XCTAssertEqual(measure(sine(-36, 10), sine(-23, 60), sine(-36, 10)).integrated, -23, accuracy: 0.1)
    }

    /// EBU Tech 3341, test 4: the outermost parts fall below the absolute gate as well.
    func testAbsoluteGate() {
        let meter = measure(sine(-72, 10), sine(-36, 10), sine(-23, 60), sine(-36, 10), sine(-72, 10))
        XCTAssertEqual(meter.integrated, -23, accuracy: 0.1)
    }

    /// EBU Tech 3341, test 5: all parts pass the gate.
    func testUngatedAverage() {
        XCTAssertEqual(measure(sine(-26, 20), sine(-20, 20.1), sine(-26, 20)).integrated, -23, accuracy: 0.1)
    }

    func testWindowLengths() {
        XCTAssertEqual(measure(sine(-20, 0.3)).momentary, LoudnessMeter.silence)
        let meter = measure(sine(-40, 4), sine(-20, 0.4))
        XCTAssertEqual(meter.momentary, -20, accuracy: 0.1)
        XCTAssertEqual(meter.shortTerm, 10 * log10((0.4 * 0.01 + 2.6 * 0.0001) / 3), accuracy: 0.1)
        XCTAssertEqual(measure(sine(-.infinity, 5)).integrated, LoudnessMeter.silence)
    }

    /// Sampled at 45 degrees, a sine at a quarter of the sample rate never shows its peak.
    func testTruePeakBetweenSamples() {
        var signal = StereoSignal.sine(frequency: 12_000, decibels: -6, duration: 1, phase: .pi / 4)
        for i in 0..<4800 { signal.left[i] *= Float(i) / 4800 }
        signal.right = [Float](repeating: 0, count: signal.count)
        XCTAssertEqual(20 * log10(Double(signal.left.max()!)), -9.01, accuracy: 0.01)
        // The sudden end stays inside the filter's delay, so it is not measured.
        XCTAssertEqual(measure(signal).truePeak, -6, accuracy: 0.1)
    }

    func testPhaseCorrelation() throws {
        let noise = Groove(tempo: 120, key: MusicalKey(tonic: 0, mode: .major), rhythm: .breakbeat).render().left
        XCTAssertEqual(try XCTUnwrap(StereoPhase.correlation(left: noise, right: noise)), 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(StereoPhase.correlation(left: noise, right: noise.map { -0.3 * $0 })), -1, accuracy: 1e-6)
        let sine = StereoSignal.sine(frequency: 1000, decibels: 0, duration: 1).left
        let cosine = StereoSignal.sine(frequency: 1000, decibels: 0, duration: 1, phase: .pi / 2).left
        XCTAssertEqual(try XCTUnwrap(StereoPhase.correlation(left: sine, right: cosine)), 0, accuracy: 1e-6)
        XCTAssertNil(StereoPhase.correlation(left: sine, right: [Float](repeating: 0, count: sine.count)))
    }
}
