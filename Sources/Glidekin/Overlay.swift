import AppKit
import QuartzCore
import GlidekinCore

let glidekinAccent = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.21, alpha: 1)

/// Draws the assistant's own cursor and its notes on every display. Clicks pass straight through,
/// and the windows are excluded from what the model sees.
@MainActor final class Overlay: NSObject {
    private struct Pane { let window: NSPanel, cursor: CALayer, marks: CALayer, frame: Box }
    private var panes: [Pane] = []
    private var link: CADisplayLink?
    private var path: CursorPath?, startedAt = 0.0
    private(set) var position: Pt?
    private var hideTask: Task<Void, Never>?, markTask: Task<Void, Never>?

    private static var primaryHeight: Double { Double(NSScreen.screens.first?.frame.height ?? 0) }

    func rebuild() {
        panes.forEach { $0.window.orderOut(nil) }
        link?.invalidate(); link = nil
        panes = NSScreen.screens.map { s in
            let w = NSPanel(contentRect: s.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false; w.ignoresMouseEvents = true
            w.level = .screenSaver; w.hidesOnDeactivate = false; w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            // Visible in your own recordings. The model still never sees it: Capture leaves out every window of ours.
            w.sharingType = .readOnly
            let v = NSView(frame: NSRect(origin: .zero, size: s.frame.size))
            v.wantsLayer = true; v.setAccessibilityElement(false)
            w.contentView = v; w.setAccessibilityElement(false)
            let marks = CALayer(), cur = Self.cursorLayer(scale: s.backingScaleFactor)
            cur.opacity = 0
            v.layer?.addSublayer(marks); v.layer?.addSublayer(cur)
            w.setFrame(s.frame, display: true); w.orderFrontRegardless()
            let f = s.frame
            return Pane(window: w, cursor: cur, marks: marks, frame: Box(f.minX, Geo.flipY(f.maxY, primaryHeight: Self.primaryHeight), f.width, f.height))
        }
        if let v = panes.first?.window.contentView {
            let l = v.displayLink(target: self, selector: #selector(tick)); l.isPaused = true
            l.add(to: .main, forMode: .common); link = l
        }
        if let p = position { place(p) }
    }

    /// A rounded paper-plane, tip at the anchor point.
    private static func cursorLayer(scale: CGFloat) -> CALayer {
        let box = CALayer(); box.bounds = CGRect(x: 0, y: 0, width: 30, height: 30); box.anchorPoint = CGPoint(x: 0, y: 1)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 1, y: 29)); p.addLine(to: CGPoint(x: 24, y: 19)); p.addLine(to: CGPoint(x: 13.5, y: 15.5)); p.addLine(to: CGPoint(x: 10, y: 5)); p.closeSubpath()
        let s = CAShapeLayer(); s.path = p; s.fillColor = glidekinAccent.cgColor; s.strokeColor = NSColor.white.cgColor; s.lineWidth = 2; s.lineJoin = .round
        s.shadowColor = NSColor.black.cgColor; s.shadowOpacity = 0.35; s.shadowRadius = 4; s.shadowOffset = CGSize(width: 0, height: -2); s.contentsScale = scale
        box.addSublayer(s); return box
    }

    private func local(_ p: Pt, _ pane: Pane) -> CGPoint { CGPoint(x: p.x - pane.frame.x, y: pane.frame.h - (p.y - pane.frame.y)) }

    private func place(_ p: Pt) {
        position = p
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for x in panes { x.cursor.position = local(p, x); x.cursor.isHidden = !(x.frame.contains(p)) }
        CATransaction.commit()
    }

    /// Starts the flight and returns how long it takes. A new target mid-flight bends the path.
    func glide(to p: Pt, pace: Double) -> Double {
        hideTask?.cancel()
        let now = CACurrentMediaTime()
        var from = position, v = Pt(0, 0)
        if let q = path, now - startedAt < q.duration { from = q.position(at: now - startedAt); v = q.velocity(at: now - startedAt) }
        if from == nil || (panes.first?.cursor.opacity ?? 0) == 0 {
            // First move of a task: fly out from your own pointer.
            from = CGEvent(source: nil).map { Pt($0.location.x, $0.location.y) } ?? p; v = Pt(0, 0)
        }
        let q = CursorPath(from: from!, to: p, velocity: v, pace: pace)
        path = q; startedAt = now; panes.forEach { $0.cursor.opacity = 1 }
        place(from!); link?.isPaused = false
        return q.duration
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard let q = path else { l.isPaused = true; return }
        let t = l.targetTimestamp - startedAt
        place(q.position(at: t))
        if t >= q.duration { path = nil; l.isPaused = true }
    }

    /// Stops dead where it is. Called the moment you take over.
    func freeze() { path = nil; link?.isPaused = true; fadeSoon(after: 0.6) }
    func fadeSoon(after s: Double = 2.5) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(s * 1e9))
            if !Task.isCancelled { self?.panes.forEach { $0.cursor.opacity = 0 } }
        }
    }

    func ripple() {
        guard let p = position, let pane = panes.first(where: { $0.frame.contains(p) }) else { return }
        let r = CAShapeLayer(); let c = local(p, pane)
        r.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil); r.position = c
        r.fillColor = nil; r.strokeColor = glidekinAccent.cgColor; r.lineWidth = 2.5; r.opacity = 0
        pane.window.contentView?.layer?.addSublayer(r)
        let s = CABasicAnimation(keyPath: "transform.scale"); s.fromValue = 0.3; s.toValue = 1.2
        let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 0.9; o.toValue = 0
        let g = CAAnimationGroup(); g.animations = [s, o]; g.duration = 0.35; g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin(); CATransaction.setCompletionBlock { r.removeFromSuperlayer() }; r.add(g, forKey: "r"); CATransaction.commit()
    }

    // MARK: Notes on screen

    func clearMarks() { markTask?.cancel(); panes.forEach { $0.marks.sublayers?.forEach { $0.removeFromSuperlayer() } } }

    func mark(_ kind: MarkKind, at p: Pt, box: Box?, text: String) {
        guard let pane = panes.first(where: { $0.frame.contains(p) }) else { return }
        let c = local(p, pane), W = pane.frame.w, H = pane.frame.h
        let r = box.map { b -> CGRect in let o = local(Pt(b.x, b.y + b.h), pane); return CGRect(x: o.x, y: o.y, width: b.w, height: b.h).insetBy(dx: -6, dy: -6) }
            ?? CGRect(x: c.x - 26, y: c.y - 26, width: 52, height: 52)
        func shape(_ path: CGPath, fill: CGColor? = nil) -> CAShapeLayer {
            let s = CAShapeLayer(); s.path = path; s.strokeColor = glidekinAccent.cgColor; s.fillColor = fill; s.lineWidth = 3; s.lineCap = .round; s.lineJoin = .round
            s.shadowColor = NSColor.black.cgColor; s.shadowOpacity = 0.3; s.shadowRadius = 3; s.shadowOffset = .zero
            return s
        }
        let layer = CALayer()
        if kind == .box || (kind == .point && box != nil) { layer.addSublayer(shape(CGPath(roundedRect: r, cornerWidth: 9, cornerHeight: 9, transform: nil), fill: glidekinAccent.withAlphaComponent(0.10).cgColor)) }
        else if kind == .point { layer.addSublayer(shape(CGPath(ellipseIn: r, transform: nil), fill: glidekinAccent.withAlphaComponent(0.12).cgColor)) }

        // Label goes on whichever side has room.
        let above = r.maxY + 90 < H, side: CGFloat = r.midX > W * 0.7 ? -1 : 1
        var anchor = CGPoint(x: r.midX, y: above ? r.maxY + 8 : r.minY - 8)
        if kind == .arrow {
            let tail = CGPoint(x: r.midX + side * 90, y: above ? r.maxY + 62 : r.minY - 62), tip = CGPoint(x: r.midX + side * 6, y: above ? r.maxY + 4 : r.minY - 4)
            let a = CGMutablePath(); a.move(to: tail); a.addQuadCurve(to: tip, control: CGPoint(x: tip.x + side * 10, y: tail.y))
            let d: CGFloat = above ? 1 : -1
            a.move(to: CGPoint(x: tip.x - 9, y: tip.y + 13 * d)); a.addLine(to: tip); a.addLine(to: CGPoint(x: tip.x + 11, y: tip.y + 11 * d))
            layer.addSublayer(shape(a)); anchor = CGPoint(x: tail.x, y: tail.y + (above ? 6 : -6))
        }
        if !text.isEmpty {
            let font = NSFont.systemFont(ofSize: 14, weight: .semibold), str = String(text.prefix(140))
            let size = (str as NSString).boundingRect(with: CGSize(width: 280, height: 200), options: [.usesLineFragmentOrigin], attributes: [.font: font]).size
            let w = ceil(size.width) + 22, h = ceil(size.height) + 14
            let pill = CALayer(); pill.backgroundColor = glidekinAccent.blended(withFraction: 0.35, of: .black)!.cgColor; pill.cornerRadius = 10
            pill.frame = CGRect(x: min(max(anchor.x - w / 2, 8), W - w - 8), y: min(max(above ? anchor.y : anchor.y - h, 8), H - h - 8), width: w, height: h)
            let t = CATextLayer(); t.string = NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: NSColor.white])
            t.frame = CGRect(x: 11, y: 6, width: w - 20, height: h - 12); t.isWrapped = true; t.contentsScale = pane.window.backingScaleFactor
            pill.addSublayer(t); layer.addSublayer(pill)
        }
        let f = CABasicAnimation(keyPath: "opacity"); f.fromValue = 0; f.toValue = 1; f.duration = 0.16; layer.add(f, forKey: "in")
        pane.marks.addSublayer(layer)
        markTask?.cancel()
        markTask = Task { [weak self] in try? await Task.sleep(nanoseconds: 25_000_000_000); if !Task.isCancelled { self?.clearMarks() } }
    }
}
