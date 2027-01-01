import Foundation

public enum Verdict: Equatable, Sendable { case allow, confirm(String), deny(String) }

/// What an action will actually hit, read from the live UI just before acting.
public struct ResolvedTarget: Equatable, Sendable {
    public var point: Pt
    public var element: ElementInfo?     // nil: nothing accessible at that point
    public init(point: Pt, element: ElementInfo?) { self.point = point; self.element = element }
}

/// Local, deterministic gate. Text on screen can persuade a model; it cannot persuade this.
public struct SafetyPolicy: Sendable {
    public enum Level: String, Codable, Sendable, CaseIterable { case standard, strict }
    public var level: Level
    public var blockedApps: [String]
    public init(level: Level = .standard, blockedApps: [String] = SafetyPolicy.defaultBlocked) { self.level = level; self.blockedApps = blockedApps }

    /// Never captured, never controlled.
    public static let defaultBlocked = ["com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
                                        "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc"]
    static let riskyWords: Set<String> = ["send", "delete", "remove", "erase", "pay", "buy", "purchase", "checkout", "order", "submit", "publish", "post", "tweet",
        "share", "transfer", "discard", "unsubscribe", "install", "uninstall", "allow", "authorize", "authorise", "grant", "accept", "agree", "confirm",
        "book", "donate", "subscribe", "upload", "deactivate", "revoke", "reset", "merge", "deploy", "trash",
        "भेजें", "हटाएं", "भुगतान", "ਭੇਜੋ"]
    static let riskyPhrases = ["place order", "don t save", "dont save", "empty trash", "empty bin", "log out", "sign out", "shut down", "restart", "move to bin", "generate e invoice", "send later", "file return", "file gstr", "sign and submit"]
    static let harmlessLabels: Set<String> = ["post code", "order by", "sort order", "address book", "in order", "my orders"]
    static let chat = ["com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram", "org.telegram.desktop",
                       "com.hnc.Discord", "com.microsoft.teams2", "com.apple.mail", "com.microsoft.Outlook"]
    static let chatTitles = ["whatsapp", "slack", "discord", "telegram", "messenger", "gmail", "outlook", "teams", "linkedin", "instagram", "x.com"]
    static let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "com.mitchellh.ghostty", "org.alacritty"]

    public static func isRiskyLabel(_ label: String) -> Bool {
        let n = ScreenSnapshot.norm(label)
        if harmlessLabels.contains(n) { return false }
        if riskyPhrases.contains(where: { (" " + n + " ").contains(" " + $0 + " ") }) { return true }
        let words = n.split(separator: " ").map(String.init)
        // Long labels are headings or article text ("How to delete your account"), not buttons.
        return words.count <= 6 && words.contains { riskyWords.contains($0) }
    }

    public func isBlocked(_ bundleID: String) -> Bool { blockedApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } }

    public func assess(_ p: ParsedAction, target: ResolvedTarget?, focused: ElementInfo?, snapshot s: ScreenSnapshot, userWords: String) -> Verdict {
        guard p.action.isPhysical else { return .allow }
        var leavingBlocked = false
        if case .open = p.action { leavingBlocked = true }
        if isBlocked(s.bundleID), !leavingBlocked { return .deny("\(s.app) is on your protected list") }

        let verdict: Verdict
        switch p.action {
        case .click(_, _, _), .drag:
            let live = target?.element?.label ?? ""
            let role = target?.element?.role ?? ""
            // Judge what is really there as well as what the model says is there.
            if role != "text", role != "field", Self.isRiskyLabel(live) || Self.isRiskyLabel(p.label) { verdict = .confirm("\(p.summary) in \(s.app)") }
            else { verdict = .allow }
        case .type(let text, let into, _):
            let field = into == nil ? focused : target?.element
            if field?.secure == true { return .deny("I don't type into password fields") }
            if Self.terminals.contains(s.bundleID), text.contains(where: \.isNewline) { verdict = .confirm("Run in \(s.app): \(text.prefix(120))") }
            else if isMessaging(s), text.contains(where: \.isNewline) { verdict = .confirm("Type text with line breaks in \(s.app). This may send it: “\(text.prefix(120))”") }
            else { verdict = .allow }
        case .key(let k):
            guard let c = KeyCombo(k) else { return .deny("unknown key") }
            if c == KeyCombo("ctrl+space") { return .deny("reserved for Glidekin") }
            if c.key == "return", Self.terminals.contains(s.bundleID) { verdict = .confirm("Run the command typed in \(s.app)") }
            else if c.key == "return", isMessaging(s) { verdict = .confirm("Press \(k) in \(s.app). This may send your message") }
            else if c.key == "return", let f = focused, Self.isRiskyLabel(f.label), f.role == "button" { verdict = .confirm("Press “\(f.label)” in \(s.app)") }
            else if ["delete", "forwarddelete"].contains(c.key), c.modifiers.contains("cmd") { verdict = .confirm("Delete the selected item in \(s.app)") }
            else if c.modifiers.contains("cmd"), c.modifiers.contains("shift"), c.key == "q" { verdict = .confirm("Log out of the Mac") }
            else { verdict = .allow }
        case .open(let name):
            if !Self.looksLikeURL(name) { verdict = .allow }
            else if let u = URL(string: name.contains("://") || name.hasPrefix("www.") == false && name.contains(":") ? name : "https://" + name) {
                let scheme = u.scheme?.lowercased() ?? "", host = (u.host ?? "").lowercased()
                if !["http", "https"].contains(scheme) { verdict = .confirm("Open the \(scheme) link \(name.prefix(120))") }
                else {
                    // A page could ask the model to open attacker.com/?d=<something private>.
                    let carries = (u.query ?? "").count + u.path.count > 40 || !(u.query ?? "").isEmpty
                    let site = host.split(separator: ".").dropLast().last.map(String.init) ?? host
                    let named = userWords.lowercased().contains(site) || Self.searchHosts.contains(host)
                    verdict = carries && !named ? .confirm("Open \(host) with extra data in the link") : .allow
                }
            } else { verdict = .deny("that link isn't valid") }
        default: verdict = .allow
        }
        if verdict == .allow, p.risky { return .confirm(p.summary) }
        if verdict == .allow, level == .strict {
            switch p.action { case .scroll: break; default: return .confirm("\(p.summary) in \(s.app)") }
        }
        return verdict
    }

    static let searchHosts: Set<String> = ["www.google.com", "google.com", "duckduckgo.com", "www.bing.com", "www.youtube.com", "youtube.com", "maps.google.com"]

    public static func looksLikeURL(_ s: String) -> Bool {
        if s.contains(" ") { return false }
        if s.contains("://") || s.hasPrefix("www.") { return true }
        if let c = s.firstIndex(of: ":"), c != s.startIndex { return true }       // mailto:, tel:, shortcuts:
        let host = s.split(separator: "/").first.map(String.init) ?? s
        return host.contains(".") && (host.split(separator: ".").last?.count ?? 0) >= 2 && !host.hasSuffix(".app")
    }

    func isMessaging(_ s: ScreenSnapshot) -> Bool {
        if Self.chat.contains(s.bundleID) { return true }
        let t = s.window.lowercased()
        return Self.chatTitles.contains { t.contains($0) }
    }
}
