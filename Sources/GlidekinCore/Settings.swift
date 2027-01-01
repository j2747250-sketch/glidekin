import Foundation

public struct ProviderConfig: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case openAIResponses, anthropic, chatCompletions }
    public enum Images: String, Codable, Sendable, CaseIterable { case always, whenNeeded, never }
    public var kind: Kind
    public var baseURL: String
    public var model: String
    public var effort: String            // sent only when non-empty
    public var images: Images
    public init(kind: Kind, baseURL: String, model: String, effort: String = "", images: Images = .always) {
        self.kind = kind; self.baseURL = baseURL; self.model = model; self.effort = effort; self.images = images
    }
    public static let presets: [(name: String, config: ProviderConfig)] = [
        ("OpenAI GPT-6.1 Terra", .init(kind: .openAIResponses, baseURL: "https://api.openai.com/v1", model: "gpt-6.1-terra", effort: "none")),
        ("Anthropic Claude Haiku 5.5", .init(kind: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-haiku-5-5", effort: "low")),
        ("OpenRouter", .init(kind: .chatCompletions, baseURL: "https://openrouter.ai/api/v1", model: "openai/gpt-6.1-terra")),
        ("Ollama (local)", .init(kind: .chatCompletions, baseURL: "http://localhost:11434/v1", model: "", images: .whenNeeded)),
        ("LM Studio (local)", .init(kind: .chatCompletions, baseURL: "http://localhost:1234/v1", model: "", images: .whenNeeded)),
        ("Other (Chat Completions API, text only)", .init(kind: .chatCompletions, baseURL: "https://", model: "", images: .never)),
    ]
    public var isLocal: Bool { ["localhost", "127.0.0.1", "::1"].contains(URL(string: baseURL)?.host ?? "") }

    public func validate() throws {
        guard let u = URL(string: baseURL), u.host?.isEmpty == false else { throw ModelError.config("The provider address isn't a valid URL.") }
        // Never put an API key or a picture of the screen on an unencrypted connection.
        guard u.scheme == "https" || (u.scheme == "http" && isLocal) else { throw ModelError.config("The provider address must use https, unless it is on this Mac.") }
        guard !model.isEmpty else { throw ModelError.config("Choose a model in Settings.") }
    }
}

public enum SpeechKind: String, Codable, Sendable, CaseIterable { case parakeet, apple, openAI }
public enum Pace: String, Codable, Sendable, CaseIterable {
    case fast, natural, deliberate
    public var factor: Double { self == .fast ? 0.55 : self == .natural ? 1 : 2 }
}

public struct Config: Codable, Equatable, Sendable {
    public var provider = ProviderConfig.presets[0].config
    public var speech = SpeechKind.parakeet
    public var speechModel = "gpt-live-transcribe"
    public var language = "en-IN"
    public var allowAppleCloudSpeech = false
    public var pace = Pace.fast
    public var speakReplies = false
    public var speculativeStart = true
    public var voiceCanConfirm = true
    public var safety = SafetyPolicy.Level.standard
    public var blockedApps = SafetyPolicy.defaultBlocked
    public var resumeAfterIdle = 0.0            // seconds; 0 = wait for you
    public var preferAccessibilityPress = true
    public init() {}

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    /// Overlay saved keys on today's defaults, so adding a setting never wipes the old ones.
    public static func decode(_ d: Data) -> Config {
        guard var base = (try? JSONSerialization.jsonObject(with: Config().encoded())) as? [String: Any],
              let saved = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return Config() }
        for (k, v) in saved where base[k] != nil { base[k] = v }
        guard let merged = try? JSONSerialization.data(withJSONObject: base) else { return Config() }
        return (try? JSONDecoder().decode(Config.self, from: merged)) ?? Config()
    }
}
