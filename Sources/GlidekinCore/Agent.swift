import Foundation

public protocol ScreenObserving: Sendable {
    /// `after`: the time of the last action. Implementations wait briefly for the screen to settle.
    func observe(display: Int?, image: Bool, after: TimeInterval?) async throws -> Observation
}

public enum Outcome: Equatable, Sendable { case ok, stale, failed(String) }

public protocol Actuating: Sendable {
    /// Re-reads the target from the live UI. nil when it no longer exists.
    func resolve(_ t: Target, in s: ScreenSnapshot) async -> ResolvedTarget?
    /// Which app, window and field would receive input at this instant.
    func liveContext() async -> LiveContext
    /// Must re-check the target immediately before the click lands and return `.stale` if it changed:
    /// the cursor's flight is long enough for a page to move a different button underneath it.
    func perform(_ p: ParsedAction, target: ResolvedTarget?, end: ResolvedTarget?, permit: Permit) async throws -> Outcome
}

public struct LiveContext: Equatable, Sendable {
    public var app: String, bundleID: String, window: String, focused: ElementInfo?
    public init(app: String, bundleID: String, window: String, focused: ElementInfo?) { self.app = app; self.bundleID = bundleID; self.window = window; self.focused = focused }
}

public struct ConfirmRequest: Equatable, Sendable, Identifiable {
    public var id: Int, text: String
    public init(id: Int, text: String) { self.id = id; self.text = text }
}

public enum AgentState: Equatable, Sendable { case idle, thinking, acting, confirming, paused(String), waitingForAnswer }

public enum AgentEvent: Equatable, Sendable {
    case state(AgentState), heard(String), plan([String]), step(Int), action(String), say(String)
    case confirm(ConfirmRequest), confirmClosed, question(String), done(String), problem(String)
}

public actor Agent {
    public struct Options: Sendable {
        public var maxRounds = 40, confirmTimeout = 60.0, images = ProviderConfig.Images.always
        public var policy = SafetyPolicy(), speculative = true, voiceCanConfirm = true, language = "en-US"
        public init() {}
    }

    public nonisolated let gate: ControlGate
    public nonisolated let metrics: Metrics
    private let screen: ScreenObserving, hands: Actuating
    private var model: PlannerModel
    private var options: Options
    private let emit: @Sendable (AgentEvent) -> Void

    private var history: [String] = []
    private var goal = "", userWords = ""
    private var running: Task<Void, Never>?
    private var trace: Trace?
    private var nextID = 0
    private var state = AgentState.idle
    private var pendingConfirm: (id: Int, cont: CheckedContinuation<Bool, Never>)?
    private var preempted: String?                        // goal cut off by speech that may not be for us
    private var pausedGoal: String?                       // so a remark to someone else leaves a paused task paused
    private var guess: Guess?
    private struct Guess { var words: String; var observation: Observation; var stream: ModelStream; var sentAt: Double }

    public init(gate: ControlGate, metrics: Metrics, screen: ScreenObserving, hands: Actuating, model: PlannerModel,
                options: Options = Options(), emit: @escaping @Sendable (AgentEvent) -> Void) {
        self.gate = gate; self.metrics = metrics; self.screen = screen; self.hands = hands
        self.model = model; self.options = options; self.emit = emit
    }

    public func configure(model: PlannerModel? = nil, options: Options? = nil) {
        if let model { self.model = model; dropGuess() }
        if let options { self.options = options }
    }
    public var currentState: AgentState { state }
    public var isConfirming: Bool { pendingConfirm != nil }
    public var transcript: [String] { history }

    private func set(_ s: AgentState) { if s != state { state = s; emit(.state(s)) } }

    // MARK: Requests

    /// Start on a likely-finished sentence. Nothing is executed until `submit` confirms the words.
    public func speculate(_ words: String) async {
        guard options.speculative, state == .idle || state == .waitingForAnswer, guess == nil else { return }
        guard let obs = try? await screen.observe(display: nil, image: options.images == .always, after: nil) else { return }
        guard state == .idle || state == .waitingForAnswer, guess == nil else { return }
        let s = model.stream(ModelRequest(system: Prompt.system, user: Prompt.user(history: history + ["USER: \(words)"], goal: words, observation: obs, language: options.language), images: obs.images))
        guess = Guess(words: ScreenSnapshot.norm(words), observation: obs, stream: s, sentAt: ControlGate.now())
    }
    private func dropGuess() { guess?.stream.cancel(); guess = nil }

    /// A new request, or a correction if something is already running. Always takes over at once.
    public func submit(_ words: String, voice: Bool, lastWordAt: Double? = nil, local: ParsedAction? = nil) {
        let now = ControlGate.now()
        let busy = state == .thinking || state == .acting || state == .confirming
        var wasPaused = false
        if case .paused = state { wasPaused = true }
        // Speech during a task might be for someone else: keep the task so "ignore" can pick it up again.
        preempted = busy && voice && !Endpointer.startsWithInterjection(words) ? goal : nil
        pausedGoal = wasPaused ? goal : nil
        halt(outcome: "corrected")
        history.append((busy ? "USER (correction, while you were working on it): " : wasPaused ? "USER (after pausing you): " : "USER: ") + words)
        goal = busy || wasPaused || state == .waitingForAnswer ? "\(goal) [then the user said: \(words)]" : words
        userWords = busy || wasPaused || state == .waitingForAnswer ? userWords + " " + words : words
        if goal.count > 1500 { goal = String(goal.suffix(1500)) }
        emit(.heard(words))
        start(voice: voice, submitted: now, lastWord: lastWordAt, local: local, words: words)
    }

    public func resume() {
        guard case .paused = state, !goal.isEmpty else { return }
        history.append("NOTE: the user had control and has handed it back. The screen may have changed; carry on from what you see.")
        start(voice: false, submitted: ControlGate.now(), lastWord: nil, local: nil, words: goal)
    }

    private func start(voice: Bool, submitted: Double, lastWord: Double?, local: ParsedAction?, words: String) {
        nextID += 1
        var t = Trace(id: nextID, source: voice ? "voice" : "text")
        if let lastWord { t.mark(.lastWord, lastWord) }
        t.mark(.submitted, submitted); t.local = local != nil
        trace = t
        var use: Guess?
        if let g = guess { if g.words == ScreenSnapshot.norm(words), local == nil { use = g; guess = nil } else { dropGuess() } }
        let permit = gate.begin()
        set(.thinking)
        running = Task { await self.run(permit, local: local, guess: use) }
    }

    // MARK: Interruption

    /// The gate has normally been revoked already, synchronously, by the input tap. This tidies up.
    public func interrupted(_ why: StopReason) {
        guard state != .idle else { return }
        let had = goal
        switch why {
        case .stopped:
            halt(outcome: "stopped"); preempted = nil
            history.append("NOTE: the user pressed stop."); goal = ""; set(.idle)
        default:
            if case .paused = state { return }
            if state == .waitingForAnswer { return }
            halt(outcome: why.rawValue)
            guard !had.isEmpty else { set(.idle); return }
            set(.paused(why == .userInput ? "You have control" : "Paused"))
        }
    }

    private func halt(outcome: String) {
        gate.revoke()
        running?.cancel(); running = nil
        dropGuessIfRunning()
        closeConfirm(false)
        finishTrace(outcome)
    }
    private func dropGuessIfRunning() { if state != .idle && state != .waitingForAnswer { dropGuess() } }

    private func finishTrace(_ outcome: String) {
        guard var t = trace else { return }
        t.mark(.finished); t.outcome = outcome; metrics.record(t); trace = nil
    }

    // MARK: Confirmation

    public func answerConfirm(_ yes: Bool, id: Int? = nil, byVoice: Bool = false) {
        guard let p = pendingConfirm, id == nil || id == p.id else { return }
        if yes, byVoice, !options.voiceCanConfirm { emit(.problem("Click Allow to approve. Voice approval is turned off.")); return }
        closeConfirm(yes)
    }
    private func closeConfirm(_ yes: Bool) {
        guard let p = pendingConfirm else { return }
        pendingConfirm = nil; emit(.confirmClosed); p.cont.resume(returning: yes)
    }
    private func confirm(_ text: String, _ permit: Permit) async throws -> Bool {
        nextID += 1; let id = nextID
        permit.setAwaitingHuman(true); set(.confirming)
        let timeout = options.confirmTimeout
        let timer = Task { try await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); self.answerConfirm(false, id: id) }
        defer { timer.cancel() }
        let ok = await withCheckedContinuation { c in
            if !permit.isValid { c.resume(returning: false); return }
            pendingConfirm = (id, c); emit(.confirm(ConfirmRequest(id: id, text: text)))
        }
        permit.setAwaitingHuman(false)
        try permit.check()
        return ok
    }

    // MARK: The loop

    private enum Step { case next, look(Int?), end(String) }

    private func run(_ permit: Permit, local: ParsedAction?, guess: Guess?) async {
        do {
            if let local {
                let obs = try await screen.observe(display: nil, image: false, after: nil)
                try permit.check()
                trace?.mark(.firstAction)
                var r: (result: Outcome, declined: Bool) = (.stale, false)
                // The words were matched against an earlier snapshot; the same id must still carry that label.
                if case .element(let id)? = local.action.target, obs.snapshot.element(id)?.label != local.label {} else {
                    r = try await execute(local, obs, permit, appMayDiffer: false)
                }
                if r.declined { complete(permit, "declined", "Okay, I left that."); return }
                if r.result == .ok { complete(permit, "done", ""); return }
                if case .failed(let m) = r.result { throw ActionError(m) }
                // The label moved between hearing and clicking: let the model sort it out.
            }
            try await loop(permit, guess: guess)
        } catch {
            guard permit.isValid else { return }          // interrupted: whoever revoked owns the state
            permit.finish(); running = nil
            let text = (error as? ModelError)?.description ?? (error as? ActionError)?.description ?? "Something went wrong: \(error.localizedDescription)"
            history.append("NOTE: stopped by an error: \(text)")
            finishTrace("error"); emit(.problem(text))
            // Stay resumable: the work so far is still on screen.
            set(.paused("Couldn’t continue"))
        }
    }

    private func complete(_ permit: Permit, _ outcome: String, _ text: String) {
        guard permit.isValid else { return }
        permit.finish(); running = nil
        finishTrace(outcome); trim()
        if outcome == "ask" { set(.waitingForAnswer); emit(.question(text)) }
        else { goal = ""; set(.idle); if outcome == "failed" { emit(.problem(text)) } else { emit(.done(text)) } }
    }
    private func trim() { if history.count > 60 { history.removeFirst(history.count - 60) } }

    private func loop(_ permit: Permit, guess firstGuess: Guess?) async throws {
        var guess = firstGuess
        var lastActionAt: Double?, wantDisplay: Int?, wantImage = options.images == .always
        var silentRounds = 0, repeats: [String: Int] = [:]

        for _ in 0..<options.maxRounds {
            try permit.check()
            set(.thinking)
            let obs: Observation, stream: ModelStream
            if let g = guess {
                (obs, stream) = (g.observation, g.stream); guess = nil
                trace?.speculative = true; trace?.mark(.requestSent, g.sentAt)
            } else {
                obs = try await screen.observe(display: wantDisplay, image: wantImage, after: lastActionAt)
                try permit.check()
                stream = model.stream(ModelRequest(system: Prompt.system, user: Prompt.user(history: history, goal: goal, observation: obs, language: options.language), images: obs.images))
                trace?.mark(.requestSent)
            }
            defer { stream.cancel() }
            trace?.modelCalls += 1
            wantDisplay = nil

            var objects = ObjectStream(), parsedAny = false, pixelsMoved = false
            var next = Step.next
            reading: for try await chunk in stream.chunks {
                try permit.check()
                trace?.mark(.firstToken)
                for raw in objects.feed(chunk) {
                    try permit.check()
                    let p: ParsedAction
                    do { p = try ActionParser.parse(raw) }
                    catch { history.append("YOU: \(raw.prefix(200)) -> rejected: \(error)"); parsedAny = true; continue }
                    parsedAny = true
                    trace?.mark(.firstAction)

                    switch p.action {
                    case .look(let d): wantImage = options.images != .never; next = .look(d); break reading
                    case .done(let t): history.append("YOU: done: \(t)"); complete(permit, "done", t); return
                    case .fail(let t): history.append("YOU: could not do it: \(t)"); complete(permit, "failed", t); return
                    case .ask(let t): history.append("YOU asked: \(t)"); complete(permit, "ask", t); return
                    case .ignore:
                        if let g = preempted {          // the talk wasn't for us; pick the task back up
                            preempted = nil; goal = g
                            history.append("NOTE: that remark was not for you. Continue the task."); next = .look(nil); break reading
                        }
                        if !history.isEmpty { history.removeLast() }
                        if let g = pausedGoal { permit.finish(); running = nil; finishTrace("ignored"); goal = g; set(.paused("Paused")); return }
                        complete(permit, "ignored", ""); return
                    case .plan(let s): preempted = nil; emit(.plan(s)); history.append("YOU planned: " + s.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ")); continue
                    case .step(let n): emit(.step(n)); continue
                    case .say(let t): history.append("YOU said: \(t)"); emit(.say(t)); continue
                    case .wait(let ms): try await permit.sleep(Double(ms) / 1000); continue
                    default: break
                    }
                    preempted = nil

                    // A coordinate read off an image that no longer matches the screen is never clicked.
                    if pixelsMoved, usesPoint(p.action) {
                        history.append("YOU: \(raw) -> not run, the screen changed first. Look again.")
                        trace?.staleTargets += 1; next = .look(nil); break reading
                    }
                    let sig = "\(raw)#\(obs.snapshot.fingerprint)"
                    repeats[sig, default: 0] += 1
                    if repeats[sig]! > repeatLimit(p.action) { throw ActionError("I kept trying the same thing and the screen didn’t change, so I stopped.") }

                    let r = try await execute(p, obs, permit, appMayDiffer: pixelsMoved)
                    if p.action.isPhysical { lastActionAt = ControlGate.now(); if p.action.movesPixels { pixelsMoved = true } }
                    switch r.result {
                    case .ok: history.append("YOU: \(raw) -> ok")
                    case .stale:
                        trace?.staleTargets += 1
                        history.append("YOU: \(raw) -> not run, that element is gone. Look again."); next = .look(nil); break reading
                    case .failed(let m):
                        history.append("YOU: \(raw) -> not done: \(m)")
                        if r.declined { complete(permit, "declined", "Okay, I left that."); return }
                        next = .look(nil); break reading
                    }
                }
            }
            if case .look(let d) = next { wantDisplay = d; continue }
            if parsedAny { silentRounds = 0; continue }      // batch ended without "done": look at the result
            silentRounds += 1
            if silentRounds > 1 { throw ActionError("The model didn’t answer in a form I can act on. Try another model in Settings.") }
            history.append("NOTE: reply with JSON action lines only.")
        }
        throw ActionError("I stopped after \(options.maxRounds) rounds without finishing.")
    }

    private func usesPoint(_ a: AgentAction) -> Bool {
        func pt(_ t: Target?) -> Bool { if case .point? = t { return true }; return false }
        if case .drag(let f, let t) = a { return pt(f) || pt(t) }
        if case .mark = a { return pt(a.target) }
        return pt(a.target)
    }
    /// Pressing an arrow key twenty times in a game is normal; clicking one dead button four times is not.
    private func repeatLimit(_ a: AgentAction) -> Int { switch a { case .scroll, .key: return 25; default: return 3 } }

    private func execute(_ p: ParsedAction, _ obs: Observation, _ permit: Permit, appMayDiffer: Bool) async throws -> (result: Outcome, declined: Bool) {
        var target: ResolvedTarget?, end: ResolvedTarget?
        if let t = p.action.target {
            target = await hands.resolve(t, in: obs.snapshot)
            if target == nil { return (.stale, false) }
            // Same slot, different meaning ("Play" became "Delete"): not what the model chose.
            if case .element(let id) = t, let seen = obs.snapshot.element(id), let live = target?.element,
               !seen.label.isEmpty, seen.role != "field", live.label != seen.label { return (.stale, false) }
        }
        if case .drag(_, let to) = p.action {
            end = await hands.resolve(to, in: obs.snapshot)
            if end == nil { return (.stale, false) }
        }
        if p.action.isPhysical {
            let live = await hands.liveContext()
            try permit.check()
            // Another app jumped to the front since the screen was read: keys would land in the wrong place.
            if !appMayDiffer, live.bundleID != obs.snapshot.bundleID {
                if case .open = p.action {} else { return (.stale, false) }
            }
            // Judge where input will land now, not where it would have landed when the model looked.
            var now = obs.snapshot
            now.app = live.app; now.bundleID = live.bundleID; now.window = live.window
            let focus = live.focused
            var verdict = options.policy.assess(p, target: target, focused: focus, snapshot: now, userWords: userWords)
            if verdict == .allow, let end {      // dropping onto Trash is a delete
                verdict = options.policy.assess(p, target: end, focused: focus, snapshot: now, userWords: userWords)
            }
            switch verdict {
            case .allow: break
            case .deny(let why): emit(.say(why)); if trace != nil { trace!.actions += 1; trace!.failedActions += 1 }; return (.failed("blocked: \(why)"), false)
            case .confirm(let text):
                if try await !confirm(text, permit) { return (.failed("the user said no"), true) }
                // Approval covers what was shown, so check it is still the same thing.
                let after = await hands.liveContext()
                guard after.bundleID == live.bundleID, after.window == live.window, after.focused?.label == live.focused?.label else { return (.stale, false) }
                if let t = p.action.target {
                    let again = await hands.resolve(t, in: obs.snapshot)
                    guard let again, again.element?.label == target?.element?.label, again.element?.role == target?.element?.role else { return (.stale, false) }
                    target = again
                }
                if case .drag(_, let to) = p.action {
                    let again = await hands.resolve(to, in: obs.snapshot)
                    guard let again, again.element?.label == end?.element?.label else { return (.stale, false) }
                    end = again
                }
            }
        }
        try permit.check()
        var shown = p
        if shown.label.isEmpty { shown.label = String((target?.element?.label ?? "").prefix(60)) }      // never show an internal id
        set(.acting); emit(.action(shown.summary))
        let r = try await hands.perform(p, target: target, end: end, permit: permit)
        try permit.check()
        if r == .ok { trace?.mark(.firstEffect) }
        trace?.actions += 1
        if r != .ok { trace?.failedActions += 1 }
        return (r, false)
    }
}
