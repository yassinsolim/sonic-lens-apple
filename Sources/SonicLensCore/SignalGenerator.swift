import Foundation

public struct StereoSignal: Sendable {
    public let sampleRate: Double
    public var left: [Float]
    public var right: [Float]

    public init(sampleRate: Double, left: [Float], right: [Float]) {
        precondition(left.count == right.count)
        self.sampleRate = sampleRate
        self.left = left
        self.right = right
    }

    public var count: Int { left.count }
    public var duration: Double { Double(count) / sampleRate }

    /// The mono sum. Out-of-phase material would vanish from it, so then the left channel stands in.
    public var mid: [Float] {
        if let correlation = StereoPhase.correlation(left: left, right: right), correlation < -0.9 { return left }
        return zip(left, right).map { 0.5 * ($0 + $1) }
    }

    /// The same sine in both channels. `decibels` is the peak level in dBFS.
    public static func sine(frequency: Double, decibels: Double, duration: Double, sampleRate: Double = 48_000,
                            phase: Double = 0) -> StereoSignal {
        let amplitude = pow(10, decibels / 20), step = 2 * Double.pi * frequency / sampleRate
        let samples = (0..<Int(duration * sampleRate)).map { Float(amplitude * sin(step * Double($0) + phase)) }
        return StereoSignal(sampleRate: sampleRate, left: samples, right: samples)
    }
}

/// Test signals generated in code. All of them last eight seconds and, except for the sweep, loop seamlessly.
public enum SignalPreset: String, CaseIterable, Identifiable, Sendable {
    case synthwave, calibration, pad, antiphase, chirp

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .synthwave: "Synthwave, 120 BPM"
        case .calibration: "1 kHz Calibration"
        case .pad: "Wide Ambient Pad"
        case .antiphase: "Out-of-Phase Warning"
        case .chirp: "Sweep 20 Hz to 20 kHz"
        }
    }

    public func render(sampleRate: Double = 48_000) -> StereoSignal {
        switch self {
        case .synthwave:
            return Groove(tempo: 120, key: MusicalKey(tonic: 0, mode: .major), rhythm: .fourOnTheFloor,
                          brightness: 0.5, seed: 99).render(sampleRate: sampleRate)
        case .calibration:
            return .sine(frequency: 1000, decibels: -18, duration: 8, sampleRate: sampleRate)
        case .pad:
            return Self.chord([53, 57, 60, 64, 67], phaseOffset: { 0.38 * Double.pi + 0.12 * Double($0) }, sampleRate: sampleRate)
        case .antiphase:
            return Self.chord([45, 52, 57, 60, 64], phaseOffset: { _ in .pi }, sampleRate: sampleRate)
        case .chirp:
            return Self.sweep(sampleRate: sampleRate)
        }
    }

    /// Slowly swelling notes whose right channel lags by a phase offset per note.
    private static func chord(_ notes: [Int], phaseOffset: (Int) -> Double, sampleRate: Double) -> StereoSignal {
        let duration = 8.0, count = Int(duration * sampleRate)
        var left = [Float](repeating: 0, count: count), right = left
        for (voice, note) in notes.enumerated() {
            for partial in 1...4 {
                // Whole cycles per loop.
                let cycles = (Groove.frequency(ofNote: note) * Double(partial) * duration).rounded()
                let amplitude = 0.16 / Double(partial * partial), offset = phaseOffset(voice)
                for i in 0..<count {
                    let t = Double(i) / Double(count)
                    let swell = 0.7 + 0.3 * sin(2 * .pi * (Double(1 + voice % 2) * t + Double(voice) / 5))
                    let angle = 2 * .pi * cycles * t
                    left[i] += Float(amplitude * swell * sin(angle))
                    right[i] += Float(amplitude * swell * sin(angle + offset))
                }
            }
        }
        return StereoSignal(sampleRate: sampleRate, left: left, right: right)
    }

    /// Equal time per octave, at -12 dBFS, with short fades.
    private static func sweep(sampleRate: Double) -> StereoSignal {
        let duration = 8.0, count = Int(duration * sampleRate), low = 20.0, octaves = log(1000.0)
        let samples = (0..<count).map { i -> Float in
            let t = Double(i) / sampleRate
            let phase = 2 * .pi * low * duration / octaves * (exp(t / duration * octaves) - 1)
            return Float(0.251 * min(1, t / 0.05, (duration - t) / 0.01) * sin(phase))
        }
        return StereoSignal(sampleRate: sampleRate, left: samples, right: samples)
    }
}

/// A 16-beat loop with chords, bass and drums, synthesised from scratch.
public struct Groove: Sendable {
    public enum Rhythm: Sendable { case fourOnTheFloor, halfTime, breakbeat }

    public var tempo: Double
    public var key: MusicalKey
    public var rhythm: Rhythm
    /// Strength of the overtones, 0 to 1.
    public var brightness = 0.5
    /// Chord notes moved up an octave.
    public var inversion = 0
    /// Selects the drum noise and the level.
    public var seed: UInt64 = 0

    static func frequency(ofNote note: Int) -> Double { 440 * pow(2, Double(note - 69) / 12) }

    /// Root in semitones above the tonic, and whether the third is minor. Two beats each.
    private var progression: [(Int, Bool)] {
        key.mode == .major
            ? [(0, false), (7, false), (9, true), (5, false), (0, false), (5, false), (7, false), (0, false)]
            : [(0, true), (5, true), (7, false), (0, true), (0, true), (8, false), (7, false), (0, true)]
    }

    public func render(sampleRate: Double = 48_000) -> StereoSignal {
        let beat = 60 / tempo, count = Int((16 * beat * sampleRate).rounded())
        var mix = Mixer(sampleRate: sampleRate, count: count, seed: seed)
        let tone = Self.wavetable(brightness: brightness), round = Self.wavetable(brightness: 0.25)

        for (i, chord) in progression.enumerated() {
            let start = Double(2 * i) * beat, root = key.tonic + chord.0
            let notes = [0, chord.1 ? 3 : 4, 7].enumerated().map { 60 + root % 12 + $1 + ($0 < inversion ? 12 : 0) }
            for (voice, note) in notes.enumerated() {
                mix.add(tone, note: note, at: start, length: 1.9 * beat, level: 0.11, decay: 1.2 * beat,
                        pan: [-0.5, 0, 0.5][voice])
            }
            // The bass also plays the tonic of the whole piece harder, as a player would.
            for half in 0..<4 {
                mix.add(round, note: 36 + root % 12, at: start + Double(half) * beat / 2, length: 0.45 * beat,
                        level: chord.0 == 0 ? 0.26 : 0.2, decay: 0.4 * beat, pan: 0)
            }
        }

        // One bar in sixteenths: K kick, S snare, h hi-hat.
        let pattern: [Character]
        switch rhythm {
        case .fourOnTheFloor: pattern = Array("K.h.B.h.K.h.B.h.")
        case .halfTime: pattern = Array("K.h.h.h.S.h.h.h.")
        case .breakbeat: pattern = Array("K.h.S.hKh.K.S.h.")
        }
        for bar in 0..<4 {
            for (step, symbol) in pattern.enumerated() {
                let time = (Double(4 * bar) + Double(step) / 4) * beat
                if symbol == "K" || symbol == "B" { mix.addKick(at: time) }
                if symbol == "S" || symbol == "B" { mix.addNoise(at: time, level: 0.22, decay: 0.07, isBright: false) }
                if symbol == "h" { mix.addNoise(at: time, level: 0.1, decay: 0.02, isBright: true) }
            }
        }
        return mix.finish(peak: 0.5 + 0.2 * Float(seed % 3) / 2)
    }

    /// One cycle with eight harmonics.
    private static func wavetable(brightness: Double) -> [Float] {
        (0..<Mixer.tableSize).map { i -> Float in
            let angle = 2 * Double.pi * Double(i) / Double(Mixer.tableSize)
            var sum = 0.0
            for harmonic in 1...8 { sum += pow(brightness, Double(harmonic - 1)) * sin(Double(harmonic) * angle) }
            return Float(sum)
        }
    }
}

/// Adds sounds to a loop. Whatever rings past the end wraps around to the start.
private struct Mixer {
    static let tableSize = 2048

    let sampleRate: Double
    private var left: [Float]
    private var right: [Float]
    private var randomState: UInt64

    init(sampleRate: Double, count: Int, seed: UInt64) {
        self.sampleRate = sampleRate
        left = [Float](repeating: 0, count: count)
        right = left
        randomState = seed
    }

    mutating func add(_ table: [Float], note: Int, at time: Double, length: Double, level: Float, decay: Double, pan: Float) {
        let step = Groove.frequency(ofNote: note) / sampleRate * Double(Self.tableSize)
        let start = Int(time * sampleRate), samples = Int(length * sampleRate)
        let falloff = Float(exp(-1 / (decay * sampleRate))), ramp = Float(0.004 * sampleRate)
        var position = 0.0, envelope = level
        for i in 0..<samples {
            let index = Int(position), fraction = Float(position - Double(index))
            let a = table[index], b = table[(index + 1) % Self.tableSize]
            let fade = min(1, Float(i) / ramp, Float(samples - i) / ramp)
            let value = (a + (b - a) * fraction) * envelope * fade
            mix(value * (1 - pan), value * (1 + pan), at: start + i)
            envelope *= falloff
            position += step
            if position >= Double(Self.tableSize) { position -= Double(Self.tableSize) }
        }
    }

    /// A sine that falls from 150 Hz to 48 Hz.
    mutating func addKick(at time: Double) {
        let start = Int(time * sampleRate)
        var phase = 0.0
        for i in 0..<Int(0.25 * sampleRate) {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * (48 + 102 * exp(-t / 0.03)) / sampleRate
            let value = Float(0.6 * exp(-t / 0.08) * min(1, (0.25 - t) / 0.02) * sin(phase))
            mix(value, value, at: start + i)
        }
    }

    mutating func addNoise(at time: Double, level: Float, decay: Double, isBright: Bool) {
        let start = Int(time * sampleRate), falloff = Float(exp(-1 / (decay * sampleRate)))
        var envelope = level, previous: Float = 0
        for i in 0..<Int(6 * decay * sampleRate) {
            let noise = nextNoise()
            let value = envelope * (isBright ? 0.5 * (noise - previous) : 0.5 * (noise + previous))
            previous = noise
            envelope *= falloff
            mix(value, value, at: start + i)
        }
    }

    func finish(peak: Float) -> StereoSignal {
        let largest = max(left.lazy.map(abs).max() ?? 0, right.lazy.map(abs).max() ?? 0)
        let gain = largest > 0 ? peak / largest : 0
        return StereoSignal(sampleRate: sampleRate, left: left.map { $0 * gain }, right: right.map { $0 * gain })
    }

    private mutating func mix(_ l: Float, _ r: Float, at index: Int) {
        let i = index % left.count
        left[i] += l
        right[i] += r
    }

    /// SplitMix64, scaled to -1...1.
    private mutating func nextNoise() -> Float {
        randomState &+= 0x9E37_79B9_7F4A_7C15
        var z = randomState
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Float(Int32(truncatingIfNeeded: (z ^ (z >> 31)) >> 32)) / 2_147_483_648
    }
}
