//
//  HaircutHeadView.swift
//  HairBarbot
//
//  The person's scanned head, colored by the cut length a style gives each spot
//  (fade ramp from design/style-guide.md: dark = longer, light = shorter), with an
//  optional dot where the cutter is. Drag to turn it.
//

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
        var maxY = -Float.greatestFiniteMagnitude
        for i in 0..<n { maxY = max(maxY, v[3 * i + 1]) }
        // The PC's head center is at ear level, about 11.5 cm below the crown, halfway front to back.
        let cy = maxY - 0.115
        var minZ = Float.greatestFiniteMagnitude, maxZ = -Float.greatestFiniteMagnitude
        for i in 0..<n where v[3 * i + 1] > cy {
            minZ = min(minZ, v[3 * i + 2]); maxZ = max(maxZ, v[3 * i + 2])
        }
        center = SIMD3(0, cy, (minZ + maxZ) / 2)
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
        guard let head = c.head, let spots = c.spots, let old = head.geometry else { return }
        c.plan = plan
        let skin = LengthColors.rgba(UIColor(Color.brand.warmWhite))
        var colors = [SIMD4<Float>]()
        colors.reserveCapacity(spots.yaw.count)
        for i in spots.yaw.indices {
            let y = spots.yaw[i], p = spots.pitch[i]
            colors.append(GuardMap.inCutZone(yaw: y, pitch: p)
                          ? LengthColors.color(mm: GuardMap.length(yaw: y, pitch: p, plan: plan))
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
