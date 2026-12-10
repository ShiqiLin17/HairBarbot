//
//  Styles.swift
//  HaircutControl
//
//  Haircut styles: a guard length (= hair length, mm) for every spot on the head.
//  A direct port of Shiqi's pc/styles.py and the cut zone in pc/orientation.py, so the phone
//  cuts exactly what the style screen shows. If you change one, change the other, then run
//  `python3 tools/style_golden.py` and `swift test` (StyleParityTests checks the two agree).
//
//  Spots on the head: yaw around the head (0 = face, +90 = left ear, 180 = back),
//  pitch down from the crown (0 = crown, 90 = ear level).
//

import Foundation

/// The five regions a style sets a length for. Lengths blend smoothly between them.
public enum HeadRegion: String, CaseIterable, Codable, Hashable, Sendable {
    case top, front, sides, back, nape

    public var title: String {
        switch self {
        case .top: "Top"
        case .front: "Front"
        case .sides: "Sides"
        case .back: "Back"
        case .nape: "Neck"
        }
    }
}

/// What the user chose: a style's lengths, maybe edited.
public struct HaircutPlan: Codable, Hashable, Sendable {
    /// Key of the built-in style (same keys as pc/styles.py), or "custom".
    public var key: String
    public var name: String
    public var detail: String
    /// mm per region, within the guard's range.
    public var lengths: [HeadRegion: Double]
    /// Fade: sides and back get shorter toward the bottom, down to this length (mm). nil = no fade.
    public var fadeTo: Double?

    public init(key: String, name: String, detail: String, lengths: [HeadRegion: Double], fadeTo: Double?) {
        self.key = key
        self.name = name
        self.detail = detail
        self.lengths = lengths
        self.fadeTo = fadeTo
    }

    public func length(_ r: HeadRegion) -> Double { lengths[r] ?? GuardRange.max }

    /// "Top 2.5 · Sides 1.8 · Neck 1.3 cm"
    public var summary: String {
        let parts = [HeadRegion.top, .sides, .nape].map { "\($0.title) \(GuardRange.cm(length($0)))" }
        return parts.joined(separator: " · ") + " cm"
    }

    public var isFade: Bool { fadeTo != nil }

    /// The longest length anywhere in this style: where the guard goes whenever the app isn't sure.
    public var longest: Double {
        GuardRange.clamp(HeadRegion.allCases.map { length($0) }.max() ?? GuardRange.max)
    }

    /// The shortest length anywhere in this style.
    public var shortest: Double {
        GuardRange.clamp((HeadRegion.allCases.map { length($0) } + [fadeTo].compactMap { $0 }).min() ?? GuardRange.min)
    }

    /// This style with every length raised to at least `minimum` (the cutter's real shortest length today).
    public func raised(toAtLeast minimum: Double) -> HaircutPlan {
        var p = self
        for r in HeadRegion.allCases { p.lengths[r] = Swift.max(length(r), minimum) }
        if let f = fadeTo { p.fadeTo = Swift.max(f, minimum) }
        return p
    }
}

/// The guard's range for styles (GUARD_MIN / GUARD_MAX in pc/config.py): about 13–25 mm.
/// The cutter itself may not reach 13 mm (see `GuardLimits`).
public enum GuardRange {
    public static let min = 13.0
    public static let max = 25.0

    /// mm → "1.8" (cm, one decimal)
    public static func cm(_ mm: Double) -> String { String(format: "%.1f", mm / 10) }
    public static func clamp(_ v: Double) -> Double { Swift.max(min, Swift.min(max, v)) }
}

public enum HaircutStyles {
    /// Built-in styles, same as STYLES in pc/styles.py. Fades first.
    public static let all: [HaircutPlan] = [
        plan("fade", "Fade", "Longer on top. The sides and back fade down to the shortest guard at the bottom.",
             top: 25, front: 25, sides: 18, back: 18, nape: 13, fadeTo: 13),
        plan("fade25", "Soft fade", "2.5 cm on top, fading down to 1.5 cm at the neck and sides.",
             top: 25, front: 25, sides: 25, back: 25, nape: 15, fadeTo: 15),
        plan("classic", "Classic short", "Longer on top, short and tidy on the sides and back.",
             top: 25, front: 25, sides: 16, back: 16, nape: 13, fadeTo: nil),
        plan("buzz", "Short all over", "The shortest guard (about 1.3 cm) everywhere.",
             top: 13, front: 13, sides: 13, back: 13, nape: 13, fadeTo: nil),
        plan("even20", "Even 2 cm", "2 cm all over. A simple, tidy trim.",
             top: 20, front: 20, sides: 20, back: 20, nape: 20, fadeTo: nil),
        plan("even25", "Even 2.5 cm", "The longest guard everywhere. Good for a first test.",
             top: 25, front: 25, sides: 25, back: 25, nape: 25, fadeTo: nil),
    ]

    private static func plan(_ key: String, _ name: String, _ detail: String,
                             top: Double, front: Double, sides: Double, back: Double, nape: Double,
                             fadeTo: Double?) -> HaircutPlan {
        HaircutPlan(key: key, name: name, detail: detail,
                    lengths: [.top: top, .front: front, .sides: sides, .back: back, .nape: nape],
                    fadeTo: fadeTo)
    }
}

/// Guard length at a spot on the head. Port of guard_length() in pc/styles.py.
public enum GuardMap {
    static func interp(_ x: Double, _ xs: [Double], _ ys: [Double]) -> Double {
        if x <= xs[0] { return ys[0] }
        for i in 1..<xs.count where x <= xs[i] {
            let t = (x - xs[i - 1]) / (xs[i] - xs[i - 1])
            return ys[i - 1] + (ys[i] - ys[i - 1]) * t
        }
        return ys[ys.count - 1]
    }

    private static func clamp01(_ v: Double) -> Double { Swift.max(0, Swift.min(1, v)) }

    public static func length(yaw: Double, pitch: Double, plan: HaircutPlan) -> Double {
        let ay = abs(yaw)
        let l = { (r: HeadRegion) in plan.length(r) }
        var lower = interp(ay, [0, 50, 70, 115, 135, 180],
                           [l(.front), l(.front), l(.sides), l(.sides), l(.back), l(.back)])
        if let fadeTo = plan.fadeTo {
            // fade over a wide band, from 40° down to the edge of the cut zone, so the guard never jumps
            let mp = interp(ay, [0, 50, 70, 115, 135, 180], [55, 55, 72, 75, 90, 105])
            let t = clamp01((pitch - 40) / (mp - 40))
            lower += (fadeTo - lower) * t
        }
        if ay > 115 {
            let w = clamp01((ay - 115) / 20) * clamp01((pitch - 85) / 10)
            lower = lower * (1 - w) + l(.nape) * w
        }
        let wt = clamp01((pitch - 35) / 20)   // 0 = pure top, 1 = pure lower region
        return GuardRange.clamp(l(.top) * (1 - wt) + lower * wt)
    }

    /// Lowest pitch that still gets cut at this yaw (face, ears and neck are not cut).
    /// Same as ZONE_YAW / ZONE_PITCH in pc/orientation.py (average forehead line).
    public static func maxPitch(yaw: Double) -> Double {
        interp(abs(yaw), [0, 50, 62, 80, 115, 128, 145, 180], [55, 55, 70, 75, 75, 90, 105, 105])
    }

    public static func inCutZone(yaw: Double, pitch: Double) -> Bool { pitch <= maxPitch(yaw: yaw) }

    /// Friendly name of the area, like region_name() in pc/styles.py ("nape" is called "neck" here).
    public static func regionName(yaw: Double, pitch: Double) -> String {
        let ay = abs(yaw)
        if pitch < 35 { return "top" }
        if ay > 115 && pitch > 85 { return "neck" }
        if ay <= 50 { return "front" }
        if ay >= 135 { return "back" }
        return yaw > 0 ? "left side" : "right side"
    }
}
