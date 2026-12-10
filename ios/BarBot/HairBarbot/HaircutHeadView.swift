//
//  HaircutHeadView.swift
//  HairBarbot
//
//  The person's scanned head, colored by the cut length a style gives each spot
//  (fade ramp from design/style-guide.md: dark = longer, light = shorter), with an
//  optional dot where the cutter is. Drag to turn it.
//

import HaircutControl
import SceneKit
import SwiftUI

/// Where each vertex of the head sits in the cutter's terms (yaw around the head, pitch down from the crown).
/// FLAME head space: meters, y = up, z = out of the face, x = toward the person's left.
struct HeadSpots {
    let center: SIMD3<Float>
    let yaw: [Double]
    let pitch: [Double]
    let directions: [SIMD3<Float>]

    init(mesh: HeadMesh) {
        let v = mesh.vertices
        let n = v.count / 3
        // The PC's head center: ear level, about 11.5 cm below the crown, halfway front to back.
        // Same rule the haircut uses to find the cutter's spot (HaircutControl).
        center = HeadSurface.center(vertices: v)
        var yaw = [Double](), pitch = [Double](), dirs = [SIMD3<Float>]()
        yaw.reserveCapacity(n); pitch.reserveCapacity(n); dirs.reserveCapacity(n)
        for i in 0..<n {
            let d = SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2]) - center
            let u = simd_length(d) > 0 ? simd_normalize(d) : SIMD3<Float>(0, 1, 0)
            dirs.append(u)
            yaw.append(Double(atan2(u.x, u.z)) * 180 / .pi)
            pitch.append(Double(acos(max(-1, min(1, u.y)))) * 180 / .pi)
        }
        self.yaw = yaw; self.pitch = pitch; self.directions = dirs
    }

    /// The vertex closest to a (yaw, pitch) spot.
    func vertex(yaw: Double, pitch: Double) -> Int {
        let y = yaw * .pi / 180, p = pitch * .pi / 180
        let want = SIMD3(Float(sin(p) * sin(y)), Float(cos(p)), Float(sin(p) * cos(y)))
        var best = 0
        var bestDot = -Float.greatestFiniteMagnitude
        for (i, d) in directions.enumerated() {
            let dot = simd_dot(d, want)
            if dot > bestDot { bestDot = dot; best = i }
        }
        return best
    }
}

/// Fade ramp colors for a length (mm).
enum LengthColors {
    static let ramp: [UIColor] = Color.brand.fadeRamp.map { UIColor($0) }   // longest → shortest

    static func color(mm: Double) -> SIMD4<Float> {
        let t = (GuardRange.max - mm) / (GuardRange.max - GuardRange.min)    // 0 = longest, 1 = shortest
        let f = max(0, min(1, t)) * Double(ramp.count - 1)
        let i = min(ramp.count - 2, Int(f))
        let a = rgba(ramp[i]), b = rgba(ramp[i + 1])
        return a + (b - a) * Float(f - Double(i))
    }

    static func rgba(_ c: UIColor) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD4(Float(r), Float(g), Float(b), 1)
    }
}

struct HaircutHeadView: UIViewRepresentable {
    let mesh: HeadMesh
    let plan: HaircutPlan
    /// Where the cutter is, if known.
    var cutterSpot: (yaw: Double, pitch: Double)?
    var background: UIColor = UIColor(Color.brand.surface2)

    final class Coordinator {
        var head: SCNNode?
        var marker: SCNNode?
        var spots: HeadSpots?
        var plan: HaircutPlan?
        var lastMarkerVertex = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        let scene = SCNScene()
        let spots = HeadSpots(mesh: mesh)
        let head = HeadMeshNode.make(vertices: mesh.vertices, triangles: mesh.triangles, color: .white)
        head.simdPosition = -spots.center
        scene.rootNode.addChildNode(head)

        let dot = SCNNode(geometry: SCNSphere(radius: 0.007))
        dot.geometry?.firstMaterial?.diffuse.contents = UIColor(Color.brand.primary)
        dot.geometry?.firstMaterial?.lightingModel = .constant
        dot.isHidden = true
        head.addChildNode(dot)

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.01
        // three-quarter view from the left and a little above, so the fade on the side shows
        camera.simdPosition = SIMD3<Float>(0.26, 0.12, 0.34)
        camera.simdLook(at: SIMD3<Float>(0, 0.01, 0))
        scene.rootNode.addChildNode(camera)

        view.scene = scene
        view.pointOfView = camera
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.backgroundColor = background
        view.antialiasingMode = .multisampling4X

        context.coordinator.head = head
        context.coordinator.marker = dot
        context.coordinator.spots = spots
        recolor(context.coordinator)
        moveMarker(context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if context.coordinator.plan != plan { recolor(context.coordinator) }
        moveMarker(context.coordinator)
    }

    /// Colors every vertex by its cut length; face, ears and neck (not cut) stay skin colored.
    private func recolor(_ c: Coordinator) {
        guard let head = c.head, let spots = c.spots else { return }
        c.plan = plan
        LengthColors.paint(head, spots: spots, plan: plan)
    }

    private func moveMarker(_ c: Coordinator) {
        guard let dot = c.marker, let spots = c.spots else { return }
        guard let spot = cutterSpot else { dot.isHidden = true; return }
        let i = spots.vertex(yaw: spot.yaw, pitch: spot.pitch)
        dot.isHidden = false
        guard i != c.lastMarkerVertex else { return }
        c.lastMarkerVertex = i
        let v = mesh.vertices
        let p = SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2])
        dot.simdPosition = p + spots.directions[i] * 0.004
    }
}

extension LengthColors {
    /// Gives a head node's geometry one color per vertex: the style's length there (fade ramp),
    /// skin color where nothing is cut.
    static func paint(_ head: SCNNode, spots: HeadSpots, plan: HaircutPlan) {
        guard let old = head.geometry else { return }
        let skin = rgba(UIColor(Color.brand.warmWhite))
        var colors = [SIMD4<Float>]()
        colors.reserveCapacity(spots.yaw.count)
        for i in spots.yaw.indices {
            let y = spots.yaw[i], p = spots.pitch[i]
            colors.append(GuardMap.inCutZone(yaw: y, pitch: p)
                          ? color(mm: GuardMap.length(yaw: y, pitch: p, plan: plan))
                          : skin)
        }
        let data = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: data, semantic: .color, vectorCount: colors.count,
                                            usesFloatComponents: true, componentsPerVector: 4,
                                            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                            dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let sources = old.sources.filter { $0.semantic != .color } + [colorSource]
        let geometry = SCNGeometry(sources: sources, elements: old.elements)
        geometry.materials = old.materials
        head.geometry = geometry
    }
}

/// The length legend under a head map: five swatches with the lengths at both ends (never color alone).
struct LengthLegend: View {
    var body: some View {
        HStack(spacing: 8) {
            Text("\(GuardRange.cm(GuardRange.max)) cm")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.brand.muted)
            HStack(spacing: 2) {
                ForEach(Array(Color.brand.fadeRamp.enumerated()), id: \.offset) { _, c in
                    RoundedRectangle(cornerRadius: 3).fill(c).frame(height: 10)
                }
            }
            Text("\(GuardRange.cm(GuardRange.min)) cm")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.brand.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Darker is longer hair, \(GuardRange.cm(GuardRange.max)) centimeters; lighter is shorter, \(GuardRange.cm(GuardRange.min)) centimeters.")
    }
}

/// Loads a saved person's head mesh off the main thread.
@MainActor
func loadHeadMesh(_ person: String, from heads: HeadStore) async -> HeadMesh? {
    guard let head = heads.heads.first(where: { $0.name == person }) else { return nil }
    return try? await Task.detached(priority: .userInitiated) { try HeadMesh.build(head) }.value
}

// MARK: - The head while cutting

/// The person's head while cutting, drawn as in a MIRROR (they face the phone and use it like
/// one: move the cutter to your right, the ring moves right). Colored by the style; areas already
/// cut get a stripe pattern (not green: green means "ready"); the cutter is a ring the size of
/// its footprint, growing with the uncertainty. The view turns to keep the cutter's spot in front
/// (slowly), or, with Reduce Motion, jumps between five fixed views.
struct CuttingHeadView: UIViewRepresentable {
    let mesh: HeadMesh
    let plan: HaircutPlan
    var spot: Spot?
    /// Ring size: the footprint plus the uncertainty, degrees around the head.
    var ringDeg: Double
    let coverage: CoverageGrid
    let coverageVersion: Int
    var reduceMotion: Bool
    /// The summary lets you drag the head around; while cutting the view follows the cutter.
    var allowsTurning = false

    final class Coordinator {
        var head: SCNNode?
        var hatch: SCNNode?
        var ring: SCNNode?
        var camera: SCNNode?
        var spots: HeadSpots?
        var surfaceRadius: Float = 0.09
        /// For each vertex, the coverage cell closest to it (worked out once).
        var vertexCell: [Int] = []
        var shownVersion = -1
        var cameraSpot: Spot?
        var lastRingVertex = -1
        var lastRingDeg = -1.0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let c = context.coordinator
        let view = SCNView()
        let scene = SCNScene()
        let spots = HeadSpots(mesh: mesh)

        // mirror: everything on the head lives under a node flipped left to right
        let mirror = SCNNode()
        mirror.simdScale = SIMD3(-1, 1, 1)
        scene.rootNode.addChildNode(mirror)

        let head = HeadMeshNode.make(vertices: mesh.vertices, triangles: mesh.triangles, color: .white)
        head.simdPosition = -spots.center
        mirror.addChildNode(head)
        LengthColors.paint(head, spots: spots, plan: plan)

        let hatch = SCNNode()
        head.addChildNode(hatch)

        let ring = SCNNode(geometry: SCNTorus(ringRadius: 0.02, pipeRadius: 0.0018))
        let ringMaterial = SCNMaterial()
        ringMaterial.diffuse.contents = UIColor(Color.brand.primary)
        ringMaterial.lightingModel = .constant
        ring.geometry?.materials = [ringMaterial]
        ring.isHidden = true
        head.addChildNode(ring)

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.01
        camera.camera?.fieldOfView = 38
        scene.rootNode.addChildNode(camera)

        view.scene = scene
        view.pointOfView = camera
        view.allowsCameraControl = allowsTurning
        view.autoenablesDefaultLighting = true
        view.backgroundColor = UIColor(Color.brand.surface2)
        view.antialiasingMode = .multisampling4X

        c.head = head
        c.hatch = hatch
        c.ring = ring
        c.camera = camera
        c.spots = spots
        var radius: Float = 0
        let v = mesh.vertices
        let n = v.count / 3
        for i in 0..<n {
            radius += simd_length(SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2]) - spots.center)
        }
        c.surfaceRadius = n > 0 ? radius / Float(n) : 0.09
        c.vertexCell = Self.nearestCells(spots: spots, coverage: coverage)
        placeCamera(c, animated: false)
        update(c)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.allowsCameraControl = allowsTurning
        update(context.coordinator)
    }

    private func update(_ c: Coordinator) {
        if c.shownVersion != coverageVersion {
            c.shownVersion = coverageVersion
            redrawHatch(c)
        }
        moveRing(c)
        if !allowsTurning { placeCamera(c, animated: !reduceMotion) }
    }

    // MARK: Cut areas

    private static func nearestCells(spots: HeadSpots, coverage: CoverageGrid) -> [Int] {
        let cellDirs = coverage.cells.map { SIMD3<Float>(Float($0.direction.x), Float($0.direction.y), Float($0.direction.z)) }
        let reach = cos(Float(max(coverage.yawStep, coverage.pitchStep)) * .pi / 180)
        return spots.directions.map { d in
            var best = -1, bestDot: Float = -2
            for (i, cd) in cellDirs.enumerated() {
                let dot = simd_dot(d, cd)
                if dot > bestDot { bestDot = dot; best = i }
            }
            return bestDot >= reach ? best : -1
        }
    }

    /// The triangles whose three corners are in cut cells, drawn again just above the head with stripes.
    private func redrawHatch(_ c: Coordinator) {
        guard let hatch = c.hatch, let spots = c.spots else { return }
        let done = c.vertexCell.map { $0 >= 0 && coverage.isCellDone($0) }
        let t = mesh.triangles
        var indices = [UInt32]()
        var f = 0
        while f + 2 < t.count {
            if done[Int(t[f])] && done[Int(t[f + 1])] && done[Int(t[f + 2])] {
                indices += [t[f], t[f + 1], t[f + 2]]
            }
            f += 3
        }
        guard !indices.isEmpty else {
            hatch.geometry = nil
            return
        }
        let v = mesh.vertices
        let n = v.count / 3
        var positions = [SCNVector3](), uvs = [CGPoint]()
        positions.reserveCapacity(n)
        uvs.reserveCapacity(n)
        let stripe: Float = 0.009      // one stripe every 9 mm
        for i in 0..<n {
            let p = SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2]) + spots.directions[i] * 0.0015
            positions.append(SCNVector3(p.x, p.y, p.z))
            // stripes run diagonally around the head, so they show from every side
            uvs.append(CGPoint(x: CGFloat((p.x + p.z + p.y) / stripe), y: CGFloat((p.y - p.x) / stripe)))
        }
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: positions),
                                             SCNGeometrySource(textureCoordinates: uvs)],
                                   elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = Self.stripeImage
        material.diffuse.wrapS = .repeat
        material.diffuse.wrapT = .repeat
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.writesToDepthBuffer = false
        material.blendMode = .alpha
        geometry.materials = [material]
        hatch.geometry = geometry
    }

    /// One diagonal stripe: white with a navy edge, so it shows on dark and light lengths alike.
    private static let stripeImage: UIImage = {
        let size = CGSize(width: 32, height: 32)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let g = ctx.cgContext
            g.clear(CGRect(origin: .zero, size: size))
            for (width, color) in [(CGFloat(9), UIColor(Color.brand.navy).withAlphaComponent(0.55)),
                                   (CGFloat(5), UIColor(Color.brand.warmWhite).withAlphaComponent(0.9))] {
                g.setStrokeColor(color.cgColor)
                g.setLineWidth(width)
                for offset in [-32.0, 0, 32] {
                    g.move(to: CGPoint(x: offset, y: 32))
                    g.addLine(to: CGPoint(x: offset + 32, y: 0))
                }
                g.strokePath()
            }
        }
    }()

    // MARK: Cutter ring

    private func moveRing(_ c: Coordinator) {
        guard let ring = c.ring, let spots = c.spots else { return }
        guard let spot else { ring.isHidden = true; return }
        ring.isHidden = false
        let i = spots.vertex(yaw: spot.yaw, pitch: spot.pitch)
        if i != c.lastRingVertex {
            c.lastRingVertex = i
            let v = mesh.vertices
            let p = SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2])
            let normal = spots.directions[i]
            ring.simdPosition = p + normal * 0.004
            ring.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: normal)
        }
        if abs(ringDeg - c.lastRingDeg) > 0.4, let torus = ring.geometry as? SCNTorus {
            c.lastRingDeg = ringDeg
            torus.ringRadius = CGFloat(c.surfaceRadius * tan(Float(min(ringDeg, 35)) * .pi / 180))
        }
    }

    // MARK: Camera

    /// Looks at the spot being cut from outside the head (mirrored like the head), a little above.
    private func placeCamera(_ c: Coordinator, animated: Bool) {
        guard let camera = c.camera else { return }
        var want = spot ?? c.cameraSpot ?? Spot(yaw: 30, pitch: 45)
        if reduceMotion {
            // five fixed views: front, left, right, back (and the top for the crown)
            let yaws: [Double] = [0, 90, -90, 180]
            let y = yaws.min { abs(angleBetween($0, want.yaw)) < abs(angleBetween($1, want.yaw)) } ?? 0
            want = Spot(yaw: y, pitch: want.pitch < 25 ? 10 : 50)
        } else if want.pitch < 20, let old = c.cameraSpot {
            want.yaw = old.yaw    // over the crown the yaw means little: keep the side we were on
        }
        if let old = c.cameraSpot {
            let moved = abs(angleBetween(old.yaw, want.yaw)) + abs(old.pitch - want.pitch)
            if moved < (reduceMotion ? 1 : 8) { return }
        }
        c.cameraSpot = want
        // elevation: from 70° above the horizon (crown) down to 15° (around the ears)
        let elevation = max(15, min(70, 90 - want.pitch)) * .pi / 180
        let yaw = want.yaw * .pi / 180
        // mirrored: x flips (the head node lives under a mirror)
        let dir = SIMD3<Float>(Float(-sin(yaw) * cos(elevation)), Float(sin(elevation)), Float(cos(yaw) * cos(elevation)))
        let position = dir * 0.46
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.6 : 0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        camera.simdPosition = position
        camera.simdLook(at: SIMD3(0, -0.01, 0), up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        SCNTransaction.commit()
    }

    private func angleBetween(_ a: Double, _ b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }
}
