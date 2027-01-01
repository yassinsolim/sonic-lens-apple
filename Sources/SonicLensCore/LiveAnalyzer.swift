/// Meters and spectra of a running stream.
public struct LiveAnalyzer: Sendable {
    public struct Reading: Sendable {
        public var momentary = LoudnessMeter.silence
        public var shortTerm = LoudnessMeter.silence
        public var integrated = LoudnessMeter.silence
        public var truePeak = LoudnessMeter.silence
        /// Of the last 2048 samples; nil if a channel is silent.
        public var correlation: Double?
        /// The last 512 samples as (left, right), oldest first.
        public var scope: [SIMD2<Float>] = []

        public init() {}
    }

    private static let size = 2048
    private static let scopeLength = 512

    public let sampleRate: Double
    public private(set) var reading = Reading()
    private let engine: SpectrumEngine
    private let plan: SpectrumPlan
    private let axis: DisplayAxis
    private let hop: Int
    private var meter: LoudnessMeter
    /// Recent samples, including those the next spectrum still needs.
    private var left: [Float]
    private var right: [Float]
    private var unprocessed = 0

    public init(sampleRate: Double, engine: SpectrumEngine) {
        self.sampleRate = sampleRate
        self.engine = engine
        plan = SpectrumPlan(size: Self.size, sampleRate: sampleRate)
        axis = DisplayAxis(plan: plan)
        // 60 spectra per second.
        hop = max(Int((sampleRate / 60).rounded()), 1)
        meter = LoudnessMeter(sampleRate: sampleRate)
        left = [Float](repeating: 0, count: Self.size)
        right = left
    }

    /// Updates `reading` and returns the new display spectra, oldest first. Accepts any number of samples.
    public mutating func process(left newLeft: [Float], right newRight: [Float]) throws -> [[Float]] {
        guard !newLeft.isEmpty else { return [] }
        meter.process(left: newLeft, right: newRight)
        left += newLeft
        right += newRight
        unprocessed += newLeft.count

        var spectra: [[Float]] = []
        let count = unprocessed / hop
        if count > 0 {
            let end = left.count - unprocessed + count * hop
            let start = end - Self.size - (count - 1) * hop
            // Powers of both channels would need two transforms; the louder of mid and side hides nothing.
            let range = start..<end
            let isInverted = (StereoPhase.correlation(left: Array(left[range]), right: Array(right[range])) ?? 0) < 0
            let sign: Float = isInverted ? -0.5 : 0.5
            let samples = range.map { 0.5 * left[$0] + sign * right[$0] }
            let frames = try engine.analyze(samples, hop: hop, plan: plan)
            spectra = (0..<frames.count).map { axis.reduce(frames.decibels(frame: $0)) }
            unprocessed -= count * hop
        }
        let surplus = left.count - Self.size - unprocessed
        if surplus > 0 {
            left.removeFirst(surplus)
            right.removeFirst(surplus)
        }

        reading.momentary = meter.momentary
        reading.shortTerm = meter.shortTerm
        reading.integrated = meter.integrated
        reading.truePeak = meter.truePeak
        reading.correlation = StereoPhase.correlation(left: Array(left.suffix(Self.size)), right: Array(right.suffix(Self.size)))
        reading.scope = zip(left.suffix(Self.scopeLength), right.suffix(Self.scopeLength)).map { SIMD2($0, $1) }
        return spectra
    }
}
