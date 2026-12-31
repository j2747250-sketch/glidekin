import Foundation

public enum StopReason: String, Sendable { case stopped, userInput, paused, correction, superseded }

public struct Revoked: Error { public init() {} }

/// The single authority on whether the agent may touch the machine right now.
///
/// Each run holds a numbered permit. Mouse and key events are posted *inside* `post`, under the
/// same lock that `revoke` takes, so once `revoke` returns no further event can be sent. That is
/// a guarantee, not a race that is usually won.
public final class ControlGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var active = false
    private var awaitingHuman = false
    private var motionGraceUntil: TimeInterval = 0
    public init() {}

    public static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `motionGrace`: ignore pointer drift just after the person pressed a button or Return in the bar.
    public func begin(motionGrace: TimeInterval = 0.35) -> Permit {
        lock.lock(); defer { lock.unlock() }
        epoch += 1; active = true; awaitingHuman = false
        motionGraceUntil = Self.now() + motionGrace
        return Permit(gate: self, epoch: epoch)
    }

    @discardableResult public func revoke() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active else { return false }
        active = false; awaitingHuman = false; epoch += 1
        return true
    }

    /// Called from the input tap. Ignored while a confirmation is on screen, because reaching
    /// for the Allow button is not an interruption.
    public func revokeForHumanInput(isMotion: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active, !awaitingHuman, !(isMotion && Self.now() < motionGraceUntil) else { return false }
        active = false; epoch += 1
        return true
    }

    func setAwaitingHuman(_ v: Bool, _ e: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard e == epoch, active else { return }
        awaitingHuman = v
        if !v { motionGraceUntil = Self.now() + 0.6 }
    }

    func isValid(_ e: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return active && e == epoch }

    func finish(_ e: UInt64) { lock.lock(); defer { lock.unlock() }; if e == epoch { active = false } }

    func post(_ e: UInt64, _ body: () -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard active, e == epoch else { throw Revoked() }
        body()
    }
    public var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }
}

public struct Permit: Sendable {
    let gate: ControlGate
    public let epoch: UInt64
    public var isValid: Bool { gate.isValid(epoch) }
    public func check() throws { if !isValid { throw Revoked() } }
    /// Keep `body` tiny (posting one event): it runs under the gate's lock.
    public func post(_ body: () -> Void) throws { try gate.post(epoch, body) }
    public func setAwaitingHuman(_ v: Bool) { gate.setAwaitingHuman(v, epoch) }
    public func finish() { gate.finish(epoch) }
    /// Sleep that wakes within ~4 ms of losing control.
    public func sleep(_ seconds: Double) async throws {
        let end = ControlGate.now() + seconds
        while true {
            try check()
            let left = end - ControlGate.now()
            if left <= 0 { return }
            try await Task.sleep(nanoseconds: UInt64(min(left, 0.004) * 1e9))
        }
    }
}
