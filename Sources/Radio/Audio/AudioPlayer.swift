import AVFoundation
import Foundation

/// Stereo audio at 48 kHz, pushed from the decoder's thread and pulled by
/// the sound output through a ring buffer (two seconds).
final class AudioPlayer: @unchecked Sendable {
    static let rate = 48_000.0
    private let capacity = 48_000 * 2 * 2
    private var ring: [Float]
    private var readIndex = 0
    private var count = 0
    private var primed = false
    private let lock = NSLock()
    /// What was played last (mono), for Shazam and the transcript.
    private let historyCapacity = 48_000 * 30
    private var history: [Float]
    private var historyIndex = 0
    private var historyCount = 0
    /// Samples played since the start, flushes included: where the
    /// transcript is in what was played.
    private var historyTotal = 0
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?

    /// Seconds buffered before playing, at the start and after running dry:
    /// DAB+ comes in bursts (a superframe, 120 ms of audio at a time).
    var prime: Double {
        get { lock.withLock { _prime } }
        set { lock.withLock { _prime = newValue } }
    }
    private var _prime = 0.1

    init() {
        ring = [Float](repeating: 0, count: capacity)
        history = [Float](repeating: 0, count: historyCapacity)
    }

    /// The last seconds played (mono, 48 kHz), oldest first.
    func recent(seconds: Double) -> [Float] {
        lock.withLock {
            let n = min(historyCount, Int(seconds * Self.rate))
            let start = (historyIndex - n + historyCapacity) % historyCapacity
            return (0..<n).map { history[(start + $0) % historyCapacity] }
        }
    }

    /// What was played after a sample (counted as `historyTotal`), at most
    /// what the history keeps, since the last flush; and where it ends.
    func played(after mark: Int) -> (samples: [Float], end: Int) {
        lock.withLock {
            let n = min(historyCount, max(historyTotal - mark, 0))
            let start = (historyIndex - n + historyCapacity) % historyCapacity
            return ((0..<n).map { history[(start + $0) % historyCapacity] }, historyTotal)
        }
    }

    /// Seconds played since the last flush (at most the history's length).
    var played: Double {
        lock.withLock { Double(historyCount) / Self.rate }
    }

    /// The buffer's fill, 0–1: live sources follow it to stay in step.
    var fill: Double {
        lock.withLock { Double(count) / Double(capacity) }
    }

    func start() throws {
        guard node == nil else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2)!
        let node = AVAudioSourceNode(format: format) { [unowned self] _, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            let left = list[0].mData!.assumingMemoryBound(to: Float.self)
            let right = list[1].mData!.assumingMemoryBound(to: Float.self)
            self.lock.withLock {
                if !self.primed, Double(self.count) >= self._prime * Self.rate * 2 { self.primed = true }
                for k in 0..<Int(frames) {
                    if self.primed, self.count >= 2 {
                        left[k] = self.ring[self.readIndex]
                        right[k] = self.ring[(self.readIndex + 1) % self.capacity]
                        self.readIndex = (self.readIndex + 2) % self.capacity
                        self.count -= 2
                        self.history[self.historyIndex] = (left[k] + right[k]) / 2
                        self.historyIndex = (self.historyIndex + 1) % self.historyCapacity
                        self.historyCount = min(self.historyCount + 1, self.historyCapacity)
                        self.historyTotal += 1
                    } else {
                        self.primed = false
                        left[k] = 0
                        right[k] = 0
                    }
                }
            }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        self.node = node
    }

    func stop() {
        engine.stop()
        if let node { engine.detach(node) }
        node = nil
        flush()
    }

    /// Drops what is buffered (another station).
    func flush() {
        lock.withLock {
            count = 0
            readIndex = 0
            primed = false
            historyCount = 0
        }
    }

    /// Interleaved left/right. When full, the oldest samples go.
    func push(_ samples: [Float]) {
        lock.withLock {
            for s in samples {
                if count == capacity {
                    readIndex = (readIndex + 1) % capacity
                    count -= 1
                }
                ring[(readIndex + count) % capacity] = s
                count += 1
            }
        }
    }
}

/// The decoded audio written to a file: WAV (32-bit float) or AAC in an
/// MPEG-4 file (.m4a, 192 kb/s).
final class AudioRecorder: @unchecked Sendable {
    enum Kind: String { case wav, aac }

    let url: URL
    private let file: AVAudioFile
    private let format = AVAudioFormat(standardFormatWithSampleRate: AudioPlayer.rate, channels: 2)!
    private let lock = NSLock()

    init(_ kind: Kind, in directory: URL, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent(name + (kind == .wav ? ".wav" : ".m4a"))
        let settings: [String: Any] = kind == .wav
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioPlayer.rate, AVNumberOfChannelsKey: 2,
               AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
            : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: AudioPlayer.rate, AVNumberOfChannelsKey: 2,
               AVEncoderBitRateKey: 192_000]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Interleaved left/right.
    func write(_ samples: [Float]) {
        let frames = samples.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let left = buffer.floatChannelData![0], right = buffer.floatChannelData![1]
        for k in 0..<frames {
            left[k] = samples[2 * k]
            right[k] = samples[2 * k + 1]
        }
        lock.withLock { try? file.write(from: buffer) }
    }
}
