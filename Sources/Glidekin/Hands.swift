import AppKit
import Carbon.HIToolbox
import GlidekinCore

/// Moves, clicks and types. Every event goes through the permit, and every target is read again
/// at the end of the cursor's flight, directly before the click.
final class Hands: Actuating, @unchecked Sendable {
    let ax: AXReader, screen: MacScreen, overlay: Overlay, apps: AppIndex
    @MainActor weak var bar: BarPanel?
    var pace: @Sendable () -> Double = { 1 }
    var usePress: @Sendable () -> Bool = { true }
    var policy: @Sendable () -> SafetyPolicy = { SafetyPolicy() }
    private let source = CGEventSource(stateID: .privateState)

    init(ax: AXReader, screen: MacScreen, overlay: Overlay, apps: AppIndex) { self.ax = ax; self.screen = screen; self.overlay = overlay; self.apps = apps }

    // MARK: Actuating

    func resolve(_ t: Target, in s: ScreenSnapshot) async -> ResolvedTarget? {
        switch t {
        case .element(let id):
            guard let e = await ax.live(id) else { return nil }
            return ResolvedTarget(point: e.frame.center, element: e)
        case .point(let x, let y, let d):
            // Displays are read again: one may have been unplugged since the picture was taken.
            let seen = s.displays.first { $0.index == d ?? s.activeDisplay }
            guard let seen, let now = Capture.displays().first(where: { $0.systemID == seen.systemID }), now.frame == seen.frame else { return nil }
            let p = Geo.global(nx: x, ny: y, on: now)
            return ResolvedTarget(point: p, element: await ax.hit(p, notOurs: ProcessInfo.processInfo.processIdentifier))
        }
    }
    func liveContext() async -> LiveContext { await ax.context(screen.frontApp()) }

    func perform(_ p: ParsedAction, target: ResolvedTarget?, end: ResolvedTarget?, permit: Permit) async throws -> Outcome {
        switch p.action {
        case .click(let t, let right, let count):
            guard let target else { return .stale }
            return try await click(t, target, right: right, count: count, permit)
        case .type(let text, let into, let replace):
            if let into, let target {
                if case .element(let id) = into, target.element?.role == "field", await ax.focus(id) { try await travel(to: target.point, permit) }
                else { let r = try await click(into, target, right: false, count: 1, permit); if r != .ok { return r } }
                try await permit.sleep(0.05)
                let now = await liveContext().focused
                if now?.secure == true { return .failed("that is a password field") }
                if replace {
                    // Select-all anywhere but in a text field would hit the whole page or document.
                    guard now?.role == "field", let a = Self.code("a") else { return .failed("the text field did not take focus, so nothing was replaced") }
                    await letGoOfKeyboard()
                    try permit.post { self.tap(a, Self.flags(["cmd"])) }
                    try await permit.sleep(0.05)
                }
            }
            return try await type(text, permit)
        case .key(let k):
            guard let c = KeyCombo(k), let code = Self.code(c.key) else { return .failed("unknown key") }
            await letGoOfKeyboard()
            try permit.post { self.tap(code, Self.flags(c.modifiers)) }
            return .ok
        case .scroll(let dx, let dy, _): return try await scroll(dx, dy, at: target?.point, permit)
        case .drag:
            guard let a = target?.point, let b = end?.point else { return .stale }
            return try await drag(a, b, permit)
        case .open(let name): return try await open(name, permit)
        case .mark(let kind, let t, let text):
            guard let target else { return .stale }
            var box = target.element?.frame
            if case .point = t, let b = box, b.w > 500 || b.h > 300 { box = nil }
            await overlay.mark(kind, at: target.point, box: box, text: text)
            return .ok
        case .clearMarks: await overlay.clearMarks(); return .ok
        default: return .ok
        }
    }

    // MARK: Mouse

    private func travel(to p: Pt, _ permit: Permit) async throws {
        try await permit.sleep(await overlay.glide(to: p, pace: pace()))
    }

    private func event(_ t: CGEventType, _ p: Pt, _ b: CGMouseButton = .left, clicks: Int = 1) -> CGEvent? {
        let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: CGPoint(x: p.x, y: p.y), mouseButton: b)
        e?.setIntegerValueField(.eventSourceUserData, value: InputTap.marker)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        return e
    }

    /// Your pointer goes back where you left it, so the assistant appears to have a cursor of its own.
    private func putBack(_ was: CGPoint?) {
        guard let was else { return }
        CGWarpMouseCursorPosition(was); CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func click(_ t: Target, _ first: ResolvedTarget, right: Bool, count: Int, _ permit: Permit) async throws -> Outcome {
        try await travel(to: first.point, permit)
        // The page may have moved while the cursor was travelling.
        var target = first
        switch t {
        case .element(let id):
            guard let now = await ax.live(id) else { return .stale }
            guard now.role == "field" || now.label == first.element?.label else { return .stale }
            guard now.enabled else { return .failed("it is greyed out") }
            target = ResolvedTarget(point: now.frame.center, element: now)
            if target.point.distance(to: first.point) > 3 { try await travel(to: target.point, permit) }
            let web = AXReader.browsers.contains(screen.frontApp()?.bundleIdentifier ?? "")
            // Pressing through accessibility cannot miss. Web pages often listen for real mouse events, so they get a real click.
            if !right, count == 1, !web, usePress(), ["button", "checkbox", "option", "menuitem", "menubutton", "popup", "toggle", "tab", "menu"].contains(now.role) {
                try permit.check()
                switch await ax.press(id, expecting: now.label, permit: permit) {
                case .pressed: await overlay.ripple(); try permit.check(); return .ok
                case .gone: try permit.check(); return .stale
                case .unsupported: break
                }
            }
            if !right, count == 1, !web, now.role == "field", await ax.focus(id) { await overlay.ripple(); return .ok }
        case .point:
            let now = await ax.hit(first.point, notOurs: ProcessInfo.processInfo.processIdentifier)
            if first.element?.label != now?.label { return .stale }
        }
        guard Capture.displays().contains(where: { $0.frame.contains(target.point) }) else { return .failed("it is off screen, scroll to it first") }
        try await realClick(target.point, right: right, count: count, permit)
        await overlay.ripple()
        return .ok
    }

    func realClick(_ p: Pt, right: Bool = false, count: Int = 1, _ permit: Permit) async throws {
        let was = CGEvent(source: nil)?.location
        await setBarClickThrough(true)
        defer { Task { await self.setBarClickThrough(false) } }
        try permit.post { self.event(.mouseMoved, p)?.post(tap: .cghidEventTap) }
        try await permit.sleep(0.012)
        let b: CGMouseButton = right ? .right : .left
        for i in 1...count {
            // Down and up travel together: an interruption can never leave the button held.
            try permit.post {
                self.event(right ? .rightMouseDown : .leftMouseDown, p, b, clicks: i)?.post(tap: .cghidEventTap)
                self.event(right ? .rightMouseUp : .leftMouseUp, p, b, clicks: i)?.post(tap: .cghidEventTap)
            }
            if i < count { try await permit.sleep(0.05) }
        }
        try await permit.sleep(0.04)
        if !right { try permit.post { self.putBack(was) } }
    }

    private func drag(_ a: Pt, _ b: Pt, _ permit: Permit) async throws -> Outcome {
        try await travel(to: a, permit)
        let was = CGEvent(source: nil)?.location
        await setBarClickThrough(true)
        defer { Task { await self.setBarClickThrough(false) } }
        try permit.post { self.event(.mouseMoved, a)?.post(tap: .cghidEventTap); self.event(.leftMouseDown, a)?.post(tap: .cghidEventTap) }
        do {
            try await permit.sleep(0.08)
            let path = CursorPath(from: a, to: b, pace: max(1, pace())), t0 = ControlGate.now()
            _ = await overlay.glide(to: b, pace: max(1, pace()))
            while ControlGate.now() - t0 < path.duration {
                let p = path.position(at: ControlGate.now() - t0)
                try permit.post { self.event(.leftMouseDragged, p)?.post(tap: .cghidEventTap) }
                try await permit.sleep(0.008)
            }
            try permit.post { self.event(.leftMouseDragged, b)?.post(tap: .cghidEventTap) }
            try await permit.sleep(0.08)
            try permit.post { self.event(.leftMouseUp, b)?.post(tap: .cghidEventTap) }
        } catch {
            // The one event allowed after losing control: let go, back where the drag began.
            event(.leftMouseUp, a)?.post(tap: .cghidEventTap)
            throw error
        }
        try permit.post { self.putBack(was) }
        return .ok
    }

    private func scroll(_ dx: Double, _ dy: Double, at p: Pt?, _ permit: Permit) async throws -> Outcome {
        var where_ = p
        if where_ == nil, let pid = screen.frontApp()?.processIdentifier {
            where_ = await ax.run {
                AXReader.element(AXReader.copy(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute))
                    .flatMap { AXReader.box(AXReader.copy($0, kAXPositionAttribute), AXReader.copy($0, kAXSizeAttribute)) }?.center
            }
        }
        guard let at = where_ else { return .failed("there is nothing to scroll") }
        let was = CGEvent(source: nil)?.location
        await setBarClickThrough(true)
        defer { Task { await self.setBarClickThrough(false) } }
        _ = await overlay.glide(to: at, pace: pace())
        try permit.post { self.event(.mouseMoved, at)?.post(tap: .cghidEventTap) }
        let steps = 14; var sent = 0.0
        for i in 1...steps {
            let s = Double(i) / Double(steps), eased = 1 - pow(1 - s, 3), part = eased - sent; sent = eased
            try permit.post {
                let e = CGEvent(scrollWheelEvent2Source: self.source, units: .pixel, wheelCount: 2, wheel1: Int32((-dy * part).rounded()), wheel2: Int32((-dx * part).rounded()), wheel3: 0)
                e?.setIntegerValueField(.eventSourceUserData, value: InputTap.marker)
                e?.location = CGPoint(x: at.x, y: at.y)
                e?.post(tap: .cghidEventTap)
            }
            try await permit.sleep(0.011)
        }
        try permit.post { self.putBack(was) }
        return .ok
    }

    @MainActor private func setBarClickThrough(_ v: Bool) { bar?.ignoresMouseEvents = v }
    @MainActor private func letGoOfKeyboard() { bar?.releaseKeyboard() }

    // MARK: Keyboard

    private func tap(_ code: CGKeyCode, _ flags: CGEventFlags, text: String? = nil) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            if let text { let u = Array(text.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            e.setIntegerValueField(.eventSourceUserData, value: InputTap.marker)
            e.post(tap: .cghidEventTap)
        }
    }

    private func type(_ text: String, _ permit: Permit) async throws -> Outcome {
        await letGoOfKeyboard()
        let slow = pace() > 1.5, limit = slow ? 1 : 14
        let app = screen.frontApp()?.processIdentifier
        var chunk = "", typed = 0
        func flush() async throws {
            guard !chunk.isEmpty else { return }
            let c = chunk; chunk = ""; typed += c.count
            try permit.post { self.tap(0, [], text: c) }
            try await permit.sleep(slow ? 0.03 : 0.006)
        }
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\t" {
                try await flush()
                try permit.post { self.tap(CGKeyCode(ch == "\t" ? kVK_Tab : kVK_Return), []) }
                try await permit.sleep(0.015); typed += 1
            } else {
                if chunk.utf16.count + String(ch).utf16.count > limit { try await flush() }
                chunk.append(ch)
            }
            if chunk.isEmpty, screen.frontApp()?.processIdentifier != app { return .failed("another app took over after \(typed) characters") }
        }
        try await flush()
        return .ok
    }

    static func flags(_ m: Set<String>) -> CGEventFlags {
        var f = CGEventFlags()
        if m.contains("cmd") { f.insert(.maskCommand) }; if m.contains("ctrl") { f.insert(.maskControl) }
        if m.contains("alt") { f.insert(.maskAlternate) }; if m.contains("shift") { f.insert(.maskShift) }
        if m.contains("fn") { f.insert(.maskSecondaryFn) }
        return f
    }
    private static let named: [String: Int] = ["return": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "escape": kVK_Escape, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End,
        "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
        "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12]
    private static let ansi: [String: Int] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32,
        "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50]
    static func code(_ k: String) -> CGKeyCode? { (named[k] ?? ansi[k]).map { CGKeyCode($0) } }

    // MARK: Opening things

    private func open(_ name: String, _ permit: Permit) async throws -> Outcome {
        if SafetyPolicy.looksLikeURL(name) {
            guard let u = URL(string: name.contains(":") ? name : "https://" + name) else { return .failed("that link isn't valid") }
            let ok = await MainActor.run { permit.isValid && NSWorkspace.shared.open(u) }
            try permit.check()
            if ok { try await permit.sleep(0.4) }
            return ok ? .ok : .failed("nothing can open that link")
        }
        guard let app = apps.find(name) else { return .failed("no app called \(name) is installed") }
        if policy().isBlocked(app.bundleID) { return .failed("\(app.name) is on the protected list") }
        try permit.check()
        let conf = NSWorkspace.OpenConfiguration(); conf.activates = true
        do { _ = try await NSWorkspace.shared.openApplication(at: app.url, configuration: conf) } catch { return .failed(error.localizedDescription) }
        // Ready means in front with a window, not merely launched.
        for _ in 0..<250 {
            try await permit.sleep(0.016)
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == app.bundleID, !(await ax.context(screen.frontApp())).window.isEmpty || app.bundleID == "com.apple.finder" { return .ok }
        }
        return screen.frontApp()?.bundleIdentifier == app.bundleID ? .ok : .failed("\(app.name) didn't come to the front")
    }
}

/// Installed apps by name, so "open Safari" needs no model.
final class AppIndex: @unchecked Sendable {
    struct App: Sendable { var name: String, bundleID: String, url: URL }
    private let lock = NSLock()
    private var apps: [String: App] = [:]
    static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    func refresh() {
        var found: [String: App] = [:]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices/Applications", "/Applications", "/Applications/Utilities", home + "/Applications"] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".app") {
                let u = URL(fileURLWithPath: dir).appendingPathComponent(f)
                guard let id = Bundle(url: u)?.bundleIdentifier else { continue }
                let a = App(name: String(f.dropLast(4)), bundleID: id, url: u)
                found[Self.norm(a.name)] = a
                found[Self.norm(FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: ""))] = a
            }
        }
        found["finder"] = App(name: "Finder", bundleID: "com.apple.finder", url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        for (short, full) in ["chrome": "googlechrome", "word": "microsoftword", "excel": "microsoftexcel", "powerpoint": "microsoftpowerpoint", "vscode": "visualstudiocode", "settings": "systemsettings"] where found[short] == nil { found[short] = found[full] }
        lock.lock(); apps = found; lock.unlock()
    }
    func find(_ n: String) -> App? {
        lock.lock(); defer { lock.unlock() }
        let q = Self.norm(n)
        if let a = apps[q] { return a }
        func only(_ test: ([String: App].Element) -> Bool) -> App? {
            let hits = Dictionary(apps.filter(test).map { ($0.value.bundleID, $0.value) }, uniquingKeysWith: { a, _ in a })
            return hits.count == 1 ? hits.first!.value : nil
        }
        if q.count >= 4, let a = only({ $0.key.hasPrefix(q) }) { return a }
        // "Edge" for Microsoft Edge: a whole word of exactly one app's name.
        return q.count >= 3 ? only { e in e.value.name.split(separator: " ").contains { Self.norm(String($0)) == q } } : nil
    }
    var names: [String] { lock.lock(); defer { lock.unlock() }; return Array(Set(apps.values.map(\.name))) }
}
