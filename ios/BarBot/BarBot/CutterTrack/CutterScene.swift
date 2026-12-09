//
//  CutterScene.swift
//  BarBot
//
//  The 3D scene of the Cutter Track tab: the lined-up head, the cutter (simplified from the
//  CAD, with its tags and guard points), and a small phone showing where the camera is.
//  No camera picture. Drag to orbit, pinch to zoom; the view buttons jump to set views.
//  With IMU fusion: a sphere around the guard as big as the position uncertainty, a 3 s trail of
//  the guard colored by where the pose came from (green tags, blue tags+IMU, orange IMU only),
//  and optionally a faint copy of the cutter at the raw tag pose.
//  The guard (its CAD parts, contact points and the uncertainty sphere) slides out along −Y to
//  the length the cutter reports (setGuardLength); in the CAD it's at home, 1/2".
//

import ModelIO
import SceneKit
import SceneKit.ModelIO
import simd
import UIKit

final class CutterScene {
    enum ViewPreset { case phone, side, top }

    let scene = SCNScene()
    let cameraNode = SCNNode()
    weak var view: SCNView?

    private var headNode: SCNNode?
    private var headCenter = SIMD3<Float>.zero        // head space
    private let cutterNode = SCNNode()
    /// The cutter's parts, in the CAD frame, mirrored left to right. ARKit's front-camera world
    /// is a mirror image of the real one, so the cutter in it is a mirrored cutter (tag 0 on +x),
    /// and `cutterWorld` places that mirrored cutter (see CutterTagTracker).
    private let cutterContent = SCNNode()
    private var tagNodes: [Int: SCNNode] = [:]
    private let phoneNode = SCNNode()
    private var phoneWorld = matrix_identity_float4x4
    private var placedView = false
    /// The parts that slide out with the guard: the CAD "guard" object, the guard points and the
    /// uncertainty sphere. Moved by setGuardLength.
    private let guardNode = SCNNode()
    private var guardOffset = SIMD3<Float>.zero
    private static let guardNodeName = "guardAssembly"
    /// Uncertainty sphere (radius 1, scaled to σ), at the guard's middle.
    private let sigmaNode = SCNNode()
    /// A faint copy of the cutter at the raw tag pose (made after the cutter is built).
    private var rawNode = SCNNode()
    /// Show the raw tag pose next to the fused one.
    var showRaw = false
    private let trailNode = SCNNode()
    private var trail: [(point: SIMD3<Float>, source: CutterSource, time: TimeInterval)] = []
    static let trailSeconds = 3.0
    /// The guard's middle in the cutter frame.
    private static let guardCenter: SIMD3<Float> = CutterGeometry.guardPoints.reduce(.zero, +)
        / Float(CutterGeometry.guardPoints.count)

    /// The force-pad dots (CutterGeometry.forcePads order): cyan, orange while pressed.
    private var padDots: [SCNNode] = []
    private static let padPressed = UIColor.orange

    private static let tagSeen = UIColor(red: 0.2, green: 0.8, blue: 0.3, alpha: 1)
    private static let tagUnseen = UIColor(white: 0.08, alpha: 1)

    init() {
        scene.background.contents = UIColor(white: 0.13, alpha: 1)
        let camera = SCNCamera()
        camera.zNear = 0.005
        camera.zFar = 10
        camera.fieldOfView = 50
        cameraNode.camera = camera
        cameraNode.simdPosition = SIMD3(0.5, 0.1, -0.2)
        cameraNode.simdLook(at: SIMD3(0, 0, -0.45), up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        scene.rootNode.addChildNode(cameraNode)

        let light = SCNNode()
        light.light = SCNLight()
        light.light?.type = .ambient
        light.light?.intensity = 400
        scene.rootNode.addChildNode(light)
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        cameraNode.addChildNode(key)   // lights whatever the view looks at

        guardNode.name = Self.guardNodeName
        cutterContent.addChildNode(guardNode)
        buildCutter()
        buildPhone()
        cutterContent.simdScale = SIMD3(-1, 1, 1)
        cutterNode.addChildNode(cutterContent)
        scene.rootNode.addChildNode(cutterNode)
        scene.rootNode.addChildNode(phoneNode)
        cutterNode.isHidden = true

        // Raw tag pose: a faint copy (shares the geometry; its guard is moved by setGuardLength too)
        let rawContent = cutterContent.clone()
        rawNode.addChildNode(rawContent)
        rawNode.opacity = 0.2
        rawNode.isHidden = true
        scene.rootNode.addChildNode(rawNode)

        // Uncertainty sphere
        let sphere = SCNSphere(radius: 1)
        sphere.segmentCount = 24
        sphere.firstMaterial?.diffuse.contents = UIColor(red: 0.35, green: 0.75, blue: 1, alpha: 1)
        sphere.firstMaterial?.lightingModel = .constant
        sphere.firstMaterial?.transparency = 0.18
        sphere.firstMaterial?.writesToDepthBuffer = false
        sphere.firstMaterial?.isDoubleSided = true
        sigmaNode.geometry = sphere
        sigmaNode.simdPosition = Self.guardCenter
        sigmaNode.isHidden = true
        guardNode.addChildNode(sigmaNode)

        scene.rootNode.addChildNode(trailNode)
    }

    // MARK: Building

    /// A model from the app bundle (cutter.obj or cutter_guard.obj), nil if it's missing.
    private static func loadModel(_ name: String) -> SCNNode? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "obj") else { return nil }
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        let loaded = SCNScene(mdlAsset: asset)
        let model = SCNNode()
        for child in loaded.rootNode.childNodes { model.addChildNode(child) }
        model.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { $0.lightingModel = .blinn; $0.isDoubleSided = true }
        }
        return model
    }

    private func buildCutter() {
        // The guard's parts are a separate file (tools/cutter_model), so they can slide with the length
        if let guardModel = Self.loadModel("cutter_guard") {
            guardNode.addChildNode(guardModel)
        } else {
            let guardBox = SCNNode(geometry: SCNBox(width: 0.097, height: 0.076, length: 0.061, chamferRadius: 0.003))
            guardBox.simdPosition = SIMD3(0, -0.045, 0.0064)
            guardBox.opacity = 0.6
            guardNode.addChildNode(guardBox)
        }
        if let model = Self.loadModel("cutter") {
            cutterContent.addChildNode(model)
        } else {
            // Model file missing: a box the size of the cutter, so the pose is still visible
            let box = SCNNode(geometry: SCNBox(width: 0.108, height: 0.19, length: 0.11, chamferRadius: 0.005))
            box.simdPosition = SIMD3(0, 0.01, -0.01)
            box.opacity = 0.6
            cutterContent.addChildNode(box)
        }

        // The tags: a black square (green when used for the pose) with a white bar on its printed top
        for tag in CutterGeometry.tags {
            let node = SCNNode()
            let square = SCNPlane(width: 0.040, height: 0.040)
            square.firstMaterial?.diffuse.contents = Self.tagUnseen
            square.firstMaterial?.lightingModel = .constant
            square.firstMaterial?.isDoubleSided = true
            node.addChildNode(SCNNode(geometry: square))
            let bar = SCNNode(geometry: SCNPlane(width: 0.030, height: 0.004))
            bar.geometry?.firstMaterial?.diffuse.contents = UIColor.white
            bar.geometry?.firstMaterial?.lightingModel = .constant
            bar.geometry?.firstMaterial?.isDoubleSided = true
            bar.simdPosition = SIMD3(0, 0.014, 0.0003)
            node.addChildNode(bar)
            tagNodes[tag.id] = node
            cutterContent.addChildNode(node)
        }
        setTagRotations([:], swapSides: false)

        // Guard contact points
        for (i, p) in CutterGeometry.guardPoints.enumerated() {
            let dot = SCNNode(geometry: SCNSphere(radius: 0.003))
            dot.geometry?.firstMaterial?.diffuse.contents = UIColor.cyan
            dot.geometry?.firstMaterial?.lightingModel = .constant
            dot.geometry?.firstMaterial?.isDoubleSided = true
            dot.simdPosition = p
            guardNode.addChildNode(dot)
            if i < CutterGeometry.forcePads.count { padDots.append(dot) }
        }

        // Cutter axes: X, Y, Z = magenta, yellow, blue
        let axes: [(SIMD3<Float>, UIColor)] = [(SIMD3(1, 0, 0), .magenta), (SIMD3(0, 1, 0), .yellow), (SIMD3(0, 0, 1), .systemBlue)]
        for (dir, color) in axes {
            let line = SCNNode(geometry: SCNCylinder(radius: 0.0008, height: 0.03))
            line.geometry?.firstMaterial?.diffuse.contents = color
            line.geometry?.firstMaterial?.lightingModel = .constant
            line.geometry?.firstMaterial?.isDoubleSided = true
            line.simdPosition = dir * 0.015
            line.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: dir)
            cutterContent.addChildNode(line)
        }
    }

    /// Places the tag squares for the current quarter-turn settings (the white bar marks the
    /// printed top, so you can compare with the real cutter).
    func setTagRotations(_ rotations: [Int: Int], swapSides: Bool) {
        for tag in CutterGeometry.mounts(swapSides: swapSides) {
            guard let node = tagNodes[tag.id] else { continue }
            let a = CutterGeometry.axes(tag, quarterTurns: rotations[tag.id] ?? tag.mountedQuarterTurns)
            let right = -a.left
            var m = matrix_identity_float4x4
            m.columns.0 = SIMD4(right, 0)
            m.columns.1 = SIMD4(a.up, 0)
            m.columns.2 = SIMD4(tag.outward, 0)
            m.columns.3 = SIMD4(tag.center + tag.outward * 0.0006, 1)
            node.simdTransform = m
        }
    }

    private func buildPhone() {
        // A phone-sized slab; its front camera sits at the node's origin, looking along -Z
        let body = SCNNode(geometry: SCNBox(width: 0.072, height: 0.15, length: 0.008, chamferRadius: 0.006))
        body.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.55, alpha: 1)
        body.simdPosition = SIMD3(0, -0.065, 0.004)
        phoneNode.addChildNode(body)
        let lens = SCNNode(geometry: SCNSphere(radius: 0.004))
        lens.geometry?.firstMaterial?.diffuse.contents = UIColor.systemTeal
        lens.geometry?.firstMaterial?.lightingModel = .constant
        phoneNode.addChildNode(lens)
        let ray = SCNNode(geometry: SCNCylinder(radius: 0.0007, height: 0.1))
        ray.geometry?.firstMaterial?.diffuse.contents = UIColor.systemTeal
        ray.geometry?.firstMaterial?.lightingModel = .constant
        ray.simdPosition = SIMD3(0, 0, -0.05)
        ray.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: SIMD3(0, 0, -1))
        phoneNode.addChildNode(ray)
    }

    // MARK: Updating

    func setHead(_ mesh: HeadMesh?) {
        headNode?.removeFromParentNode()
        headNode = nil
        guard let mesh else { return }
        let node = HeadFitSceneView.headNode(vertices: mesh.vertices, triangles: mesh.triangles, transparency: 0.75)
        node.isHidden = true
        var sum = SIMD3<Float>.zero
        for i in stride(from: 0, to: mesh.vertices.count, by: 3) {
            sum += SIMD3(mesh.vertices[i], mesh.vertices[i + 1], mesh.vertices[i + 2])
        }
        headCenter = sum / Float(max(1, mesh.vertices.count / 3))
        scene.rootNode.addChildNode(node)
        headNode = node
    }

    /// Slides the guard out to this length (mm, as the cutter reports it). Nil = at home (1/2").
    func setGuardLength(_ mm: Double?) {
        let offset = CutterGeometry.guardOffset(lengthMm: mm)
        guard offset != guardOffset else { return }
        guardOffset = offset
        guardNode.simdPosition = offset
        rawNode.childNode(withName: Self.guardNodeName, recursively: true)?.simdPosition = offset
    }

    func setPhone(_ world: simd_float4x4) {
        phoneWorld = world
        phoneNode.simdTransform = world
    }

    /// `sigma` = guard position uncertainty (m, nil without fusion); the cutter fades as it nears
    /// `hideSigma`. `raw` = the newest raw tag pose (drawn faintly if `showRaw`).
    /// Colors the force-pad dots: pressed[i] for CutterGeometry.forcePads[i].
    func setPressedPads(_ pressed: [Bool]) {
        for (i, dot) in padDots.enumerated() {
            let on = i < pressed.count && pressed[i]
            dot.geometry?.firstMaterial?.diffuse.contents = on ? Self.padPressed : UIColor.cyan
        }
    }

    func update(head: simd_float4x4?, cutter: simd_float4x4?, source: CutterSource, seen: Set<Int>,
                sigma: Double?, hideSigma: Double, raw: simd_float4x4?, time: TimeInterval) {
        if let head {
            headNode?.simdTransform = head
            headNode?.isHidden = false
        } else {
            headNode?.isHidden = true
        }
        if let cutter, source != .lost {
            cutterNode.simdTransform = cutter
            cutterNode.isHidden = false
            switch source {
            case .tags, .fused:
                cutterNode.opacity = 1
            case .imu:
                let fraction = min(1, (sigma ?? hideSigma) / max(hideSigma, 1e-4))
                cutterNode.opacity = CGFloat(max(0.3, 1 - 0.7 * fraction))
            case .stale, .lost:
                cutterNode.opacity = 0.3
            }
            let c = Self.guardCenter + guardOffset
            let g = cutter * SIMD4(-c.x, c.y, c.z, 1)
            trail.append((SIMD3(g.x, g.y, g.z), source, time))
        } else {
            cutterNode.isHidden = true
        }
        if let sigma, source != .lost {
            sigmaNode.isHidden = false
            sigmaNode.simdScale = SIMD3(repeating: Float(max(sigma, 0.0005)))
        } else {
            sigmaNode.isHidden = true
        }
        if showRaw, let raw, source == .fused || source == .imu {
            rawNode.simdTransform = raw
            rawNode.isHidden = false
        } else {
            rawNode.isHidden = true
        }
        updateTrail(now: time)
        for (id, node) in tagNodes {
            let color = seen.contains(id) && source.hasTags ? Self.tagSeen : Self.tagUnseen
            node.childNodes.first?.geometry?.firstMaterial?.diffuse.contents = color
        }
        // First time something is tracked: start from the side view
        if !placedView, head != nil || cutter != nil {
            placedView = true
            show(.side, head: head, cutter: cutter)
        }
    }

    /// Draws the guard's path over the last few seconds as line segments, colored by source.
    private func updateTrail(now: TimeInterval) {
        trail.removeAll { now - $0.time > Self.trailSeconds }
        guard trail.count >= 2 else {
            trailNode.geometry = nil
            return
        }
        var vertices: [SCNVector3] = []
        var colors: [SIMD4<Float>] = []
        var indices: [Int32] = []
        for (k, p) in trail.enumerated() {
            vertices.append(SCNVector3(p.point.x, p.point.y, p.point.z))
            let age = Float((now - p.time) / Self.trailSeconds)
            colors.append(Self.trailColor(p.source) * SIMD4(1, 1, 1, 1 - 0.8 * age))
            if k > 0, p.time - trail[k - 1].time < 0.2 {
                indices += [Int32(k - 1), Int32(k)]
            }
        }
        guard !indices.isEmpty else {
            trailNode.geometry = nil
            return
        }
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: colors.count,
                                            usesFloatComponents: true, componentsPerVector: 4,
                                            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                            dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices), colorSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.white
        material.isDoubleSided = true
        geometry.materials = [material]
        trailNode.geometry = geometry
    }

    func clearTrail() {
        trail.removeAll()
        trailNode.geometry = nil
    }

    /// Trail colors: green = tags only, blue = tags + IMU, orange = IMU only (no red: it's for safety).
    private static func trailColor(_ source: CutterSource) -> SIMD4<Float> {
        switch source {
        case .tags: SIMD4(0.2, 0.85, 0.35, 1)
        case .fused: SIMD4(0.3, 0.7, 1.0, 1)
        case .imu: SIMD4(1.0, 0.65, 0.1, 1)
        case .stale, .lost: SIMD4(0.6, 0.6, 0.6, 1)
        }
    }

    /// Jumps to a set view around the head (or the cutter if there's no head).
    func show(_ preset: ViewPreset, head: simd_float4x4?, cutter: simd_float4x4?) {
        let target: SIMD3<Float>
        if let head {
            let c = head * SIMD4(headCenter, 1)
            target = SIMD3(c.x, c.y, c.z)
        } else if let cutter {
            target = SIMD3(cutter.columns.3.x, cutter.columns.3.y, cutter.columns.3.z)
        } else {
            target = SIMD3(0, 0, -0.45)
        }
        let right = SIMD3(phoneWorld.columns.0.x, phoneWorld.columns.0.y, phoneWorld.columns.0.z)
        let up = SIMD3(phoneWorld.columns.1.x, phoneWorld.columns.1.y, phoneWorld.columns.1.z)
        let back = SIMD3(phoneWorld.columns.2.x, phoneWorld.columns.2.y, phoneWorld.columns.2.z)
        let phonePosition = SIMD3(phoneWorld.columns.3.x, phoneWorld.columns.3.y, phoneWorld.columns.3.z)
        let eye: SIMD3<Float>
        var viewUp = up
        switch preset {
        case .phone:
            // From just behind the phone, so the phone marker isn't in the way
            eye = phonePosition + back * 0.05
        case .side:
            eye = target + right * 0.6 + back * 0.15
        case .top:
            eye = target + up * 0.6 + back * 0.05
            viewUp = -back
        }
        // In the Phone view the eye is just behind the phone marker, which would cover the view
        phoneNode.isHidden = preset == .phone
        cameraNode.simdPosition = eye
        cameraNode.simdLook(at: target, up: viewUp, localFront: SIMD3(0, 0, -1))
        if let view {
            // (Side and Top are flipped back to the real world by CutterTrackView with
            // .scaleEffect, not here: SwiftUI owns the transform of a view it hosts.)
            view.pointOfView = cameraNode
            view.defaultCameraController.target = SCNVector3(target.x, target.y, target.z)
            view.defaultCameraController.worldUp = SCNVector3(viewUp.x, viewUp.y, viewUp.z)
        }
    }
}
