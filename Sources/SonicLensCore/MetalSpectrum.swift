#if canImport(Metal)
import Foundation
import Metal
import SonicLensShaders

public struct MetalError: Error, CustomStringConvertible {
    public let description: String
}

/// Where the compiled kernels come from.
public enum ShaderLibrary: Sendable {
    /// Compile the bundled MSL source on this device.
    case source
    /// Load a `.metallib` built by Scripts/build-metallib.sh.
    case metallib(URL)
    /// Use the app's own default library, compiled by Xcode from the same source.
    case bundle(Bundle)
}

// Layouts shared with AudioDSP.metal.

private struct FrameParameters {
    var size: UInt32
    var stageCount: UInt32
    var frameCount: UInt32
    var hop: UInt32
}

private struct SpectrumParameters {
    var size: UInt32
    var binCount: UInt32
    var bandCount = UInt32(SpectrumPlan.bandCount)
    var melCount = UInt32(SpectrumPlan.melCount)
    var powerScale: Float
    var powerFloor = SpectrumPlan.powerFloor
}

private struct WaterfallParameters {
    var frame: SIMD4<UInt32>
    var history: SIMD4<UInt32>
    var range: SIMD4<Float>
}

/// Runs the SonicLens kernels on a Metal device.
public final class MetalSpectrum: SpectrumEngine, @unchecked Sendable {
    private enum Kernel: String, CaseIterable {
        case window = "hann_window_complex"
        case stage = "fft_radix2_stage"
        case spectrum = "spectrum_mag_db_and_mel"
        case color = "spectrogram_waterfall_color"
    }

    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let pipelines: [Kernel: MTLComputePipelineState]

    public init(device: MTLDevice? = nil, library: ShaderLibrary = .source) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else { throw MetalError(description: "No Metal device") }
        guard let queue = device.makeCommandQueue() else { throw MetalError(description: "Cannot create a command queue") }
        let compiled = try Self.load(library, device: device)
        var pipelines: [Kernel: MTLComputePipelineState] = [:]
        for kernel in Kernel.allCases {
            guard let function = compiled.makeFunction(name: kernel.rawValue) else {
                throw MetalError(description: "The library has no kernel named \(kernel.rawValue)")
            }
            pipelines[kernel] = try device.makeComputePipelineState(function: function)
        }
        self.device = device
        self.queue = queue
        self.pipelines = pipelines
    }

    private static func load(_ library: ShaderLibrary, device: MTLDevice) throws -> MTLLibrary {
        switch library {
        case .source:
            let options = MTLCompileOptions()
            options.languageVersion = .version3_0
            // Fast math may reorder and approximate, which breaks parity with the CPU reference.
            options.fastMathEnabled = false
            return try device.makeLibrary(source: ShaderSource.text(), options: options)
        case .metallib(let url):
            return try device.makeLibrary(URL: url)
        case .bundle(let bundle):
            return try device.makeDefaultLibrary(bundle: bundle)
        }
    }

    // MARK: Spectrum

    public func analyze(_ samples: [Float], hop: Int, plan: SpectrumPlan) throws -> SpectrumFrames {
        let count = plan.frameCount(samples: samples.count, hop: hop), bins = plan.binCount
        guard count > 0 else { return SpectrumFrames(count: 0, binCount: bins, decibels: [], bands: []) }
        let levels = try buffer(of: Float.self, count: count * bins)
        let bands = try buffer(of: Float.self, count: count * SpectrumPlan.bandCount)
        let filters = [try buffer(plan.rowStart), try buffer(plan.filterBins), try buffer(plan.filterWeights)]
        try run { commands in
            let spectra = try encodeTransform(samples, hop: hop, plan: plan, stages: plan.fft.stageCount, in: commands)
            let width = bins + SpectrumPlan.bandCount
            try dispatch(.spectrum, width: width, height: count, in: commands) { encoder in
                encoder.setBuffer(spectra, offset: 0, index: 0)
                for (i, filter) in filters.enumerated() { encoder.setBuffer(filter, offset: 0, index: 1 + i) }
                encoder.setBuffer(levels, offset: 0, index: 4)
                encoder.setBuffer(bands, offset: 0, index: 5)
                encoder.setValue(SpectrumParameters(size: UInt32(plan.fft.size), binCount: UInt32(bins),
                                                    powerScale: plan.powerScale), index: 6)
                encoder.setValue(UInt32(count), index: 7)
            }
        }
        return SpectrumFrames(count: count, binCount: bins, decibels: levels.read(count: count * bins),
                              bands: bands.read(count: count * SpectrumPlan.bandCount))
    }

    /// The complex values after windowing and the first `stages` butterfly stages.
    func transform(_ samples: [Float], hop: Int, plan: SpectrumPlan, stages: Int) throws -> [SIMD2<Float>] {
        let count = plan.frameCount(samples: samples.count, hop: hop)
        guard count > 0 else { return [] }
        var spectra: MTLBuffer?
        try run { spectra = try encodeTransform(samples, hop: hop, plan: plan, stages: stages, in: $0) }
        return spectra!.read(count: count * plan.fft.size)
    }

    private func encodeTransform(_ samples: [Float], hop: Int, plan: SpectrumPlan, stages: Int,
                                 in commands: MTLCommandBuffer) throws -> MTLBuffer {
        let size = plan.fft.size, count = plan.frameCount(samples: samples.count, hop: hop)
        let values = try buffer(of: SIMD2<Float>.self, count: count * size)
        let input = try buffer(samples), window = try buffer(plan.window), twiddles = try buffer(plan.fft.twiddles)
        let parameters = FrameParameters(size: UInt32(size), stageCount: UInt32(plan.fft.stageCount),
                                         frameCount: UInt32(count), hop: UInt32(hop))
        try dispatch(.window, width: size, height: count, in: commands) { encoder in
            encoder.setBuffer(input, offset: 0, index: 0)
            encoder.setBuffer(window, offset: 0, index: 1)
            encoder.setBuffer(values, offset: 0, index: 2)
            encoder.setValue(parameters, index: 3)
        }
        for stage in 0..<stages {
            try dispatch(.stage, width: size / 2, height: count, in: commands) { encoder in
                encoder.setBuffer(values, offset: 0, index: 0)
                encoder.setBuffer(twiddles, offset: 0, index: 1)
                encoder.setValue(parameters, index: 2)
                encoder.setValue(UInt32(stage), index: 3)
            }
        }
        return values
    }

    // MARK: Spectrogram

    public func makeHistoryTexture() throws -> MTLTexture {
        try texture(.r32Float, width: DisplayAxis.bandCount, height: SpectrumHistory.rowCount, usage: .shaderRead)
    }

    /// Copies the newest `rows` rows of the history. The GPU must not be reading the texture.
    public func upload(_ history: SpectrumHistory, newest rows: Int, to texture: MTLTexture) {
        let bands = DisplayAxis.bandCount, all = SpectrumHistory.rowCount
        history.levels.withUnsafeBytes { levels in
            for age in 0..<min(rows, all) {
                let row = (history.newestRow + all - age) % all, stride = bands * MemoryLayout<Float>.stride
                texture.replace(region: MTLRegionMake2D(0, row, bands, 1), mipmapLevel: 0,
                                withBytes: levels.baseAddress! + row * stride, bytesPerRow: stride)
            }
        }
    }

    /// Draws the history in sRGB values over all of `output`, which needs `.shaderWrite` usage.
    public func encodeWaterfall(_ history: MTLTexture, newestRow: Int, style: WaterfallStyle, to output: MTLTexture,
                                in commands: MTLCommandBuffer) throws {
        let stops = style.gradient.stops.map { SIMD4($0, 1) }
        let parameters = WaterfallParameters(
            frame: SIMD4(UInt32(output.width), UInt32(output.height), style.view == .spectrogram ? 0 : 1, UInt32(stops.count)),
            history: SIMD4(UInt32(DisplayAxis.bandCount), UInt32(SpectrumHistory.rowCount), UInt32(newestRow),
                           UInt32(WaterfallStyle.ridgeCount)),
            range: SIMD4(style.floor, style.inverseRange, style.highlightGain, 0))
        try dispatch(.color, width: output.width, height: output.height, in: commands) { encoder in
            encoder.setTexture(history, index: 0)
            encoder.setTexture(output, index: 1)
            stops.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
            encoder.setValue(parameters, index: 1)
        }
    }

    /// Draws the history and waits for the pixels, top row first.
    public func renderWaterfall(_ history: SpectrumHistory, style: WaterfallStyle, width: Int, height: Int) throws -> [SIMD4<Float>] {
        let source = try makeHistoryTexture()
        upload(history, newest: SpectrumHistory.rowCount, to: source)
        let output = try texture(.rgba32Float, width: width, height: height, usage: .shaderWrite)
        try run { try encodeWaterfall(source, newestRow: history.newestRow, style: style, to: output, in: $0) }
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        pixels.withUnsafeMutableBytes {
            output.getBytes($0.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return pixels
    }

    // MARK: Helpers

    private func dispatch(_ kernel: Kernel, width: Int, height: Int, in commands: MTLCommandBuffer,
                          _ bind: (MTLComputeCommandEncoder) -> Void) throws {
        guard let encoder = commands.makeComputeCommandEncoder() else {
            throw MetalError(description: "Cannot create a compute encoder")
        }
        encoder.setComputePipelineState(pipelines[kernel]!)
        bind(encoder)
        // Whole threadgroups work on every GPU family; the kernels ignore threads outside the grid.
        let group = kernel == .color ? MTLSize(width: 8, height: 8, depth: 1) : MTLSize(width: 64, height: 1, depth: 1)
        encoder.dispatchThreadgroups(MTLSize(width: (width + group.width - 1) / group.width,
                                             height: (height + group.height - 1) / group.height, depth: 1),
                                     threadsPerThreadgroup: group)
        encoder.endEncoding()
    }

    private func run(_ body: (MTLCommandBuffer) throws -> Void) throws {
        guard let commands = queue.makeCommandBuffer() else { throw MetalError(description: "Cannot create a command buffer") }
        try body(commands)
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else {
            throw MetalError(description: commands.error?.localizedDescription ?? "The command buffer did not complete")
        }
    }

    private func buffer<Element>(of type: Element.Type, count: Int) throws -> MTLBuffer {
        let length = count * MemoryLayout<Element>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalError(description: "Cannot allocate \(length) bytes")
        }
        return buffer
    }

    private func buffer<Element>(_ elements: [Element]) throws -> MTLBuffer {
        let buffer = try buffer(of: Element.self, count: elements.count)
        elements.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return buffer
    }

    private func texture(_ format: MTLPixelFormat, width: Int, height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw MetalError(description: "Cannot create a \(width)x\(height) texture")
        }
        return texture
    }
}

private extension MTLBuffer {
    func read<Element>(count: Int) -> [Element] {
        Array(UnsafeBufferPointer(start: contents().bindMemory(to: Element.self, capacity: count), count: count))
    }
}

private extension MTLComputeCommandEncoder {
    func setValue<Value>(_ value: Value, index: Int) {
        withUnsafeBytes(of: value) { setBytes($0.baseAddress!, length: $0.count, index: index) }
    }
}
#endif
