# SonicLens

A real-time audio analyzer for macOS 14 and iOS 17, in Swift and Metal Shading Language 3.0: spectrogram and 3D waterfall, BS.1770 loudness, true peak, stereo phase, tempo, key, and search for similar tracks. The package has a library, a command-line tool and a SwiftUI app.

[![CI](https://github.com/yassinsolim/sonic-lens-apple/actions/workflows/ci.yml/badge.svg)](https://github.com/yassinsolim/sonic-lens-apple/actions/workflows/ci.yml)

<img src="docs/mac.png" width="660" alt="The app on macOS"> <img src="docs/iphone.png" width="202" alt="The app on iPhone">

Screenshots from the CI runner: a virtual Mac and the iPhone simulator.

<img src="docs/waterfall.png" width="660" alt="3D waterfall of the synthwave loop: spectra as ridges, the newest in front">

The 3D waterfall of the synthwave loop, drawn by the CPU reference, whose pixels are identical to the GPU's.

## What it measures

- **Spectrum:** radix-2 FFT with Hann or Blackman-Harris windows, in dBFS, plus 40 log-mel bands and 12 pitch classes.
- **Loudness:** momentary, short-term and integrated LUFS after ITU-R BS.1770-4, with both gates, at any sample rate.
- **True peak:** 4x oversampling, in dBTP.
- **Stereo:** vectorscope and phase correlation from -1 (out of phase) to +1 (mono).
- **Tempo and key:** autocorrelation of the spectral flux, and the Krumhansl-Schmuckler profiles.
- **Similarity:** cosine similarity and CSLS over an embedding of chroma, mel cepstrum, spectral centroid and flux. CSLS lowers the rank of tracks that resemble everything.

Nothing needs an audio file. Five test signals and a catalog of 16 tracks are synthesised in code, and the app can listen to the microphone.

## App

```sh
brew install xcodegen
xcodegen generate
open SonicLens.xcodeproj
```

Choose `SonicLensApp_macOS` or `SonicLensApp_iOS`. Running on a device needs your own signing team. Test signals are silent until you turn on the speaker button.

## Command line

```sh
swift build -c release
.build/release/sonic-lens-cli analyze --preset synthwave
.build/release/sonic-lens-cli verify --require-gpu
```

Presets are `synthwave`, `calibration`, `pad`, `antiphase` and `chirp`. On Linux the package builds without Metal.

```
Synthwave, 120 BPM, 8.00 s at 48000 Hz

Integrated loudness   -19.63 LUFS
Short-term maximum    -19.42 LUFS
Momentary maximum     -17.43 LUFS
True peak             -6.02 dBTP
Phase correlation     +0.922
Tempo                 120.00 BPM
Key                   C Major (r = 0.95)

Most similar catalog tracks, by CSLS
  1. Neon Highway, C Major, 120 BPM: CSLS +0.045, cosine 0.999
  2. Neon Highway (Night Mix), C Major, 120 BPM: CSLS +0.024, cosine 0.989
  3. Signal Fire (Ember Mix), A Minor, 128 BPM: CSLS -0.027, cosine 0.964
```

## Library

```swift
import SonicLensCore

let signal = StereoSignal(sampleRate: 48_000, left: left, right: right)
let analysis = try TrackAnalysis(signal, engine: MetalSpectrum())
print(analysis.integratedLoudness, analysis.truePeak, analysis.music.key?.key.description ?? "no key")
```

`CPUSpectrum` is the same engine without a GPU. For a stream, feed `LiveAnalyzer`, as `StudioModel.swift` does.

## Calibration

BS.1770 adds up the channels, so the same sine reads 3 dB more in stereo than in one channel:

| 1 kHz sine | One channel | Both channels |
|---|---|---|
| 0 dBFS | -3.01 LUFS | 0.00 LUFS |
| -18 dBFS | -21.01 LUFS | -18.00 LUFS |

`verify` and the tests require these readings within 0.1 LU at 44.1 and 48 kHz. The tests also compare the filter coefficients with the tables in the recommendation and check the gates with signals from EBU Tech 3341.

## Verification

`CPUSpectrum` and `WaterfallReference` repeat the four kernels on the CPU, operation by operation. `verify` and the tests compare the window, every FFT stage, the dB spectrum, the mel and chroma bands, and the colours of both views, and accept a difference below 0.0001. The FFT itself is checked against the definition of the Fourier transform and Parseval's theorem.

CI does this on the virtual Apple GPU of a GitHub `macos-15` runner, with kernels compiled at run time and with a precompiled `.metallib`. It also builds both apps and runs UI tests in the iOS simulator. That shows the results are correct, not how fast they are: **nothing here has been timed or run on a physical Mac or iPhone**, and the microphone, the speaker output and HDR highlights have not been tested.

## Limits

- Tempo and key are tested on synthesised loops only. Expect half or double tempo and relative keys on some real music.
- Tempo is between 60 and 200 BPM and assumed to be constant.
- The similarity catalog demonstrates the search. Its tracks are short synthetic loops.
- Loudness covers mono and stereo, not surround.

## License

MIT
