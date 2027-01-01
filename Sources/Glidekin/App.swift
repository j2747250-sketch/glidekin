import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import SwiftUI
import GlidekinCore

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let gate = ControlGate(), bar = BarModel(), permissions = Permissions()
    private let ax = AXReader(), capture = Capture(), overlay = Overlay(), apps = AppIndex(), voice = Voice()
    private let settingsBox = Locked(Config())
    private lazy var support: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Glidekin")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }()
    private lazy var metrics = Metrics(file: support.appendingPathComponent("metrics.jsonl"))
    private lazy var screen = MacScreen(ax: ax, capture: capture)
    private lazy var hands = Hands(ax: ax, screen: screen, overlay: overlay, apps: apps)
    private lazy var tap = InputTap(gate: gate, metrics: metrics)
    private lazy var diagnostics = Diagnostics(metrics: metrics, hands: hands, gate: gate)
    private var agent: Agent!, planner: HTTPPlanner?
    private var panel: BarPanel!, item: NSStatusItem!, windows: [String: NSWindow] = [:]
    private var ear = Endpointer(), ticker: Timer?, hotKey: EventHotKeyRef?
    private let mouth = AVSpeechSynthesizer()
    private var ownQuestion: ((Bool) -> Void)?, preparing = false
    private var resizer: AnyCancellable?, fitQueued = false
    private var settings: Config { settingsBox.value }

    // MARK: Launch

    func applicationDidFinishLaunching(_ n: Notification) {
        adoptOldSettings()
        if let d = UserDefaults.standard.data(forKey: "settings") { settingsBox.value = Config.decode(d) }
        NSApp.mainMenu = Self.menu()
        let box = settingsBox
        screen.blocked = { box.value.blockedApps }; capture.blocked = { box.value.blockedApps }
        hands.pace = { box.value.pace.factor }; hands.usePress = { box.value.preferAccessibilityPress }
        hands.policy = { SafetyPolicy(level: box.value.safety, blockedApps: box.value.blockedApps) }

        // Parakeet replaced Apple's recogniser as the default in 0.3; move existing setups over once.
        if !CommandLine.arguments.contains("--smoke"), !UserDefaults.standard.bool(forKey: "parakeetDefault") {
            UserDefaults.standard.set(true, forKey: "parakeetDefault")
            if settings.speech == .apple { settingsBox.value.speech = .parakeet; UserDefaults.standard.set(try? settings.encoded(), forKey: "settings") }
        }

        // One ordered queue from the agent to the interface; separate tasks could arrive shuffled.
        let (events, push) = AsyncStream<AgentEvent>.makeStream()
        agent = Agent(gate: gate, metrics: metrics, screen: screen, hands: hands, model: makePlanner(), options: options()) { push.yield($0) }
        Task { for await e in events { show(e) } }

        panel = BarPanel(model: bar); hands.bar = panel
        wireBar(); wireInput(); wireVoice()
        overlay.rebuild()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.menuIcon()
        item.menu = statusMenu()
        registerHotKey()
        Task.detached { [apps] in apps.refresh() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }
                // Coordinates from before the change are meaningless now.
                if self.gate.revoke() { Task { await self.agent.interrupted(.paused) } }
                self.overlay.rebuild(); Task { try? await self.capture.rebuild() } }
        }
        if CommandLine.arguments.contains("--smoke") { smoke(); return }
        permissions.watch()
        if permissions.ready { ready() } else { welcome() }
    }

    /// Versions before 0.2 were called Updraft. Bring their settings and key across once.
    private func adoptOldSettings() {
        let now = UserDefaults.standard
        guard !CommandLine.arguments.contains("--smoke"), now.data(forKey: "settings") == nil,
              let d = UserDefaults(suiteName: "dev.updraft.mac")?.data(forKey: "settings") else { return }
        now.set(d, forKey: "settings")
        for account in Set([URL(string: Config.decode(d).provider.baseURL)?.host ?? "", "api.openai.com"]) where !account.isEmpty && Keychain.get(account).isEmpty {
            let old = Keychain.get(account, service: "dev.updraft.keys")
            if !old.isEmpty { Keychain.set(old, account) }
        }
    }

    private func ready() {
        guard tap.start() else { say("Glidekin can’t watch for your mouse and keyboard yet. Turn Accessibility off and on again for it.", problem: true); panel.show(typing: false); return }
        if settings.provider.model.isEmpty || (Keychain.get(host).isEmpty && !settings.provider.isLocal) { openSettings() } else { open(typing: true) }
    }
    private var host: String { URL(string: settings.provider.baseURL)?.host ?? "" }
    private func makePlanner() -> HTTPPlanner { let p = HTTPPlanner(config: settings.provider, key: Keychain.get(host)); planner = p; return p }
    private func options() -> Agent.Options {
        var o = Agent.Options(); o.images = settings.provider.images; o.speculative = settings.speculativeStart; o.voiceCanConfirm = settings.voiceCanConfirm
        o.language = settings.language
        o.policy = SafetyPolicy(level: settings.safety, blockedApps: settings.blockedApps); return o
    }
    func applicationSupportsSecureRestorableState(_ a: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows f: Bool) -> Bool { toggleBar(); return false }
    func applicationWillTerminate(_ n: Notification) { gate.revoke(); voice.stop() }

    // MARK: Wiring

    private func wireBar() {
        bar.send = { [weak self] t in self?.request(t, voice: false, lastWord: nil) }
        bar.stop = { [weak self] in self?.stopAll() }
        bar.pauseOrResume = { [weak self] in guard let self else { return }
            if self.bar.paused { self.resume() } else { self.pause(.paused) } }
        bar.mic = { [weak self] in guard let self else { return }; self.bar.listening ? self.stopListening() : self.listen() }
        bar.close = { [weak self] in self?.close() }
        bar.settings = { [weak self] in self?.openSettings() }
        bar.answer = { [weak self] y in guard let self else { return }; if let f = self.ownQuestion { self.ownQuestion = nil; self.bar.confirm = nil; f(y); return }; Task { await self.agent.answerConfirm(y) } }
        // Any visible change may alter the bar's height.
        // Not `objectWillChange.values`: that publisher ignores back-pressure and the async bridge traps on it.
        resizer = bar.objectWillChange.sink { [weak self] _ in
            guard let self, !self.fitQueued else { return }
            self.fitQueued = true
            DispatchQueue.main.async { self.fitQueued = false; self.panel.fit() }      // after SwiftUI has applied the change
        }
    }

    private func wireInput() {
        tap.onYield = { [weak self] in DispatchQueue.main.async { self?.pause(.userInput) } }
        tap.onDoubleEscape = { [weak self] in DispatchQueue.main.async { self?.stopAll() } }
        tap.onTapLost = { [weak self] in DispatchQueue.main.async { self?.pause(.paused); self?.say("Paused: macOS briefly stopped Glidekin from seeing your input.", problem: true) } }
    }

    private func pause(_ why: StopReason) { gate.revoke(); overlay.freeze(); mouth.stopSpeaking(at: .immediate); Task { await agent.interrupted(why) } }
    private func stopAll() { gate.revoke(); overlay.freeze(); overlay.clearMarks(); mouth.stopSpeaking(at: .immediate); ear.reset(); bar.hearing = ""; Task { await agent.interrupted(.stopped) } }
    private func resume() { panel.releaseKeyboard(); Task { await agent.resume() } }

    // MARK: Requests

    private func request(_ text: String, voice byVoice: Bool, lastWord: Double?) {
        let intent = LocalIntents.match(text, snapshot: screen.last.flatMap { ControlGate.now() - $0.at < 5 ? $0.snap : nil }, isApp: { [apps] in apps.find($0) != nil })
        let state = bar.state
        switch intent {
        case .stop: stopAll(); return
        case .clearMarks: overlay.clearMarks(); if !bar.busy { return }
        case .pause: if bar.busy { pause(.paused) }; return
        case .resume where bar.paused: resume(); return
        case .yes where state == .confirming: Task { await agent.answerConfirm(true, byVoice: byVoice) }; return
        case .no where state == .confirming: Task { await agent.answerConfirm(false) }; return
        case .yes where state == .idle, .no where state == .idle, .resume where state == .idle: return
        default: break
        }
        var local: ParsedAction?
        if case .act(let a)? = intent, !bar.busy, !bar.paused { local = a }
        panel.releaseKeyboard(); overlay.clearMarks()
        bar.plan = []; bar.step = 0; bar.isProblem = false; bar.caption = ""
        Task { await agent.submit(text, voice: byVoice, lastWordAt: lastWord, local: local) }
    }

    private func say(_ t: String, problem: Bool = false) {
        bar.caption = t; bar.isProblem = problem
        guard settings.speakReplies, !t.isEmpty, !problem else { return }
        let u = AVSpeechUtterance(string: t); u.voice = AVSpeechSynthesisVoice(language: settings.language); u.rate = 0.54; mouth.speak(u)
    }

    private func show(_ e: AgentEvent) {
        switch e {
        case .state(let s):
            bar.state = s
            if s == .thinking { bar.isProblem = false; if tap.isRunning == false { _ = tap.start() } }
            if s == .idle || s == .waitingForAnswer { overlay.fadeSoon() }
            if case .paused = s { overlay.freeze() }
        case .heard(let t): bar.caption = t
        case .plan(let p): bar.plan = p; bar.step = 1
        case .step(let n): bar.step = n
        case .action(let t): bar.caption = t
        case .say(let t), .question(let t): say(t)
        case .confirm(let c): bar.confirm = c; panel.show(typing: false); if settings.speakReplies { say(c.text) }
        case .confirmClosed: bar.confirm = nil
        case .done(let t): if !bar.plan.isEmpty { bar.step = bar.plan.count + 1 }; say(t)
        case .problem(let t): say(t, problem: true)
        }
    }

    // MARK: Voice

    private func wireVoice() {
        voice.onLevel = { [weak self] l in DispatchQueue.main.async { guard let self, abs(self.bar.level - l) > 0.03 else { return }; self.bar.level = l } }
        voice.onProblem = { [weak self] t in DispatchQueue.main.async { self?.stopListening(); self?.say(t, problem: true) } }
        voice.onPartial = { [weak self] t in DispatchQueue.main.async { self?.heard(t) } }
    }

    private func heard(_ t: String) {
        guard bar.listening else { return }
        if mouth.isSpeaking {
            // Don't answer our own voice, but always let you cut in.
            guard Endpointer.startsWithInterjection(t) else { return }
            mouth.stopSpeaking(at: .immediate)
        }
        if ear.pending.isEmpty {
            // First word: get everything warm while you are still speaking.
            planner?.warmUp()
            Task { _ = try? await screen.observe(display: nil, image: false, after: nil) }
        }
        bar.hearing = t
        if case .hold = ear.update(t, at: ControlGate.now()), bar.state == .thinking || bar.state == .acting { pause(.paused) }
    }

    private func listen() {
        Task {
            guard !preparing else { return }
            let parakeet = settings.speech == .parakeet && ParakeetSupport.covers(settings.language)
            if let p = await Voice.authorize(apple: settings.speech != .openAI && !parakeet) { say(p, problem: true); return }
            if parakeet, await !ParakeetSupport.isReady() {
                if !ParakeetSupport.isInstalled(settings.language) {
                    let yes = await withCheckedContinuation { c in
                        ownQuestion = { c.resume(returning: $0) }
                        bar.confirm = ConfirmRequest(id: -1, text: "Voice needs a speech model that runs on your Mac. It’s a one-time download of about 600 MB. Download it now?")
                    }
                    guard yes else { say("Voice is off. To use Apple’s speech recognition instead, open Settings > Voice."); return }
                }
                preparing = true; defer { preparing = false }
                say("Getting voice ready. The first time can take a few minutes.")
                do {
                    try await ParakeetSupport.load(settings.language) { [weak self] f in
                        DispatchQueue.main.async { guard let self, self.preparing, f < 1 else { return }; self.bar.caption = "Getting voice ready: \(Int(f * 100))%" }
                    }
                } catch { say("The voice model couldn’t be set up: \(error.localizedDescription)", problem: true); return }
                say("")
            }
            do {
                try voice.start(settings, key: Keychain.get("api.openai.com"), vocabulary: ["Glidekin"] + apps.names)
                bar.listening = true; bar.isProblem = false; ear.reset()
                ticker?.invalidate()
                let t = Timer(timeInterval: 0.02, repeats: true) { [weak self = self] _ in MainActor.assumeIsolated { self?.tick() } }
                RunLoop.main.add(t, forMode: .common); ticker = t
            } catch { say(error.localizedDescription, problem: true) }
        }
    }
    private func stopListening() { voice.stop(); ticker?.invalidate(); ticker = nil; bar.listening = false; bar.hearing = ""; bar.level = 0; ear.reset() }

    private func tick() {
        let last = ear.lastChange
        let snap = screen.last?.snap
        let signal = ear.tick(at: ControlGate.now(), stillTalking: voice.stillTalking) { [apps] in LocalIntents.match($0, snapshot: snap, isApp: { apps.find($0) != nil }) != nil }
        switch signal {
        case .speculate(let t): if bar.state == .idle || bar.state == .waitingForAnswer { Task { await agent.speculate(t) } }
        case .final(let t): bar.hearing = ""; voice.nextUtterance(); request(t, voice: true, lastWord: last)
        default: break
        }
        if settings.resumeAfterIdle > 0, bar.state == .paused("You have control"), ear.pending.isEmpty, ControlGate.now() - tap.lastHuman > settings.resumeAfterIdle { resume() }
    }

    // MARK: Bar, menu, windows

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            let c = Unmanaged<AppController>.fromOpaque(me!).takeUnretainedValue()
            DispatchQueue.main.async { c.toggleBar() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        if RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey), EventHotKeyID(signature: 0x55504454, id: 1), GetApplicationEventTarget(), 0, &hotKey) != noErr {
            say("Control-Space is taken by another app. Open Glidekin from the menu bar instead.", problem: true)
        }
    }

    @objc func toggleBar() {
        guard permissions.ready || CommandLine.arguments.contains("--smoke") else { welcome(); return }
        panel.isVisible && !bar.busy ? close() : open(typing: true)
    }
    /// Only while the bar is open is the screen captured at all.
    private func open(typing: Bool) {
        panel.show(typing: typing)
        planner?.warmUp()
        let s = settings
        if s.speech == .parakeet, ParakeetSupport.covers(s.language), ParakeetSupport.isInstalled(s.language) { Task.detached { try? await ParakeetSupport.load(s.language) } }
        capture.onProblem = { [weak self] t in DispatchQueue.main.async { self?.say(t, problem: true) } }
        Task { do { try await capture.start() } catch { say("Glidekin can’t see the screen. Allow Screen Recording, then restart Glidekin.", problem: true) } }
    }
    private func close() { stopAll(); stopListening(); panel.releaseKeyboard(); panel.orderOut(nil); Task { await capture.stop() } }

    /// The two cursors from the app icon, as a template so macOS tints it for light and dark menu bars.
    private static func menuIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            func cursor(_ x: Double, _ y: Double, _ k: Double, fill: Bool) {
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x, y: y)); p.line(to: NSPoint(x: x + 22 * k, y: y + 9 * k))
                p.line(to: NSPoint(x: x + 12 * k, y: y + 12.5 * k)); p.line(to: NSPoint(x: x + 8.5 * k, y: y + 22 * k)); p.close()
                p.lineJoinStyle = .round; p.lineWidth = 1.2; NSColor.black.set()
                if fill { p.fill() }; p.stroke()
            }
            cursor(1.2, 9, 0.29, fill: false); cursor(6.4, 1.8, 0.48, fill: true)
            return true
        }
        img.isTemplate = true; img.accessibilityDescription = "Glidekin"
        return img
    }

    private func statusMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ t: String, _ s: Selector, _ k: String = "") { let i = NSMenuItem(title: t, action: s, keyEquivalent: k); i.target = self; m.addItem(i) }
        add("Open Glidekin  (⌃Space)", #selector(toggleBar)); add("Stop everything", #selector(menuStop)); m.addItem(.separator())
        add("Settings…", #selector(openSettings), ","); add("Diagnostics…", #selector(openDiagnostics)); add("Permissions…", #selector(welcome)); m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit Glidekin", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")); return m
    }
    /// Without an Edit menu, paste doesn't work in the settings fields.
    private static func menu() -> NSMenu {
        let main = NSMenu(), i = NSMenuItem(), e = NSMenu(title: "Edit"); i.submenu = e; main.addItem(i)
        for (t, s, k) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] { e.addItem(NSMenuItem(title: t, action: Selector((s)), keyEquivalent: k)) }
        return main
    }
    @objc private func menuStop() { stopAll() }

    private func window<V: View>(_ id: String, _ title: String, _ v: V) {
        windows[id]?.close()
        let w = NSWindow(contentViewController: NSHostingController(rootView: v))
        w.title = title; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false; w.center()
        windows[id] = w; NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil)
    }
    @objc private func openSettings() {
        pause(.paused)
        window("settings", "Glidekin Settings", SettingsView(s: settings) { [weak self] s in
            guard let self else { return }
            self.settingsBox.value = s; UserDefaults.standard.set(try? s.encoded(), forKey: "settings")
            let p = self.makePlanner(), o = self.options(), again = self.bar.listening
            Task { await self.agent.configure(model: p, options: o); try? await self.capture.rebuild() }
            if again { self.stopListening(); self.listen() }
            self.windows["settings"]?.close(); self.bar.isProblem = false; self.bar.caption = ""; self.open(typing: false)
        })
    }
    @objc private func openDiagnostics() { _ = tap.start(); window("diagnostics", "Glidekin Diagnostics", DiagnosticsView(d: diagnostics, log: support.appendingPathComponent("metrics.jsonl"))) }
    @objc private func welcome() {
        permissions.watch()
        window("welcome", "Welcome", WelcomeView(p: permissions, done: { [weak self] in self?.windows["welcome"]?.close(); self?.ready() }, relaunch: { [weak self] in self?.relaunch() }))
    }
    private func relaunch() {
        let c = NSWorkspace.OpenConfiguration(); c.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c) { _, _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
    }

    // MARK: Build check (no permissions, no network): draws each bar state to a PNG and quits.

    private func smoke() {
        let dir = URL(fileURLWithPath: CommandLine.arguments.last!.hasPrefix("/") ? CommandLine.arguments.last! : NSTemporaryDirectory())
        func shot(_ name: String) {
            panel.show(typing: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.25)); panel.fit(); RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            guard let v = panel.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: r)
            try? r.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("glidekin-\(name).png"))
        }
        shot("idle")
        for c in "typing quickly" { bar.draft.append(c); bar.level = Double.random(in: 0...1); bar.isProblem.toggle() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1)); bar.draft = ""; bar.isProblem = false; bar.level = 0
        bar.state = .acting; bar.listening = true; bar.level = 0.7; bar.caption = "Click “New Note”"; bar.plan = ["Open Notes", "Write the list", "Pin the note"]; bar.step = 2; shot("working")
        bar.plan = []; bar.state = .confirming; bar.confirm = ConfirmRequest(id: 1, text: "Click “Send” in Mail"); shot("confirm")
        bar.confirm = nil; bar.state = .paused("You have control"); shot("paused")
        let lines = ["displays: \(Capture.displays().map { "\($0.index) \($0.frame)" })", "apps found: \(apps.names.count)", "accessibility: \(AXIsProcessTrusted())", "screen recording: \(CGPreflightScreenCaptureAccess())", "smoke ok"]
        try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("glidekin-smoke.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }
}

final class Locked<V>: @unchecked Sendable {
    private let lock = NSLock(); private var v: V
    init(_ v: V) { self.v = v }
    var value: V { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
}
