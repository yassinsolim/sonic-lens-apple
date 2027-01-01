/// Every measurement of one recording.
public struct TrackAnalysis: Sendable {
    public let integratedLoudness: Double
    /// Highest momentary and short-term loudness along the way.
    public let maximumMomentary: Double
    public let maximumShortTerm: Double
    public let truePeak: Double
    public let correlation: Double?
    public let music: MusicAnalysis

    public init(_ signal: StereoSignal, engine: SpectrumEngine = CPUSpectrum()) throws {
        var meter = LoudnessMeter(sampleRate: signal.sampleRate)
        var momentary = LoudnessMeter.silence, shortTerm = LoudnessMeter.silence
        let step = Int(signal.sampleRate / 10)
        for start in stride(from: 0, to: signal.count, by: step) {
            let range = start..<min(start + step, signal.count)
            meter.process(left: Array(signal.left[range]), right: Array(signal.right[range]))
            momentary = max(momentary, meter.momentary)
            shortTerm = max(shortTerm, meter.shortTerm)
        }
        integratedLoudness = meter.integrated
        maximumMomentary = momentary
        maximumShortTerm = shortTerm
        truePeak = meter.truePeak
        correlation = StereoPhase.correlation(left: signal.left, right: signal.right)
        music = try MusicAnalysis(signal, engine: engine)
    }
}

/// Tempo, key and the embedding for similarity search.
public struct MusicAnalysis: Sendable {
    public let tempo: TempoEstimate?
    public let key: KeyEstimate?
    public let embedding: AudioEmbedding

    public init(_ signal: StereoSignal, engine: SpectrumEngine = CPUSpectrum()) throws {
        let chroma = try KeyEstimator.chroma(signal, engine: engine)
        tempo = try TempoEstimator.estimate(signal, engine: engine)
        key = KeyEstimator.estimate(chroma: chroma)
        embedding = try AudioEmbedding(signal, chroma: chroma, engine: engine)
    }
}
