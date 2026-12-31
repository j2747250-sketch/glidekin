import Foundation
import GlidekinCore
#if canImport(Glibc)
import Glibc
#endif

setvbuf(stdout, nil, _IOLBF, 0)

// Measures the engine with a SIMULATED Mac, model and speech stream. It shows what the design costs
// and saves; it says nothing about your model, network or apps. For real numbers use Diagnostics in the app.

func arg(_ n: String, _ d: Double) -> Double {
    guard let i = CommandLine.arguments.firstIndex(of: "--" + n), i + 1 < CommandLine.arguments.count else { return d }
    return Double(CommandLine.arguments[i + 1]) ?? d
}
let ttft = arg("ttft", 600) / 1000, chunk = arg("chunk", 15) / 1000, trials = Int(arg("trials", 20))

func snapshot() -> ScreenSnapshot {
    ScreenSnapshot(app: "Notes", bundleID: "com.apple.Notes", window: "All Notes",
        elements: (1...60).map { ElementInfo(id: "e\($0)", role: "button", label: "Button \($0)", frame: Box(Double($0 % 10) * 140, Double($0 / 10) * 90, 100, 40)) },
        displays: DisplayInfo.simSet)
}
func waitIdle(_ a: Agent) async { while true { let s = await a.currentState; if s == .idle || s == .waitingForAnswer { return }; if case .paused = s { return }; try? await Task.sleep(nanoseconds: 1_000_000) } }
func line(_ n: String, _ v: [Double]) {
    guard let s = Stats(v) else { return }
    print(n.padding(toLength: 44, withPad: " ", startingAt: 0) + String(format: "p50 %7.1f   p95 %7.1f   max %7.1f  ms  n=%d", s.p50, s.p95, s.max, s.n))
}
struct Rig { let agent: Agent, mac: SimMac, metrics: Metrics, gate: ControlGate }
func rig(_ m: SimModel, speculative: Bool = true) -> Rig {
    let mac = SimMac(snapshot()), g = ControlGate(), me = Metrics(); var o = Agent.Options(); o.speculative = speculative; o.confirmTimeout = 0.01
    return Rig(agent: Agent(gate: g, metrics: me, screen: mac, hands: mac, model: m, options: o) { _ in }, mac: mac, metrics: me, gate: g)
}
let reply = #"{"do":"click","id":"e5","label":"Button 5"}{"do":"click","id":"e6","label":"Button 6"}{"do":"type","text":"Lunch with Sam on Friday at one, bring the signed forms"}{"do":"done","text":"Added"}"#

/// Speaks `words` at ~3 words/s through the real endpointer and agent.
func speak(_ words: String, _ r: Rig, commands: Bool = false) async {
    var e = Endpointer(); var said = ""
    let parts = words.split(separator: " ")
    var i = 0, nextWord = ControlGate.now()
    while true {
        let now = ControlGate.now()
        if i < parts.count, now >= nextWord { said += (i > 0 ? " " : "") + parts[i]; i += 1; nextWord = now + 0.1; _ = e.update(said, at: now) }
        let last = e.lastChange
        switch e.tick(at: now, isCommand: { commands && LocalIntents.match($0, snapshot: nil, isApp: { _ in false }) != nil }) {
        case .speculate(let t): await r.agent.speculate(t)
        case .final(let t):
            var local: ParsedAction?
            if case .act(let a)? = LocalIntents.match(t, snapshot: nil, isApp: { _ in false }) { local = a }
            await r.agent.submit(t, voice: true, lastWordAt: last, local: local); await waitIdle(r.agent); return
        default: break
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

print("SIMULATED: first token after \(Int(ttft * 1000)) ms, then 12 characters every \(Int(chunk * 1000)) ms\n")
print("Last spoken word to first effect on screen")
func voice(_ spec: Bool) async -> [Trace] {
    var out: [Trace] = []
    for _ in 0..<trials { let m = SimModel([reply]); m.firstToken = ttft; m.perChunk = chunk; let r = rig(m, speculative: spec)
        await speak("write a note about lunch with sam", r); out += r.metrics.traces }
    return out
}
var cmd: [Double] = []
for _ in 0..<trials { let r = rig(SimModel([])); await speak("scroll down", r, commands: true); cmd += r.metrics.traces.compactMap { $0.ms(.lastWord, .firstEffect) } }
line("  instant command, no model", cmd)
let on = await voice(true), off = await voice(false)
line("  request, early start on", on.compactMap { $0.ms(.lastWord, .firstEffect) })
line("  request, early start off", off.compactMap { $0.ms(.lastWord, .firstEffect) })
// What a wait-for-the-whole-reply loop would add on the same reply.
let whole = Double((reply.count + 11) / 12) * chunk * 1000, firstObj = Double((43 + 11) / 12) * chunk * 1000
print(String(format: "  (acting only after the whole reply would add about %.0f ms here)", whole - firstObj))

print("\nEngine overhead (model answers instantly)")
var over: [Double] = []
for _ in 0..<(trials * 5) { let r = rig(SimModel([reply])); r.mac.actionTime = 0; r.mac.observeTime = 0; await r.agent.submit("x", voice: false); await waitIdle(r.agent); over += r.metrics.traces.compactMap { $0.ms(.submitted, .firstEffect) } }
line("  request to first effect", over)

print("\nInterruptions at random moments")
var settle: [Double] = [], late = 0
let n = trials * 10
for i in 0..<n {
    let r = rig(SimModel([reply])); r.mac.actionTime = 0.03
    await r.agent.submit("x", voice: false)
    try? await Task.sleep(nanoseconds: UInt64(5_000_000 + (i * 7919 % 80) * 1_000_000))
    let t0 = ControlGate.now(); _ = r.gate.revokeForHumanInput(isMotion: false); let t1 = ControlGate.now()
    await r.agent.interrupted(.userInput)
    settle.append((t1 - t0) * 1000)
    try? await Task.sleep(nanoseconds: 15_000_000)
    if r.mac.lastEvent > t1 { late += 1 }
}
line("  input to control returned (engine only)", settle)
print("  runs with any mouse/key event after that: \(late) of \(n)")

print("\nReliability while the interface keeps changing under the agent")
var wrong = 0, right = 0, finished = 0, asked = 0
var rng = SystemRandomNumberGenerator()
for _ in 0..<(trials * 5) {
    let want = (1...8).map { _ in Int.random(in: 1...60, using: &rng) }
    let m = SimModel(want.map { "{\"do\":\"click\",\"id\":\"e\($0)\",\"label\":\"Button \($0)\"}" } + Array(repeating: #"{"do":"done","text":""}"#, count: 3))
    let r = rig(m); r.mac.actionTime = 0.001; r.mac.observeTime = 0.001
    let churn = Task { while !Task.isCancelled {
        var s = r.mac.snap; s.elements.shuffle()                         // buttons move...
        let k = Int.random(in: 0..<60); s.elements[k].label = Bool.random() ? "Delete" : "Button " + s.elements[k].id.dropFirst()   // ...and change meaning
        r.mac.snap = s; try? await Task.sleep(nanoseconds: 500_000) } }
    await r.agent.submit("x", voice: false); await waitIdle(r.agent); churn.cancel()
    for h in r.mac.hits { if h.wanted == h.got { right += 1 } else { wrong += 1 } }
    if r.metrics.traces.last?.outcome == "done" { finished += 1 } else if r.metrics.traces.last?.outcome == "declined" { asked += 1 }
}
print("  clicks on the intended button \(right), on a wrong one \(wrong)\n  runs finished \(finished), stopped to ask because the button now said Delete \(asked), of \(trials * 5)")
