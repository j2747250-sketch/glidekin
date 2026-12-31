import AppKit
import GlidekinCore

/// Watches the physical mouse and keyboard on its own high-priority thread. The callback revokes the
/// agent's permit synchronously; nothing waits for the main thread or an actor.
final class InputTap: @unchecked Sendable {
    /// Stamped on every event we post, so our own clicks are never mistaken for yours.
    static let marker: Int64 = 0x5550_4452

    private let gate: ControlGate, metrics: Metrics
    var onYield: @Sendable () -> Void = {}
    var onDoubleEscape: @Sendable () -> Void = {}
    var onTapLost: @Sendable () -> Void = {}
    private var tap: CFMachPort?
    private var travel = 0.0, travelAt = 0.0, escapeAt = 0.0
    private let lock = NSLock()
    private var _lastHuman = 0.0
    var lastHuman: Double { lock.lock(); defer { lock.unlock() }; return _lastHuman }

    init(gate: ControlGate, metrics: Metrics) { self.gate = gate; self.metrics = metrics }
    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start() -> Bool {
        if tap != nil { return isRunning }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, me in
            Unmanaged<InputTap>.fromOpaque(me!).takeUnretainedValue().handle(type, e)
            return Unmanaged.passUnretained(e)          // always passed through untouched
        }, userInfo: me) else { return false }
        tap = t
        let th = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            CFRunLoopRun()
        }
        th.name = "glidekin.input"; th.qualityOfService = .userInteractive; th.start()
        return true
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Without the tap we could not notice you, so stop first and ask questions later.
            if gate.revoke() { onTapLost() }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        if e.getIntegerValueField(.eventSourceUserData) == Self.marker { return }
        let now = ControlGate.now()
        lock.lock(); _lastHuman = now; lock.unlock()

        if type == .keyDown {
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            if code == 49, e.flags.contains(.maskControl) { return }         // our own shortcut
            if code == 53, e.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if now - escapeAt < 1 { escapeAt = 0; gate.revoke(); onDoubleEscape(); return }
                escapeAt = now
            }
        }
        let motion = type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged
        if motion {
            if now - travelAt > 0.15 { travel = 0 }
            travelAt = now
            travel += abs(e.getDoubleValueField(.mouseEventDeltaX)) + abs(e.getDoubleValueField(.mouseEventDeltaY))
            if travel < 3 { return }                                          // a nudged desk, not a decision
        }
        if gate.revokeForHumanInput(isMotion: motion) {
            metrics.interrupt(ms: Self.age(e)); onYield()
        }
    }

    /// Hardware timestamp to now. The unit differs between machines, so take the reading that makes sense.
    private static func age(_ e: CGEvent) -> Double {
        let ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let a = Double(ns) - Double(e.timestamp), b = Double(ns) - Double(e.timestamp) * Double(tb.numer) / Double(tb.denom)
        return ([a, b].filter { $0 >= 0 && $0 < 2e9 }.min() ?? 0) / 1e6
    }
}
