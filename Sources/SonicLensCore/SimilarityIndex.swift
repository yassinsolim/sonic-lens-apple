import Foundation

/// A unit vector that describes the harmony, timbre and movement of a recording.
///
/// 12 chroma values, the mean and the deviation of 13 mel cepstral coefficients, spectral centroid and
/// spectral flux. Level does not matter.
public struct AudioEmbedding: Sendable, Equatable {
    public let values: [Float]

    /// Scales `values` to unit length.
    public init(_ values: [Float]) {
        self.values = Self.unit(values.map(Double.init)).map(Float.init)
    }

    public init(_ signal: StereoSignal, engine: SpectrumEngine = CPUSpectrum()) throws {
        try self.init(signal, chroma: KeyEstimator.chroma(signal, engine: engine), engine: engine)
    }

    init(_ signal: StereoSignal, chroma: [Double], engine: SpectrumEngine) throws {
        let plan = SpectrumPlan(size: 2048, sampleRate: signal.sampleRate)
        let frames = try engine.analyze(signal.mid, hop: 1024, plan: plan)
        let coefficients = 13, bands = SpectrumPlan.melCount
        let cosines = (1...coefficients).map { k in
            (0..<bands).map { cos(.pi * Double(k) * (Double($0) + 0.5) / Double(bands)) }
        }
        let loudest = (0..<frames.count).lazy.flatMap { frames.mel(frame: $0) }.max() ?? 0
        var mean = [Double](repeating: 0, count: coefficients), square = mean
        var centroid = 0.0, flux = 0.0, audible = 0.0
        for frame in 0..<frames.count {
            let levels = frames.mel(frame: frame).map { Double(max($0, loudest - 80)) }
            for k in 0..<coefficients {
                let value = zip(levels, cosines[k]).reduce(0) { $0 + $1.0 * $1.1 } / Double(bands)
                mean[k] += value / Double(frames.count)
                square[k] += value * value / Double(frames.count)
            }
            if frame > 0 { flux += meanRise(from: frames.mel(frame: frame - 1), to: frames.mel(frame: frame)) }
            var weighted = 0.0, total = 0.0
            for (bin, level) in frames.decibels(frame: frame).enumerated() where level > SpectrumPlan.floorDecibels {
                let power = pow(10, Double(level) / 10)
                weighted += power * plan.frequency(ofBin: bin)
                total += power
            }
            if total > 0 {
                centroid += log2(max(weighted / total, 20) / 1000)
                audible += 1
            }
        }
        let deviation = zip(square, mean).map { max($0 - $1 * $1, 0).squareRoot() }
        let movement = [centroid / max(audible, 1) / 5, flux / Double(max(frames.count - 1, 1)) / 5]
        let blocks: [(Double, [Double])] = [
            (1, Self.unit(chroma)), (0.6, Self.unit(mean)), (0.4, Self.unit(deviation)),
            (0.5, movement.map { min(max($0, -1), 1) }),
        ]
        self.init(blocks.flatMap { weight, block in block.map { Float(weight * $0) } })
    }

    public func cosine(_ other: AudioEmbedding) -> Double {
        precondition(values.count == other.values.count)
        return zip(values, other.values).reduce(0) { $0 + Double($1.0) * Double($1.1) }
    }

    private static func unit(_ values: [Double]) -> [Double] {
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? values.map { $0 / length } : values
    }
}

public enum SimilarityMetric: String, CaseIterable, Sendable {
    case cosine = "Cosine"
    /// Cosine similarity corrected for hubs, which are close to everything.
    case csls = "CSLS"
}

public struct SimilarityMatch: Sendable, Equatable {
    /// Position in the index.
    public let index: Int
    public let cosine: Double
    /// Cross-domain similarity local scaling: 2 cos(q, x) - r(q) - r(x), where r is the mean cosine
    /// similarity to the K nearest neighbours in the index.
    public let csls: Double

    public func score(_ metric: SimilarityMetric) -> Double { metric == .cosine ? cosine : csls }
}

/// Exhaustive nearest-neighbour search.
public struct SimilarityIndex: Sendable {
    public let embeddings: [AudioEmbedding]
    public let neighbors: Int
    /// Mean similarity of each item to its nearest neighbours, itself excluded.
    private let density: [Double]

    public init(_ embeddings: [AudioEmbedding], neighbors: Int = 3) {
        precondition(neighbors > 0)
        self.embeddings = embeddings
        self.neighbors = neighbors
        density = embeddings.indices.map { i in
            Self.meanOfLargest(neighbors, embeddings.indices.filter { $0 != i }.map { embeddings[i].cosine(embeddings[$0]) })
        }
    }

    /// The `limit` best matches, best first. `excluded` leaves out one item, for queries from the index.
    public func search(_ query: AudioEmbedding, by metric: SimilarityMetric, limit: Int = .max,
                       excluding excluded: Int? = nil) -> [SimilarityMatch] {
        let similarities = embeddings.indices.filter { $0 != excluded }.map { ($0, query.cosine(embeddings[$0])) }
        let queryDensity = Self.meanOfLargest(neighbors, similarities.map { $0.1 })
        return similarities
            .map { SimilarityMatch(index: $0.0, cosine: $0.1, csls: 2 * $0.1 - queryDensity - density[$0.0]) }
            .sorted { ($0.score(metric), $1.index) > ($1.score(metric), $0.index) }
            .prefix(limit).map { $0 }
    }

    private static func meanOfLargest(_ count: Int, _ values: [Double]) -> Double {
        let largest = values.sorted(by: >).prefix(count)
        return largest.isEmpty ? 0 : largest.reduce(0, +) / Double(largest.count)
    }
}

/// The built-in music library: eight original loops, each with a remix in the same key and groove.
public struct Catalog: Sendable {
    public struct Track: Sendable {
        public let title: String
        public let groove: Groove
    }

    public static let tracks: [Track] = {
        let songs: [(String, String, Groove)] = [
            ("Neon Highway", "Night Mix", Groove(tempo: 120, key: .init(tonic: 0, mode: .major), rhythm: .fourOnTheFloor)),
            ("Glass Harbor", "Tide Mix", Groove(tempo: 100, key: .init(tonic: 6, mode: .minor), rhythm: .halfTime)),
            ("Signal Fire", "Ember Mix", Groove(tempo: 128, key: .init(tonic: 9, mode: .minor), rhythm: .fourOnTheFloor)),
            ("Paper Satellites", "Orbit Mix", Groove(tempo: 90, key: .init(tonic: 3, mode: .major), rhythm: .breakbeat)),
            ("Copper Rain", "Storm Mix", Groove(tempo: 140, key: .init(tonic: 2, mode: .minor), rhythm: .halfTime)),
            ("Morning Relay", "Dawn Mix", Groove(tempo: 110, key: .init(tonic: 7, mode: .major), rhythm: .breakbeat)),
            ("Velvet Static", "Noir Mix", Groove(tempo: 96, key: .init(tonic: 10, mode: .minor), rhythm: .breakbeat)),
            ("Prism Avenue", "Skyline Mix", Groove(tempo: 132, key: .init(tonic: 4, mode: .major), rhythm: .fourOnTheFloor)),
        ]
        return songs.enumerated().flatMap { i, song -> [Track] in
            var original = song.2, remix = song.2
            original.seed = UInt64(2 * i + 1)
            original.brightness = [0.45, 0.7, 0.3, 0.55][i % 4]
            remix.seed = UInt64(2 * i + 2)
            remix.brightness = original.brightness + 0.12
            remix.inversion = 1
            return [Track(title: song.0, groove: original), Track(title: "\(song.0) (\(song.1))", groove: remix)]
        }
    }()

    public let index: SimilarityIndex

    /// Renders and describes all tracks.
    public init(engine: SpectrumEngine = CPUSpectrum()) throws {
        index = SimilarityIndex(try Self.tracks.map { try AudioEmbedding($0.groove.render(), engine: engine) })
    }
}
