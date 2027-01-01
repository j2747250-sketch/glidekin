import AVFoundation
import Speech
import GlidekinCore

protocol SpeechEngine: AnyObject {
    func start() throws
    /// `voiced`: this very moment sounds like speech. `loud`: it did within the last second.
    func feed(_ b: AVAudioPCMBuffer, loud: Bool, voiced: Bool)
    /// False while spoken audio is still waiting to be turned into words.
    var caughtUp: Bool { get }
    /// The sentence is over; forget it and be ready for the next one without losing audio.
    func nextUtterance()
    func stop()
}
extension SpeechEngine { var caughtUp: Bool { true } }
struct SpeechProblem: Error, LocalizedError { var errorDescription: String?; init(_ s: String) { errorDescription = s } }

/// Microphone capture with continuous partial transcripts. Audio is streamed to the recogniser and dropped.
final class Voice: @unchecked Sendable {
    private let audio = AVAudioEngine()
    private var engine: SpeechEngine?
    private let q = DispatchQueue(label: "glidekin.voice", qos: .userInteractive)
    private var floorLevel: Float = 0.004, loudUntil = 0.0, voicedAt = 0.0, observer: NSObjectProtocol?, on = false
    var onPartial: @Sendable (String) -> Void = { _ in }
    var onLevel: @Sendable (Double) -> Void = { _ in }
    var onProblem: @Sendable (String) -> Void = { _ in }

    static func authorize(apple: Bool) async -> String? {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { return "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone." }
        if apple {
            let s = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            if s != .authorized { return "Speech Recognition is off. Turn it on in System Settings > Privacy & Security > Speech Recognition." }
        }
        return nil
    }

    func start(_ s: Config, key: String, vocabulary: [String]) throws {
        stop()
        try use(s, key: key, vocabulary: vocabulary)
        // Echo cancellation matters only when we talk back; it also changes how other apps sound.
        if audio.inputNode.isVoiceProcessingEnabled != s.speakReplies { try? audio.inputNode.setVoiceProcessingEnabled(s.speakReplies) }
        try tap()
        on = true
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: nil) { [weak self] _ in
            // Headphones plugged in or out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { guard let self, self.on else { return }
                do { try self.tap() } catch { self.onProblem("The microphone changed and couldn’t restart.") } }
        }
    }

    private func use(_ s: Config, key: String, vocabulary: [String]) throws {
        let heard: (String) -> Void = { [weak self] in self?.onPartial($0) }, trouble: (String) -> Void = { [weak self] in self?.onProblem($0) }
        let e: SpeechEngine
        switch s.speech {
        case .parakeet where ParakeetSupport.covers(s.language): e = ParakeetSupport.engine(s.language, onPartial: heard, onProblem: trouble)!
        case .openAI: e = try OpenAISpeech(key: key, model: s.speechModel, language: s.language, onPartial: heard, onProblem: trouble)
        default: e = try AppleSpeech(language: s.language, allowCloud: s.allowAppleCloudSpeech, vocabulary: vocabulary, onPartial: heard, onProblem: trouble)
        }
        try e.start()
        q.sync { engine = e }
    }

    /// Plays a recording through the same path as the microphone. Used by the automatic speech test.
    func play(_ url: URL, _ s: Config) throws -> Double {
        try use(s, key: "", vocabulary: [])
        let f = try AVAudioFile(forReading: url), rate = f.processingFormat.sampleRate
        Thread.detachNewThread { [self] in
            let t0 = ControlGate.now(); var sent = 0.0
            while let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1024), (try? f.read(into: b, frameCount: 1024)) != nil, b.frameLength > 0 {
                take(b); sent += Double(b.frameLength) / rate
                Thread.sleep(forTimeInterval: max(0, t0 + sent - ControlGate.now()))
            }
            while let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1024) {      // silence afterwards, like a quiet room
                b.frameLength = 1024; take(b); Thread.sleep(forTimeInterval: 1024 / rate)
            }
        }
        return Double(f.length) / rate
    }

    /// You are mid-word, or something you said is still being worked out.
    var stillTalking: Bool { q.sync { engine != nil && (ControlGate.now() - voicedAt < 0.25 || engine?.caughtUp == false) } }

    private func tap() throws {
        audio.stop(); audio.inputNode.removeTap(onBus: 0)
        let f = audio.inputNode.outputFormat(forBus: 0)
        guard f.sampleRate > 0, f.channelCount > 0 else { throw SpeechProblem("No microphone was found.") }
        audio.inputNode.installTap(onBus: 0, bufferSize: 1024, format: f) { [weak self] b, _ in self?.take(b) }
        audio.prepare(); try audio.start()
    }

    private func take(_ b: AVAudioPCMBuffer) {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        let rms = (sum / Float(b.frameLength)).squareRoot()
        q.async { [self] in
            // Follow the room's noise: drop quickly to a quieter floor, rise to a louder one slowly.
            floorLevel = rms < floorLevel ? floorLevel * 0.8 + rms * 0.2 : floorLevel * 0.998 + rms * 0.002
            let now = ControlGate.now()
            let voiced = rms > max(floorLevel * 2.6, 0.004)
            if voiced { loudUntil = now + 0.9; voicedAt = now }
            onLevel(Double(min(1, max(0, (rms - floorLevel) * 14))))
            engine?.feed(b, loud: now < loudUntil, voiced: voiced)
        }
    }
    func nextUtterance() { q.async { self.engine?.nextUtterance() } }
    func stop() {
        on = false
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        audio.inputNode.removeTap(onBus: 0); audio.stop()
        q.sync { engine?.stop(); engine = nil }
        onLevel(0)
    }
}

final class AppleSpeech: SpeechEngine, @unchecked Sendable {
    private let rec: SFSpeechRecognizer, onDevice: Bool, words: [String]
    private let onPartial: (String) -> Void, onProblem: (String) -> Void
    private var request: SFSpeechAudioBufferRecognitionRequest?, task: SFSpeechRecognitionTask?
    private var generation = 0, startedAt = 0.0, heardAt = 0.0, loudSince: Double?, failures: [Double] = [], hasText = false, deafRuns = 0, lastError = ""
    private let lock = NSRecursiveLock()

    init(language: String, allowCloud: Bool, vocabulary: [String], onPartial: @escaping (String) -> Void, onProblem: @escaping (String) -> Void) throws {
        var found = SFSpeechRecognizer(locale: Locale(identifier: language))
        if found?.supportsOnDeviceRecognition != true, !allowCloud {
            // The exact region may not be on this Mac. A sibling (en-US for en-IN) keeps audio local.
            let lang = language.prefix(2).lowercased(), prefer = [lang + "-US", lang + "-GB"]
            let kin = SFSpeechRecognizer.supportedLocales().filter { $0.identifier.lowercased().hasPrefix(lang) }
                .sorted { a, b in prefer.contains(a.identifier.replacingOccurrences(of: "_", with: "-")) && !prefer.contains(b.identifier.replacingOccurrences(of: "_", with: "-")) }
            found = kin.lazy.compactMap { SFSpeechRecognizer(locale: $0) }.first { $0.supportsOnDeviceRecognition } ?? found
        }
        guard let r = found else { throw SpeechProblem("Apple speech recognition doesn’t support \(language).") }
        guard r.supportsOnDeviceRecognition || allowCloud else {
            throw SpeechProblem("On-device recognition isn’t available for \(language). Add the language under System Settings > Keyboard > Dictation, or allow Apple’s servers in Glidekin’s Settings.")
        }
        rec = r; onDevice = r.supportsOnDeviceRecognition; words = Array(vocabulary.prefix(100)); self.onPartial = onPartial; self.onProblem = onProblem
    }
    func start() throws { begin() }

    private func begin() {
        lock.lock(); defer { lock.unlock() }
        generation += 1; let g = generation
        request?.endAudio(); task?.cancel()
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true; r.requiresOnDeviceRecognition = onDevice; r.contextualStrings = words; r.addsPunctuation = false
        request = r; startedAt = ControlGate.now(); heardAt = startedAt; loudSince = nil; hasText = false
        task = rec.recognitionTask(with: r) { [weak self] res, err in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard g == self.generation else { return }              // late words from the previous sentence
            if let t = res?.bestTranscription.formattedString, !t.isEmpty { self.heardAt = ControlGate.now(); self.hasText = true; self.deafRuns = 0; self.loudSince = nil; self.onPartial(t) }
            if let err { self.lastError = err.localizedDescription }
            if err != nil || res?.isFinal == true { self.ended(failed: err != nil) }
        }
    }
    private func ended(failed: Bool) {
        let now = ControlGate.now()
        // "No speech detected" ends a task routinely. Only a burst of quick failures is a real problem.
        if failed, now - startedAt < 1 { failures = failures.filter { now - $0 < 15 } + [now] }
        if failures.count >= 6 { generation += 1; failures = []; onProblem("Speech recognition keeps failing. Check that Dictation is set up, or switch the speech provider in Settings."); return }
        let g = generation
        DispatchQueue.global().asyncAfter(deadline: .now() + (failures.isEmpty ? 0 : 0.4)) { [weak self] in
            guard let self else { return }; self.lock.lock(); let same = g == self.generation; self.lock.unlock(); if same { self.begin() } }
    }
    func feed(_ b: AVAudioPCMBuffer, loud: Bool, voiced: Bool) {
        lock.lock(); request?.append(b)
        let now = ControlGate.now()
        // Watchdog against "stuck listening": you are clearly talking but no words are arriving.
        if loud { loudSince = loudSince ?? now } else { loudSince = nil }
        let deaf = loudSince.map { now - max($0, heardAt) > 5 } ?? false
        let old = now - startedAt > 50 && !hasText && !loud
        if deaf { deafRuns += 1 }
        let hopeless = deafRuns >= 2, why = lastError
        lock.unlock()
        // Hearing you but producing nothing is a fault to report, not a state to sit in.
        if hopeless { stop(); onProblem("I can hear you, but Apple’s speech recognition isn’t returning any words." + (why.isEmpty ? "" : " It says: \(why)") + " Choose Parakeet under Settings > Voice.") }
        else if deaf || old { begin() }
    }
    func nextUtterance() { begin() }
    func stop() { lock.lock(); generation += 1; request?.endAudio(); task?.cancel(); request = nil; task = nil; lock.unlock() }
}

/// OpenAI streaming transcription. Sends audio only while someone is speaking, plus a short lead-in.
final class OpenAISpeech: SpeechEngine, @unchecked Sendable {
    private let key: String, model: String, language: String
    private let onPartial: (String) -> Void, onProblem: (String) -> Void
    private let session = URLSession(configuration: .ephemeral)
    private var ws: URLSessionWebSocketTask?, text: [String: String] = [:], order: [String] = [], closed: Set<String> = []
    private var lead: [Data] = [], sending = false, dirty = false, tries = 0, alive = false
    private var conv: AVAudioConverter?, inFormat: AVAudioFormat?
    private let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    private let lock = NSRecursiveLock()

    init(key: String, model: String, language: String, onPartial: @escaping (String) -> Void, onProblem: @escaping (String) -> Void) throws {
        guard !key.isEmpty else { throw SpeechProblem("Add your OpenAI key in Settings to use OpenAI speech.") }
        self.key = key; self.model = model; self.language = String(language.prefix(2)); self.onPartial = onPartial; self.onProblem = onProblem
    }
    func start() throws { alive = true; connect() }

    private func connect() {
        lock.lock(); defer { lock.unlock() }
        guard alive else { return }
        var r = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let w = session.webSocketTask(with: r); ws = w; w.resume()
        let format: [String: Any] = ["type": "audio/pcm", "rate": 24000]
        let transcription: [String: Any] = ["model": model, "languages": [language], "delay": "low"]
        let input: [String: Any] = ["format": format, "transcription": transcription, "turn_detection": NSNull()]
        let audio: [String: Any] = ["input": input]
        let config: [String: Any] = ["type": "transcription", "audio": audio]
        send(["type": "session.update", "session": config])
        listen(w)
    }
    private func listen(_ w: URLSessionWebSocketTask) {
        w.receive { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let m):
                if case .string(let s) = m, let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] { self.handle(o) }
                self.listen(w)
            case .failure:
                self.lock.lock(); defer { self.lock.unlock() }
                guard self.alive, self.ws === w else { return }
                self.tries += 1
                if self.tries > 5 { self.alive = false; self.onProblem("Lost the connection to OpenAI speech. Check the key and your internet."); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + min(4, 0.3 * pow(2, Double(self.tries)))) { self.connect() }
            }
        }
    }
    private func handle(_ o: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        let id = o["item_id"] as? String ?? ""
        switch o["type"] as? String {
        case "session.updated": tries = 0
        case "conversation.item.input_audio_transcription.delta":
            guard !closed.contains(id) else { return }
            if text[id] == nil { order.append(id) }
            text[id, default: ""] += o["delta"] as? String ?? ""; publish()
        case "conversation.item.input_audio_transcription.completed":
            guard !closed.contains(id) else { return }
            if text[id] == nil { order.append(id) }
            text[id] = o["transcript"] as? String ?? text[id]; publish()
        case "error": onProblem("OpenAI speech: " + (((o["error"] as? [String: Any])?["message"] as? String) ?? "unknown error"))
        default: break
        }
    }
    private func publish() { let t = order.compactMap { text[$0] }.joined(separator: " ").trimmingCharacters(in: .whitespaces); if !t.isEmpty { onPartial(t) } }

    private func send(_ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        ws?.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
    }
    private func pcm(_ b: AVAudioPCMBuffer) -> Data? {
        if inFormat != b.format { inFormat = b.format; conv = AVAudioConverter(from: b.format, to: out) }
        guard let conv, let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * 24_000 / b.format.sampleRate) + 32) else { return nil }
        var used = false, err: NSError?
        conv.convert(to: o, error: &err) { _, s in if used { s.pointee = .noDataNow; return nil }; used = true; s.pointee = .haveData; return b }
        guard err == nil, o.frameLength > 0, let p = o.int16ChannelData?[0] else { return nil }
        return Data(bytes: p, count: Int(o.frameLength) * 2)
    }
    func feed(_ b: AVAudioPCMBuffer, loud: Bool, voiced: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let d = pcm(b) else { return }
        if loud {
            if !sending { sending = true; for x in lead { append(x) }; lead = [] }
            append(d)
        } else {
            if sending { sending = false; if dirty { dirty = false; send(["type": "input_audio_buffer.commit"]) } }
            lead.append(d); if lead.count > 16 { lead.removeFirst() }
        }
    }
    private func append(_ d: Data) { dirty = true; send(["type": "input_audio_buffer.append", "audio": d.base64EncodedString()]) }
    func nextUtterance() {
        lock.lock(); defer { lock.unlock() }
        closed.formUnion(order); text = [:]; order = []
        if dirty { dirty = false; send(["type": "input_audio_buffer.commit"]) }
    }
    func stop() { lock.lock(); alive = false; ws?.cancel(with: .normalClosure, reason: nil); ws = nil; lock.unlock(); session.invalidateAndCancel() }
}
