import Foundation

/// Timings and outcomes only. No transcript, label, typed text or window title is ever recorded.
public struct Trace: Codable, Sendable, Equatable {
    public enum Mark: String, Codable, Sendable, CaseIterable {
        case lastWord, submitted, requestSent, firstToken, firstAction, firstEffect, finished
    }
    public var id: Int
    public var source: String             // voice | text
    public var marks: [String: Double] = [:]
    public var actions = 0, failedActions = 0, staleTargets = 0, modelCalls = 0
    public var speculative = false, local = false
    public var outcome = "running"
    public init(id: Int, source: String) { self.id = id; self.source = source }
    public mutating func mark(_ m: Mark, _ t: Double = ControlGate.now()) { if marks[m.rawValue] == nil { marks[m.rawValue] = t } }
    public func ms(_ a: Mark, _ b: Mark) -> Double? {
        guard let x = marks[a.rawValue], let y = marks[b.rawValue] else { return nil }
        return (y - x) * 1000
    }
}

public struct Stats: Sendable, Equatable {
    public var n: Int, p50: Double, p95: Double, max: Double
    public init?(_ v: [Double]) {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        func q(_ p: Double) -> Double { s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1)] }
        n = s.count; p50 = q(0.5); p95 = q(0.95); max = s.last!
    }
}

public final class Metrics: @unchecked Sendable {
    private let lock = NSLock()
    private var _traces: [Trace] = [], _interrupts: [Double] = []
    private let file: URL?
    public init(file: URL? = nil) { self.file = file }

    public func record(_ t: Trace) { lock.lock(); _traces.append(t); if _traces.count > 2000 { _traces.removeFirst(500) }; lock.unlock(); write(t) }
    /// Physical input (event timestamp) to control revoked.
    public func interrupt(ms: Double) { lock.lock(); _interrupts.append(ms); lock.unlock(); write(["interruptMs": ms]) }
    public var traces: [Trace] { lock.lock(); defer { lock.unlock() }; return _traces }
    public var interrupts: [Double] { lock.lock(); defer { lock.unlock() }; return _interrupts }

    private func write<T: Encodable>(_ v: T) {
        guard let file, var d = try? JSONEncoder().encode(v) else { return }
        d.append(10)
        if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: file) }
    }

    public func report() -> String {
        let t = traces
        func row(_ name: String, _ v: [Double]) -> String {
            let l = name.padding(toLength: 36, withPad: " ", startingAt: 0)
            guard let s = Stats(v) else { return l + "no data yet" }
            func f(_ x: Double) -> String { String(format: "%.1f", x) }
            return l + "p50 \(f(s.p50)) ms   p95 \(f(s.p95)) ms   max \(f(s.max)) ms   n=\(s.n)"
        }
        let voice = t.filter { $0.source == "voice" }
        let acts = t.reduce(0) { $0 + $1.actions }, bad = t.reduce(0) { $0 + $1.failedActions }
        var out = [
            row("voice to action (last word to effect)", voice.compactMap { $0.ms(.lastWord, .firstEffect) }),
            row("  waiting for end of speech", voice.compactMap { $0.ms(.lastWord, .submitted) }),
            row("request to first token", t.compactMap { $0.ms(.requestSent, .firstToken) }),
            row("first token to first effect", t.compactMap { $0.ms(.firstToken, .firstEffect) }),
            row("text to action", t.filter { $0.source == "text" }.compactMap { $0.ms(.submitted, .firstEffect) }),
            row("your input to control returned", interrupts),
        ]
        out.append("actions: \(acts), failed: \(bad)" + (acts > 0 ? String(format: " (%.1f%% ok)", 100 * Double(acts - bad) / Double(acts)) : ""))
        out.append("tasks: " + Dictionary(grouping: t, by: \.outcome).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", "))
        return out.joined(separator: "\n")
    }
}
