import Foundation

/// Decides when you have finished talking. Fixed silence timeouts feel either slow or rude;
/// this one waits less when the words already form a complete command and more when they trail off.
public struct Endpointer {
    public enum Signal: Equatable { case none, hold(String), speculate(String), final(String) }
    public struct Timing: Sendable {
        public var command = 0.30, sentence = 0.60, dangling = 1.30, speculate = 0.15
        public init() {}
    }
    public var timing = Timing()
    private var text = "", changedAt = 0.0, speculated = false, held = false
    public private(set) var lastChange = 0.0
    public init() {}

    static let danglers: Set<String> = ["and", "then", "the", "a", "an", "to", "in", "on", "of", "for", "with", "my", "please", "um", "uh",
                                        "or", "but", "into", "from", "at", "called", "saying", "that", "type", "open", "click", "aur", "phir"]
    /// Words that mean "stop what you are doing" when they come first.
    static let interjections = ["stop", "wait", "hold on", "no", "nope", "actually", "cancel", "not that", "pause", "ruko", "रुको"]

    public static func startsWithInterjection(_ s: String) -> Bool {
        let n = ScreenSnapshot.norm(s)
        return interjections.contains { n == $0 || n.hasPrefix($0 + " ") }
    }

    public mutating func reset() { text = ""; speculated = false; held = false }
    public var pending: String { text }

    /// New partial transcript. `.hold` fires at once so motion freezes before the sentence is over.
    public mutating func update(_ t: String, at now: Double) -> Signal {
        let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ScreenSnapshot.norm(t) != ScreenSnapshot.norm(text) else { text = t.isEmpty ? text : t; return .none }
        text = t; changedAt = now; lastChange = now; speculated = false
        if !held, Self.startsWithInterjection(t) { held = true; return .hold(t) }
        return .none
    }

    /// Call every ~30 ms. `isCommand` says the text already matches a local instant command.
    public mutating func tick(at now: Double, stillTalking: Bool = false, isCommand: (String) -> Bool) -> Signal {
        guard !text.isEmpty else { return .none }
        let quiet = now - changedAt
        // Never cut in mid-sentence; but steady noise must not hold a finished one hostage either.
        if stillTalking, quiet < 4 { return .none }
        let last = ScreenSnapshot.norm(text).split(separator: " ").last.map(String.init) ?? ""
        let command = isCommand(text)
        let need = command ? timing.command : Self.danglers.contains(last) ? timing.dangling : timing.sentence
        if quiet >= need { let t = text; reset(); return .final(t) }
        if !speculated, !command, quiet >= timing.speculate, !Self.danglers.contains(last), text.split(separator: " ").count >= 3 {
            speculated = true; return .speculate(text)
        }
        return .none
    }
}

public enum LocalIntent: Equatable, Sendable {
    case stop, pause, resume, yes, no, clearMarks
    case act(ParsedAction)
}

/// Commands that need no model. Whole-utterance matches only: "open Safari and Mail" or
/// "don't scroll" must fall through to the model, not half-match.
public enum LocalIntents {
    static let stop: Set<String> = ["stop", "stop it", "stop that", "stop now", "cancel", "cancel that", "abort", "quit it", "ruko", "ruk jao", "रुको"]
    static let pause: Set<String> = ["pause", "wait", "hold on", "hang on", "wait a second", "wait a moment"]
    static let resume: Set<String> = ["continue", "resume", "go on", "carry on", "keep going"]
    static let yes: Set<String> = ["yes", "yes do it", "confirm", "go ahead", "approve", "allow", "yes go ahead", "haan", "हाँ", "हां"]
    static let no: Set<String> = ["no", "don t", "do not", "deny", "no don t", "nahin", "nahi", "नहीं"]

    public static func match(_ raw: String, snapshot: ScreenSnapshot?, isApp: (String) -> Bool) -> LocalIntent? {
        var s = ScreenSnapshot.norm(raw)
        for p in ["please ", "okay ", "ok ", "hey "] where s.hasPrefix(p) { s.removeFirst(p.count) }
        if s.hasSuffix(" please") { s.removeLast(7) }
        if stop.contains(s) { return .stop }
        if pause.contains(s) { return .pause }
        if resume.contains(s) { return .resume }
        if yes.contains(s) { return .yes }
        if no.contains(s) { return .no }
        if ["clear", "clear drawings", "clear annotations", "clear the screen", "clear that"].contains(s) { return .clearMarks }

        func act(_ a: AgentAction, _ label: String = "") -> LocalIntent { .act(ParsedAction(a, label: label)) }
        switch s {
        case "scroll down", "scroll": return act(.scroll(dx: 0, dy: 500, at: nil))
        case "scroll up": return act(.scroll(dx: 0, dy: -500, at: nil))
        case "page down": return act(.key("pagedown"))
        case "page up": return act(.key("pageup"))
        case "copy", "copy that": return act(.key("cmd+c"))
        case "paste", "paste it": return act(.key("cmd+v"))
        case "undo", "undo that": return act(.key("cmd+z"))
        case "redo": return act(.key("cmd+shift+z"))
        case "select all": return act(.key("cmd+a"))
        case "press enter", "press return", "hit enter": return act(.key("return"))
        case "press escape": return act(.key("escape"))
        case "press tab": return act(.key("tab"))
        case "new tab": return act(.key("cmd+t"))
        default: break
        }
        for p in ["open ", "launch ", "switch to ", "go to "] where s.hasPrefix(p) {
            let n = String(s.dropFirst(p.count))
            if isApp(n) { return act(.open(n), n) }
        }
        for p in ["click on ", "click the ", "click ", "press the ", "press ", "tap "] where s.hasPrefix(p) {
            var n = String(s.dropFirst(p.count))
            if n.hasPrefix("the ") { n.removeFirst(4) }
            for tail in ["", " button", " link", " tab"] where n.hasSuffix(tail) {
                if let e = snapshot?.uniqueMatch(String(n.dropLast(tail.count))) {
                    return act(.click(.element(e.id), right: false, count: 1), e.label)
                }
            }
            return nil
        }
        return nil
    }
}
