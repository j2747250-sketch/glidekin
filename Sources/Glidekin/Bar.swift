import AppKit
import SwiftUI
import GlidekinCore

@MainActor final class BarModel: ObservableObject {
    @Published var draft = ""
    @Published var state = AgentState.idle
    @Published var listening = false
    @Published var level = 0.0
    @Published var hearing = ""
    @Published var caption = ""
    @Published var isProblem = false
    @Published var plan: [String] = []
    @Published var step = 0
    @Published var confirm: ConfirmRequest?
    @Published var focusTick = 0
    var send: (String) -> Void = { _ in }
    var stop: () -> Void = {}, pauseOrResume: () -> Void = {}, mic: () -> Void = {}, close: () -> Void = {}
    var settings: () -> Void = {}
    var answer: (Bool) -> Void = { _ in }

    var busy: Bool { state == .thinking || state == .acting || state == .confirming }
    var paused: Bool { if case .paused = state { return true }; return false }
    var status: String {
        if !hearing.isEmpty { return hearing }
        switch state {
        case .idle: return caption
        case .thinking: return caption.isEmpty ? "Looking…" : caption
        case .acting: return caption
        case .confirming: return ""
        case .paused(let s): return isProblem ? caption : s + (listening ? ". Say “continue” or press play" : ". Press play to continue")
        case .waitingForAnswer: return caption
        }
    }
}

@MainActor struct BarView: View {
    @ObservedObject var m: BarModel
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    private let accent = Color(nsColor: glidekinAccent)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                indicator
                TextField("Ask, or tell your Mac what to do", text: $m.draft)
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                    .onSubmit { let t = m.draft.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { m.draft = ""; focused = false; m.send(t) } }
                if m.busy || m.paused {
                    button(m.paused ? "play.fill" : "pause.fill", m.paused ? "Continue" : "Pause", action: m.pauseOrResume)
                    button("stop.fill", "Stop (Esc twice)", tint: .red, action: m.stop)
                }
                button(m.listening ? "mic.fill" : "mic.slash", m.listening ? "Turn microphone off (⌘D)" : "Turn microphone on (⌘D)", tint: m.listening ? accent : .secondary, action: m.mic)
                    .keyboardShortcut("d", modifiers: .command)
                button("xmark", "Close", action: m.close)
            }
            .padding(.horizontal, 12).frame(height: 46)

            if let c = m.confirm { confirmation(c) }
            else if !m.status.isEmpty || !m.plan.isEmpty { progress }
        }
        .frame(width: 480)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.12)))
        .padding(14)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: m.focusTick) { focused = true }
    }

    private var indicator: some View {
        // Shows sound level while listening, so "is it hearing me?" is never a question.
        HStack(spacing: 2.5) {
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(m.isProblem ? Color.red : m.listening || m.busy ? accent : Color.secondary.opacity(0.5))
                    .frame(width: 3, height: m.listening ? 5 + 15 * min(1, m.level * [0.7, 1, 0.85, 0.6][i]) : 5)
            }
        }
        .frame(width: 24, height: 22).animation(still ? nil : .linear(duration: 0.08), value: m.level)
        .accessibilityLabel(m.listening ? "Listening" : "Microphone off")
    }

    private func button(_ icon: String, _ help: String, tint: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !m.status.isEmpty {
                Text(m.status).font(.system(size: 13)).foregroundStyle(m.isProblem ? Color.red : m.hearing.isEmpty ? Color.primary : Color.secondary).lineLimit(4).textSelection(.enabled)
            }
            ForEach(Array(m.plan.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 7) {
                    Image(systemName: i + 1 < m.step ? "checkmark.circle.fill" : i + 1 == m.step ? "circle.inset.filled" : "circle")
                        .font(.system(size: 11)).foregroundStyle(i + 1 <= m.step ? accent : .secondary)
                    Text(s).font(.system(size: 12.5)).foregroundStyle(i + 1 == m.step ? .primary : .secondary).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 12)
    }

    private func confirmation(_ c: ConfirmRequest) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(c.text).font(.system(size: 13.5, weight: .medium)).lineLimit(5).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Don’t allow") { m.answer(false) }
                Button("Allow") { m.answer(true) }.buttonStyle(.borderedProminent).tint(accent)
            }.controlSize(.regular)
        }.padding(.horizontal, 14).padding(.bottom, 12)
    }
}

/// Floats above everything without becoming the active app, so the window you're working in stays in front.
@MainActor final class BarPanel: NSPanel {
    private var takesKeys = false
    let model: BarModel
    private var host: NSHostingView<BarView>!
    private var topCenter = CGPoint.zero

    init(model: BarModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 508, height: 76), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true; level = .statusBar; hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]; isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        host = NSHostingView(rootView: BarView(m: model)); host.sizingOptions = [.intrinsicContentSize]
        contentView = host
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: self)
    }
    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }

    func fit() {
        host.layoutSubtreeIfNeeded()
        let s = host.fittingSize
        guard s.height > 0, abs(s.height - frame.height) > 0.5 || abs(s.width - frame.width) > 0.5 else { return }
        setFrame(NSRect(x: topCenter.x - s.width / 2, y: topCenter.y - s.height, width: s.width, height: s.height), display: true)
    }
    @objc private func moved() { topCenter = CGPoint(x: frame.midX, y: frame.maxY) }

    func show(typing: Bool) {
        if !isVisible {
            let mouse = NSEvent.mouseLocation
            let s = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
            topCenter = CGPoint(x: s.visibleFrame.midX, y: s.visibleFrame.maxY - 2)
            setFrameTopLeftPoint(NSPoint(x: topCenter.x - frame.width / 2, y: topCenter.y))
            fit()
        }
        orderFrontRegardless()
        if typing { takesKeys = true; makeKey(); model.focusTick += 1 }
    }
    /// Hands keyboard focus back to your app before anything is typed for you.
    func releaseKeyboard() {
        guard takesKeys || isKeyWindow else { return }
        takesKeys = false
        if isKeyWindow { makeFirstResponder(nil); orderOut(nil); orderFrontRegardless() }
    }
    /// Clicking the text field asks for the keyboard; clicking a button does not.
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown, !takesKeys, let v = contentView, e.locationInWindow.y > v.bounds.height - 62, e.locationInWindow.x < v.bounds.width - (model.busy || model.paused ? 150 : 90) {
            takesKeys = true; makeKey(); model.focusTick += 1
        }
        super.sendEvent(e)
    }
    override func cancelOperation(_ sender: Any?) { releaseKeyboard() }
}
