import Foundation
import Observation
import SonicLensCore

/// Keeps the meters off the main thread.
private actor Worker {
    private var analyzer: LiveAnalyzer

    init(sampleRate: Double, engine: SpectrumEngine) { analyzer = LiveAnalyzer(sampleRate: sampleRate, engine: engine) }

    func process(left: [Float], right: [Float]) throws -> ([[Float]], LiveAnalyzer.Reading) {
        (try analyzer.process(left: left, right: right), analyzer.reading)
    }
}

@MainActor @Observable
final class StudioModel {
    enum Input: Hashable {
        case preset(SignalPreset)
        case microphone
    }

    private(set) var input = Input.preset(.synthwave)
    /// Whether the preset is audible.
    var isListening = false {
        didSet { if isListening != oldValue { restart() } }
    }
    var style = WaterfallStyle(gradient: .inferno)
    var metric = SimilarityMetric.csls

    private(set) var engine: MetalSpectrum?
    private(set) var reading = LiveAnalyzer.Reading()
    private(set) var history = SpectrumHistory()
    private(set) var sampleRate = 48_000.0
    private(set) var music: MusicAnalysis?
    var errorMessage: String?

    private var catalog: Catalog?
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var player: LoopPlayer?

    /// Best catalog tracks for the current input, nil while the analysis runs.
    var matches: [SimilarityMatch]? {
        guard let music, let catalog else { return nil }
        return catalog.index.search(music.embedding, by: metric, limit: 4)
    }

    func start() async {
        guard engine == nil else { return }
        do {
            let engine = try await Task.detached { try MetalSpectrum(library: .bundle(.main)) }.value
            self.engine = engine
            restart()
            catalog = try await Task.detached(priority: .userInitiated) { try Catalog(engine: engine) }.value
        } catch {
            errorMessage = "\(error)"
        }
    }

    func select(_ input: Input) {
        guard input != self.input else { return }
        self.input = input
        restart()
    }

    /// Clears the meters and starts the current input over.
    func restart() {
        guard let engine else { return }
        session?.cancel()
        player = nil
        reading = LiveAnalyzer.Reading()
        history = SpectrumHistory()
        music = nil
        errorMessage = nil
        let input = input
        session = Task { [weak self] in
            do {
                switch input {
                case .preset(let preset): try await self?.play(preset, engine: engine)
                case .microphone: try await self?.record(engine: engine)
                }
            } catch is CancellationError {
            } catch {
                self?.errorMessage = "\(error)"
            }
        }
    }

    private func play(_ preset: SignalPreset, engine: MetalSpectrum) async throws {
        let signal = await Task.detached(priority: .userInitiated) { preset.render() }.value
        try Task.checkCancellation()
        if isListening { player = try LoopPlayer(signal) }
        let analysis = Task.detached(priority: .userInitiated) { try MusicAnalysis(signal, engine: engine) }
        let result = Task { [weak self] in
            let music = try await analysis.value
            try Task.checkCancellation()
            self?.music = music
        }
        defer { result.cancel() }
        try await pump(LoopSource(signal), engine: engine) { _, _ in }
    }

    private func record(engine: MetalSpectrum) async throws {
        guard await MicrophoneSource.requestAccess() else {
            throw AudioError(description: "SonicLens may not use the microphone. Allow it in the system's privacy settings.")
        }
        try Task.checkCancellation()
        let source = try MicrophoneSource(), rate = source.sampleRate
        var recent = StereoSignal(sampleRate: rate, left: [], right: []), sinceAnalysis = 0
        var analysis: Task<Void, Error>?
        defer { analysis?.cancel() }
        try await pump(source, engine: engine) { [weak self] left, right in
            recent.left += left
            recent.right += right
            let surplus = recent.count - Int(8 * rate)
            if surplus > 0 {
                recent.left.removeFirst(surplus)
                recent.right.removeFirst(surplus)
            }
            sinceAnalysis += left.count
            guard sinceAnalysis >= Int(4 * rate) else { return }
            sinceAnalysis = 0
            analysis?.cancel()
            let excerpt = recent
            analysis = Task {
                let music = try await Task.detached(priority: .utility) { try MusicAnalysis(excerpt, engine: engine) }.value
                try Task.checkCancellation()
                self?.music = music
            }
        }
    }

    /// Feeds the meters until the task is cancelled.
    private func pump(_ source: SampleSource, engine: MetalSpectrum, onSamples: ([Float], [Float]) -> Void) async throws {
        sampleRate = source.sampleRate
        let worker = Worker(sampleRate: source.sampleRate, engine: engine)
        while true {
            let (left, right) = source.pull()
            if !left.isEmpty {
                let (spectra, reading) = try await worker.process(left: left, right: right)
                try Task.checkCancellation()
                self.reading = reading
                for bands in spectra { history.append(bands) }
                onSamples(left, right)
            }
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
