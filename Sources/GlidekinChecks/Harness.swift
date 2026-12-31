import Foundation
import GlidekinCore

enum T { static var passed = 0, failed = 0
    static var problems: [String] = [] }
func expect(_ c: Bool, _ m: String = "", line: UInt = #line) {
    if !c { T.problems.append("line \(line) \(m)") }
}
func equal<V: Equatable>(_ a: V, _ b: V, line: UInt = #line) { if a != b { T.problems.append("line \(line): got \(a), wanted \(b)") } }
func check(_ name: String, _ body: () async throws -> Void) async {
    T.problems = []
    do { try await body() } catch { T.problems.append("threw \(error)") }
    if T.problems.isEmpty { T.passed += 1; print("  ok    \(name)") } else { T.failed += 1; print("  FAIL  \(name)\n        " + T.problems.joined(separator: "\n        ")) }
}
func throwsError(_ f: () throws -> Void) -> Bool { do { try f(); return false } catch { return true } }

final class Events: @unchecked Sendable {
    private let l = NSLock(); private var v: [AgentEvent] = []
    func add(_ e: AgentEvent) { l.lock(); v.append(e); l.unlock() }
    var all: [AgentEvent] { l.lock(); defer { l.unlock() }; return v }
    func wait(_ p: (AgentEvent) -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(3)
        while Date() < end { if all.contains(where: p) { return true }; try? await Task.sleep(nanoseconds: 1_000_000) }
        return false
    }
}

final class Shared<V>: @unchecked Sendable {
    private let l = NSLock(); private var v: V
    init(_ v: V) { self.v = v }
    func with<R>(_ f: (inout V) -> R) -> R { l.lock(); defer { l.unlock() }; return f(&v) }
}
