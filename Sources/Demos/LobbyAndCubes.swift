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
        if core.roomState == .building {
            let pct = Int(core.roomBuildProgress * 100)
            let bar = String(repeating: "█", count: pct / 5) + String(repeating: "░", count: 20 - pct / 5)
            return [[.label("build.title", "Building your room…", size: 22, bold: true)],
                    [.label("build.bar", "\(bar)  \(pct)%", size: 14, width: 360)]]
        }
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
    private let size: Float = 0.08
    private let palette: [UIColor] = [.systemOrange, .systemTeal, .systemPink, .systemYellow, .systemGreen, .systemIndigo, .white]
    private var colorIndex = 0

    override var usesPhysicsHands: Bool { true }

    override func panelRows() -> [UIRow] {
        [[.button("cubes.add", "Add cube", symbol: "plus.square.fill") { [weak self] in self?.addRandomCube() },
          .button("cubes.add5", "Add 5", symbol: "square.stack.3d.up.fill") { [weak self] in for _ in 0..<5 { self?.addRandomCube() } },
          .button("cubes.gravity", "Gravity", symbol: "arrow.down.circle", selected: gravityOn) { [weak self] in self?.gravityOn.toggle() },
          .button("cubes.clear", "Clear", symbol: "trash") { [weak self] in self?.clear() },
          .label("cubes.count", cubeCount == 1 ? "1 cube" : "\(cubeCount) cubes", size: 14, width: 80)]]
    }

    override func enter() {
        core.showHint("Add cubes, then close your whole hand around one to grab it (point at a far cube and close your hand to pull it). Open your hand to throw. You can also push cubes or balance one on your flat palm.", seconds: 7)
    }

    override func update(dt: Float) {
        let limit = (core.floorY ?? (core.headPosition.y - 2)) - 3
        for c in cubes where c.presentation.simdWorldPosition.y < limit { remove(c) }
    }

    // Close your whole hand around a cube to grab it (or point at a far cube and close your hand to pull it).
    override func gripBegan(_ hand: TrackedHand) {
        _ = core.grab.gripBegan(hand, candidates: cubes, allowFar: true)
    }

    override func gripEnded(_ hand: TrackedHand) {
        core.grab.gripEnded(hand.index)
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
        n.simdPosition = core.randomSpawnPoint(maxDistance: 1.3)
        n.simdOrientation = simd_quatf(angle: Float.random(in: 0...(2 * .pi)), axis: simd_normalize(SIMD3<Float>(Float.random(in: -1...1), 1, Float.random(in: -1...1))))
        let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(geometry: box, options: nil))
        body.mass = 0.3
        body.friction = 0.8
        body.restitution = 0.2
        body.angularDamping = 0.25
        body.damping = 0.05
        body.continuousCollisionDetectionThreshold = 0.02
        body.isAffectedByGravity = gravityOn
        PhysicsMask.configureObject(body)
        n.physicsBody = body
        root.addChildNode(n)
        cubes.append(n)
        cubeCount = cubes.count
        Synth.shared.play("pop", volume: 0.5)
    }

    func clear() {
        core.grab.releaseAll()
        cubes.forEach { $0.removeFromParentNode() }
        cubes.removeAll()
        cubeCount = 0
    }

    private func remove(_ n: SCNNode) {
        core.grab.forget(n)
        n.removeFromParentNode()
        cubes.removeAll { $0 === n }
        cubeCount = cubes.count
    }
}
