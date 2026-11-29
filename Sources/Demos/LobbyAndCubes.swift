import Foundation
import SceneKit
import UIKit
import simd

// MARK: - Lobby

final class LobbyDemo: DemoBase {
    override var panelDrop: Float { 0.1 }

    override func enter() {
        if core.roomState == .scanning {
            core.showHint("Scanning your room: walk around and look at the floor, walls and furniture. Press OK when the blue mesh covers your space.", seconds: 8)
        }
    }

    override func panelRows() -> [UIRow] {
        let s = core.status
        let c = core
        if core.roomState == .scanning {
            let detail: String
            if !s.lidar { detail = "No LiDAR on this phone: only flat surfaces will be found." }
            else { detail = "\(s.meshAnchors) mesh pieces · \(s.planes) surfaces · tracking: \(s.tracking)" }
            return [[.label("scan.title", "Scan your room", size: 24, bold: true)],
                    [.label("scan.help", "Walk around slowly and look at the floor, walls, tables and furniture. The blue mesh shows what LiDAR has scanned.", size: 13, width: 460)],
                    [.label("scan.stats", detail, size: 13, width: 460)],
                    [.button("scan.ok", "OK: use this room", symbol: "checkmark", selected: true, tint: .systemGreen) { [weak c] in c?.confirmRoom() }]]
        }
        let tiles: UIRow = DemoID.experiences.map { d in
            UIItem.tile("tile.\(d.rawValue)", title: d.title, subtitle: d.tagline, symbol: d.symbol, tint: d.uiTint) { [weak c] in
                c?.open(d)
            }
        }
        return [[.label("lobby.title", "CardboardXR", size: 26, bold: true)],
                tiles,
                [.button("lobby.rescan", "Rescan room", symbol: "arrow.clockwise") { [weak c] in c?.rescanRoom() }]]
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
    /// Invisible physics spheres that follow your palm and fingertips, so your hand can push cubes.
    private var handBodies: [[SCNNode]] = []
    private let handJoints: [(HandJoint, CGFloat)] = [(.middleMCP, 0.035), (.indexTip, 0.012), (.middleTip, 0.012), (.thumbTip, 0.012), (.ringTip, 0.011)]
    private let size: Float = 0.08
    private let palette: [UIColor] = [.systemOrange, .systemTeal, .systemPink, .systemYellow, .systemGreen, .systemIndigo, .white]
    private var colorIndex = 0

    override init(core: XRCore) {
        super.init(core: core)
        for _ in 0..<2 {
            var bodies: [SCNNode] = []
            for (_, r) in handJoints {
                let sphere = SCNSphere(radius: r)
                sphere.firstMaterial = Mat.invisible()
                let n = SCNNode(geometry: sphere)
                n.castsShadow = false
                let body = SCNPhysicsBody(type: .kinematic, shape: SCNPhysicsShape(geometry: sphere, options: nil))
                body.friction = 0.6
                body.restitution = 0.2
                n.physicsBody = body
                n.simdPosition = SIMD3<Float>(0, -100, 0)
                root.addChildNode(n)
                bodies.append(n)
            }
            handBodies.append(bodies)
        }
    }

    override func panelRows() -> [UIRow] {
        [[.button("cubes.add", "Add cube", symbol: "plus.square.fill") { [weak self] in self?.addRandomCube() },
          .button("cubes.add5", "Add 5", symbol: "square.stack.3d.up.fill") { [weak self] in for _ in 0..<5 { self?.addRandomCube() } },
          .button("cubes.gravity", "Gravity", symbol: "arrow.down.circle", selected: gravityOn) { [weak self] in self?.gravityOn.toggle() },
          .button("cubes.clear", "Clear", symbol: "trash") { [weak self] in self?.clear() },
          .label("cubes.count", cubeCount == 1 ? "1 cube" : "\(cubeCount) cubes", size: 14, width: 80)]]
    }

    override func enter() {
        core.showHint("Press Add cube to drop cubes into your room. Pinch a cube to grab it, swing it into others, let go to throw. Your hand pushes cubes too.", seconds: 6)
    }

    override func exit() {
        grabs.removeAll()
        parkHands()
    }

    private func parkHands() {
        for hb in handBodies { for n in hb { n.simdPosition = SIMD3<Float>(0, -100, 0) } }
    }

    override func update(dt: Float) {
        // Hand colliders follow the tracked joints (off for a hand that is holding a cube).
        for h in core.hands.hands {
            let bodies = handBodies[h.index]
            let active = h.visible && grabs[h.index] == nil
            for (i, (joint, _)) in handJoints.enumerated() {
                let n = bodies[i]
                let target = active ? h.joint(joint) : SIMD3<Float>(0, -100, 0)
                let cur = n.simdWorldPosition
                n.simdWorldPosition = (active && cur.y > -50) ? cur + (target - cur) * 0.6 : target
            }
        }

        // Held cubes glide to the hand (hand tracking runs at ~30 Hz, the display at 120).
        for (_, g) in grabs {
            let cur = g.node.simdWorldPosition
            g.node.simdWorldPosition = cur + (g.target - cur) * 0.35
        }

        // Clean up cubes that fell out of the room.
        let limit = (core.floorY ?? (core.headPosition.y - 2)) - 3
        for c in cubes where c.presentation.simdWorldPosition.y < limit { remove(c) }
    }

    override func pinchBegan(_ hand: TrackedHand) {
        let p = hand.pinchPoint
        guard let c = nearestCube(to: p, within: 0.11) else { return }
        let pos = c.presentation.simdWorldPosition
        c.simdWorldPosition = pos
        c.simdOrientation = c.presentation.simdOrientation
        c.physicsBody?.type = .kinematic
        c.physicsBody?.velocity = SCNVector3(0, 0, 0)
        c.physicsBody?.angularVelocity = SCNVector4(0, 0, 0, 0)
        grabs[hand.index] = Grab(node: c, offset: pos - p, target: pos, history: [(core.time, pos)])
        Synth.shared.play("pop", volume: 0.3)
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

    /// Tap a cube (screen, or viewer button while looking at it) to flick it.
    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        if let hit = core.hitVirtual(origin: origin, direction: direction, under: root, maxDistance: 6, where: { $0.name == "cube" }) {
            hit.0.physicsBody?.applyForce(SCNVector3(direction.x * 1.2, 1.0, direction.z * 1.2), asImpulse: true)
            Synth.shared.play("thud", volume: 0.5)
        }
    }

    func addRandomCube() {
        guard cubes.count < 60 else { return }
        let s = CGFloat(size)
        let box = SCNBox(width: s, height: s, length: s, chamferRadius: 0.008)
        box.firstMaterial = Mat.pbr(palette[colorIndex % palette.count], roughness: 0.35)
        colorIndex += 1
        let n = SCNNode(geometry: box)
        n.name = "cube"
        n.castsShadow = true
        n.simdPosition = core.randomSpawnPoint()
        n.simdOrientation = simd_quatf(angle: Float.random(in: 0...(2 * .pi)), axis: simd_normalize(SIMD3<Float>(Float.random(in: -1...1), 1, Float.random(in: -1...1))))
        let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(geometry: box, options: nil))
        body.mass = 0.3
        body.friction = 0.8
        body.restitution = 0.15
        body.angularDamping = 0.3
        body.damping = 0.05
        body.continuousCollisionDetectionThreshold = 0.03
        body.isAffectedByGravity = gravityOn
        n.physicsBody = body
        root.addChildNode(n)
        cubes.append(n)
        cubeCount = cubes.count
        Synth.shared.play("pop", volume: 0.5)
    }

    func clear() {
        cubes.forEach { $0.removeFromParentNode() }
        cubes.removeAll()
        grabs.removeAll()
        cubeCount = 0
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
