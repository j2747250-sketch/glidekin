import AppKit
import SwiftUI
import GlidekinCore

// MARK: Permissions

@MainActor final class Permissions: ObservableObject {
    @Published var accessibility = false
    @Published var screen = false
    private var timer: Timer?
    func refresh() { accessibility = AXIsProcessTrusted(); screen = CGPreflightScreenCaptureAccess() }
    func watch() { refresh(); timer?.invalidate(); timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } } }
    var ready: Bool { accessibility && screen }
    func askAccessibility() { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary); open("Privacy_Accessibility") }
    func askScreen() { CGRequestScreenCaptureAccess(); open("Privacy_ScreenCapture") }
    private func open(_ pane: String) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!) }
}

@MainActor struct WelcomeView: View {
    @ObservedObject var p: Permissions
    var done: () -> Void, relaunch: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Set up Glidekin").font(.system(size: 22, weight: .bold))
            row("Accessibility", "Click, type, read button names, and notice when you take over.", p.accessibility, p.askAccessibility)
            row("Screen Recording", "See your screen while Glidekin is open. Frames stay in memory and go only to the model you choose.", p.screen, p.askScreen)
            Text("The microphone is asked for the first time you turn it on. macOS may need Glidekin to restart after you allow Screen Recording.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Button("Restart Glidekin", action: relaunch); Spacer(); Button("Continue", action: done).buttonStyle(.borderedProminent).disabled(!p.ready) }
        }.padding(24).frame(width: 460)
    }
    private func row(_ t: String, _ d: String, _ ok: Bool, _ ask: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(ok ? .green : .secondary)
            VStack(alignment: .leading, spacing: 3) { Text(t).font(.headline); Text(d).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Spacer(); if !ok { Button("Allow…", action: ask) }
        }
    }
}

// MARK: Settings

/// Holds the form's values. An observable object rather than @State, because in recent SDKs @State is a
/// macro whose plugin ships only with full Xcode, and this builds with Command Line Tools alone.
@MainActor final class SettingsForm: ObservableObject {
    @Published var s: Config
    @Published var key = ""
    @Published var speechKey = ""
    @Published var note = ""
    init(_ s: Config) { self.s = s }
}

@MainActor struct SettingsView: View {
    @ObservedObject private var f: SettingsForm
    private let save: (Config) -> Void
    init(s: Config, save: @escaping (Config) -> Void) { f = SettingsForm(s); self.save = save }
    private var s: Config { get { f.s } nonmutating set { f.s = newValue } }
    private var key: String { get { f.key } nonmutating set { f.key = newValue } }
    private var speechKey: String { get { f.speechKey } nonmutating set { f.speechKey = newValue } }
    private var note: String { get { f.note } nonmutating set { f.note = newValue } }
    private var account: String { URL(string: s.provider.baseURL)?.host ?? "" }

    var body: some View {
        TabView {
            Form {
                Menu("Use a preset") { ForEach(ProviderConfig.presets, id: \.name) { p in Button(p.name) { s.provider = p.config; loadKey() } } }
                Picker("API", selection: $f.s.provider.kind) {
                    Text("OpenAI Responses").tag(ProviderConfig.Kind.openAIResponses); Text("Anthropic Messages").tag(ProviderConfig.Kind.anthropic); Text("Chat Completions (most others)").tag(ProviderConfig.Kind.chatCompletions)
                }
                TextField("Address", text: $f.s.provider.baseURL).onSubmit(loadKey)
                TextField("Model", text: $f.s.provider.model)
                SecureField(s.provider.isLocal ? "API key (not needed for local models)" : "API key", text: $f.key)
                TextField("Reasoning effort (blank to leave out)", text: $f.s.provider.effort)
                Picker("Screen images", selection: $f.s.provider.images) {
                    Text("Always (most reliable)").tag(ProviderConfig.Images.always); Text("Only when the model asks").tag(ProviderConfig.Images.whenNeeded); Text("Never (text-only models)").tag(ProviderConfig.Images.never)
                }
                Toggle("Start thinking before I finish speaking", isOn: $f.s.speculativeStart)
                Text("Saves up to half a second. Uses extra tokens when you keep talking.").font(.caption).foregroundStyle(.secondary)
            }.formStyle(.grouped).tabItem { Label("Model", systemImage: "cpu") }
            Form {
                Picker("Speech recognition", selection: $f.s.speech) { Text("Parakeet, on this Mac").tag(SpeechKind.parakeet); Text("Apple, on this Mac").tag(SpeechKind.apple); Text("OpenAI, streaming").tag(SpeechKind.openAI) }
                TextField("Language", text: $f.s.language, prompt: Text("en-IN, hi-IN, en-US"))
                if s.speech == .parakeet {
                    Text(ParakeetSupport.covers(s.language) ? "English and 24 other European languages. Uses a model of about 600 MB, downloaded once." : "Parakeet doesn’t cover this language, so Apple’s recogniser will be used.").font(.caption).foregroundStyle(.secondary)
                } else if s.speech == .apple { Toggle("Allow Apple’s servers when this language isn’t available on the Mac", isOn: $f.s.allowAppleCloudSpeech) }
                else { TextField("Speech model", text: $f.s.speechModel); SecureField("OpenAI key", text: $f.speechKey) }
                Toggle("Speak replies aloud", isOn: $f.s.speakReplies)
            }.formStyle(.grouped).tabItem { Label("Voice", systemImage: "waveform") }
            Form {
                Picker("Action speed", selection: $f.s.pace) { Text("Fast").tag(Pace.fast); Text("Natural").tag(Pace.natural); Text("Deliberate").tag(Pace.deliberate) }
                Picker("Ask before", selection: $f.s.safety) { Text("Sending, paying, deleting, sharing, installing").tag(SafetyPolicy.Level.standard); Text("Every click and keystroke").tag(SafetyPolicy.Level.strict) }
                Toggle("Let me approve by voice", isOn: $f.s.voiceCanConfirm)
                Picker("After I use the mouse or keyboard", selection: $f.s.resumeAfterIdle) { Text("Wait until I say continue").tag(0.0); Text("Carry on after 3 seconds").tag(3.0); Text("Carry on after 8 seconds").tag(8.0) }
                Section("Protected apps, one bundle ID per line. Never seen, never controlled.") {
                    TextEditor(text: Binding(get: { s.blockedApps.joined(separator: "\n") }, set: { s.blockedApps = $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) } }))
                        .font(.system(size: 12, design: .monospaced)).frame(height: 110)
                }
            }.formStyle(.grouped).tabItem { Label("Control", systemImage: "cursorarrow.motionlines") }
        }
        .frame(width: 540, height: 470)
        .safeAreaInset(edge: .bottom) {
            HStack { Text(note).font(.callout).foregroundStyle(.red); Spacer(); Button("Save", action: commit).buttonStyle(.borderedProminent).keyboardShortcut("s") }.padding(12)
        }
        .onAppear { loadKey(); speechKey = Keychain.get("api.openai.com") }
    }
    private func loadKey() { key = Keychain.get(account) }
    private func commit() {
        do { try s.provider.validate() } catch { note = "\(error)"; return }
        if s.speech == .openAI { Keychain.set(speechKey, "api.openai.com") }
        guard s.speech == .openAI && account == "api.openai.com" ? true : Keychain.set(key, account) else { note = "The key couldn’t be saved to your Keychain."; return }
        note = ""; save(s)
    }
}

// MARK: Diagnostics

@MainActor final class Diagnostics: ObservableObject {
    @Published var text = ""
    @Published var running = false
    let metrics: Metrics, hands: Hands, gate: ControlGate
    init(metrics: Metrics, hands: Hands, gate: ControlGate) { self.metrics = metrics; self.hands = hands; self.gate = gate }
    private var extra = ""
    func refresh() { text = metrics.report() + (extra.isEmpty ? "" : "\n\n" + extra) }

    private final class Dot: NSView {
        let id: Int, hit: (Int) -> Void
        init(_ id: Int, _ f: NSRect, _ hit: @escaping (Int) -> Void) { self.id = id; self.hit = hit; super.init(frame: f); wantsLayer = true; layer?.cornerRadius = f.width / 2; layer?.backgroundColor = glidekinAccent.cgColor }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
        override func mouseDown(with e: NSEvent) { hit(id); layer?.backgroundColor = NSColor.systemGreen.cgColor }
    }

    /// Real clicks on real 16-point targets on every display, then real interruptions. No model involved.
    func selfTest() async {
        guard !running else { return }
        running = true; defer { running = false; refresh() }
        extra = ""; text = "Testing. Keep your hands off the mouse for a few seconds…"
        var windows: [NSWindow] = [], hits: [Int: Int] = [:], targets: [(Int, Pt)] = []
        let H = Double(NSScreen.screens.first?.frame.height ?? 0)
        for (k, s) in NSScreen.screens.enumerated() {
            let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false; w.level = .floating; w.backgroundColor = NSColor.black.withAlphaComponent(0.75); w.isOpaque = false
            let v = NSView(frame: NSRect(origin: .zero, size: s.frame.size)); w.contentView = v
            // The Dock and menu bar sit above this window, so a target under them would click the Dock instead.
            let free = s.visibleFrame.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY).insetBy(dx: 24, dy: 24)
            for r in 0..<4 { for c in 0..<4 {
                let id = k * 100 + r * 4 + c, x = free.minX + free.width * Double(c) / 3, y = free.minY + free.height * Double(r) / 3
                v.addSubview(Dot(id, NSRect(x: x - 8, y: y - 8, width: 16, height: 16)) { hits[$0, default: 0] += 1 })
                targets.append((id, Pt(s.frame.minX + x, Geo.flipY(s.frame.minY + y, primaryHeight: H))))
            } }
            w.setFrame(s.frame, display: true); w.orderFrontRegardless(); windows.append(w)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        var times: [Double] = [], interrupted = false
        for (_, p) in targets.shuffled() {
            let permit = gate.begin(motionGrace: 0), t = ControlGate.now()
            do {
                let d = hands.overlay.glide(to: p, pace: 0.55); try await permit.sleep(d)
                try await hands.realClick(p, permit); times.append((ControlGate.now() - t) * 1000)
            } catch { interrupted = true; break }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let once = targets.filter { hits[$0.0] == 1 }.count, twice = hits.values.filter { $0 > 1 }.count

        // Unmarked events look exactly like a person's, so they travel the true interruption path.
        var yields: [Double] = [], missed = 0
        if !interrupted {
            for i in 0..<30 {
                let permit = gate.begin(motionGrace: 0)
                let moving = Task { while permit.isValid { _ = hands.overlay.glide(to: Pt(200 + Double(i % 5) * 100, 300), pace: 1); try? await Task.sleep(nanoseconds: 5_000_000) } }
                try? await Task.sleep(nanoseconds: 25_000_000)
                let at = CGEvent(source: nil)?.location ?? .zero
                let e = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: at.x + (i % 2 == 0 ? 8 : -8), y: at.y), mouseButton: .left)
                e?.setIntegerValueField(.mouseEventDeltaX, value: 8)
                let t = ControlGate.now(); e?.post(tap: .cghidEventTap)
                while permit.isValid, ControlGate.now() - t < 0.5 { await Task.yield() }
                if permit.isValid { missed += 1; gate.revoke() } else { yields.append((ControlGate.now() - t) * 1000) }
                moving.cancel()
            }
        }
        windows.forEach { $0.orderOut(nil) }; hands.overlay.fadeSoon(after: 0.2)
        var out = ["SELF-TEST on \(NSScreen.screens.count) display(s)"]
        if interrupted { out.append("Stopped early because you moved the mouse. Run it again.") }
        out.append("Targets hit exactly once: \(once) of \(targets.count)   double-hits: \(twice)")
        if let s = Stats(times) { out.append(String(format: "Flight plus click: p50 %.0f ms   p95 %.0f ms", s.p50, s.p95)) }
        if let s = Stats(yields) { out.append(String(format: "Mouse moved to control returned: p50 %.1f ms   p95 %.1f ms   max %.1f ms   missed %d", s.p50, s.p95, s.max, missed)) }
        else if !interrupted { out.append("Mouse movement was not noticed. Check Accessibility permission.") }
        extra = out.joined(separator: "\n")
    }
}

@MainActor struct DiagnosticsView: View {
    @ObservedObject var d: Diagnostics
    var log: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView { Text(d.text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            HStack {
                Button("Run self-test") { Task { await d.selfTest() } }.disabled(d.running)
                Button("Refresh") { d.refresh() }
                Spacer()
                Button("Show log file") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
            }
            Text("Timings and counts only. Nothing you say, type or see is logged.").font(.caption).foregroundStyle(.secondary)
        }.padding(18).frame(width: 700, height: 360).onAppear { d.refresh() }
    }
}
