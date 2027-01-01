import AVFoundation
import SonicLensCore

struct AudioError: Error, CustomStringConvertible {
    let description: String
}

/// Delivers the samples that have arrived since the last call.
protocol SampleSource: AnyObject {
    var sampleRate: Double { get }
    func pull() -> (left: [Float], right: [Float])
}

/// Plays a loop against the clock, without needing an audio device.
final class LoopSource: SampleSource {
    private let signal: StereoSignal
    private var position = 0
    private var last = ContinuousClock.now
    private var remainder = 0.0

    init(_ signal: StereoSignal) { self.signal = signal }

    var sampleRate: Double { signal.sampleRate }

    func pull() -> (left: [Float], right: [Float]) {
        let now = ContinuousClock.now, elapsed = (now - last) / .seconds(1)
        last = now
        // After a pause in the background, continue instead of catching up.
        let due = min(elapsed, 0.25) * sampleRate + remainder, count = Int(due)
        remainder = due - Double(count)
        let indices = (0..<count).map { (position + $0) % signal.count }
        position = (position + count) % signal.count
        return (indices.map { signal.left[$0] }, indices.map { signal.right[$0] })
    }
}

/// The default input device. Stops when released.
final class MicrophoneSource: SampleSource, @unchecked Sendable {
    let sampleRate: Double
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var left: [Float] = []
    private var right: [Float] = []

    init() throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        let input = engine.inputNode, format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError(description: "No audio input is available.") }
        sampleRate = format.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in self?.append(buffer) }
        try engine.start()
    }

    deinit {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    static func requestAccess() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }

    func pull() -> (left: [Float], right: [Float]) {
        lock.withLock {
            defer { (left, right) = ([], []) }
            return (left, right)
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength), second = buffer.format.channelCount > 1 ? 1 : 0
        lock.withLock {
            left += UnsafeBufferPointer(start: channels[0], count: count)
            right += UnsafeBufferPointer(start: channels[second], count: count)
        }
    }
}

/// Plays a loop through the default output device. Stops when released.
final class LoopPlayer {
    private let engine = AVAudioEngine()

    init(_ signal: StereoSignal) throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        guard let format = AVAudioFormat(standardFormatWithSampleRate: signal.sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(signal.count)),
              let channels = buffer.floatChannelData else { throw AudioError(description: "Cannot create an audio buffer.") }
        buffer.frameLength = buffer.frameCapacity
        channels[0].update(from: signal.left, count: signal.count)
        channels[1].update(from: signal.right, count: signal.count)
        guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw AudioError(description: "No audio output is available.")
        }
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
    }

    deinit { engine.stop() }
}
