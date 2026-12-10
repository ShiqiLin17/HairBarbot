//
//  CoverageGrid.swift
//  HaircutControl
//
//  Which parts of the head have been cut. Port of the PC's coverage grid (pc/controller.py):
//  a yaw × pitch grid over the cut area; a cell is done once it has spent `doneDwell` seconds
//  under the cutter's footprint while the gate said "Cut here".
//
//  The PC only counted time with the clipper reported on, which the Rev 3 board never reports
//  (no relay), so its coverage stayed at 0. Here the gate's "Cut here" (seated, sure, right
//  length) is what counts.
//

import Foundation
import simd

/// The areas shown as "next" to the user (the style's five regions, with left and right sides apart).
public enum CoverageArea: String, CaseIterable, Codable, Sendable {
    case top, front, leftSide, rightSide, back, neck

    public var title: String {
        switch self {
        case .top: "Top"
        case .front: "Front"
        case .leftSide: "Left side"
        case .rightSide: "Right side"
        case .back: "Back"
        case .neck: "Neck"
        }
    }

    public static func of(_ s: Spot) -> CoverageArea {
        switch GuardMap.regionName(yaw: s.yaw, pitch: s.pitch) {
        case "top": .top
        case "neck": .neck
        case "front": .front
        case "back": .back
        case "left side": .leftSide
        default: .rightSide
        }
    }
}

public struct CoverageGrid: Sendable {
    public struct Cell: Sendable {
        public let spot: Spot
        public let direction: SIMD3<Double>
        public let area: CoverageArea
        public var dwell: Double = 0
    }

    public let yawStep: Double
    public let pitchStep: Double
    /// Seconds under the footprint for a cell to count as cut (COVER_DWELL_S).
    public var doneDwell = 0.4
    /// Half-width of the footprint, degrees (COVER_RADIUS_DEG).
    public var footprintDeg = 12.0
    public private(set) var cells: [Cell]
    /// Time spent cutting, seconds.
    public private(set) var cutTime: Double = 0
    /// Cells per area, and how many of them are done (kept up to date by `add`).
    private var areaTotal: [CoverageArea: Int] = [:]
    private var areaDone: [CoverageArea: Int] = [:]
    private var doneTotal = 0

    /// Cells cover the cut area only (above the face, ears and neck line).
    public init(yawStep: Double = 10, pitchStep: Double = 5) {
        self.yawStep = yawStep
        self.pitchStep = pitchStep
        var cells = [Cell]()
        var p = 0.0
        while p <= 110 + 1e-9 {
            var y = -180.0
            // the crown is one cell, not a ring of 36
            let yawCount = p < 1e-9 ? 1 : Int((360 / yawStep).rounded())
            for _ in 0..<yawCount {
                let s = Spot(yaw: y, pitch: p)
                if GuardMap.inCutZone(yaw: y, pitch: p) {
                    cells.append(Cell(spot: s, direction: s.direction, area: .of(s)))
                }
                y += yawStep
            }
            p += pitchStep
        }
        self.cells = cells
        for c in cells { areaTotal[c.area, default: 0] += 1 }
    }

    /// Adds `dt` seconds of cutting at `spot` (call only while the gate says Cut here).
    /// - Returns: the areas that just became done (for a chime).
    @discardableResult
    public mutating func add(_ spot: Spot, dt: Double) -> [CoverageArea] {
        guard dt > 0 else { return [] }
        cutTime += dt
        let c = spot.direction
        let cosR = cos(footprintDeg * .pi / 180)
        var finished = [CoverageArea]()
        for i in cells.indices where simd_dot(cells[i].direction, c) >= cosR {
            let wasDone = isCellDone(i)
            cells[i].dwell += dt
            guard !wasDone, isCellDone(i) else { continue }
            let area = cells[i].area
            let areaWasDone = isDone(area)
            areaDone[area, default: 0] += 1
            doneTotal += 1
            if !areaWasDone && isDone(area) { finished.append(area) }
        }
        return finished
    }

    public mutating func reset() {
        for i in cells.indices { cells[i].dwell = 0 }
        cutTime = 0
        areaDone = [:]
        doneTotal = 0
    }

    public func isCellDone(_ i: Int) -> Bool { cells[i].dwell >= doneDwell }

    /// Fraction of the cut area done, 0...1.
    public var fraction: Double {
        guard !cells.isEmpty else { return 0 }
        return Double(doneTotal) / Double(cells.count)
    }

    public func fraction(_ area: CoverageArea) -> Double {
        guard let total = areaTotal[area], total > 0 else { return 1 }
        return Double(areaDone[area] ?? 0) / Double(total)
    }

    /// An area counts as done at 90% (the PC's "todo" threshold).
    public func isDone(_ area: CoverageArea) -> Bool { fraction(area) >= 0.9 }

    /// The area to suggest next: the least-covered one that isn't done (nil when all are).
    public var next: CoverageArea? {
        CoverageArea.allCases.filter { !isDone($0) }.min { fraction($0) < fraction($1) }
    }

    /// Is the spot closest to `spot` already cut? (for drawing the hatch on the head)
    public func isDone(near spot: Spot) -> Bool {
        let d = spot.direction
        var best = -2.0, bestI = -1
        for i in cells.indices {
            let dot = simd_dot(cells[i].direction, d)
            if dot > best { best = dot; bestI = i }
        }
        return bestI >= 0 && best > cos(max(yawStep, pitchStep) * .pi / 180) && isCellDone(bestI)
    }
}
