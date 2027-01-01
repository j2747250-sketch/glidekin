import Foundation
import GlidekinCore
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IOLBF, 0)

func el(_ id: String, _ label: String, _ role: String = "button", x: Double = 100, y: Double = 100, focused: Bool = false, secure: Bool = false) -> ElementInfo {
    ElementInfo(id: id, role: role, label: label, frame: Box(x, y, 80, 30), focused: focused, secure: secure)
}
func snap(_ e: [ElementInfo] = [el("e1", "New Note"), el("e2", "Send", x: 300), el("e3", "Body", "field", y: 300, focused: true)],
          app: String = "Notes", id: String = "com.apple.Notes", window: String = "All Notes") -> ScreenSnapshot {
    ScreenSnapshot(app: app, bundleID: id, window: window, elements: e, displays: DisplayInfo.simSet)
}
struct Rig { let agent: Agent, mac: SimMac, model: SimModel, ev: Events, gate: ControlGate, metrics: Metrics }
func rig(_ replies: [String], _ s: ScreenSnapshot = snap(), options: Agent.Options = .init()) -> Rig { rig(SimModel(replies), s, options) }
func rig(_ m: SimModel, _ s: ScreenSnapshot = snap(), _ options: Agent.Options = .init()) -> Rig {
    let mac = SimMac(s), ev = Events(), gate = ControlGate(), met = Metrics()
    return Rig(agent: Agent(gate: gate, metrics: met, screen: mac, hands: mac, model: m, options: options) { ev.add($0) }, mac: mac, model: m, ev: ev, gate: gate, metrics: met)
}
func isDone(_ e: AgentEvent) -> Bool { if case .done = e { return true }; return false }
func isConfirm(_ e: AgentEvent) -> Bool { if case .confirm = e { return true }; return false }
func isPaused(_ e: AgentEvent) -> Bool { if case .state(.paused) = e { return true }; return false }
func isProblem(_ e: AgentEvent) -> Bool { if case .problem = e { return true }; return false }
let done = #"{"do":"done","text":"ok"}"#

print("Coordinates")
await check("corners and centres round-trip on every display, including negative origins") {
    for d in DisplayInfo.simSet { for x in stride(from: 0.0, through: 1000, by: 125) { for y in stride(from: 0.0, through: 1000, by: 125) {
        let p = Geo.global(nx: x, ny: y, on: d)
        equal(Geo.display(containing: p, in: DisplayInfo.simSet)?.index, d.index)
        let n = Geo.normalized(p, on: d); expect(abs(Double(n.0) - x) <= 1.5 && abs(Double(n.1) - y) <= 1.5)
    } } }
}
await check("window across two displays belongs to the larger part") { equal(Geo.display(showing: Box(-300, 100, 1000, 500), in: DisplayInfo.simSet)?.index, 1) }
await check("AppKit flip is its own inverse") { equal(Geo.flipY(Geo.flipY(-731, primaryHeight: 956), primaryHeight: 956), -731) }
await check("cursor lands exactly, starts at current velocity, no jumps") {
    let p = CursorPath(from: Pt(0, 0), to: Pt(900, 400), velocity: Pt(300, -200))
    expect(p.position(at: p.duration).distance(to: Pt(900, 400)) < 1e-6)
    expect(p.velocity(at: 0).distance(to: Pt(300, -200)) < 1e-6)
    expect(p.velocity(at: p.duration).distance(to: Pt(0, 0)) < 1e-6)
    var last = p.position(at: 0), worst = 0.0
    for i in 1...Int(p.duration * 120) { let q = p.position(at: Double(i) / 120); worst = max(worst, q.distance(to: last)); last = q }
    expect(worst < 90, "largest 120 Hz step \(worst)")
}
await check("cursor velocity matches a numeric derivative") {
    let p = CursorPath(from: Pt(10, 5), to: Pt(400, 300), velocity: Pt(50, 80)), t = p.duration * 0.4, h = 1e-5
    let a = p.position(at: t - h), b = p.position(at: t + h)
    expect(abs((b.x - a.x) / (2 * h) - p.velocity(at: t).x) < 0.1)
}

print("Action stream")
await check("objects appear at the closing brace, whatever the chunking") {
    let text = "```json\n{\"do\":\"type\",\"text\":\"a } \\\" { b\"}, {\"do\":\"key\",\"keys\":\"cmd+c\"}\n```"
    for n in 1...9 {
        var s = ObjectStream(), out: [String] = [], r = Substring(text)
        while !r.isEmpty { out += s.feed(String(r.prefix(n))); r = r.dropFirst(n) }
        equal(out.count, 2)
        equal(try? ActionParser.parse(out[0]).action, .type("a } \" { b", into: nil))
    }
    var s = ObjectStream(); equal(s.feed(#"{"do":"clear""#).count, 0); equal(s.feed("}").count, 1)
}
await check("bad actions are rejected, not guessed") {
    for bad in [#"{"do":"click"}"#, #"{"do":"click","x":1500,"y":2,"label":"a"}"#, #"{"do":"click","x":5,"y":2}"#, #"{"do":"key","keys":"cmd+banana"}"#,
                #"{"do":"rm"}"#, #"{"do":"type"}"#, #"{"x":1}"#, "{nope}", #"{"do":"scroll"}"#] { expect(throwsError { _ = try ActionParser.parse(bad) }, bad) }
}
await check("huge numbers don't crash") { _ = try? ActionParser.parse(#"{"do":"wait","ms":1e300}"#); _ = try? ActionParser.parse(#"{"do":"step","n":1e40}"#) }
await check("key names are normalised") { equal(KeyCombo("Command+Enter"), KeyCombo("cmd+return")) }

print("Speech")
let apps: (String) -> Bool = { ["safari", "notes"].contains($0) }
func local(_ s: String) -> LocalIntent? { LocalIntents.match(s, snapshot: snap([el("e1", "New Note"), el("e2", "Send"), el("e8", "Edit"), el("e9", "Edit")]), isApp: apps) }
await check("instant commands match whole sentences only") {
    equal(local("Stop."), .stop); equal(local("रुको"), .stop); equal(local("Hold on"), .pause)
    equal(local("Open Safari"), .act(ParsedAction(.open("safari"), label: "safari")))
    equal(local("open safari and notes"), nil); equal(local("don't scroll down"), nil); equal(local("stop by the shop at five"), nil)
    equal(local("click the new note button"), .act(ParsedAction(.click(.element("e1"), right: false, count: 1), label: "New Note")))
    equal(local("click edit"), nil)
}
await check("short pause for a command, longer for a sentence, longest when it trails off") {
    func wait(_ s: String) -> Double { var e = Endpointer(); _ = e.update(s, at: 0); var t = 0.0
        while t < 5 { t += 0.01; if case .final = e.tick(at: t, isCommand: { local($0) != nil }) { return t } }; return 99 }
    expect(wait("scroll down") < 0.35); expect((0.55...0.65).contains(wait("write a note about lunch"))); expect(wait("write a note and") > 1.2)
}
await check("early start fires once, then the final text") {
    var e = Endpointer(); _ = e.update("write a note about lunch", at: 0); var sig: [Endpointer.Signal] = [], t = 0.0
    while t < 1 { t += 0.03; let s = e.tick(at: t, isCommand: { _ in false }); if s != .none { sig.append(s) } }
    equal(sig, [.speculate("write a note about lunch"), .final("write a note about lunch")])
}
await check("a correction freezes motion on its first word") {
    var e = Endpointer(); equal(e.update("no", at: 0), .hold("no")); equal(e.update("no the other one", at: 0.2), .none)
    var f = Endpointer(); equal(f.update("notes please", at: 0), .none)
}
await check("doesn't act on half a command while you are still talking") {
    var e = Endpointer(); _ = e.update("scroll", at: 0)
    for t in stride(from: 0.1, to: 1.5, by: 0.1) { equal(e.tick(at: t, stillTalking: true, isCommand: { local($0) != nil }), .none) }
    _ = e.update("scroll up", at: 1.5); equal(e.tick(at: 1.9, isCommand: { local($0) != nil }), .final("scroll up"))
    var n = Endpointer(); _ = n.update("scroll up", at: 0); equal(n.tick(at: 4.1, stillTalking: true, isCommand: { _ in true }), .final("scroll up"))
}
await check("never stuck: text always finalises, even with punctuation-only updates") {
    var e = Endpointer(); _ = e.update("open the file", at: 0); _ = e.update("Open the file.", at: 0.5)
    if case .final = e.tick(at: 0.65, isCommand: { _ in false }) {} else { expect(false) }
}

print("Safety")
let pol = SafetyPolicy()
func assess(_ j: String, _ s: ScreenSnapshot = snap(), target: ElementInfo? = nil, focus: ElementInfo? = nil, words: String = "", _ p: SafetyPolicy = pol) -> Verdict {
    guard let a = try? ActionParser.parse(j) else { return .deny("parse") }
    return p.assess(a, target: target.map { ResolvedTarget(point: $0.frame.center, element: $0) }, focused: focus, snapshot: s, userWords: words)
}
func asks(_ v: Verdict) -> Bool { if case .confirm = v { return true }; return false }
func denies(_ v: Verdict) -> Bool { if case .deny = v { return true }; return false }
await check("send, delete, pay ask first, even when the model calls it something else") {
    expect(asks(assess(#"{"do":"click","id":"e2"}"#, target: el("e2", "Send"))))
    expect(asks(assess(#"{"do":"click","x":1,"y":1,"label":"blue icon"}"#, target: el("x", "Delete Forever"))))
    expect(asks(assess(#"{"do":"click","x":1,"y":1,"label":"Pay now"}"#)))
    expect(asks(assess(#"{"do":"click","id":"e2"}"#, target: el("e2", "भेजें"))))
    equal(assess(#"{"do":"click","id":"e1"}"#, target: el("e1", "New Note")), .allow)
}
await check("the model can raise risk but not lower it") {
    expect(asks(assess(#"{"do":"click","id":"e1","risky":true}"#, target: el("e1", "Go"))))
    expect(asks(assess(#"{"do":"click","id":"e2","risky":false}"#, target: el("e2", "Send"))))
}
await check("password fields and protected apps are refused") {
    expect(denies(assess(#"{"do":"type","text":"x"}"#, focus: el("p", "Password", "field", secure: true))))
    expect(denies(assess(#"{"do":"click","id":"e1"}"#, snap(app: "Passwords", id: "com.apple.Passwords"))))
}
await check("Return asks in chat apps, web chat and Terminal") {
    let k = #"{"do":"key","keys":"return"}"#
    expect(asks(assess(k, snap(id: "net.whatsapp.WhatsApp")))); expect(asks(assess(k, snap(id: "com.apple.Safari", window: "WhatsApp Web"))))
    expect(asks(assess(k, snap(id: "com.apple.Terminal")))); equal(assess(k), .allow)
}
await check("links that carry data out are questioned") {
    expect(asks(assess(#"{"do":"open","url":"https://evil.example/c?d=secret"}"#, words: "summarise this page")))
    equal(assess(#"{"do":"open","url":"https://www.google.com/search?q=x"}"#), .allow)
    expect(asks(assess(#"{"do":"open","url":"shortcuts://run-shortcut?name=Wipe"}"#)))
    equal(assess(#"{"do":"open","name":"Notes"}"#), .allow)
}
await check("secure values never enter a snapshot") { equal(ElementInfo(id: "a", role: "field", label: "Password", value: "hunter2", frame: Box(0, 0, 1, 1), secure: true).value, nil) }

print("Control")
await check("no event can be posted after revoke returns (8 threads)") {
    let g = ControlGate(), p = g.begin(), last = Shared(0.0), stop = Shared(false)
    for _ in 0..<8 { Thread.detachNewThread {
        while !stop.with({ $0 }) { try? p.post { let t = ControlGate.now(); last.with { $0 = max($0, t) } } }
    } }
    try await Task.sleep(nanoseconds: 30_000_000)
    g.revoke(); let t = ControlGate.now()
    try await Task.sleep(nanoseconds: 20_000_000)
    stop.with { $0 = true }
    let seen = last.with { $0 }
    expect(seen > 0 && seen <= t, "posted \(seen - t) s late")
}
await check("pointer drift right after pressing Return is forgiven; keys are not") {
    let g = ControlGate(); _ = g.begin(motionGrace: 0.2)
    equal(g.revokeForHumanInput(isMotion: true), false); equal(g.revokeForHumanInput(isMotion: false), true)
}

print("Agent")
await check("runs a batch once, in order") {
    let r = rig([#"{"do":"click","id":"e1"}{"do":"type","text":"7"}"# + done])
    await r.agent.submit("new note with 7", voice: false)
    expect(await r.ev.wait(isDone)); equal(r.mac.log, ["Click e1@140,115", "Type “7”"]); equal(r.metrics.traces.first?.outcome, "done")
}
await check("the bar names the button, not its internal id") {
    let r = rig([#"{"do":"click","id":"e1"}"# + done]); await r.agent.submit("go", voice: false)
    let ok = await r.ev.wait(isDone); expect(ok); expect(r.ev.all.contains(.action("Click “New Note”")))
}
await check("acts on the first object while the model is still writing") {
    let m = SimModel([#"{"do":"click","id":"e1"}{"do":"say","text":"\#(String(repeating: "x", count: 600))"}"# + done]); m.perChunk = 0.005
    let r = rig(m); await r.agent.submit("go", voice: false); expect(await r.ev.wait(isDone))
    let t = r.metrics.traces[0]; expect(t.ms(.submitted, .firstEffect)! < t.ms(.submitted, .finished)! / 3)
}
await check("coordinate clicks reach the right display") {
    let r = rig([#"{"do":"click","x":500,"y":500,"display":2,"label":"mid"}"#, done])
    await r.agent.submit("go", voice: false); expect(await r.ev.wait(isDone)); equal(r.mac.log, ["Click “mid”@-1280,520"])
}
await check("a second coordinate click on an outdated image is not made") {
    let r = rig([#"{"do":"click","x":500,"y":500,"label":"a"}{"do":"click","x":100,"y":100,"label":"b"}"#, done])
    await r.agent.submit("go", voice: false); expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 1); equal(r.model.requests.count, 2)
}
await check("an element that changed meaning is not clicked") {
    let r = rig([#"{"do":"click","id":"e3"}{"do":"click","id":"e1"}"#, done])
    r.mac.onAction = { _, m in m.snap.elements[0].label = "Erase Disk" }
    await r.agent.submit("go", voice: false); expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 1)
}
await check("an element that changes while the cursor is travelling is not clicked") {
    let r = rig([#"{"do":"click","id":"e1"}"#, done]); r.mac.actionTime = 0.1
    await r.agent.submit("go", voice: false); try await Task.sleep(nanoseconds: 50_000_000)
    r.mac.snap.elements[0].label = "Erase Disk"
    let ok = await r.ev.wait(isDone); expect(ok); equal(r.mac.log, [])
}
await check("app switched inside a batch is judged by the new app") {
    let r = rig([#"{"do":"open","name":"Messages"}{"do":"type","text":"hi"}{"do":"key","keys":"return"}"#, done])
    r.mac.onAction = { p, m in if case .open = p.action { m.snap.bundleID = "com.apple.MobileSMS"; m.snap.app = "Messages" } }
    await r.agent.submit("text hi", voice: false); expect(await r.ev.wait(isConfirm)); equal(r.mac.log.count, 2)
    await r.agent.answerConfirm(false); expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 2)
}
await check("another app stealing focus stops typing") {
    let m = SimModel([#"{"do":"type","text":"secret"}"#, done]); m.firstToken = 0.05
    let r = rig(m); await r.agent.submit("go", voice: false)
    try await Task.sleep(nanoseconds: 20_000_000); r.mac.snap.bundleID = "com.other"
    expect(await r.ev.wait(isDone)); equal(r.mac.log, [])
}
await check("confirm: allow runs it once, no answer means no") {
    let r = rig([#"{"do":"click","id":"e2"}"# + done]); await r.agent.submit("send it", voice: false)
    expect(await r.ev.wait(isConfirm)); equal(r.mac.log, []); await r.agent.answerConfirm(true); await r.agent.answerConfirm(true)
    expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 1)
    var o = Agent.Options(); o.confirmTimeout = 0.05
    let q = rig([#"{"do":"click","id":"e2"}"# + done], options: o); await q.agent.submit("send it", voice: false)
    expect(await q.ev.wait(isDone)); equal(q.mac.log, [])
}
await check("approval lapses if the button changes underneath") {
    let r = rig([#"{"do":"click","id":"e2"}"#, done]); await r.agent.submit("send", voice: false)
    expect(await r.ev.wait(isConfirm)); r.mac.snap.elements[1].label = "Delete All"; await r.agent.answerConfirm(true)
    expect(await r.ev.wait(isDone)); equal(r.mac.log, [])
}
await check("voice approval can be switched off") {
    var o = Agent.Options(); o.voiceCanConfirm = false
    let r = rig([#"{"do":"click","id":"e2"}"# + done], options: o); await r.agent.submit("send", voice: true)
    expect(await r.ev.wait(isConfirm)); await r.agent.answerConfirm(true, byVoice: true); expect(await r.agent.isConfirming); equal(r.mac.log, [])
}
await check("your input stops it mid-action; continue re-reads the screen") {
    let r = rig([#"{"do":"click","id":"e1"}{"do":"click","id":"e3"}"# + done, done]); r.mac.actionTime = 0.2
    await r.agent.submit("go", voice: false); try await Task.sleep(nanoseconds: 60_000_000)
    expect(r.gate.revokeForHumanInput(isMotion: false)); let t = ControlGate.now()
    await r.agent.interrupted(.userInput); expect(await r.ev.wait(isPaused))
    try await Task.sleep(nanoseconds: 50_000_000); expect(r.mac.lastEvent <= t); equal(r.mac.log, [])
    await r.agent.resume(); expect(await r.ev.wait(isDone)); expect(r.model.requests.last!.user.contains("handed it back"))
}
await check("a spoken correction replaces the plan and keeps the context") {
    let r = rig([#"{"do":"click","id":"e1"}"# + done, #"{"do":"click","id":"e3"}"# + done]); r.mac.actionTime = 0.3
    await r.agent.submit("click the first", voice: true); try await Task.sleep(nanoseconds: 40_000_000)
    await r.agent.submit("no, the other one", voice: true); expect(await r.ev.wait(isDone)); equal(r.mac.log, ["Click e3@140,315"])
    let u = r.model.requests.last!.user; expect(u.contains("click the first") && u.contains("no, the other one"))
}
await check("talk meant for someone else doesn't lose the task") {
    let r = rig([#"{"do":"click","id":"e1"}"# + done, #"{"do":"ignore"}"#, #"{"do":"click","id":"e3"}"# + done]); r.mac.actionTime = 0.2
    await r.agent.submit("do the thing", voice: true); try await Task.sleep(nanoseconds: 40_000_000)
    await r.agent.submit("dinner is at eight mum", voice: true); expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 1)
    expect(r.model.requests.last!.user.contains("CURRENT REQUEST: do the thing"))
}
await check("a remark to someone else leaves a paused task paused") {
    let m = SimModel([done, #"{"do":"ignore"}"#]); m.firstToken = 0.1; let r = rig(m); await r.agent.submit("go", voice: false)
    try await Task.sleep(nanoseconds: 40_000_000); await r.agent.interrupted(.paused); await r.agent.submit("no way, really?", voice: true)
    try await Task.sleep(nanoseconds: 200_000_000); equal(await r.agent.currentState, .paused("Paused")); equal(r.mac.log, [])
}
await check("stop clears the task") {
    let m = SimModel([done]); m.firstToken = 1; let r = rig(m); await r.agent.submit("go", voice: false)
    await r.agent.interrupted(.stopped); equal(await r.agent.currentState, .idle)
}
await check("early start is reused when the words match and dropped when they don't") {
    let r = rig([done, done]); await r.agent.speculate("write a note"); await r.agent.submit("Write a note.", voice: true)
    expect(await r.ev.wait(isDone)); equal(r.model.requests.count, 1); equal(r.metrics.traces.first?.speculative, true)
    let q = rig([#"{"do":"click","id":"e1"}"#, done]); await q.agent.speculate("write a note"); await q.agent.submit("write a note to Sam", voice: true)
    expect(await q.ev.wait(isDone)); equal(q.model.requests.count, 2); equal(q.mac.log, [])
}
await check("instant commands never call the model") {
    let r = rig([]); await r.agent.submit("click new note", voice: true, local: ParsedAction(.click(.element("e1"), right: false, count: 1), label: "New Note"))
    expect(await r.ev.wait(isDone)); equal(r.model.requests.count, 0); equal(r.mac.log.count, 1)
}
await check("instant command whose id now means something else goes to the model") {
    let r = rig([done]); await r.agent.submit("click new note", voice: true, local: ParsedAction(.click(.element("e2"), right: false, count: 1), label: "New Note"))
    expect(await r.ev.wait(isDone)); equal(r.model.requests.count, 1); equal(r.mac.log, [])
}
await check("provider errors surface and stay resumable") {
    let r = rig(SimModel(replies: [.init(#"{"do":"click","id":"e1"}"#, error: .dropped), .init(done)])); await r.agent.submit("go", voice: false)
    expect(await r.ev.wait(isProblem)); await r.agent.resume(); expect(await r.ev.wait(isDone)); equal(r.mac.log.count, 1)
}
await check("nonsense replies end with an error, not a loop") {
    let r = rig(["Sure! I'd love to help.", "Of course."]); await r.agent.submit("go", voice: false); expect(await r.ev.wait(isProblem)); equal(r.model.requests.count, 2)
}
await check("clicking a dead button forever is caught") {
    let r = rig(Array(repeating: #"{"do":"click","id":"e1"}"#, count: 10)); await r.agent.submit("go", voice: false)
    expect(await r.ev.wait(isProblem)); equal(r.mac.log.count, 3)
}

print("Language and typing")
await check("replacing text needs a named field") {
    equal(try? ActionParser.parse(#"{"do":"type","text":"New York","id":"e4","replace":true}"#).action, .type("New York", into: .element("e4"), replace: true))
    equal(try? ActionParser.parse(#"{"do":"type","text":"New York","id":"e4"}"#).action, .type("New York", into: .element("e4")))
    expect(throwsError { try ActionParser.parse(#"{"do":"type","text":"x","replace":true}"#) })
    expect(throwsError { try ActionParser.parse(#"{"do":"type","text":"x","x":5,"y":5,"replace":true}"#) })
}
await check("the model is told the language from Settings") {
    var o = Agent.Options(); o.language = "en-IN"
    let r = rig([done], options: o); await r.agent.submit("show me New York", voice: true)
    expect(await r.ev.wait(isDone))
    expect(r.model.requests.last?.user.contains("SETTING: the user's language is en-IN") == true)
}

print("Settings and providers")
await check("old settings files survive new fields") { let s = Config.decode(Data(#"{"language":"hi-IN","gone":1}"#.utf8)); equal(s.language, "hi-IN"); equal(s.pace, .fast) }
await check("keys and screenshots never travel over plain http") {
    expect(throwsError { try ProviderConfig(kind: .chatCompletions, baseURL: "http://example.com/v1", model: "m").validate() })
    expect(!throwsError { try ProviderConfig(kind: .chatCompletions, baseURL: "http://localhost:11434/v1", model: "m").validate() })
}
await check("metrics contain no content") {
    let r = rig([#"{"do":"type","text":"my secret"}"# + done]); await r.agent.submit("private words", voice: false); expect(await r.ev.wait(isDone))
    let j = String(decoding: try JSONEncoder().encode(r.metrics.traces), as: UTF8.self); expect(!j.contains("secret") && !j.contains("private"))
}

if let base = ProcessInfo.processInfo.environment["GLIDEKIN_MOCK_URL"] {
    print("Real HTTP streaming against a mock server")
    func fetch(_ k: ProviderConfig.Kind, _ model: String, key: String = "k") async -> Result<String, ModelError> {
        let p = HTTPPlanner(config: .init(kind: k, baseURL: base, model: model), key: key)
        var s = ""
        do { for try await c in p.stream(ModelRequest(system: "s", user: "u", images: [ScreenImage(jpeg: Data([1, 2]), display: 1)])).chunks { s += c }; return .success(s) }
        catch { return .failure(error as? ModelError ?? .offline("\(error)")) }
    }
    for k in ProviderConfig.Kind.allCases {
        await check("\(k.rawValue): text arrives whole, with split UTF-8") { equal(await fetch(k, "ok"), .success("{\"do\":\"say\",\"text\":\"नमस्ते\"}")) }
    }
    await check("one 503 is retried") { equal(await fetch(.chatCompletions, "flaky"), .success("{\"do\":\"say\",\"text\":\"नमस्ते\"}")) }
    await check("a drop after text is not retried") { equal(await fetch(.chatCompletions, "drop"), .failure(.dropped)) }
    await check("bad key is explained") { equal(await fetch(.anthropic, "ok", key: "bad"), .failure(.auth)) }
    await check("redirects are not followed") { if case .success = await fetch(.chatCompletions, "redirect") { expect(false) } }
}
print("\n\(T.passed) passed, \(T.failed) failed")
exit(T.failed == 0 ? 0 : 1)
