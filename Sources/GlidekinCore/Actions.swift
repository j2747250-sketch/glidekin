import Foundation

public enum Target: Equatable, Sendable {
    case element(String)
    case point(x: Double, y: Double, display: Int?)
}

public enum MarkKind: String, Sendable { case point, box, arrow }

public enum AgentAction: Equatable, Sendable {
    case click(Target, right: Bool, count: Int)
    case type(String, into: Target?, replace: Bool = false)
    case key(String)
    case scroll(dx: Double, dy: Double, at: Target?)
    case drag(from: Target, to: Target)
    case open(String)
    case wait(ms: Int)
    case mark(MarkKind, Target, text: String)
    case clearMarks
    case say(String)
    case plan([String])
    case step(Int)
    case look(display: Int?)
    case ask(String)
    case done(String)
    case fail(String)
    case ignore

    /// Changes the machine, as opposed to talking or drawing.
    public var isPhysical: Bool {
        switch self { case .click, .type, .key, .scroll, .drag, .open: return true; default: return false }
    }
    /// After this, a coordinate read from the older screenshot can no longer be trusted.
    public var movesPixels: Bool {
        switch self { case .click, .key, .scroll, .drag, .open: return true; default: return false }
    }
    public var target: Target? {
        switch self {
        case .click(let t, _, _), .mark(_, let t, _): return t
        case .type(_, let t, _), .scroll(_, _, let t): return t
        case .drag(let f, _): return f
        default: return nil
        }
    }
}

public struct ParsedAction: Equatable, Sendable {
    public var action: AgentAction
    public var label: String       // what the model believes it is touching
    public var risky: Bool         // the model may raise risk; it can never lower it
    public init(_ action: AgentAction, label: String = "", risky: Bool = false) {
        self.action = action; self.label = label; self.risky = risky
    }

    public var summary: String {
        func t(_ x: Target) -> String {
            if !label.isEmpty { return "“\(label)”" }
            if case .element(let id) = x { return id }
            return "a spot on screen"
        }
        switch action {
        case .click(let x, let r, let n): return (r ? "Right-click " : n == 2 ? "Double-click " : n == 3 ? "Triple-click " : "Click ") + t(x)
        case .type(let s, _, _): return "Type “\(s.prefix(60))\(s.count > 60 ? "…" : "")”"
        case .key(let k): return "Press \(k)"
        case .scroll(let dx, let dy, _): return abs(dy) >= abs(dx) ? (dy > 0 ? "Scroll down" : "Scroll up") : (dx > 0 ? "Scroll right" : "Scroll left")
        case .drag: return "Drag \(label)"
        case .open(let s): return "Open \(s.prefix(80))"
        case .wait: return "Wait"
        case .mark(_, _, let s): return "Point out \(s)"
        case .clearMarks: return "Clear drawings"
        case .say(let s), .ask(let s), .done(let s), .fail(let s): return s
        case .plan: return "Plan"
        case .step(let n): return "Step \(n)"
        case .look: return "Look again"
        case .ignore: return "Ignore"
        }
    }
}

public struct ActionError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ d: String) { description = d }
}

/// Pulls complete JSON objects out of a token stream the instant their closing brace arrives,
/// without waiting for a newline, the next token, or the end of the reply.
public struct ObjectStream {
    private var buf = "", depth = 0, inString = false, escaped = false
    public init() {}
    public mutating func feed(_ chunk: String) -> [String] {
        var out: [String] = []
        for c in chunk.unicodeScalars {
            if depth == 0 {
                if c == "{" { depth = 1; buf = "{"; inString = false; escaped = false }
                continue     // prose, code fences and commas between objects are skipped
            }
            buf.unicodeScalars.append(c)
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true
            } else if c == "{" { depth += 1
            } else if c == "}" { depth -= 1; if depth == 0 { out.append(buf); buf = "" } }
        }
        return out
    }
    public var hasPartial: Bool { depth > 0 }
}

public enum ActionParser {
    public static func parse(_ json: String) throws -> ParsedAction {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let verb = (o["do"] as? String)?.lowercased() else { throw ActionError("not a valid action object") }
        func num(_ k: String) -> Double? {
            if let s = o[k] as? String { return Double(s) }
            guard let v = (o[k] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
            return v
        }
        func str(_ k: String) -> String { (o[k] as? String) ?? "" }
        func int(_ v: Double?) -> Int? { v.flatMap { abs($0) < 1e6 ? Int($0) : nil } }
        func target(_ id: String = "id", _ x: String = "x", _ y: String = "y") throws -> Target? {
            if let e = o[id] as? String, !e.isEmpty { return .element(e) }
            guard let px = num(x), let py = num(y) else { return nil }
            guard (0...Geo.span).contains(px), (0...Geo.span).contains(py) else { throw ActionError("coordinates must be 0-1000, got \(px),\(py)") }
            return .point(x: px, y: py, display: int(num("display")))
        }
        func need(_ t: Target?) throws -> Target {
            guard let t else { throw ActionError("\(verb) needs id or x,y") }
            return t
        }
        let label = str("label"), risky = (o["risky"] as? Bool) ?? false
        func made(_ a: AgentAction) -> ParsedAction { ParsedAction(a, label: label, risky: risky) }

        switch verb {
        case "click", "double_click", "right_click":
            let t = try need(try target())
            if case .point = t, label.isEmpty { throw ActionError("a coordinate click needs a label saying what is there") }
            let n = verb == "double_click" ? 2 : min(max(int(num("count")) ?? 1, 1), 3)
            return made(.click(t, right: verb == "right_click", count: n))
        case "type":
            guard let s = o["text"] as? String, !s.isEmpty else { throw ActionError("type needs text") }
            let into = try target(), replace = (o["replace"] as? Bool) ?? false
            if replace { guard case .element = into else { throw ActionError("replace needs the id of a text field") } }
            return made(.type(s, into: into, replace: replace))
        case "key":
            let k = str("keys").lowercased().replacingOccurrences(of: " ", with: "")
            guard KeyCombo(k) != nil else { throw ActionError("unknown key combination \"\(k)\"") }
            return made(.key(k))
        case "scroll":
            var dx = num("dx") ?? 0, dy = num("dy") ?? 0
            switch str("dir") {
            case "down": dy = num("amount") ?? 500
            case "up": dy = -(num("amount") ?? 500)
            case "right": dx = num("amount") ?? 500
            case "left": dx = -(num("amount") ?? 500)
            default: break
            }
            guard dx != 0 || dy != 0 else { throw ActionError("scroll needs dir") }
            return made(.scroll(dx: min(max(dx, -5000), 5000), dy: min(max(dy, -5000), 5000), at: try target()))
        case "drag":
            guard let f = try target("from", "x", "y"), let t = try target("to", "x2", "y2") else { throw ActionError("drag needs a start and an end") }
            return made(.drag(from: f, to: t))
        case "open":
            let n = str("name").isEmpty ? str("url") : str("name")
            guard !n.isEmpty else { throw ActionError("open needs name or url") }
            return made(.open(n))
        case "wait": return made(.wait(ms: min(max(int(num("ms")) ?? 500, 50), 5000)))
        case "point", "box", "arrow":
            return made(.mark(MarkKind(rawValue: verb)!, try need(try target()), text: str("text").isEmpty ? label : str("text")))
        case "clear": return made(.clearMarks)
        case "say": return made(.say(str("text")))
        case "plan": return made(.plan((o["steps"] as? [String] ?? []).prefix(8).map { String($0.prefix(80)) }))
        case "step": return made(.step(int(num("n")) ?? 1))
        case "look": return made(.look(display: int(num("display"))))
        case "ask": return made(.ask(str("text")))
        case "done": return made(.done(str("text")))
        case "fail": return made(.fail(str("text")))
        case "ignore": return made(.ignore)
        default: throw ActionError("unknown action \"\(verb)\"")
        }
    }
}

public struct KeyCombo: Equatable, Sendable {
    public var modifiers: Set<String>
    public var key: String
    static let aliases = ["command": "cmd", "control": "ctrl", "option": "alt", "opt": "alt", "enter": "return",
                          "esc": "escape", "backspace": "delete", "arrowup": "up", "arrowdown": "down",
                          "arrowleft": "left", "arrowright": "right", "del": "forwarddelete"]
    public static let named: Set<String> = ["return", "tab", "space", "delete", "forwarddelete", "escape", "up", "down", "left", "right",
                                            "home", "end", "pageup", "pagedown",
                                            "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"]
    static let printable = Set("abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`".map(String.init))
    public init?(_ s: String) {
        var parts = s.lowercased().split(separator: "+", omittingEmptySubsequences: true).map { Self.aliases[String($0)] ?? String($0) }
        guard let k = parts.popLast(), Self.named.contains(k) || Self.printable.contains(k),
              parts.allSatisfy({ ["cmd", "ctrl", "alt", "shift", "fn"].contains($0) }) else { return nil }
        key = k; modifiers = Set(parts)
    }
}
