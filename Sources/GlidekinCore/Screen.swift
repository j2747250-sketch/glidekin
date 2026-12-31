import Foundation

public struct ElementInfo: Equatable, Codable, Sendable {
    public var id: String
    public var role: String        // "button", "field", "link"...
    public var label: String
    public var value: String?      // never filled for secure fields
    public var frame: Box
    public var enabled: Bool
    public var focused: Bool
    public var secure: Bool
    public init(id: String, role: String, label: String, value: String? = nil, frame: Box,
                enabled: Bool = true, focused: Bool = false, secure: Bool = false) {
        self.id = id; self.role = role; self.label = label; self.value = secure ? nil : value
        self.frame = frame; self.enabled = enabled; self.focused = focused; self.secure = secure
    }
}

public struct ScreenSnapshot: Sendable {
    public var app: String
    public var bundleID: String
    public var window: String
    public var elements: [ElementInfo]
    public var displays: [DisplayInfo]
    public var activeDisplay: Int
    public var truncated: Bool
    public var notes: [String]
    public init(app: String, bundleID: String = "", window: String = "", elements: [ElementInfo] = [],
                displays: [DisplayInfo], activeDisplay: Int = 1, truncated: Bool = false, notes: [String] = []) {
        self.app = app; self.bundleID = bundleID; self.window = window; self.elements = elements
        self.displays = displays; self.activeDisplay = activeDisplay; self.truncated = truncated; self.notes = notes
    }

    public func element(_ id: String) -> ElementInfo? { elements.first { $0.id == id } }
    public var focused: ElementInfo? { elements.first { $0.focused } }

    /// Cheap content signature, used to notice "same action, nothing changed".
    public var fingerprint: Int {
        var h = Hasher()
        h.combine(bundleID); h.combine(window)
        for e in elements { h.combine(e.label); h.combine(e.value); h.combine(Int(e.frame.x)); h.combine(Int(e.frame.y)) }
        return h.finalize()
    }

    public func render() -> String {
        func clean(_ s: String, _ n: Int) -> String {
            let one = s.split(whereSeparator: \.isNewline).joined(separator: " ").replacingOccurrences(of: "\"", with: "'")
            return one.count > n ? String(one.prefix(n)) + "…" : one
        }
        var out = "front app: \(clean(app, 60)) | window: \"\(clean(window, 100))\" | active display: \(activeDisplay) of \(displays.count)\n"
        for n in notes { out += "note: \(n)\n" }
        for e in elements {
            guard let d = Geo.display(showing: e.frame, in: displays) else { continue }
            let c = Geo.normalized(e.frame.center, on: d)
            out += "\(e.id) \(e.role) \"\(clean(e.label, 80))\""
            if let v = e.value, !v.isEmpty { out += " =\"\(clean(v, 120))\"" }
            out += " @\(c.0),\(c.1)"
            if d.index != activeDisplay { out += " d\(d.index)" }
            if e.focused { out += " FOCUSED" }
            if !e.enabled { out += " disabled" }
            if e.secure { out += " password-field" }
            out += "\n"
        }
        if truncated { out += "(list truncated; use the image for anything missing)\n" }
        return out
    }

    /// Unique, enabled element whose label matches spoken words exactly. Ambiguity returns nil,
    /// so a guess is never made locally; the model decides instead.
    public func uniqueMatch(_ spoken: String) -> ElementInfo? {
        let q = Self.norm(spoken)
        guard !q.isEmpty else { return nil }
        let hits = elements.filter { $0.enabled && $0.role != "text" && Self.norm($0.label) == q }
        return hits.count == 1 ? hits[0] : nil
    }

    static func norm(_ s: String) -> String {
        s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0.properties.isGraphemeExtend || $0.properties.generalCategory == .spacingMark ? Character($0) : " " }
            .reduce(into: "") { $0.append($1) }.split(separator: " ").joined(separator: " ")
    }
}

public struct ScreenImage: Sendable {
    public var jpeg: Data
    public var display: Int
    public init(jpeg: Data, display: Int) { self.jpeg = jpeg; self.display = display }
}

public struct Observation: Sendable {
    public var snapshot: ScreenSnapshot
    public var images: [ScreenImage]
    public init(snapshot: ScreenSnapshot, images: [ScreenImage] = []) { self.snapshot = snapshot; self.images = images }
}
