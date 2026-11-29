import Foundation
import SceneKit
import UIKit
import simd

final class OrbRushDemo: DemoBase {
    enum Phase { case idle, playing, paused, results }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var score = 0
    @Published private(set) var combo = 0
    @Published private(set) var multiplier = 1
    @Published private(set) var timeLeft: Double = 60
    @Published private(set) var perfects = 0
    @Published private(set) var goods = 0
    @Published private(set) var misses = 0
    @Published private(set) var best = UserDefaults.standard.integer(forKey: "rush.best")
    @Published private(set) var lastCallout: String?

    private final class Orb {
        let node: SCNNode
        let ring: Int
        var remaining: Float
        let speed: Float
        var done = false
        init(node: SCNNode, ring: Int, remaining: Float, speed: Float) {
            self.node = node; self.ring = ring; self.remaining = remaining; self.speed = speed
        }
    }

    private let arena = SCNNode()
    private var rings: [SCNNode] = []
    private var orbs: [Orb] = []
    private var forward = SIMD3<Float>(0, 0, -1)
    private var elapsed: Float = 0
    private var spawnTimer: Float = 0
    private var lastRing = -1
    private let roundLength: Double = 60
    private let orbColors: [UIColor] = [.systemPink, .systemCyan, .systemYellow, .systemPurple, .systemGreen, .systemOrange]

    override var environmentOcclusion: Bool { false }
    override var usesRoomMesh: Bool { false }

    override init(core: XRCore) {
        super.init(core: core)
        root.addChildNode(arena)
        let ringGeo = SCNTorus(ringRadius: 0.075, pipeRadius: 0.005)
        ringGeo.firstMaterial = Mat.glow(UIColor(white: 1, alpha: 1), alpha: 0.8)
        for _ in 0..<6 {
            let n = SCNNode(geometry: ringGeo.copy() as? SCNGeometry)
            n.geometry?.firstMaterial = Mat.glow(UIColor(white: 1, alpha: 1), alpha: 0.8)
            let holder = SCNNode()
            n.simdEulerAngles = SIMD3<Float>(.pi / 2, 0, 0) // torus lies in XZ; stand it up to face +Z
            holder.addChildNode(n)
            arena.addChildNode(holder)
            rings.append(holder)
        }
        arena.isHidden = true
    }

    override var panelDrop: Float { -0.22 }   // scoreboard floats above the rings

    override func panelRows() -> [UIRow] {
        switch phase {
        case .idle:
            return [[.button("rush.start", "Start round", symbol: "play.fill", selected: true, tint: .systemPurple) { [weak self] in self?.start() },
                     .label("rush.best", "Best \(best)", size: 15)]]
        case .playing, .paused:
            var row: UIRow = [.label("rush.score", "Score \(score)", size: 15, width: 110, bold: true),
                              .label("rush.combo", "×\(multiplier)  combo \(combo)", size: 14, width: 130),
                              .label("rush.time", "\(Int(timeLeft.rounded(.up)))s", size: 15, width: 50, bold: true),
                              .button("rush.pause", phase == .paused ? "Resume" : "Pause", symbol: phase == .paused ? "play.fill" : "pause.fill") { [weak self] in self?.togglePause() }]
            if phase == .paused { row.append(.button("rush.quit", "Quit", symbol: "xmark") { [weak self] in self?.quit() }) }
            return [row]
        case .results:
            return [[.label("rush.over", "Round over", size: 20, bold: true)],
                    [.label("rush.summary", "Score \(score) · Best \(best)\nPerfect \(perfects) · Good \(goods) · Miss \(misses)", size: 14, width: 360)],
                    [.button("rush.again", "Play again", symbol: "arrow.clockwise", selected: true, tint: .systemPurple) { [weak self] in self?.start() },
                     .button("rush.done", "Done", symbol: "checkmark") { [weak self] in self?.quit() }]]
        }
    }

    override func enter() {
        phase = .idle
        core.showHint("Press Start, then hit the orbs with your hand as they reach the rings.", seconds: 5)
    }

    override func exit() {
        if phase == .playing { phase = .paused }
    }

    private func layoutRings() {
        let head = core.headPosition
        forward = flatForward(core.headTransform.forward)
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
        let centre = head + forward * 0.45
        let xs: [Float] = [-0.24, 0, 0.24]
        let ys: [Float] = [-0.12, -0.34]
        var i = 0
        for y in ys {
            for x in xs {
                let p = centre + right * x + SIMD3<Float>(0, y, 0)
                rings[i].simdPosition = p
                rings[i].simdLook(at: p - forward, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
                i += 1
            }
        }
    }

    func start() {
        orbs.forEach { $0.node.removeFromParentNode() }
        orbs.removeAll()
        score = 0; combo = 0; multiplier = 1; perfects = 0; goods = 0; misses = 0
        elapsed = 0; spawnTimer = 0.8
        timeLeft = roundLength
        layoutRings()
        arena.isHidden = false
        phase = .playing
        Synth.shared.play("start")
    }

    func togglePause() {
        if phase == .playing { phase = .paused }
        else if phase == .paused { phase = .playing }
    }

    func quit() {
        orbs.forEach { $0.node.removeFromParentNode() }
        orbs.removeAll()
        arena.isHidden = true
        phase = .idle
    }

    override func recenter() {
        if phase != .idle { layoutRings() }
    }

    override func update(dt: Float) {
        guard phase == .playing else { return }
        elapsed += dt
        timeLeft = max(0, roundLength - Double(elapsed))
        if timeLeft <= 0 { finish(); return }

        let speed = 2.2 + elapsed * 0.045
        spawnTimer -= dt
        if spawnTimer <= 0 {
            spawn(speed: speed)
            spawnTimer = max(0.38, 1.15 - elapsed * 0.013) * Float.random(in: 0.8...1.2)
        }

        let points = core.hands.hands.filter { $0.visible }.flatMap { $0.strikePoints }
        for orb in orbs where !orb.done {
            orb.remaining -= orb.speed * dt
            let ringPos = rings[orb.ring].simdPosition
            orb.node.simdPosition = ringPos + forward * orb.remaining
            // Hand hit
            if orb.remaining < 0.9, points.contains(where: { simd_distance($0, orb.node.simdPosition) < 0.1 }) {
                judge(orb)
                continue
            }
            if orb.remaining < -0.3 {
                orb.done = true
                combo = 0
                multiplier = 1
                misses += 1
                callout("Miss", color: .systemRed, at: ringPos)
                Synth.shared.play("miss", volume: 0.5)
                orb.node.runAction(.sequence([.fadeOut(duration: 0.3), .removeFromParentNode()]))
            }
        }
        orbs.removeAll { $0.done }
    }

    private func spawn(speed: Float) {
        var ring = Int.random(in: 0..<rings.count)
        if ring == lastRing { ring = (ring + Int.random(in: 1..<rings.count)) % rings.count }
        lastRing = ring
        let geo = SCNSphere(radius: 0.045)
        geo.segmentCount = 20
        let c = orbColors[ring % orbColors.count]
        let m = Mat.pbr(c, roughness: 0.2, metalness: 0.3)
        m.emission.contents = c
        geo.firstMaterial = m
        let n = SCNNode(geometry: geo)
        n.name = "orb"
        let start: Float = 6
        n.simdPosition = rings[ring].simdPosition + forward * start
        n.opacity = 0
        n.runAction(.fadeIn(duration: 0.3))
        arena.addChildNode(n)
        orbs.append(Orb(node: n, ring: ring, remaining: start, speed: speed))
    }

    private func judge(_ orb: Orb) {
        orb.done = true
        let err = abs(orb.remaining)
        let ringPos = rings[orb.ring].simdPosition
        let base: Int
        if err < 0.07 {
            base = 300; perfects += 1
            callout("Perfect", color: .systemYellow, at: ringPos)
            Synth.shared.play("perfect")
        } else if err < 0.18 {
            base = 100; goods += 1
            callout("Good", color: .systemGreen, at: ringPos)
            Synth.shared.play("good")
        } else {
            base = 50; goods += 1
            callout("Early", color: .systemTeal, at: ringPos)
            Synth.shared.play("thud")
        }
        combo += 1
        multiplier = min(4, 1 + combo / 8)
        score += base * multiplier
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        orb.node.runAction(.sequence([.group([.scale(to: 2.2, duration: 0.18), .fadeOut(duration: 0.18)]), .removeFromParentNode()]))
        flash(ring: orb.ring)
    }

    private func flash(ring: Int) {
        guard let n = rings[ring].childNodes.first else { return }
        n.runAction(.sequence([.scale(to: 1.35, duration: 0.06), .scale(to: 1.0, duration: 0.15)]))
    }

    private func callout(_ text: String, color: UIColor, at p: SIMD3<Float>) {
        lastCallout = text
        let n = GeometryBuilder.textNode(text, color: color, size: 0.05)
        n.simdPosition = p + SIMD3<Float>(0, 0.11, 0)
        arena.addChildNode(n)
        n.runAction(.sequence([.group([.moveBy(x: 0, y: 0.08, z: 0, duration: 0.6), .fadeOut(duration: 0.6)]), .removeFromParentNode()]))
    }

    private func finish() {
        phase = .results
        orbs.forEach { $0.node.removeFromParentNode() }
        orbs.removeAll()
        if score > best {
            best = score
            UserDefaults.standard.set(score, forKey: "rush.best")
        }
        Synth.shared.play("start", volume: 0.6)
    }

    // Screen taps / gaze-trigger can also pop orbs (handy without hands).
    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        guard phase == .playing else { return }
        if let hit = core.hitVirtual(origin: origin, direction: direction, under: arena, maxDistance: 8, where: { $0.name == "orb" }),
           let orb = orbs.first(where: { $0.node === hit.0 && !$0.done }) {
            judge(orb)
        }
    }
}
