import Foundation
import SceneKit
import UIKit
import simd

// MARK: - Lobby

final class LobbyDemo: DemoBase {
    override var panelDrop: Float { 0.1 }

    override func enter() {
        core.showHint("Look around slowly so LiDAR can find your floor and tables, then pick an experience.", seconds: 5)
    }

    override func panelRows() -> [UIRow] {
        let s = core.status
        let scan: String
        if !s.lidar { scan = "No LiDAR found: camera tracking only" }
        else if s.planes < 2 { scan = "Scanning your room with LiDAR… look around slowly" }
        else { scan = "Room ready · \(s.planes) surfaces found" }
        let c = core
        let tiles: UIRow = DemoID.experiences.map { d in
            UIItem.tile("tile.\(d.rawValue)", title: d.title, subtitle: d.tagline, symbol: d.symbol, tint: d.uiTint) { [weak c] in
                c?.open(d)
            }
        }
        return [[.label("lobby.title", "CardboardXR", size: 26, bold: true)],
                [.label("lobby.scan", scan, size: 13)],
                tiles]
    }
}

// MARK: - Cube Sandbox

final class CubeSandboxDemo: DemoBase {
    @Published private(set) var cubeCount = 0
    @Published var gravityOn = true { didSet { cubes.forEach { $0.physicsBody?.isAffectedByGravity = gravityOn } } }

    private var cubes: [SCNNode] = []
    private struct Grab {
        let node: SCNNode
        var offset: SIMD3<Float>
        var target: SIMD3<Float>
        var history: [(TimeInterval, SIMD3<Float>)]
    }
    private var grabs: [Int: Grab] = [:]
    private let ghost = SCNNode()
    private var ghostHit: (position: SIMD3<Float>, normal: SIMD3<Float>)?
    private var frameCount = 0
    private let size: Float = 0.08
    private let palette: [UIColor] = [.systemOrange, .systemTeal, .systemPink, .systemYellow, .systemGreen, .systemIndigo, .white]
    private var colorIndex = 0

    override init(core: XRCore) {
        super.init(core: core)
        let g = SCNBox(width: CGFloat(size), height: CGFloat(size), length: CGFloat(size), chamferRadius: 0.008)
        let m = Mat.unlit(UIColor(white: 1, alpha: 0.35))
        m.writesToDepthBuffer = false
        g.firstMaterial = m
        ghost.geometry = g
        ghost.isHidden = true
        ghost.castsShadow = false
        root.addChildNode(ghost)
    }

    override func panelRows() -> [UIRow] {
        [[.button("cubes.add", "Add cube", symbol: "plus.square.fill") { [weak self] in self?.addAtGhostOrFront() },
          .button("cubes.gravity", "Gravity", symbol: "arrow.down.circle", selected: gravityOn) { [weak self] in self?.gravityOn.toggle() },
          .button("cubes.clear", "Clear", symbol: "trash") { [weak self] in self?.clear() },
          .label("cubes.count", cubeCount == 1 ? "1 cube" : "\(cubeCount) cubes", size: 14, width: 80)]]
    }

    override func enter() {
        core.showHint("Look at a table or the floor and tap or pinch to put a cube there. Pinch a cube to pick it up, let go to throw.", seconds: 6)
    }

    override func exit() {
        ghost.isHidden = true
        grabs.removeAll()
    }

    override func update(dt: Float) {
        frameCount += 1
        // Placement preview where you're looking (LiDAR raycast), a few times per second.
        if frameCount % 4 == 0 {
            let (o, d) = core.gazeRay
            ghostHit = core.raycastReal(origin: o, direction: d)
        }
        if let hit = ghostHit, grabs.isEmpty {
            ghost.isHidden = false
            ghost.simdPosition = hit.position + hit.normal * (size / 2 + 0.002)
            ghost.simdOrientation = simd_quatf(angle: atan2(-core.headTransform.forward.x, -core.headTransform.forward.z), axis: SIMD3<Float>(0, 1, 0))
        } else {
            ghost.isHidden = true
        }

        // Held cubes glide to the hand (hand tracking runs at ~30 Hz, the display at 60).
        for (_, g) in grabs {
            let cur = g.node.simdWorldPosition
            g.node.simdWorldPosition = cur + (g.target - cur) * 0.5
        }

        // Clean up cubes that fell out of the room.
        let limit = (core.floorY ?? (core.headPosition.y - 2)) - 3
        for c in cubes where c.presentation.simdWorldPosition.y < limit { remove(c) }
    }

    override func pinchBegan(_ hand: TrackedHand) {
        let p = hand.pinchPoint
        if let c = nearestCube(to: p, within: 0.1) {
            let pos = c.presentation.simdWorldPosition
            c.simdWorldPosition = pos
            c.physicsBody?.type = .kinematic
            c.physicsBody?.velocity = SCNVector3(0, 0, 0)
            c.physicsBody?.angularVelocity = SCNVector4(0, 0, 0, 0)
            grabs[hand.index] = Grab(node: c, offset: pos - p, target: pos, history: [(core.time, pos)])
            Synth.shared.play("pop", volume: 0.3)
            return
        }
        if core.settings.mode == .cardboard, let hit = ghostHit {
            addCube(at: hit.position, normal: hit.normal)
        } else {
            let head = core.cameraTransform.translation
            if let hit = core.raycastReal(origin: head, direction: simd_normalize(p - head)) {
                addCube(at: hit.position, normal: hit.normal)
            }
        }
    }

    override func pinchMoved(_ hand: TrackedHand) {
        guard var g = grabs[hand.index] else { return }
        let t = hand.pinchPoint + g.offset
        if simd_distance(t, g.target) > 0.0005 {
            g.target = t
            g.history.append((core.time, t))
            g.history.removeAll { core.time - $0.0 > 0.15 }
        }
        grabs[hand.index] = g
    }

    override func pinchEnded(_ hand: TrackedHand) {
        guard let g = grabs.removeValue(forKey: hand.index), let body = g.node.physicsBody else { return }
        g.node.simdWorldPosition = g.target
        body.type = .dynamic
        body.isAffectedByGravity = gravityOn
        var v = SIMD3<Float>(repeating: 0)
        if let first = g.history.first, let last = g.history.last, last.0 - first.0 > 0.02 {
            v = (last.1 - first.1) / Float(last.0 - first.0)
        }
        let speed = simd_length(v)
        if speed > 6 { v = v / speed * 6 }
        body.velocity = SCNVector3(v.x, v.y, v.z)
        body.resetTransform()
    }

    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        if let hit = core.hitVirtual(origin: origin, direction: direction, under: root, maxDistance: 6, where: { $0.name == "cube" }) {
            hit.0.physicsBody?.applyForce(SCNVector3(direction.x * 1.2, 1.0, direction.z * 1.2), asImpulse: true)
            Synth.shared.play("thud", volume: 0.5)
            return
        }
        if let hit = core.raycastReal(origin: origin, direction: direction) {
            addCube(at: hit.position, normal: hit.normal)
        }
    }

    func addAtGhostOrFront() {
        if let hit = ghostHit { addCube(at: hit.position, normal: hit.normal) }
        else {
            let (o, d) = core.gazeRay
            addCube(at: o + d * 0.6, normal: SIMD3<Float>(0, 1, 0))
        }
    }

    func clear() {
        cubes.forEach { $0.removeFromParentNode() }
        cubes.removeAll()
        grabs.removeAll()
        cubeCount = 0
    }

    private func addCube(at p: SIMD3<Float>, normal: SIMD3<Float>) {
        guard cubes.count < 60 else { return }
        let s = CGFloat(size)
        let box = SCNBox(width: s, height: s, length: s, chamferRadius: 0.008)
        box.firstMaterial = Mat.pbr(palette[colorIndex % palette.count], roughness: 0.35)
        colorIndex += 1
        let n = SCNNode(geometry: box)
        n.name = "cube"
        n.castsShadow = true
        n.simdPosition = p + normal * (size / 2 + 0.01)
        n.simdOrientation = ghost.simdOrientation
        let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(geometry: box, options: nil))
        body.mass = 0.3
        body.friction = 0.8
        body.restitution = 0.1
        body.angularDamping = 0.4
        body.damping = 0.05
        body.isAffectedByGravity = gravityOn
        n.physicsBody = body
        root.addChildNode(n)
        cubes.append(n)
        cubeCount = cubes.count
        Synth.shared.play("pop", volume: 0.5)
    }

    private func remove(_ n: SCNNode) {
        n.removeFromParentNode()
        cubes.removeAll { $0 === n }
        cubeCount = cubes.count
    }

    private func nearestCube(to p: SIMD3<Float>, within r: Float) -> SCNNode? {
        var best: (SCNNode, Float)?
        for c in cubes {
            let d = simd_distance(c.presentation.simdWorldPosition, p)
            if d < r && (best == nil || d < best!.1) { best = (c, d) }
        }
        return best?.0
    }
}
