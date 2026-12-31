import Foundation

/// A fake Mac and a fake model, shared by the checks and the benchmark.
public final class SimMac: ScreenObserving, Actuating, @unchecked Sendable {
    private let lock = NSLock()
    private var _snap: ScreenSnapshot
    private var _log: [String] = [], _lastEvent = 0.0
    public var actionTime = 0.008, observeTime = 0.004
    public var onAction: ((ParsedAction, SimMac) -> Void)?
    public init(_ s: ScreenSnapshot) { _snap = s }
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    public var snap: ScreenSnapshot { get { locked { _snap } } set { locked { _snap = newValue } } }
    private var _hits: [(wanted: String, got: String)] = []
    /// Label the model asked for, and the label that was there when the click landed.
    public var hits: [(wanted: String, got: String)] { locked { _hits } }
    public var log: [String] { locked { _log } }
    public var lastEvent: Double { locked { _lastEvent } }
    public func clearLog() { locked { _log = [] } }

    public func observe(display: Int?, image: Bool, after: TimeInterval?) async throws -> Observation {
        try await Task.sleep(nanoseconds: UInt64(observeTime * 1e9))
        return Observation(snapshot: snap, images: image ? [ScreenImage(jpeg: Data([1]), display: display ?? 1)] : [])
    }
    public func resolve(_ t: Target, in s: ScreenSnapshot) async -> ResolvedTarget? {
        switch t {
        case .element(let id): return snap.element(id).map { ResolvedTarget(point: $0.frame.center, element: $0) }
        case .point(let x, let y, let d):
            guard let disp = snap.displays.first(where: { $0.index == d ?? s.activeDisplay }) else { return nil }
            let p = Geo.global(nx: x, ny: y, on: disp)
            return ResolvedTarget(point: p, element: snap.elements.first { $0.frame.contains(p) })
        }
    }
    public func liveContext() async -> LiveContext { let s = snap; return LiveContext(app: s.app, bundleID: s.bundleID, window: s.window, focused: s.focused) }

    public func perform(_ p: ParsedAction, target: ResolvedTarget?, end: ResolvedTarget?, permit: Permit) async throws -> Outcome {
        // Ten "mouse events" per action, each through the gate like the real thing.
        for _ in 0..<10 {
            try await permit.sleep(actionTime / 10)
            try permit.post { self.locked { self._lastEvent = ControlGate.now() } }
        }
        let at = target.map { "@\(Int($0.point.x)),\(Int($0.point.y))" } ?? ""
        // Same rule as the real hands: check the target once more at the instant of the click.
        var ok = true
        try permit.post { self.locked {
            if case .element(let id)? = p.action.target {
                let now = self._snap.element(id)
                if now?.label != target?.element?.label { ok = false; return }
                self._hits.append((p.label, now?.label ?? ""))
            }
            self._log.append(p.summary + at)
        } }
        if !ok { return .stale }
        onAction?(p, self)
        return .ok
    }
}

public final class SimModel: PlannerModel, @unchecked Sendable {
    public struct Reply: Sendable { public var text: String; public var error: ModelError?
        public init(_ t: String, error: ModelError? = nil) { text = t; self.error = error } }
    public var firstToken = 0.0, perChunk = 0.0
    private let lock = NSLock()
    private var script: [Reply], _requests: [ModelRequest] = []
    public var requests: [ModelRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    public init(_ r: [String]) { script = r.map { Reply($0) } }
    public init(replies: [Reply]) { script = replies }
    public func append(_ s: String) { lock.lock(); script.append(Reply(s)); lock.unlock() }

    public func stream(_ r: ModelRequest) -> ModelStream {
        lock.lock(); _requests.append(r); let reply = script.isEmpty ? Reply(#"{"do":"done","text":"script over"}"#) : script.removeFirst(); lock.unlock()
        let (s, c) = AsyncThrowingStream<String, Error>.makeStream()
        let ft = firstToken, pc = perChunk
        let t = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(ft * 1e9))
                var rest = Substring(reply.text)
                while !rest.isEmpty {
                    c.yield(String(rest.prefix(12))); rest = rest.dropFirst(12)
                    if pc > 0 { try await Task.sleep(nanoseconds: UInt64(pc * 1e9)) }
                }
                if let e = reply.error { throw e }
                c.finish()
            } catch { c.finish(throwing: error) }
        }
        c.onTermination = { _ in t.cancel() }
        return ModelStream(chunks: s, cancel: { t.cancel() })
    }
}

public extension DisplayInfo {
    /// Laptop, a 4K monitor to its left (negative x) and a portrait one above-right.
    static let simSet = [DisplayInfo(index: 1, systemID: 1, frame: Box(0, 0, 1470, 956), isMain: true),
                         DisplayInfo(index: 2, systemID: 2, frame: Box(-2560, -200, 2560, 1440), isMain: false),
                         DisplayInfo(index: 3, systemID: 3, frame: Box(1470, -1000, 1080, 1920), isMain: false)]
}
