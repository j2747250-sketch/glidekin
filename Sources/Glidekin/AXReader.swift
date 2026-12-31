import AppKit
import ApplicationServices
import GlidekinCore

/// Reads the accessibility tree of the front window. Ids stay attached to the same element between
/// reads, so "e12" keeps meaning the same button for as long as that button exists.
final class AXReader: @unchecked Sendable {
    private struct Key: Hashable {
        let el: AXUIElement
        static func == (a: Key, b: Key) -> Bool { CFEqual(a.el, b.el) }
        func hash(into h: inout Hasher) { h.combine(CFHash(el)) }
    }
    private let queue = DispatchQueue(label: "glidekin.ax", qos: .userInteractive)
    private var ids: [Key: String] = [:], byID: [String: AXUIElement] = [:], counter = 0
    private var awakened: Set<pid_t> = []
    private let system = AXUIElementCreateSystemWide()

    struct Page { var window = ""; var windowFrame: Box?; var elements: [ElementInfo] = []; var truncated = false }

    init() { AXUIElementSetMessagingTimeout(system, 0.25) }

    func run<T>(_ f: @escaping () -> T) async -> T { await withCheckedContinuation { c in queue.async { c.resume(returning: f()) } } }

    // MARK: Attribute access

    static func copy(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    static func element(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func box(_ pos: Any?, _ size: Any?) -> Box? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let a = pos, let b = size else { return nil }
        let pos = a as AnyObject, size = b as AnyObject
        guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return Box(p.x, p.y, s.width, s.height)
    }

    private struct Node { var role = "", subrole = "", title = "", desc = "", value: Any?, box: Box?, enabled = true, focused = false, help = "", children: [AXUIElement] = [] }
    private static let attrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXHelpAttribute, kAXChildrenAttribute] as CFArray

    /// One round trip per element instead of eleven.
    private func node(_ e: AXUIElement) -> Node? {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, Self.attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
              let v = out as? [AnyObject], v.count == 11 else { return nil }
        var n = Node()
        n.role = v[0] as? String ?? ""; n.subrole = v[1] as? String ?? ""
        n.title = v[2] as? String ?? ""; n.desc = v[3] as? String ?? ""
        n.value = v[4]; n.box = Self.box(v[5], v[6])
        n.enabled = v[7] as? Bool ?? true; n.focused = v[8] as? Bool ?? false
        n.help = v[9] as? String ?? ""; n.children = v[10] as? [AXUIElement] ?? []
        return n
    }

    private static let roles: [String: String] = [
        "AXButton": "button", "AXMenuButton": "menubutton", "AXPopUpButton": "popup", "AXCheckBox": "checkbox", "AXRadioButton": "option",
        "AXTextField": "field", "AXTextArea": "field", "AXComboBox": "field", "AXSearchField": "field", "AXLink": "link", "AXMenuItem": "menuitem",
        "AXMenuBarItem": "menu", "AXRow": "row", "AXCell": "cell", "AXStaticText": "text", "AXSlider": "slider", "AXDisclosureTriangle": "toggle",
        "AXIncrementor": "stepper", "AXHeading": "text", "AXImage": "image", "AXSwitch": "checkbox", "AXTab": "tab"]

    private func info(_ e: AXUIElement, _ n: Node, deep: Bool = true) -> ElementInfo? {
        guard let role = Self.roles[n.role], let b = n.box, b.w >= 2, b.h >= 2 else { return nil }
        let secure = n.subrole == (kAXSecureTextFieldSubrole as String)
        var label = [n.title, n.desc].first { !$0.isEmpty } ?? ""
        let text = secure ? nil : (n.value as? String) ?? (n.value as? NSNumber).map { role == "checkbox" || role == "option" ? ($0.boolValue ? "on" : "off") : $0.stringValue }
        if role == "text" { label = label.isEmpty ? (text ?? "") : label }
        if label.isEmpty { label = n.help }
        if label.isEmpty, deep, ["button", "link", "row", "cell", "menubutton", "option", "tab"].contains(role) { label = innerText(e, 3) }
        if label.isEmpty, role == "field", let p = Self.copy(e, kAXPlaceholderValueAttribute) as? String { label = p }
        if label.isEmpty, ["text", "image", "cell", "row"].contains(role) { return nil }
        let key = Key(el: e)
        let id = ids[key] ?? { counter += 1; let i = "e\(counter)"; ids[key] = i; return i }()
        byID[id] = e
        return ElementInfo(id: id, role: role, label: String(label.prefix(160)), value: role == "text" ? nil : text.map { String($0.prefix(400)) },
                           frame: b, enabled: n.enabled, focused: n.focused, secure: secure)
    }

    private func innerText(_ e: AXUIElement, _ depth: Int) -> String {
        guard depth > 0, let kids = Self.copy(e, kAXChildrenAttribute) as? [AXUIElement] else { return "" }
        var parts: [String] = []
        for k in kids.prefix(6) {
            let t = (Self.copy(k, kAXRoleAttribute) as? String) == "AXStaticText" ? (Self.copy(k, kAXValueAttribute) as? String ?? "")
                : [Self.copy(k, kAXTitleAttribute) as? String, Self.copy(k, kAXDescriptionAttribute) as? String].compactMap { $0 }.first { !$0.isEmpty } ?? innerText(k, depth - 1)
            if !t.isEmpty { parts.append(t) }
            if parts.count == 3 { break }
        }
        return parts.joined(separator: " ")
    }

    // MARK: Reading a window

    static let browsers: Set<String> = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
                                        "com.operasoftware.Opera", "org.chromium.Chromium", "net.imput.helium", "com.apple.Safari", "org.mozilla.firefox"]

    func read(app: NSRunningApplication, budget: TimeInterval = 0.12, limit: Int = 220) async -> Page {
        let pid = app.processIdentifier, bundle = app.bundleIdentifier ?? ""
        return await run { [self] in
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 0.25)
            var budget = budget
            if awakened.insert(pid).inserted {
                // Chromium and Electron only build a tree once something asks for it.
                AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                if Self.browsers.contains(bundle) { AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
                budget = 0.3
            }
            var page = Page()
            let win = Self.element(Self.copy(ax, kAXFocusedWindowAttribute)) ?? Self.element(Self.copy(ax, kAXMainWindowAttribute))
            var clip: Box?
            if let win {
                page.window = Self.copy(win, kAXTitleAttribute) as? String ?? ""
                clip = Self.box(Self.copy(win, kAXPositionAttribute), Self.copy(win, kAXSizeAttribute))
                page.windowFrame = clip
            }
            let end = Date().addingTimeInterval(budget)
            var focused: AXUIElement?
            if let f = Self.element(Self.copy(ax, kAXFocusedUIElementAttribute)) { focused = f }
            if byID.count > 6000 { byID.removeAll(); ids.removeAll() }      // ids are never reused: counter keeps rising

            // Open menus first: they are on top and usually what matters. Then the window, then menu titles.
            var stack: [(AXUIElement, Box?, Int)] = []
            var seen = 0
            let bar = Self.element(Self.copy(ax, kAXMenuBarAttribute))
            let titles = bar.flatMap { Self.copy($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []
            if let win { stack.append((win, clip, 0)) }
            for k in (Self.copy(ax, kAXChildrenAttribute) as? [AXUIElement] ?? []) where (Self.copy(k, kAXRoleAttribute) as? String) == "AXMenu" { stack.append((k, nil, 0)) }
            for t in titles where (Self.copy(t, kAXSelectedAttribute) as? Bool) == true { stack.append(contentsOf: (Self.copy(t, kAXChildrenAttribute) as? [AXUIElement] ?? []).map { ($0, nil, 0) }) }

            while let (e, clip, depth) = stack.popLast() {
                if Date() > end || seen > 2500 || page.elements.count >= limit { page.truncated = true; break }
                seen += 1
                guard let n = node(e) else { continue }
                var inner = clip
                if let b = n.box, let c = clip {
                    guard b.w < 1 || b.h < 1 || b.intersection(c) != nil else { continue }      // scrolled out of view
                    if ["AXScrollArea", "AXWebArea"].contains(n.role) { inner = b.intersection(c) ?? c }
                }
                let i = info(e, n)
                if var i { if let focused, CFEqual(focused, e) { i.focused = true } else { i.focused = i.focused && i.role == "field" }; page.elements.append(i) }
                // A labelled button's icon and text say nothing new.
                if let i, ["button", "link", "text", "checkbox", "menubutton", "popup", "image"].contains(i.role) { continue }
                guard depth < 40 else { continue }
                var kids = n.children
                if ["AXTable", "AXOutline", "AXList"].contains(n.role) {
                    if let v = Self.copy(e, kAXVisibleRowsAttribute) as? [AXUIElement] ?? Self.copy(e, kAXVisibleChildrenAttribute) as? [AXUIElement], !v.isEmpty { kids = v }
                }
                for k in kids.prefix(400).reversed() { stack.append((k, inner, depth + 1)) }
            }
            for t in titles.prefix(14) { if let n = node(t), let i = info(t, n, deep: false) { page.elements.append(i) } }
            return page
        }
    }

    // MARK: Live lookups, used just before acting

    func live(_ id: String) async -> ElementInfo? {
        await run { [self] in
            guard let e = byID[id], let n = node(e), var i = info(e, n) else { return nil }
            i.id = id; return i
        }
    }

    /// The actionable thing at a point: climbs from a label or icon to the button around it.
    func hit(_ p: Pt, notOurs own: pid_t) async -> ElementInfo? {
        await run { [self] in
            var found: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &found) == .success, var e = found else { return nil }
            var pid: pid_t = 0; AXUIElementGetPid(e, &pid)
            if pid == own {
                guard let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != own,
                      AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(f.processIdentifier), Float(p.x), Float(p.y), &found) == .success, let g = found else { return nil }
                e = g
            }
            var first: ElementInfo?
            for _ in 0..<5 {
                if let n = node(e), let i = info(e, n) {
                    if !["text", "image", "cell"].contains(i.role) { return i }
                    first = first ?? i
                }
                guard let up = Self.element(Self.copy(e, kAXParentAttribute)) else { break }
                e = up
            }
            return first
        }
    }

    func context(_ app: NSRunningApplication?) async -> LiveContext {
        let name = app?.localizedName ?? "", bundle = app?.bundleIdentifier ?? "", pid = app?.processIdentifier
        return await run { [self] in
            guard let pid else { return LiveContext(app: name, bundleID: bundle, window: "", focused: nil) }
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 0.25)
            let w = Self.element(Self.copy(ax, kAXFocusedWindowAttribute)).flatMap { Self.copy($0, kAXTitleAttribute) as? String } ?? ""
            var f: ElementInfo?
            if let e = Self.element(Self.copy(ax, kAXFocusedUIElementAttribute)), let n = node(e) {
                f = info(e, n) ?? ElementInfo(id: "focus", role: n.role, label: n.title, frame: n.box ?? Box(0, 0, 0, 0), focused: true, secure: n.subrole == (kAXSecureTextFieldSubrole as String))
                f?.focused = true
            }
            return LiveContext(app: name, bundleID: bundle, window: w, focused: f)
        }
    }

    enum Press { case pressed, unsupported, gone }
    /// The final permit check happens on this queue, directly before the press.
    func press(_ id: String, expecting label: String, permit: Permit) async -> Press {
        await run { [self] in
            guard let e = byID[id], let n = node(e), let i = info(e, n), i.label == label, i.enabled else { return .gone }
            var names: CFArray?
            guard AXUIElementCopyActionNames(e, &names) == .success, (names as? [String])?.contains(kAXPressAction) == true else { return .unsupported }
            guard permit.isValid else { return .gone }
            AXUIElementSetMessagingTimeout(e, 0.8)
            switch AXUIElementPerformAction(e, kAXPressAction as CFString) {
            // A menu or modal keeps the call open until it times out, yet the press did land.
            // Falling back to a real click here is how one press becomes two.
            case .success, .cannotComplete: return .pressed
            case .actionUnsupported, .notImplemented: return .unsupported
            default: return .gone
            }
        }
    }
    func focus(_ id: String) async -> Bool {
        await run { [self] in
            guard let e = byID[id] else { return false }
            guard AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
            return Self.copy(e, kAXFocusedAttribute) as? Bool == true
        }
    }
}
