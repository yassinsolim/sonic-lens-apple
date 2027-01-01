// SonicLens: windowing, FFT, spectrum and spectrogram kernels.
//
// Every kernel has a counterpart in SonicLensCore (CPUSpectrum, Waterfall.swift) with the same
// operations in the same order, and the parity checks compare the two. So this file is compiled without
// fast math and without fused multiply-adds, and takes windows, twiddle factors, filters and gradients
// from tables made on the CPU. Only log10 may round differently.

#include <metal_stdlib>

#pragma METAL fp contract(off)

using namespace metal;

// MARK: Shared layouts (MetalSpectrum.swift)

struct FrameParameters {
    uint size;        // FFT size, a power of two.
    uint stageCount;  // log2(size)
    uint frameCount;
    uint hop;
};

struct SpectrumParameters {
    uint size;
    uint binCount;
    uint bandCount;  // Mel bands, then chroma bands.
    uint melCount;
    float powerScale;
    float powerFloor;
};

struct WaterfallParameters {
    uint4 frame;   // Width, height, view (0 spectrogram, 1 waterfall), number of gradient stops.
    uint4 history; // Bands, rows, newest row, rows in the 3D view.
    float4 range;  // Floor in dB, 1 / (ceiling - floor), highlight gain.
};

// MARK: FFT

/// Windows the real samples of every frame and stores them as complex numbers in bit-reversed order.
kernel void hann_window_complex(device const float *samples [[buffer(0)]],
                                device const float *window [[buffer(1)]],
                                device float2 *output [[buffer(2)]],
                                constant FrameParameters &p [[buffer(3)]],
                                uint2 id [[thread_position_in_grid]]) {
    if (id.x >= p.size || id.y >= p.frameCount) return;
    uint reversed = reverse_bits(id.x) >> (32 - p.stageCount);
    output[id.y * p.size + reversed] = float2(samples[id.y * p.hop + id.x] * window[id.x], 0.0f);
}

/// One butterfly of one radix-2 stage, in place.
kernel void fft_radix2_stage(device float2 *values [[buffer(0)]],
                             device const float2 *twiddles [[buffer(1)]],
                             constant FrameParameters &p [[buffer(2)]],
                             constant uint &stage [[buffer(3)]],
                             uint2 id [[thread_position_in_grid]]) {
    if (id.x >= p.size / 2 || id.y >= p.frameCount) return;
    uint half_ = 1u << stage;
    uint k = id.x & (half_ - 1);
    uint upper = id.y * p.size + ((id.x >> stage) << (stage + 1)) + k;
    float2 w = twiddles[k << (p.stageCount - 1 - stage)];
    float2 a = values[upper], b = values[upper + half_];
    float2 t = float2(w.x * b.x - w.y * b.y, w.x * b.y + w.y * b.x);
    values[upper] = a + t;
    values[upper + half_] = a - t;
}

// MARK: Spectrum

static float power_of_bin(device const float2 *spectrum, uint bin, constant SpectrumParameters &p) {
    float2 x = spectrum[bin];
    // DC and the Nyquist bin have no mirror image.
    float scale = bin == 0 || bin == p.binCount - 1 ? p.powerScale * 0.25f : p.powerScale;
    return (x.x * x.x + x.y * x.y) * scale;
}

static float decibels(float power, constant SpectrumParameters &p) {
    return 10.0f * log10(max(power, p.powerFloor));
}

/// The first `binCount` threads of a row write bin levels in dBFS, the others log-mel levels and chroma powers.
kernel void spectrum_mag_db_and_mel(device const float2 *spectra [[buffer(0)]],
                                    device const uint *rowStart [[buffer(1)]],
                                    device const uint *filterBins [[buffer(2)]],
                                    device const float *filterWeights [[buffer(3)]],
                                    device float *levels [[buffer(4)]],
                                    device float *bands [[buffer(5)]],
                                    constant SpectrumParameters &p [[buffer(6)]],
                                    constant uint &frameCount [[buffer(7)]],
                                    uint2 id [[thread_position_in_grid]]) {
    if (id.x >= p.binCount + p.bandCount || id.y >= frameCount) return;
    device const float2 *spectrum = spectra + id.y * p.size;
    if (id.x < p.binCount) {
        levels[id.y * p.binCount + id.x] = decibels(power_of_bin(spectrum, id.x, p), p);
        return;
    }
    uint row = id.x - p.binCount;
    float sum = 0.0f;
    for (uint entry = rowStart[row]; entry < rowStart[row + 1]; ++entry) {
        sum += power_of_bin(spectrum, filterBins[entry], p) * filterWeights[entry];
    }
    bands[id.y * p.bandCount + row] = row < p.melCount ? decibels(sum, p) : sum;
}

// MARK: Spectrogram

/// Level between 0 and 1, interpolated between two bands. `age` counts rows back from the newest.
static float level_at(texture2d<float, access::read> history, float band, uint age, constant WaterfallParameters &p) {
    uint first = min(uint(band), p.history.x - 1), second = min(first + 1, p.history.x - 1);
    uint row = (p.history.z + p.history.y - age) % p.history.y;
    float a = history.read(uint2(first, row)).x, b = history.read(uint2(second, row)).x;
    float level = a + (b - a) * (band - float(first));
    return min(max((level - p.range.x) * p.range.y, 0.0f), 1.0f);
}

/// The gradient, with the top fifth of the range raised above SDR white by up to the highlight gain.
static float3 gradient(float level, constant float4 *stops, constant WaterfallParameters &p) {
    float position = level * float(p.frame.w - 1);
    uint i = min(uint(position), p.frame.w - 2);
    float3 a = stops[i].xyz, b = stops[i + 1].xyz;
    float3 color = a + (b - a) * (position - float(i));
    return color * (1.0f + p.range.z * (max(level - 0.8f, 0.0f) * 5.0f));
}

/// Time runs to the right, frequency upwards.
static float3 spectrogram(float2 uv, uint x, texture2d<float, access::read> history, constant float4 *stops,
                          constant WaterfallParameters &p) {
    uint age = (p.frame.x - 1 - x) * p.history.y / p.frame.x;
    return gradient(level_at(history, uv.y * float(p.history.x - 1), age, p), stops, p);
}

/// Spectra as ridges in perspective, the newest in front. Frequency runs to the right.
static float3 waterfall(float2 uv, texture2d<float, access::read> history, constant float4 *stops,
                        constant WaterfallParameters &p) {
    uint step = p.history.y / p.history.w;
    for (uint ridge = 0; ridge < p.history.w; ++ridge) {
        float depth = float(ridge) / float(p.history.w);
        float scale = 1.0f / (1.0f + 1.2f * depth);
        float base = 0.05f + 1.1f * (1.0f - scale);
        if (uv.y < base) break;
        float across = (uv.x - 0.5f) / (scale * 0.96f) + 0.5f;
        if (across < 0.0f || across > 1.0f) continue;
        float level = level_at(history, across * float(p.history.x - 1), ridge * step, p);
        float height = level * 0.36f * scale;
        float below = base + height - uv.y;
        if (below < 0.0f) continue;
        float light = below < 0.007f * scale ? 1.0f : 0.4f;
        return gradient(level, stops, p) * (light * (1.0f - 0.6f * depth));
    }
    return float3(0.008f, 0.010f, 0.016f);
}

kernel void spectrogram_waterfall_color(texture2d<float, access::read> history [[texture(0)]],
                                        texture2d<float, access::write> output [[texture(1)]],
                                        constant float4 *stops [[buffer(0)]],
                                        constant WaterfallParameters &p [[buffer(1)]],
                                        uint2 id [[thread_position_in_grid]]) {
    if (id.x >= p.frame.x || id.y >= p.frame.y) return;
    float2 uv = float2((float(id.x) + 0.5f) / float(p.frame.x),
                       (float(p.frame.y - 1 - id.y) + 0.5f) / float(p.frame.y));
    float3 color = p.frame.z == 0 ? spectrogram(uv, id.x, history, stops, p) : waterfall(uv, history, stops, p);
    output.write(float4(color, 1.0f), id);
}
