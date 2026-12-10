import Accelerate
import Foundation
import Observation

/// Speech written as it is heard. Silero VAD finds where speech begins and
/// ends; while someone speaks, what was said so far is written again as soon
/// as the engine is free (`partial`, a few times a second); at the pause, it
/// is written for good (a line). Speech going on without a pause is cut
/// (at its quietest) every few seconds: Parakeet drifts into English over
/// longer stretches of French. On FM and DAB recordings, a line comes 0.4 to
/// 0.9 s after the words, and fewer words are cut in two than with pieces of
/// a fixed length.
///
/// SenseVoice hears each line (the language, music) and writes Chinese,
/// Cantonese, Japanese and Korean; Parakeet writes the others.
@MainActor
@Observable
final class Transcript {
    struct Line: Identifiable {
        let id = UUID()
        var time: Date
        var text: String
        var language: String
        /// Music heard with it (SenseVoice).
        var music = false
    }

    typealias Engine = Recognizer.Model

    /// Written by SenseVoice; Parakeet writes the others (English better).
    static let asian: Set<String> = ["zh", "yue", "ja", "ko"]

    static func engine(for language: String) -> Engine {
        asian.contains(language) ? .senseVoice : .parakeet
    }

    enum State: Equatable {
        case off
        case downloading(Engine, Double)
        case loading(Engine)
        case listening
        case failed(String)
    }

    private(set) var state: State = .off
    private(set) var lines: [Line] = []
    /// What is being said, as far as it went.
    private(set) var partial = ""
    /// The language spoken: nil to detect it (then kept for the station).
    var language: String? = UserDefaults.standard.string(forKey: "transcript.language") {
        didSet {
            UserDefaults.standard.set(language, forKey: "transcript.language")
            detected = nil
            votes = []
            if isOn, let engine { Task { _ = await prepare(engine) } }
        }
    }
    /// The language detected (SenseVoice), when automatic: an Asian one,
    /// or "eu" for the others (Parakeet finds which by itself).
    private(set) var detected: String?
    /// SenseVoice's language for the last lines of speech (music left
    /// out): it hears French as English, but one piece in five as Japanese
    /// or Korean, and music as Chinese.
    @ObservationIgnored private var votes: [String] = []
    /// The language SenseVoice heard last in speech.
    @ObservationIgnored private var lastHeard = "eu"

    /// The engine writing, once the language is known.
    var engine: Engine? { (language ?? detected).map(Self.engine(for:)) }

    var isOn: Bool { state != .off }

    static let rate = 16_000.0

    /// Seconds of speech without a pause written as one line at most.
    static func cap(_ engine: Engine) -> Double { engine == .senseVoice ? 8 : 4 }

    /// Listening to what is played (while a session runs).
    @ObservationIgnored private var listener: Listener?
    /// Listeners whose session stopped, writing what they had heard.
    @ObservationIgnored private var finishing: [Listener] = []
    /// The models, downloaded and loaded: go on when the session stops.
    @ObservationIgnored private var loads: [Engine: Task<Bool, Never>] = [:]
    @ObservationIgnored private var ready: Set<Engine> = []
    @ObservationIgnored private var played: (@MainActor (Int) -> (samples: [Float], end: Int))?
    @ObservationIgnored private var clock: (@MainActor () -> Date)?

    /// What one session played (16 kHz), where speech is in it, and how far
    /// it was written.
    @MainActor
    private final class Listener {
        var task: Task<Void, Never>?
        let vad: VoiceActivity
        /// From what the player still has (30 s, since the station began).
        var mark = 0
        var decimator = Decimator()
        /// Samples kept, the first being `base` (counted from the first fed).
        var audio: [Float] = []
        var base = 0
        var fed: Int { base + audio.count }
        /// When the last sample fed was heard.
        var heard = Date()
        /// Written for good up to there.
        var done = 0
        /// Where the speech going on began.
        var speech: Int?
        /// Where the last partial ended.
        var partialEnd = 0
        /// The last line was cut short: the next one goes on with it.
        var cut = false
        /// The session stopped: what was fed is all.
        var last = false

        init() throws {
            vad = try VoiceActivity()
        }

        /// What was played since the last time.
        func pull(_ played: (Int) -> (samples: [Float], end: Int), _ clock: () -> Date) {
            let (samples, end) = played(mark)
            mark = end
            let new = decimator.run(samples)
            audio += new
            vad.accept(new)
            heard = clock()
            // 30 s at most, and nothing written for good and before speech.
            let keep = min(done, speech ?? done, fed - Int(30 * Transcript.rate))
            if keep > base {
                audio.removeFirst(min(keep - base, audio.count))
                base = keep
            }
        }

        func samples(_ range: Range<Int>) -> [Float] {
            let lo = max(range.lowerBound, base) - base, hi = min(range.upperBound, fed) - base
            return lo < hi ? Array(audio[lo..<hi]) : []
        }

        /// When a sample was heard.
        func time(_ index: Int) -> Date {
            heard.addingTimeInterval(-Double(fed - index) / Transcript.rate)
        }

        /// Where to cut speech going on from `start`: its quietest 200 ms
        /// in its last 2 s before `cap`.
        func quietest(from start: Int, cap: Double) -> Int {
            let frame = Int(Transcript.rate / 50) // 20 ms
            let lo = start + Int((cap - 2) * Transcript.rate), hi = start + Int(cap * Transcript.rate)
            let x = samples(lo..<hi)
            guard x.count >= frame else { return hi }
            var energies: [Float] = stride(from: 0, to: x.count - frame + 1, by: frame).map { i in
                var e: Float = 0
                x[i..<i + frame].withUnsafeBufferPointer { vDSP_measqv($0.baseAddress!, 1, &e, vDSP_Length(frame)) }
                return e
            }
            // Over ten frames.
            energies = energies.indices.map { i in energies[max(0, i - 5)..<min(energies.count, i + 5)].reduce(0, +) }
            let best = energies.indices.min { energies[$0] < energies[$1] } ?? energies.count - 1
            return lo + best * frame
        }
    }

    /// Listens to what is played: `played(mark)` gives the samples played
    /// since `mark` (48 kHz mono) and the new mark; `clock` the time heard.
    func start(played: @escaping @MainActor (Int) -> (samples: [Float], end: Int), clock: @escaping @MainActor () -> Date) {
        self.played = played
        self.clock = clock
        state = .loading(.senseVoice)
        run()
    }

    func stop() {
        starting?.cancel()
        starting = nil
        listener?.task?.cancel()
        listener = nil
        finishing.forEach { $0.task?.cancel() }
        finishing = []
        partial = ""
        state = .off
    }

    /// The session stopped (a recording's end): what was heard is written
    /// to the end; on again with the next session.
    func suspend() {
        guard let listener, let played, let clock else {
            // Still preparing: the next session starts it again.
            starting?.cancel()
            starting = nil
            return
        }
        listener.pull(played, clock)
        listener.vad.flush()
        listener.last = true
        finishing.append(listener)
        self.listener = nil
    }

    /// Another station, or the session started again: listened to from
    /// there (the lines stay).
    func reset() {
        detected = nil
        votes = []
        if isOn { run() }
    }

    func clear() { lines = [] }

    var text: String {
        let format = Date.FormatStyle(date: .omitted, time: .standard)
        return lines.map { "\($0.time.formatted(format))  \($0.text)" }.joined(separator: "\n")
    }

    /// A model, downloaded and loaded if it is not yet.
    private func prepare(_ engine: Engine) async -> Bool {
        if ready.contains(engine) { return true }
        let task = loads[engine] ?? Task { [weak self] in
            let report: @Sendable (Double) -> Void = { fraction in
                Task { @MainActor in
                    guard let self else { return }
                    switch self.state {
                    case .loading, .downloading:
                        self.state = fraction < 1 ? .downloading(engine, fraction) : .loading(engine)
                    default: break
                    }
                }
            }
            do {
                switch engine {
                case .senseVoice: try await Recognizer.senseVoice.load(progress: report)
                case .parakeet: try await Recognizer.parakeet.load(progress: report)
                case .vad: try await Recognizer.vad.load(progress: report)
                }
                self?.ready.insert(engine)
                return true
            } catch {
                self?.state = .failed("\(engine.name): \(error.localizedDescription)")
                self?.loads[engine] = nil
                return false
            }
        }
        loads[engine] = task
        if isOn, state == .listening { state = .loading(engine) }
        let done = await task.value
        if done, isOn, state != .listening, !state.isFailure { state = .listening }
        return done
    }

    private func run() {
        listener?.task?.cancel()
        partial = ""
        guard let played, let clock else { return }
        let task = Task { [weak self] in
            guard let self, await self.prepare(.vad), await self.prepare(.senseVoice), !Task.isCancelled else { return }
            if let engine = self.engine { _ = await self.prepare(engine) }
            let listener: Listener
            do {
                listener = try Listener()
            } catch {
                self.state = .failed("\(Engine.vad.name): \(error.localizedDescription)")
                return
            }
            guard !Task.isCancelled else { return }
            self.listener = listener
            listener.task = Task { await self.listen(listener, played, clock) }
            await listener.task?.value
            self.finishing.removeAll { $0 === listener }
        }
        // Until the listener is made, the task stands for it.
        listener = nil
        starting?.cancel()
        starting = task
    }

    @ObservationIgnored private var starting: Task<Void, Never>?

    private func listen(_ listener: Listener, _ played: @escaping @MainActor (Int) -> (samples: [Float], end: Int), _ clock: @escaping @MainActor () -> Date) async {
        while !Task.isCancelled {
            for segment in listener.vad.segments() {
                let range = max(segment.lowerBound, listener.done)..<segment.upperBound
                if Double(range.count) > 0.3 * Self.rate { await write(listener, range, pause: true) }
                listener.done = max(listener.done, segment.upperBound)
                if Task.isCancelled { return }
            }
            if listener.last {
                if self.listener == nil || self.listener === listener { partial = "" }
                return
            }
            if listener.vad.speaking {
                let start = listener.speech ?? max(listener.done, listener.fed - Int(0.6 * Self.rate))
                listener.speech = start
                let cap = Self.cap(engine ?? Self.engine(for: lastHeard))
                if Double(listener.fed - start) > cap * Self.rate {
                    // Speech going on: written for good up to its quietest moment.
                    let cut = listener.quietest(from: start, cap: cap)
                    await write(listener, start..<cut, pause: false)
                    listener.done = cut
                    listener.speech = cut
                } else if Double(listener.fed - listener.partialEnd) >= 0.3 * Self.rate {
                    listener.partialEnd = listener.fed
                    await sketch(listener.samples(start..<listener.fed))
                    if Task.isCancelled { return }
                    continue
                }
            } else {
                listener.speech = nil
                // Too short to be a line.
                partial = ""
            }
            try? await Task.sleep(for: .milliseconds(100))
            listener.pull(played, clock)
        }
    }

    /// What is being said, as far as it went: written by the engine of the
    /// language; until it is known, by SenseVoice if it hears an Asian one.
    private func sketch(_ audio: [Float]) async {
        do {
            var language = language ?? detected
            if language == nil {
                let heard = try await Recognizer.senseVoice.transcribe(audio)
                if Self.asian.contains(heard.language), !heard.music {
                    lastHeard = heard.language
                    if !Task.isCancelled { partial = heard.text }
                    return
                }
                language = "eu"
            }
            let text = try await Self.engine(for: language!) == .senseVoice
                ? Recognizer.senseVoice.transcribe(audio, language: language!).text
                : Recognizer.parakeet.transcribe(audio).text
            if !Task.isCancelled { partial = text }
        } catch {}
    }

    /// A line written for good. `pause`: it ends at a pause (else the next
    /// goes on with it).
    private func write(_ listener: Listener, _ range: Range<Int>, pause: Bool) async {
        let piece = listener.samples(range)
        guard piece.count > Int(0.3 * Self.rate), Self.level(piece) > -50 else { return }
        do {
            // SenseVoice hears every line: the language, when automatic,
            // and music.
            let chosen = language ?? detected
            let heard = try await Recognizer.senseVoice.transcribe(piece, language: chosen.flatMap { Self.asian.contains($0) ? $0 : nil } ?? "auto")
            guard !Task.isCancelled else { return }
            var language = chosen
            if !heard.music, !heard.language.isEmpty { lastHeard = heard.language }
            if language == nil {
                if !heard.music, Recognizer.senseVoiceLanguages.contains(heard.language) { votes.append(heard.language) }
                decide()
                // Until decided, Parakeet but for an Asian language heard.
                language = detected ?? (Self.asian.contains(heard.language) && !heard.music ? heard.language : "eu")
            }
            var text = heard.text
            if Self.engine(for: language ?? "eu") == .parakeet {
                guard await prepare(.parakeet), !Task.isCancelled else { return }
                text = try await Recognizer.parakeet.transcribe(piece).text
                guard !Task.isCancelled else { return }
            }
            let goesOn = listener.cut
            listener.cut = !pause
            partial = ""
            // Nothing but punctuation (SenseVoice on silence: 。).
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            // Cut short, it goes on with the last line, unless that ended a
            // sentence.
            if goesOn, var previous = lines.last, !(previous.text.last.map { ".?!…。？！".contains($0) } ?? true) {
                let space = Self.asian.contains(previous.language) ? "" : " "
                previous.text += space + text
                previous.music = previous.music || heard.music
                lines[lines.count - 1] = previous
            } else {
                lines.append(Line(time: listener.time(range.lowerBound), text: text, language: language ?? "", music: heard.music))
            }
        } catch {
            if !Task.isCancelled { state = .failed(error.localizedDescription) }
        }
    }

    /// The language, when four of the last five lines of speech agree on
    /// an Asian one, or on none.
    private func decide() {
        guard detected == nil, votes.count >= 5 else { return }
        let asian = votes.suffix(5).filter(Self.asian.contains)
        if asian.count >= 4 {
            detected = Dictionary(grouping: asian) { $0 }.max { $0.value.count < $1.value.count }?.key
        } else if asian.count <= 1 {
            detected = "eu"
        }
    }

    /// dBFS (RMS).
    private static func level(_ x: [Float]) -> Float {
        var rms: Float = 0
        vDSP_rmsqv(x, 1, &rms, vDSP_Length(x.count))
        return 20 * log10(max(rms, 1e-9))
    }
}

extension Transcript.State {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}

/// 48 kHz to 16 kHz: low-pass (7 kHz, 63 taps, Hamming), one sample in three.
struct Decimator {
    static let taps: [Float] = {
        let n = 63, m = Double(n - 1) / 2, fc = 7_000.0 / 48_000
        var h = (0..<n).map { i -> Double in
            let t = Double(i) - m
            let sinc = t == 0 ? 2 * fc : sin(2 * .pi * fc * t) / (.pi * t)
            return sinc * (0.54 - 0.46 * cos(2 * .pi * Double(i) / Double(n - 1)))
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        return h.map(Float.init)
    }()

    private var carry: [Float] = []

    mutating func run(_ x: [Float]) -> [Float] {
        let input = carry + x
        let n = Self.taps.count
        guard input.count >= n else {
            carry = input
            return []
        }
        let count = (input.count - n) / 3 + 1
        var out = [Float](repeating: 0, count: count)
        vDSP_desamp(input, 3, Self.taps, &out, vDSP_Length(count), vDSP_Length(n))
        carry = Array(input[(count * 3)...])
        return out
    }
}
