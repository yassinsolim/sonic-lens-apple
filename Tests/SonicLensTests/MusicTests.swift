@testable import SonicLensCore
import XCTest

final class MusicTests: XCTestCase {
    private static let catalog = Result { try Catalog() }

    func testTempoAndKeyOfTheSynthwaveProgression() throws {
        for rate in [44_100.0, 48_000] {
            let music = try MusicAnalysis(SignalPreset.synthwave.render(sampleRate: rate))
            XCTAssertEqual(try XCTUnwrap(music.tempo).beatsPerMinute, 120, accuracy: 0.5)
            XCTAssertEqual(music.key?.key.description, "C Major")
        }
    }

    func testTempoAndKeyOfTheWholeCatalog() throws {
        for track in Catalog.tracks {
            let music = try MusicAnalysis(track.groove.render())
            XCTAssertEqual(music.tempo?.beatsPerMinute ?? 0, track.groove.tempo, accuracy: 0.5, track.title)
            XCTAssertEqual(music.key?.key, track.groove.key, track.title)
        }
    }

    func testSignalsWithoutPulseOrKey() throws {
        let tone = try MusicAnalysis(SignalPreset.calibration.render())
        XCTAssertNil(tone.tempo)
        XCTAssertNil(tone.key)
        XCTAssertNil(try MusicAnalysis(SignalPreset.pad.render()).tempo)
        let silence = [Float](repeating: 0, count: 240_000)
        let quiet = try MusicAnalysis(StereoSignal(sampleRate: 48_000, left: silence, right: silence))
        XCTAssertNil(quiet.tempo)
        XCTAssertNil(quiet.key)
        XCTAssertTrue(quiet.embedding.values.allSatisfy(\.isFinite))
    }

    func testEveryCatalogTrackFindsItsRemixFirst() throws {
        let index = try Self.catalog.get().index
        XCTAssertEqual(index.embeddings.count, 16)
        for (i, embedding) in index.embeddings.enumerated() {
            for metric in SimilarityMetric.allCases {
                let best = index.search(embedding, by: metric, limit: 1, excluding: i)
                XCTAssertEqual(best.first?.index, i ^ 1, "\(Catalog.tracks[i].title), \(metric)")
            }
        }
    }

    func testSynthwavePresetMatchesItsCatalogPair() throws {
        let query = try MusicAnalysis(SignalPreset.synthwave.render()).embedding
        let best = try Self.catalog.get().index.search(query, by: .csls, limit: 2)
        XCTAssertEqual(Set(best.map(\.index)), [0, 1])
    }

    func testEmbeddingIgnoresLevel() throws {
        var signal = SignalPreset.synthwave.render()
        let loud = try AudioEmbedding(signal)
        signal.left = signal.left.map { $0 * 0.25 }
        signal.right = signal.right.map { $0 * 0.25 }
        XCTAssertGreaterThan(try AudioEmbedding(signal).cosine(loud), 0.999)
    }

    /// Item 0 is a hub between two tight pairs. The query belongs to the first pair but lies slightly
    /// closer to the hub.
    func testCSLSDemotesAHub() {
        func planar(_ degrees: Float) -> AudioEmbedding { AudioEmbedding([cos(degrees * .pi / 180), sin(degrees * .pi / 180)]) }
        let index = SimilarityIndex([planar(0), planar(40), planar(-40), planar(5), planar(-5)], neighbors: 2)
        let query = planar(22)
        let cosine = index.search(query, by: .cosine), csls = index.search(query, by: .csls)
        XCTAssertEqual(cosine.first?.index, 3)
        XCTAssertEqual(csls.first?.index, 1)

        // By hand: r(query) = (cos 17 + cos 18) / 2, r(item 1) = (cos 35 + cos 40) / 2.
        func c(_ degrees: Double) -> Double { cos(degrees * .pi / 180) }
        XCTAssertEqual(csls[0].csls, 2 * c(18) - (c(17) + c(18)) / 2 - (c(35) + c(40)) / 2, accuracy: 1e-6)
    }

    /// Hubs are items that appear among the nearest neighbours of many others.
    func testCSLSReducesHubness() {
        var state: UInt32 = 7
        func uniform() -> Float {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(state >> 8) / 16_777_216 - 0.5
        }
        let vectors = (0..<300).map { _ in AudioEmbedding((0..<40).map { _ in 0.25 + uniform() + uniform() + uniform() }) }
        let index = SimilarityIndex(vectors, neighbors: 10)
        func largestHub(_ metric: SimilarityMetric) -> Int {
            var occurrences = [Int](repeating: 0, count: vectors.count)
            for (i, vector) in vectors.enumerated() {
                for match in index.search(vector, by: metric, limit: 10, excluding: i) { occurrences[match.index] += 1 }
            }
            return occurrences.max()!
        }
        let cosine = largestHub(.cosine), csls = largestHub(.csls)
        XCTAssertLessThan(Double(csls), 0.7 * Double(cosine), "cosine \(cosine), CSLS \(csls)")
    }

    func testPresetsAreCleanAndCoverTheStereoField() throws {
        let expected: [SignalPreset: ClosedRange<Double>] = [
            .synthwave: 0.7...0.99, .calibration: 0.9999...1, .pad: -0.3...0.3, .antiphase: -1 ... -0.9999, .chirp: 0.9999...1,
        ]
        for preset in SignalPreset.allCases {
            let signal = preset.render()
            XCTAssertEqual(signal.duration, 8, accuracy: 1e-6)
            let correlation = try XCTUnwrap(StereoPhase.correlation(left: signal.left, right: signal.right))
            XCTAssertTrue(expected[preset]!.contains(correlation), "\(preset): \(correlation)")
            let peak = (signal.left + signal.right).map(abs).max()!
            XCTAssertTrue((0.1...0.9).contains(peak), "\(preset): \(peak)")
        }
    }
}
