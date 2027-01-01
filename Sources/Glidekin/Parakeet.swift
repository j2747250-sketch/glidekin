import AVFoundation
import GlidekinCore
#if canImport(FluidAudio) && arch(arm64)
import FluidAudio

/// Loads Parakeet once and keeps it warm. Models live in FluidAudio's shared folder, so one that another
/// app already downloaded there is reused.
actor ParakeetHub {
    static let shared = ParakeetHub()
    private var loaded: AsrManager?, loading: Task<AsrManager, Error>?

    static func installed(english: Bool) -> AsrModelVersion? {
        ([.ultra, .v3] + (english ? [.v2] : [])).first { AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: $0), version: $0) }
    }
    var isReady: Bool { loaded != nil }

    func load(english: Bool, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        if loaded != nil { return }
        if loading == nil {
            let version = Self.installed(english: english) ?? .ultra
            loading = Task {
                let models = try await AsrModels.downloadAndLoad(version: version) { progress($0.fractionCompleted) }
                let m = AsrManager(config: .init(), models: models)
                // The first run compiles the model for this Mac. Do it now, not on your first sentence.
                var s = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
                _ = try? await m.transcribe([Float](repeating: 0, count: 24_000), decoderState: &s)
                return m
            }
        }
        defer { loading = nil }
        loaded = try await loading!.value
    }

    func transcribe(_ samples: [Float], language: String) async throws -> String {
        guard let m = loaded else { throw SpeechProblem("The voice model isn’t loaded.") }
        var s = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
        return try await m.transcribe(samples, decoderState: &s, language: Language(rawValue: String(language.prefix(2)).lowercased())).text
    }
}

/// Re-reads the current sentence every quarter second while you talk. Parakeet is fast enough that this
/// behaves like streaming, with the accuracy of hearing the whole sentence.
final class ParakeetSpeech: SpeechEngine, @unchecked Sendable {
    static let languages: Set<String> = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
    private let language: String, onPartial: (String) -> Void, onProblem: (String) -> Void
    private let lock = NSLock()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var conv: AVAudioConverter?, inFormat: AVAudioFormat?
    private var samples: [Float] = [], spoken = 0, lastSpoken = 0, read = 0, generation = 0, busy = false, alive = false, failures = 0
    private let lead = 6_400, step = 4_000, tail = 3_200         // 0.4 s kept before speech, 0.25 s between reads, 0.2 s after

    init(language: String, onPartial: @escaping (String) -> Void, onProblem: @escaping (String) -> Void) { self.language = language; self.onPartial = onPartial; self.onProblem = onProblem }
    func start() throws { alive = true }

    func feed(_ b: AVAudioPCMBuffer, loud: Bool, voiced: Bool) {
        guard let s = resample(b) else { return }
        lock.lock(); defer { lock.unlock() }
        guard alive else { return }
        samples += s
        if voiced { spoken += s.count; lastSpoken = samples.count }
        if spoken == 0, samples.count > lead { samples.removeFirst(samples.count - lead) }      // silence: keep a short lead-in only
        // A click or cough that never became words: forget it.
        if spoken < 3_200, spoken > 0, samples.count - lastSpoken > 16_000 { clear() }
        if samples.count > 16_000 * 60 { samples.removeFirst(16_000 * 10); read = max(0, read - 160_000); lastSpoken = max(0, lastSpoken - 160_000) }
        pump()
    }
    /// True once every spoken moment has been read, so a half-heard sentence is never treated as finished.
    var caughtUp: Bool { lock.lock(); defer { lock.unlock() }; return !alive || spoken < 3_200 || (!busy && read >= lastSpoken) }

    private func clear() { samples = Array(samples.suffix(lead)); spoken = 0; lastSpoken = 0; read = 0 }

    private func pump() {        // lock held
        guard !busy, spoken >= 3_200, read < lastSpoken else { return }
        let ended = samples.count - lastSpoken >= tail
        guard ended || samples.count - read >= step else { return }
        busy = true; let g = generation, end = samples.count
        var clip = samples
        clip += [Float](repeating: 0, count: max(8_000, 24_000 - clip.count))      // very short clips lose words without padding
        Task.detached(priority: .userInitiated) { [self] in
            let r: Result<String, Error>
            do { r = .success(try await ParakeetHub.shared.transcribe(clip, language: language)) } catch { r = .failure(error) }
            self.finished(r, g, end)
        }
    }
    private func finished(_ r: Result<String, Error>, _ g: Int, _ end: Int) {
        lock.lock()
        busy = false
        guard g == generation, alive else { lock.unlock(); return }       // belongs to the sentence before
        read = end
        var say: String?, trouble: String?
        switch r {
        case .success(let t): failures = 0; if t.contains(where: { $0.isLetter || $0.isNumber }) { say = t }
        case .failure(let e): failures += 1; if failures == 3 { trouble = "Voice recognition failed: \(e.localizedDescription)" }
        }
        lock.unlock()
        if let say { onPartial(say) }
        if let trouble { onProblem(trouble) }
    }
    func nextUtterance() {
        lock.lock(); defer { lock.unlock() }
        generation += 1; clear()
    }
    func stop() { lock.lock(); alive = false; generation += 1; samples = []; spoken = 0; lock.unlock() }

    private func resample(_ b: AVAudioPCMBuffer) -> [Float]? {
        if inFormat != b.format { inFormat = b.format; conv = AVAudioConverter(from: b.format, to: format) }
        guard let conv, let o = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * 16_000 / b.format.sampleRate) + 32) else { return nil }
        var used = false, err: NSError?
        conv.convert(to: o, error: &err) { _, s in if used { s.pointee = .noDataNow; return nil }; used = true; s.pointee = .haveData; return b }
        guard err == nil, let p = o.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: p, count: Int(o.frameLength)))
    }
}
#endif

/// Whether and how Parakeet can be used here, so the rest of the app needs no conditional compilation.
enum ParakeetSupport {
    static func covers(_ language: String) -> Bool {
        #if canImport(FluidAudio) && arch(arm64)
        return ParakeetSpeech.languages.contains(String(language.prefix(2)).lowercased())
        #else
        return false
        #endif
    }
    static func isInstalled(_ language: String) -> Bool {
        #if canImport(FluidAudio) && arch(arm64)
        return ParakeetHub.installed(english: language.lowercased().hasPrefix("en")) != nil
        #else
        return false
        #endif
    }
    static func isReady() async -> Bool {
        #if canImport(FluidAudio) && arch(arm64)
        return await ParakeetHub.shared.isReady
        #else
        return false
        #endif
    }
    static func load(_ language: String, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        #if canImport(FluidAudio) && arch(arm64)
        try await ParakeetHub.shared.load(english: language.lowercased().hasPrefix("en"), progress: progress)
        #endif
    }
    static func engine(_ language: String, onPartial: @escaping (String) -> Void, onProblem: @escaping (String) -> Void) -> SpeechEngine? {
        #if canImport(FluidAudio) && arch(arm64)
        return ParakeetSpeech(language: language, onPartial: onPartial, onProblem: onProblem)
        #else
        return nil
        #endif
    }
}

/// `Glidekin --speech-test recording.wav report.txt` plays a file through the real voice path, in real time.
enum SpeechTest {
    static func run(_ args: [String]) -> Never {
        let out = Locked<[String]>([]), ear = Locked(Endpointer()), voice = Voice()
        @Sendable func note(_ s: String) { print(s); out.value += [s] }
        @Sendable func finish(_ code: Int32) -> Never { try? out.value.joined(separator: "\n").write(toFile: args[1], atomically: true, encoding: .utf8); exit(code) }
        var s = Config(); s.speech = .parakeet; s.language = "en-US"
        let config = s
        voice.onProblem = { note("PROBLEM \($0)"); finish(1) }
        voice.onPartial = { t in DispatchQueue.main.async { note("partial: \(t)"); _ = ear.value.update(t, at: ControlGate.now()) } }
        Task { @MainActor in
            do {
                let t0 = Date()
                try await ParakeetSupport.load(config.language); note(String(format: "model ready in %.1f s", Date().timeIntervalSince(t0)))
                let length = try voice.play(URL(fileURLWithPath: args[0]), config)
                let end = ControlGate.now() + length + 6
                while ControlGate.now() < end {
                    let last = ear.value.lastChange
                    if case .final(let t) = ear.value.tick(at: ControlGate.now(), stillTalking: voice.stillTalking, isCommand: { LocalIntents.match($0, snapshot: nil, isApp: { _ in false }) != nil }) {
                        note(String(format: "FINAL: %@  (%.0f ms after the last word appeared)", t, (ControlGate.now() - last) * 1000)); voice.nextUtterance()
                    }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                finish(0)
            } catch { note("FAILED \(error.localizedDescription)"); finish(1) }
        }
        RunLoop.main.run(); exit(1)
    }
}
