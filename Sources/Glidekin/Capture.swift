import AppKit
import CoreMedia
import ScreenCaptureKit
import GlidekinCore
import VideoToolbox

/// Keeps the newest frame of every display warm in memory, so looking at the screen costs a JPEG
/// encode rather than a capture. Frames are never written to disk.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct Feed { var stream: SCStream; var frame: CVPixelBuffer?; var changedAt: Double }
    private let lock = NSLock()
    private var feeds: [CGDirectDisplayID: Feed] = [:]
    private var excluded: Set<pid_t> = []
    private var running = false
    private let queue = DispatchQueue(label: "glidekin.frames", qos: .userInteractive)
    private let encoder = DispatchQueue(label: "glidekin.jpeg", qos: .userInteractive, attributes: .concurrent)
    var blocked: @Sendable () -> [String] = { [] }
    var onProblem: @Sendable (String) -> Void = { _ in }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    static func displays() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return [] }
        let main = CGMainDisplayID()
        return ids.prefix(Int(n)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .sorted { a, b in a == main ? b != main : b == main ? false : a < b }.enumerated().map { i, id in
                let b = CGDisplayBounds(id)
                return DisplayInfo(index: i + 1, systemID: id, frame: Box(b.minX, b.minY, b.width, b.height), isMain: id == main)
            }
    }

    func start() async throws {
        if locked({ running }) { return }
        locked { running = true }
        do { try await rebuild() } catch { locked { running = false }; throw error }
    }

    func stop() async {
        let old = locked { () -> [SCStream] in running = false; let s = feeds.values.map(\.stream); feeds = [:]; return s }
        for s in old { try? await s.stopCapture() }
    }

    /// Called when displays change or a protected app opens a window.
    func rebuild() async throws {
        guard locked({ running }) else { return }
        let old = locked { () -> [SCStream] in let s = feeds.values.map(\.stream); feeds = [:]; return s }
        for s in old { try? await s.stopCapture() }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let own = ProcessInfo.processInfo.processIdentifier, hide = Set(blocked().map { $0.lowercased() })
        let apps = content.applications.filter { $0.processID == own || hide.contains($0.bundleIdentifier.lowercased()) }
        locked { excluded = Set(apps.map(\.processID)) }
        for d in content.displays {
            let c = SCStreamConfiguration()
            let k = min(1, 1440 / Double(max(d.width, d.height)))
            c.width = Int(Double(d.width) * k); c.height = Int(Double(d.height) * k)
            c.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            c.queueDepth = 4; c.showsCursor = true; c.capturesAudio = false
            c.pixelFormat = kCVPixelFormatType_32BGRA
            let s = SCStream(filter: SCContentFilter(display: d, excludingApplications: apps, exceptingWindows: []), configuration: c, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            locked { feeds[d.displayID] = Feed(stream: s, frame: nil, changedAt: ControlGate.now()) }
            try await s.startCapture()
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let px = CMSampleBufferGetImageBuffer(b),
              let a = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = a[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        // A blinking text cursor is not a screen change worth waiting for.
        var area = CGFloat.infinity
        if let rects = a[.dirtyRects] as? [NSDictionary] {
            area = rects.reduce(0) { $0 + (CGRect(dictionaryRepresentation: $1 as CFDictionary).map { $0.width * $0.height } ?? 0) }
        }
        locked { for (k, f) in feeds where f.stream === s { feeds[k]!.frame = px; if area > 900 { feeds[k]!.changedAt = ControlGate.now() } } }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        guard locked({ running && feeds.values.contains { $0.stream === s } }) else { return }
        Task { try? await Task.sleep(nanoseconds: 700_000_000)
            do { try await self.rebuild() } catch { self.locked { self.running = false }; self.onProblem("Screen capture stopped: \(error.localizedDescription)") } }
    }

    /// Waits for the screen to react to an action and then go quiet; gives up waiting after `limit`.
    func settle(since t: Double, limit: Double = 0.8) async throws {
        let end = t + limit
        while ControlGate.now() < end {
            let now = ControlGate.now(), last = locked { feeds.values.map(\.changedAt).max() ?? 0 }
            if last > t ? now - last > 0.12 : now - t > 0.35 { return }
            try await Task.sleep(nanoseconds: 12_000_000)
        }
    }

    /// True when a protected app has a window on screen that the current filter does not hide.
    private func leaking() -> Bool {
        let hide = Set(blocked().map { $0.lowercased() })
        let pids = Set(NSWorkspace.shared.runningApplications.filter { hide.contains(($0.bundleIdentifier ?? "").lowercased()) }.map(\.processIdentifier)).subtracting(locked { excluded })
        guard !pids.isEmpty, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { ($0[kCGWindowOwnerPID as String] as? pid_t).map(pids.contains) ?? false }
    }

    func jpeg(_ d: DisplayInfo) async -> Data? {
        if leaking() {
            try? await rebuild()
            if leaking() { return nil }      // no picture beats a picture of your passwords
        }
        for _ in 0..<40 {
            if let px = locked({ feeds[d.systemID]?.frame }) {
                return await withCheckedContinuation { c in encoder.async {
                    var img: CGImage?
                    VTCreateCGImageFromCVPixelBuffer(px, options: nil, imageOut: &img)
                    let out = NSMutableData()
                    guard let img, let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { c.resume(returning: nil); return }
                    CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.62] as CFDictionary)
                    c.resume(returning: CGImageDestinationFinalize(dst) ? out as Data : nil)
                } }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }
}

final class MacScreen: ScreenObserving, @unchecked Sendable {
    let ax: AXReader, capture: Capture
    var blocked: @Sendable () -> [String] = { [] }
    private let lock = NSLock()
    private var _last: (at: Double, snap: ScreenSnapshot)?
    private var _front: NSRunningApplication?
    init(ax: AXReader, capture: Capture) { self.ax = ax; self.capture = capture }

    var last: (at: Double, snap: ScreenSnapshot)? { lock.lock(); defer { lock.unlock() }; return _last }

    /// Our own settings window being in front must not make us operate ourselves.
    func frontApp() -> NSRunningApplication? {
        let f = NSWorkspace.shared.frontmostApplication
        lock.lock(); defer { lock.unlock() }
        if let f, f.processIdentifier != ProcessInfo.processInfo.processIdentifier { _front = f }
        return _front
    }

    func observe(display want: Int?, image: Bool, after: TimeInterval?) async throws -> Observation {
        if let after { try await capture.settle(since: after) }
        let ds = Capture.displays()
        guard !ds.isEmpty else { throw ActionError("No display is available.") }
        guard let app = frontApp() else {
            return Observation(snapshot: ScreenSnapshot(app: "Finder", bundleID: "com.apple.finder", displays: ds))
        }
        let id = app.bundleIdentifier ?? ""
        if blocked().contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
            return Observation(snapshot: ScreenSnapshot(app: app.localizedName ?? "", bundleID: id, displays: ds, notes: ["This app is protected. You cannot see or use it. You may open another app."]))
        }
        async let reading = ax.read(app: app)
        // Guess the display from the last window position so the image can encode in parallel with the read.
        let guessDisplay = want.flatMap { w in ds.first { $0.index == w } } ?? last.flatMap { l in ds.first { $0.index == l.snap.activeDisplay } } ?? ds[0]
        async let early: Data? = image ? capture.jpeg(guessDisplay) : nil
        let page = await reading
        var active = page.windowFrame.flatMap { Geo.display(showing: $0, in: ds) } ?? guessDisplay
        if let want, let d = ds.first(where: { $0.index == want }) { active = d }
        var data = await early
        if image, active.index != guessDisplay.index { data = await capture.jpeg(active) }
        var notes: [String] = []
        if image, data == nil { notes.append("The screen image is unavailable right now.") }
        if want != nil { notes.append("You asked to see display \(active.index).") }
        let snap = ScreenSnapshot(app: app.localizedName ?? "", bundleID: id, window: page.window, elements: page.elements, displays: ds,
                                  activeDisplay: active.index, truncated: page.truncated, notes: notes)
        lock.withLock { _last = (ControlGate.now(), snap) }
        return Observation(snapshot: snap, images: data.map { [ScreenImage(jpeg: $0, display: active.index)] } ?? [])
    }
}
