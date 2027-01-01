import SonicLensCore
import SwiftUI

struct StudioView: View {
    @Bindable var model: StudioModel
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    #endif

    private var isCompact: Bool {
        #if os(iOS)
        widthClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: 10) {
            header
            inputs
            if let message = model.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .accessibilityIdentifier("error")
            }
            if isCompact {
                ScrollView {
                    VStack(spacing: 10) {
                        visualizer.frame(height: 270)
                        LoudnessPanel(model: model)
                        StereoPanel(model: model).frame(height: 270)
                        analyzer.frame(height: 190)
                        similarity
                    }
                }
            } else {
                HStack(spacing: 10) {
                    VStack(spacing: 10) {
                        visualizer
                        analyzer.frame(height: 190)
                    }
                    ScrollView {
                        VStack(spacing: 10) {
                            LoudnessPanel(model: model)
                            StereoPanel(model: model).frame(height: 260)
                            similarity
                        }
                    }
                    .frame(width: 320)
                }
            }
        }
        .padding(12)
        .background(Color(red: 0.045, green: 0.05, blue: 0.065).ignoresSafeArea())
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("SonicLens").font(.title2.bold())
            Spacer()
            badge(model.music.map { $0.tempo.map { String(format: "%.1f BPM", $0.beatsPerMinute) } ?? "No pulse" } ?? "…",
                  label: "Tempo", identifier: "tempo")
            badge(model.music.map { $0.key?.key.description ?? "No key" } ?? "…", label: "Key", identifier: "key")
        }
    }

    private func badge(_ text: String, label: String, identifier: String) -> some View {
        Text(text)
            .font(.callout.monospacedDigit().weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.cyan.opacity(0.16), in: Capsule())
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(text)
            .accessibilityIdentifier(identifier)
    }

    private var inputs: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    inputButton("Live Mic", icon: "mic.fill", .microphone)
                    ForEach(SignalPreset.allCases) { preset in
                        inputButton(preset.title, icon: "waveform", .preset(preset))
                    }
                }
            }
            if model.input != .microphone {
                Toggle(isOn: $model.isListening) {
                    Image(systemName: model.isListening ? "speaker.wave.2.fill" : "speaker.slash.fill")
                }
                .toggleStyle(.button)
                .accessibilityLabel("Listen")
            }
            Button { model.restart() } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.bordered)
                .accessibilityLabel("Reset Meters")
        }
    }

    private func inputButton(_ title: String, icon: String, _ input: StudioModel.Input) -> some View {
        let isSelected = model.input == input
        return Button { model.select(input) } label: {
            Label(title, systemImage: icon)
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(isSelected ? AnyShapeStyle(.cyan.opacity(0.35)) : AnyShapeStyle(.white.opacity(0.07)), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var visualizer: some View {
        VStack(spacing: 8) {
            HStack {
                Picker("View", selection: $model.style.view) {
                    ForEach(WaterfallStyle.View.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Picker("Colors", selection: $model.style.gradient) {
                    ForEach(ColorGradient.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            .labelsHidden()
            WaterfallView(model: model).clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .panel()
    }

    private var analyzer: some View {
        AnalyzerCurve(model: model).panel()
    }

    private var similarity: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Similar Tracks").font(.headline)
                Spacer()
                Picker("Metric", selection: $model.metric) {
                    ForEach(SimilarityMetric.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
            }
            if let matches = model.matches {
                ForEach(Array(matches.enumerated()), id: \.element.index) { rank, match in
                    MatchRow(rank: rank + 1, match: match, metric: model.metric)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .panel()
    }
}

private struct MatchRow: View {
    let rank: Int
    let match: SimilarityMatch
    let metric: SimilarityMetric

    var body: some View {
        let track = Catalog.tracks[match.index], score = String(format: "%.3f", match.score(metric))
        HStack {
            Text("\(rank)").foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading) {
                Text(track.title).lineLimit(1)
                Text("\(track.groove.key.description), \(Int(track.groove.tempo)) BPM").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(score).monospacedDigit().foregroundStyle(.cyan)
        }
        .accessibilityElement()
        .accessibilityLabel(track.title)
        .accessibilityValue("\(metric.rawValue) \(score)")
        .accessibilityIdentifier("match-\(rank)")
    }
}

// The fast-changing panels are views of their own, so that a new reading redraws only them.

private struct LoudnessPanel: View {
    let model: StudioModel

    var body: some View {
        let reading = model.reading
        VStack(spacing: 10) {
            LevelMeter(title: "Momentary", unit: "LUFS", value: reading.momentary, identifier: "momentary", limit: 0)
            LevelMeter(title: "Short-Term", unit: "LUFS", value: reading.shortTerm, identifier: "short-term", limit: 0)
            LevelMeter(title: "Integrated", unit: "LUFS", value: reading.integrated, identifier: "integrated", limit: 0)
            LevelMeter(title: "True Peak", unit: "dBTP", value: reading.truePeak, identifier: "true-peak", limit: -1)
        }
        .panel()
    }
}

private struct StereoPanel: View {
    let model: StudioModel

    var body: some View {
        VStack(spacing: 8) {
            Vectorscope(model: model)
            CorrelationBar(correlation: model.reading.correlation)
        }
        .panel()
    }
}

private extension View {
    func panel() -> some View {
        padding(12)
            .frame(maxWidth: .infinity)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}
