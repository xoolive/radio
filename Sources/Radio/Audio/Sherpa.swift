import CSherpaOnnx
import Foundation

/// A speech recognizer of sherpa-onnx (ONNX Runtime, on the CPU), its model
/// downloaded once into Application Support:
/// - SenseVoice-Small (int8, 228 MB): Chinese, Cantonese, Japanese, Korean
///   (and English); on FM talk in Mandarin, half the errors of Whisper
///   large-v3 turbo, a 4 s piece in 50 ms. It also tells the language, and
///   music (its BGM event).
/// - Parakeet TDT 0.6B v3 (NVIDIA, int8, 640 MB): 25 European languages,
///   Russian and Ukrainian among them, found by itself; on DAB news and talk
///   (French, English, Dutch) as good as Whisper turbo, five to ten times
///   faster, and nothing made up over music where Whisper wrote "Sous-titrage
///   ST' 501".
/// - Silero VAD (644 kB), not a recognizer: where speech begins and ends
///   (`VoiceActivity`).
actor Recognizer {
    enum Model {
        case senseVoice, parakeet, vad

        var name: String {
            switch self {
            case .senseVoice: "SenseVoice"
            case .parakeet: "Parakeet v3"
            case .vad: "Silero VAD"
            }
        }

        var folder: URL {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Radio/\(self == .senseVoice ? "SenseVoice" : self == .parakeet ? "Parakeet" : "VAD")")
        }

        var source: String {
            switch self {
            case .senseVoice: "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/"
            case .parakeet: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/"
            case .vad: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/"
            }
        }

        /// The largest last: the download's progress is its.
        var files: [String] {
            switch self {
            case .senseVoice: ["tokens.txt", "model.int8.onnx"]
            case .parakeet: ["tokens.txt", "decoder.int8.onnx", "joiner.int8.onnx", "encoder.int8.onnx"]
            case .vad: ["silero_vad.onnx"]
            }
        }
    }

    static let senseVoice = Recognizer(.senseVoice)
    static let parakeet = Recognizer(.parakeet)
    static let vad = Recognizer(.vad)
    /// The languages SenseVoice knows.
    static let senseVoiceLanguages: Set<String> = ["zh", "yue", "ja", "ko", "en"]

    let model: Model
    private var recognizer: OpaquePointer?
    /// SenseVoice's language, set when the recognizer is created.
    private var language: String?
    private var downloading: Task<Void, Error>?

    init(_ model: Model) {
        self.model = model
    }

    /// The model's files, downloaded if missing.
    func load(progress: @escaping @Sendable (Double) -> Void) async throws {
        let model = model
        if model.files.allSatisfy({ FileManager.default.fileExists(atPath: model.folder.appendingPathComponent($0).path) }) { return }
        if downloading == nil {
            downloading = Task {
                try FileManager.default.createDirectory(at: model.folder, withIntermediateDirectories: true)
                for (index, name) in model.files.enumerated() {
                    let target = model.folder.appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: target.path) { continue }
                    let last = index == model.files.count - 1
                    let observer = DownloadProgress { progress(last ? $0 : 0) }
                    let (temporary, response) = try await URLSession.shared.download(from: URL(string: model.source + name)!, delegate: observer)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw URLError(.badServerResponse, userInfo: [NSURLErrorFailingURLStringErrorKey: model.source + name])
                    }
                    try FileManager.default.moveItem(at: temporary, to: target)
                }
            }
        }
        do {
            try await downloading!.value
        } catch {
            downloading = nil
            throw error
        }
    }

    struct Result {
        var text: String
        /// The language SenseVoice heard (empty for Parakeet).
        var language: String
        /// Music heard (SenseVoice's BGM event): a song, or a voice over one.
        var music: Bool
    }

    /// 16 kHz mono. `language`: SenseVoice's ("auto" to detect it); not
    /// used by Parakeet.
    func transcribe(_ audio: [Float], language: String = "auto") throws -> Result {
        let recognizer = try self.recognizer(language: language)
        let stream = SherpaOnnxCreateOfflineStream(recognizer)
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        audio.withUnsafeBufferPointer { SherpaOnnxAcceptWaveformOffline(stream, 16_000, $0.baseAddress, Int32($0.count)) }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return Result(text: "", language: "", music: false) }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        func string(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }
        return Result(
            text: string(result.pointee.text).trimmingCharacters(in: .whitespacesAndNewlines),
            language: string(result.pointee.lang).trimmingCharacters(in: CharacterSet(charactersIn: "<|>")),
            music: string(result.pointee.event).contains("BGM")
        )
    }

    private func recognizer(language: String) throws -> OpaquePointer {
        if let recognizer, model == .parakeet || self.language == language { return recognizer }
        if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
        recognizer = nil
        let path = { self.model.folder.appendingPathComponent($0).path }
        var strings: [UnsafeMutablePointer<CChar>?] = []
        defer { strings.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar>? {
            strings.append(strdup(s))
            return UnsafePointer(strings.last!)
        }
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.tokens = c(path("tokens.txt"))
        config.model_config.provider = c("cpu")
        config.model_config.num_threads = 4
        config.decoding_method = c("greedy_search")
        switch model {
        case .senseVoice:
            config.model_config.sense_voice.model = c(path("model.int8.onnx"))
            config.model_config.sense_voice.language = c(language)
            config.model_config.sense_voice.use_itn = 1 // numbers as digits, punctuation
        case .vad:
            preconditionFailure("Silero VAD is not a recognizer")
        case .parakeet:
            config.model_config.transducer.encoder = c(path("encoder.int8.onnx"))
            config.model_config.transducer.decoder = c(path("decoder.int8.onnx"))
            config.model_config.transducer.joiner = c(path("joiner.int8.onnx"))
            config.model_config.model_type = c("nemo_transducer")
        }
        guard let created = SherpaOnnxCreateOfflineRecognizer(&config) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: model.folder.path])
        }
        recognizer = created
        self.language = language
        return created
    }
}

/// Where speech begins and ends (Silero VAD, 16 kHz): a segment once 0.3 s
/// of silence followed it. Its samples are counted from the first fed.
final class VoiceActivity {
    private let detector: OpaquePointer

    init() throws {
        let folder = Recognizer.Model.vad.folder
        let model = strdup(folder.appendingPathComponent("silero_vad.onnx").path), cpu = strdup("cpu")
        defer { free(model); free(cpu) }
        var config = SherpaOnnxVadModelConfig()
        config.silero_vad.model = UnsafePointer(model)
        config.silero_vad.threshold = 0.5
        config.silero_vad.min_silence_duration = 0.3
        config.silero_vad.min_speech_duration = 0.25
        config.silero_vad.window_size = 512
        // Not kept to (segments of 20 s and more, in news read at one go):
        // the transcript cuts long speech itself.
        config.silero_vad.max_speech_duration = 20
        config.sample_rate = 16_000
        config.num_threads = 1
        config.provider = UnsafePointer(cpu)
        guard let detector = SherpaOnnxCreateVoiceActivityDetector(&config, 60) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.path])
        }
        self.detector = detector
    }

    deinit { SherpaOnnxDestroyVoiceActivityDetector(detector) }

    func accept(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { SherpaOnnxVoiceActivityDetectorAcceptWaveform(detector, $0.baseAddress, Int32($0.count)) }
    }

    /// Someone speaking now.
    var speaking: Bool { SherpaOnnxVoiceActivityDetectorDetected(detector) != 0 }

    /// What was fed is the end: the speech going on ends there.
    func flush() { SherpaOnnxVoiceActivityDetectorFlush(detector) }

    /// The segments ended, as sample ranges.
    func segments() -> [Range<Int>] {
        var out: [Range<Int>] = []
        while SherpaOnnxVoiceActivityDetectorEmpty(detector) == 0 {
            if let segment = SherpaOnnxVoiceActivityDetectorFront(detector) {
                let start = Int(segment.pointee.start)
                out.append(start..<start + Int(segment.pointee.n))
                SherpaOnnxDestroySpeechSegment(segment)
            }
            SherpaOnnxVoiceActivityDetectorPop(detector)
        }
        return out
    }
}

/// A download's progress, 0–1.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in
            report(progress.fractionCompleted)
        }
    }
}
