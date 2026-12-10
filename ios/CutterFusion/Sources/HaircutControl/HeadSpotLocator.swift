//
//  HeadSpotLocator.swift
//  HaircutControl
//
//  Where on the head is the cutter? Two answers, blended by how sure each one is:
//
//  1. Position: the guard's centre point in head space (from the fused tags + IMU pose).
//     Good while the camera sees the tags (σ of a few mm). Goes stale within seconds without them.
//  2. Orientation: the spot whose surface faces the cutter's into-scalp axis (the PC's
//     SurfaceLocator idea). Needs only the head pose (the face is in view: the person faces the
//     phone) and the IMU, so it keeps working at the back of the head where the tags are hidden.
//     Only valid while the cutter sits flat: at least two force pads pressed.
//
//  When both are available and disagree by more than `maxDisagreeDeg`, the result is marked
//  unsure: the app keeps the guard long and asks the user to show the cutter to the camera.
//

import Foundation
import simd

public struct LocatorInput: Sendable {
    /// The guard's centre point in head space (meters), if the fused pose is known.
    public var guardPoint: SIMD3<Double>?
    /// 1-σ position uncertainty of that point (meters).
    public var positionSigma: Double?
    /// The cutter's into-scalp axis in head space (unit), if the IMU / fused pose is known.
    public var intoScalp: SIMD3<Double>?
    /// 1-σ orientation uncertainty of that axis (degrees).
    public var rotationSigmaDeg: Double
    /// Pads pressed (0...3).
    public var padsPressed: Int

    public init(guardPoint: SIMD3<Double>? = nil, positionSigma: Double? = nil,
                intoScalp: SIMD3<Double>? = nil, rotationSigmaDeg: Double = 2, padsPressed: Int = 0) {
        self.guardPoint = guardPoint
        self.positionSigma = positionSigma
        self.intoScalp = intoScalp
        self.rotationSigmaDeg = rotationSigmaDeg
        self.padsPressed = padsPressed
    }

    /// Seated = pressed flat on the head: two of the three pads at least.
    public var seated: Bool { padsPressed >= 2 }
}

public struct LocatedSpot: Hashable, Sendable {
    public enum Source: String, Sendable { case position, orientation, both }

    public var spot: Spot
    /// 1-σ uncertainty of the spot, degrees around the head.
    public var sigmaDeg: Double
    public var source: Source
    /// Angle between the two answers when both were available (degrees).
    public var disagreeDeg: Double?
    /// The two answers disagree too much to trust either.
    public var unsure: Bool

    public init(spot: Spot, sigmaDeg: Double, source: Source, disagreeDeg: Double? = nil, unsure: Bool = false) {
        self.spot = spot
        self.sigmaDeg = sigmaDeg
        self.source = source
        self.disagreeDeg = disagreeDeg
        self.unsure = unsure
    }
}

public struct HeadSpotLocator: Sendable {
    public struct Config: Sendable {
        /// Use the position answer only while it's this sure (meters).
        public var maxPositionSigma = 0.008
        /// Ignore a position this far off the scalp (meters): the cutter is in the air.
        public var maxOffSurface = 0.025
        /// Base uncertainty of the orientation answer (degrees): tilted contact, head not round.
        public var orientationSigmaDeg = 6.0
        /// Ignore the orientation answer if no surface faces the axis within this (degrees).
        public var maxNormalErrorDeg = 25.0
        /// Both answers available and further apart than this: unsure.
        public var maxDisagreeDeg = 15.0
        public init() {}
    }

    public let surface: HeadSurface
    public var config: Config

    public init(surface: HeadSurface, config: Config = Config()) {
        self.surface = surface
        self.config = config
    }

    public func locate(_ input: LocatorInput) -> LocatedSpot? {
        let byPosition = positionAnswer(input)
        let byOrientation = orientationAnswer(input)
        switch (byPosition, byOrientation) {
        case (nil, nil):
            return nil
        case let (p?, nil):
            return LocatedSpot(spot: HeadSphere.spot(p.dir), sigmaDeg: p.sigma, source: .position)
        case let (nil, o?):
            return LocatedSpot(spot: HeadSphere.spot(o.dir), sigmaDeg: o.sigma, source: .orientation)
        case let (p?, o?):
            let gap = HeadSphere.angle(p.dir, o.dir)
            if gap > config.maxDisagreeDeg {
                // Keep the tags' answer for drawing, but mark it unsure.
                return LocatedSpot(spot: HeadSphere.spot(p.dir), sigmaDeg: max(p.sigma, gap),
                                   source: .both, disagreeDeg: gap, unsure: true)
            }
            // Inverse-variance blend on the sphere.
            let wp = 1 / (p.sigma * p.sigma), wo = 1 / (o.sigma * o.sigma)
            let dir = simd_normalize(p.dir * wp + o.dir * wo)
            let sigma = (1 / (wp + wo)).squareRoot()
            return LocatedSpot(spot: HeadSphere.spot(dir), sigmaDeg: sigma, source: .both, disagreeDeg: gap)
        }
    }

    private func positionAnswer(_ input: LocatorInput) -> (dir: SIMD3<Double>, sigma: Double)? {
        guard let point = input.guardPoint, let sigma = input.positionSigma,
              sigma <= config.maxPositionSigma else { return nil }
        let d = point - surface.center
        let r = simd_length(d)
        guard r > 0.02 else { return nil }
        // Hovering well off the head: not on a spot (still drawn by the app, but not cut).
        if abs(r - surface.meanRadius) > config.maxOffSurface + 0.03 && !input.seated { return nil }
        let sigmaDeg = atan2(sigma, max(r, 0.05)) * 180 / .pi
        return (d / r, max(sigmaDeg, 1))
    }

    private func orientationAnswer(_ input: LocatorInput) -> (dir: SIMD3<Double>, sigma: Double)? {
        guard input.seated, let axis = input.intoScalp,
              let hit = surface.spotFacing(-axis), hit.errorDeg <= config.maxNormalErrorDeg else { return nil }
        let sigma = (config.orientationSigmaDeg * config.orientationSigmaDeg
                     + input.rotationSigmaDeg * input.rotationSigmaDeg).squareRoot()
        return (hit.spot.direction, sigma)
    }
}
