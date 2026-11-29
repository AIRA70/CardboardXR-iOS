import Foundation
import SceneKit
import UIKit
import simd

// MARK: - Lobby

final class LobbyDemo: DemoBase {
    override func enter() {
        core.showHint("Look around slowly so LiDAR can scan your room, then pick an experience.", seconds: 5)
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
        var last: SIMD3<Float>
        var velocity: SIMD3<Float>
        var rayDistance: Float?
    }
    private var grabs: [Int: Grab] = [:]
    private let rays: [SCNNode]
    private let floorNode = SCNNode()
    private let palette: [UIColor] = [.systemOrange, .systemTeal, .systemPink, .systemYellow, .systemGreen, .systemIndigo, .white]
    private var colorIndex = 0

    override init(core: XRCore) {
        let rayGeo = SCNCylinder(radius: 0.0018, height: 1)
        rayGeo.firstMaterial = Mat.glow(UIColor.white, alpha: 0.35)
        rays = (0..<2).map { _ in
            let n = SCNNode(geometry: rayGeo)
            n.isHidden = true
            return n
        }
        super.init(core: core)
        rays.forEach { root.addChildNode($0) }
        // Fallback floor (in case the LiDAR mesh hasn't covered the floor yet).
        let floorBox = SCNBox(width: 40, height: 0.1, length: 40, chamferRadius: 0)
        floorBox.firstMaterial = Mat.invisible()
        floorNode.geometry = floorBox
        floorNode.physicsBody = SCNPhysicsBody(type: .kinematic, shape: SCNPhysicsShape(geometry: floorBox, options: nil))
        floorNode.isHidden = false
        root.addChildNode(floorNode)
    }

    override func update(dt: Float) {
        if let fy = core.floorY { floorNode.simdPosition = SIMD3<Float>(core.headPosition.x, fy - 0.05, core.headPosition.z) }
        else { floorNode.simdPosition = SIMD3<Float>(0, -50, 0) }

        // Remove cubes that fell through the world.
        let limit = (core.floorY ?? (core.headPosition.y - 2)) - 3
        for c in cubes where c.presentation.simdWorldPosition.y < limit { remove(c) }

        // Far-pointing rays from each hand.
        for h in core.hands.hands {
            let ray = rays[h.index]
            guard h.visible else { ray.isHidden = true; continue }
            let (o, d) = core.handRay(h)
            var length: Float = 1.5
            if let g = grabs[h.index], let rd = g.rayDistance { length = rd }
            else if let hit = core.hitVirtual(origin: o, direction: d, under: root, maxDistance: 4, where: { $0.name == "cube" }) {
                length = simd_distance(o, hit.1)
            }
            ray.isHidden = grabs[h.index] != nil && grabs[h.index]?.rayDistance == nil
            ray.stretch(from: o, to: o + d * length)
        }
    }

    override func pinchBegan(_ hand: TrackedHand) {
        let p = hand.pinchPoint
        // 1. Near grab
        if let c = nearestCube(to: p, within: 0.09) {
            startGrab(hand: hand.index, node: c, at: p, rayDistance: nil)
            return
        }
        // 2. Ray grab
        let (o, d) = core.handRay(hand)
        if let hit = core.hitVirtual(origin: o, direction: d, under: root, maxDistance: 4, where: { $0.name == "cube" }) {
            startGrab(hand: hand.index, node: hit.0, at: o + d * simd_distance(o, hit.1), rayDistance: simd_distance(o, hit.1))
            return
        }
        // 3. Place a new cube on the real surface you are pinching towards.
        let head = core.headPosition
        let dir = simd_normalize(p - head)
        if let hit = core.raycastReal(origin: head, direction: dir) {
            addCube(at: hit.position, normal: hit.normal)
        } else {
            addCube(at: p, normal: SIMD3<Float>(0, 1, 0))
        }
    }

    override func pinchMoved(_ hand: TrackedHand) {
        guard var g = grabs[hand.index] else { return }
        let target: SIMD3<Float>
        if let rd = g.rayDistance {
            let (o, d) = core.handRay(hand)
            target = o + d * rd
        } else {
            target = hand.pinchPoint + g.offset
        }
        let dt = Float(1.0 / 60.0)
        let v = (target - g.last) / dt
        g.velocity = g.velocity * 0.6 + v * 0.4
        g.last = target
        g.node.simdWorldPosition = target
        grabs[hand.index] = g
    }

    override func pinchEnded(_ hand: TrackedHand) {
        guard let g = grabs.removeValue(forKey: hand.index), let body = g.node.physicsBody else { return }
        body.type = .dynamic
        body.isAffectedByGravity = gravityOn
        let v = g.velocity
        let speed = simd_length(v)
        let capped = speed > 6 ? v / speed * 6 : v
        body.velocity = SCNVector3(capped.x, capped.y, capped.z)
        Synth.shared.play("pop", volume: 0.4)
    }

    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        if let hit = core.hitVirtual(origin: origin, direction: direction, under: root, maxDistance: 6, where: { $0.name == "cube" }) {
            hit.0.physicsBody?.applyForce(SCNVector3(direction.x * 1.2, 1.2, direction.z * 1.2), asImpulse: true)
            Synth.shared.play("thud", volume: 0.5)
            return
        }
        if let hit = core.raycastReal(origin: origin, direction: direction) {
            addCube(at: hit.position, normal: hit.normal)
        }
    }

    func addCubeAtGaze() {
        let (o, d) = core.gazeRay
        if let hit = core.raycastReal(origin: o, direction: d) { addCube(at: hit.position, normal: hit.normal) }
        else { addCube(at: o + d * 0.6, normal: SIMD3<Float>(0, 1, 0)) }
    }

    func clear() {
        cubes.forEach { $0.removeFromParentNode() }
        cubes.removeAll()
        grabs.removeAll()
        cubeCount = 0
    }

    private func addCube(at p: SIMD3<Float>, normal: SIMD3<Float>) {
        let size: CGFloat = 0.08
        let box = SCNBox(width: size, height: size, length: size, chamferRadius: 0.008)
        box.firstMaterial = Mat.pbr(palette[colorIndex % palette.count], roughness: 0.35)
        colorIndex += 1
        let n = SCNNode(geometry: box)
        n.name = "cube"
        n.castsShadow = true
        n.simdPosition = p + normal * Float(size / 2 + 0.01)
        n.simdOrientation = simd_quatf(angle: Float.random(in: 0...(.pi / 2)), axis: SIMD3<Float>(0, 1, 0))
        let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(geometry: box, options: nil))
        body.mass = 0.3
        body.friction = 0.8
        body.restitution = 0.15
        body.angularDamping = 0.3
        body.isAffectedByGravity = gravityOn
        body.continuousCollisionDetectionThreshold = 0.04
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

    private func startGrab(hand: Int, node: SCNNode, at p: SIMD3<Float>, rayDistance: Float?) {
        let pos = node.presentation.simdWorldPosition
        node.simdWorldPosition = pos
        node.physicsBody?.type = .kinematic
        node.physicsBody?.velocity = SCNVector3(0, 0, 0)
        node.physicsBody?.angularVelocity = SCNVector4(0, 0, 0, 0)
        grabs[hand] = Grab(node: node, offset: rayDistance == nil ? pos - p : .zero, last: pos, velocity: .zero, rayDistance: rayDistance)
        Synth.shared.play("pop", volume: 0.3)
    }
}
