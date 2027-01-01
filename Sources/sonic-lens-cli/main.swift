import Foundation
import SonicLensCore
#if canImport(Metal)
import Metal
#endif

let usage = """
    Usage:
      sonic-lens-cli verify [--require-gpu] [--metallib FILE]
          Check the loudness calibration and compare the Metal kernels with the CPU reference.
      sonic-lens-cli analyze [--preset \(SignalPreset.allCases.map(\.rawValue).joined(separator: "|"))]
          Print loudness, true peak, phase, tempo, key and the most similar catalog tracks.
    """

struct UsageError: Error, CustomStringConvertible {
    var description: String
}

func verify(_ arguments: [String]) throws -> Bool {
    var requiresGPU = false, metallib: String?
    var rest = arguments[...]
    while let argument = rest.popFirst() {
        switch argument {
        case "--require-gpu": requiresGPU = true
        case "--metallib":
            guard let path = rest.popFirst() else { throw UsageError(description: "--metallib needs a value") }
            metallib = path
        default: throw UsageError(description: "unknown argument '\(argument)'")
        }
    }

    var results = CalibrationCheck.run(), hasGPU = false
    #if canImport(Metal)
    if let device = MTLCreateSystemDefaultDevice() {
        hasGPU = true
        print("Device: \(device.name) (\(device.familySummary))")
        print("Kernels: \(metallib ?? "MSL compiled at run time")\n")
        let library = metallib.map { ShaderLibrary.metallib(URL(fileURLWithPath: $0)) } ?? .source
        results += try ParityCheck.run(MetalSpectrum(device: device, library: library))
    }
    #endif
    for result in results {
        print("\(result.passed ? "PASS" : "FAIL")  \(result.name): \(result.detail)")
    }
    let failures = results.filter { !$0.passed }.count
    print(failures == 0 ? "\nAll \(results.count) checks passed." : "\n\(failures) of \(results.count) checks failed.")
    if !hasGPU { print("No Metal device: the kernels were not checked.") }
    return failures == 0 && (hasGPU || !requiresGPU)
}

func analyze(_ arguments: [String]) throws {
    var preset = SignalPreset.synthwave
    var rest = arguments[...]
    while let argument = rest.popFirst() {
        guard argument == "--preset" else { throw UsageError(description: "unknown argument '\(argument)'") }
        guard let name = rest.popFirst(), let named = SignalPreset(rawValue: name) else {
            throw UsageError(description: "--preset needs one of the names below")
        }
        preset = named
    }

    let signal = preset.render(), analysis = try TrackAnalysis(signal), music = analysis.music
    func number(_ value: Double, _ unit: String) -> String { String(format: "%.2f \(unit)", value) }
    print("""
        \(preset.title), \(number(signal.duration, "s")) at \(Int(signal.sampleRate)) Hz

        Integrated loudness   \(number(analysis.integratedLoudness, "LUFS"))
        Short-term maximum    \(number(analysis.maximumShortTerm, "LUFS"))
        Momentary maximum     \(number(analysis.maximumMomentary, "LUFS"))
        True peak             \(number(analysis.truePeak, "dBTP"))
        Phase correlation     \(analysis.correlation.map { String(format: "%+.3f", $0) } ?? "none, a channel is silent")
        Tempo                 \(music.tempo.map { number($0.beatsPerMinute, "BPM") } ?? "no clear pulse")
        Key                   \(music.key.map { "\($0.key) (r = \(String(format: "%.2f", $0.correlation)))" } ?? "no clear key")

        Most similar catalog tracks, by CSLS
        """)
    for (rank, match) in try Catalog().index.search(music.embedding, by: .csls, limit: 3).enumerated() {
        let track = Catalog.tracks[match.index]
        print("  \(rank + 1). \(track.title), \(track.groove.key), \(Int(track.groove.tempo)) BPM: "
            + String(format: "CSLS %+.3f, cosine %.3f", match.csls, match.cosine))
    }
}

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case "verify": exit(try verify(Array(arguments.dropFirst())) ? 0 : 1)
    case "analyze": try analyze(Array(arguments.dropFirst()))
    case "help", "--help", "-h": print(usage)
    case let other: throw UsageError(description: other.map { "unknown command '\($0)'" } ?? "no command given")
    }
} catch let error as UsageError {
    FileHandle.standardError.write(Data("error: \(error)\n\n\(usage)\n".utf8))
    exit(2)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
