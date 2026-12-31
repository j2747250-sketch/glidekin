import Foundation

/// All coordinates inside the core are global points with a TOP-LEFT origin
/// (the CoreGraphics event space). Only the overlay converts to AppKit's space.
public struct Pt: Equatable, Codable, Sendable {
    public var x: Double, y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    public func distance(to o: Pt) -> Double { ((x - o.x) * (x - o.x) + (y - o.y) * (y - o.y)).squareRoot() }
}

public struct Box: Equatable, Codable, Sendable {
    public var x: Double, y: Double, w: Double, h: Double
    public init(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { self.x = x; self.y = y; self.w = w; self.h = h }
    public var center: Pt { Pt(x + w / 2, y + h / 2) }
    public var area: Double { max(0, w) * max(0, h) }
    public func contains(_ p: Pt) -> Bool { p.x >= x && p.x < x + w && p.y >= y && p.y < y + h }
    public func intersection(_ o: Box) -> Box? {
        let l = max(x, o.x), t = max(y, o.y), r = min(x + w, o.x + o.w), b = min(y + h, o.y + o.h)
        return r > l && b > t ? Box(l, t, r - l, b - t) : nil
    }
}

public struct DisplayInfo: Equatable, Codable, Sendable {
    public var index: Int          // 1-based; what the model sees
    public var systemID: UInt32
    public var frame: Box          // global points, top-left origin; may be negative
    public var isMain: Bool
    public init(index: Int, systemID: UInt32, frame: Box, isMain: Bool) {
        self.index = index; self.systemID = systemID; self.frame = frame; self.isMain = isMain
    }
}

/// Models answer in 0...1000 coordinates *per display image*. Resolution, Retina scale and
/// screenshot downscaling therefore never enter the maths, which is what usually breaks
/// clicks on a second monitor.
public enum Geo {
    public static let span = 1000.0

    public static func global(nx: Double, ny: Double, on d: DisplayInfo) -> Pt {
        let f = d.frame
        // Stay one point inside so 1000 never lands on the neighbouring display.
        let x = min(max(f.x + nx / span * f.w, f.x + 1), f.x + f.w - 1)
        let y = min(max(f.y + ny / span * f.h, f.y + 1), f.y + f.h - 1)
        return Pt(x, y)
    }

    public static func normalized(_ p: Pt, on d: DisplayInfo) -> (Int, Int) {
        (Int(((p.x - d.frame.x) / d.frame.w * span).rounded()), Int(((p.y - d.frame.y) / d.frame.h * span).rounded()))
    }

    public static func display(containing p: Pt, in ds: [DisplayInfo]) -> DisplayInfo? {
        ds.first { $0.frame.contains(p) }
    }

    /// The display showing most of a box (windows can straddle two).
    public static func display(showing b: Box, in ds: [DisplayInfo]) -> DisplayInfo? {
        ds.map { ($0, $0.frame.intersection(b)?.area ?? 0) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    /// Top-left global <-> AppKit bottom-left global. Its own inverse.
    public static func flipY(_ y: Double, primaryHeight: Double) -> Double { primaryHeight - y }
}

/// A quintic segment that starts with the cursor's current velocity and lands at rest.
/// Retargeting mid-flight bends the path instead of stopping and restarting.
public struct CursorPath: Sendable {
    public let from: Pt, to: Pt, velocity: Pt, duration: Double
    public init(from: Pt, to: Pt, velocity: Pt = Pt(0, 0), pace: Double = 1) {
        self.from = from; self.to = to; self.velocity = velocity
        let d = from.distance(to: to)
        duration = d < 1 ? 0.01 : min(max((0.09 + 0.075 * log2(1 + d / 60)) * pace, 0.08), 0.6 * max(pace, 1))
    }
    public func position(at t: Double) -> Pt {
        let s = min(max(t / duration, 0), 1)
        func f(_ p0: Double, _ p1: Double, _ v: Double) -> Double {
            let D = p1 - p0, V = v * duration
            return p0 + V * s + (10 * D - 6 * V) * pow(s, 3) + (8 * V - 15 * D) * pow(s, 4) + (6 * D - 3 * V) * pow(s, 5)
        }
        return Pt(f(from.x, to.x, velocity.x), f(from.y, to.y, velocity.y))
    }
    public func velocity(at t: Double) -> Pt {
        let s = min(max(t / duration, 0), 1)
        func f(_ p0: Double, _ p1: Double, _ v: Double) -> Double {
            let D = p1 - p0, V = v * duration
            return (V + 3 * (10 * D - 6 * V) * s * s + 4 * (8 * V - 15 * D) * pow(s, 3) + 5 * (6 * D - 3 * V) * pow(s, 4)) / duration
        }
        return Pt(f(from.x, to.x, velocity.x), f(from.y, to.y, velocity.y))
    }
}
