import Foundation
import SceneKit
import UIKit
import simd

/// Repulsor: open your hand wide and a beam fires from your palm. Tiny invaders run at you across
/// your real floor; they hide behind your real furniture (live depth masking) and cast shadows from
/// your room's real lights.
final class RepulsorDemo: DemoBase {
    private final class Enemy {
        let node = SCNNode()
        let legs: [SCNNode]
        var speed: Float
        var phase: Float = Float.random(in: 0...(2 * .pi))
        var hp: Int
        var fall: Float = 0
        var turn: Float = 0
        let wobble: Float = Float.random(in: 0.15...0.45)
        var stun: Float = 0

        init(color: UIColor, big: Bool) {
            let s: Float = big ? 1.45 : 1
            let bodyMat = Mat.pbr(color, roughness: 0.35, metalness: 0.4)
            let body = SCNNode(geometry: SCNCapsule(capRadius: CGFloat(0.032 * s), height: CGFloat(0.095 * s)))
            body.geometry?.firstMaterial = bodyMat
            body.simdPosition = SIMD3<Float>(0, 0.075 * s, 0)
            let head = SCNNode(geometry: SCNSphere(radius: CGFloat(0.03 * s)))
            head.geometry?.firstMaterial = bodyMat
            head.simdPosition = SIMD3<Float>(0, 0.135 * s, 0)
            let eyeMat = Mat.unlit(UIColor(red: 1, green: 0.15, blue: 0.1, alpha: 1))
            for x: Float in [-0.012, 0.012] {
                let e = SCNNode(geometry: SCNSphere(radius: CGFloat(0.0075 * s)))
                e.geometry?.firstMaterial = eyeMat
                e.simdPosition = SIMD3<Float>(x * s, 0.005 * s, 0.025 * s)
                e.castsShadow = false
                head.addChildNode(e)
            }
            let antenna = SCNNode(geometry: SCNCylinder(radius: CGFloat(0.003 * s), height: CGFloat(0.04 * s)))
            antenna.geometry?.firstMaterial = bodyMat
            antenna.simdPosition = SIMD3<Float>(0, 0.045 * s, 0)
            let tip = SCNNode(geometry: SCNSphere(radius: CGFloat(0.007 * s)))
            tip.geometry?.firstMaterial = Mat.glow(UIColor(red: 1, green: 0.3, blue: 0.2, alpha: 1))
            tip.simdPosition = SIMD3<Float>(0, 0.022 * s, 0)
            antenna.addChildNode(tip)
            head.addChildNode(antenna)
            var legs: [SCNNode] = []
            for x: Float in [-0.016, 0.016] {
                let hip = SCNNode()
                hip.simdPosition = SIMD3<Float>(x * s, 0.045 * s, 0)
                let leg = SCNNode(geometry: SCNBox(width: CGFloat(0.014 * s), height: CGFloat(0.045 * s), length: CGFloat(0.014 * s), chamferRadius: CGFloat(0.004 * s)))
                leg.geometry?.firstMaterial = Mat.pbr(color.blend(with: .black, amount: 0.45), roughness: 0.5)
                leg.simdPosition = SIMD3<Float>(0, -0.0225 * s, 0)
                hip.addChildNode(leg)
                node.addChildNode(hip)
                legs.append(hip)
            }
            self.legs = legs
            node.addChildNode(body)
            node.addChildNode(head)
            node.name = "invader"
            hp = big ? 3 : 1
            speed = 0
        }

        var center: SIMD3<Float> { node.simdWorldPosition + SIMD3<Float>(0, 0.08 * (hp > 1 ? 1.45 : 1), 0) }
        var hitRadius: Float { hp > 1 ? 0.12 : 0.09 }
    }

    // Game state
    private var enemies: [Enemy] = []
    @Published private(set) var score = 0
    @Published private(set) var hearts = 5
    @Published private(set) var wave = 0
    @Published private(set) var playing = false
    @Published private(set) var gameOver = false
    private var best = UserDefaults.standard.integer(forKey: "CardboardXR.repulsor.best")
    private var toSpawn = 0
    private var spawnTimer: Float = 0
    private var waveBreak: Float = 0

    // Firing, per hand
    private var charge: [Float] = [0, 0]
    private var cooldown: [Float] = [0, 0]
    private var palmGlow: [SCNNode] = []
    private var aim: [SIMD3<Float>] = [SIMD3<Float>(0, 0, -1), SIMD3<Float>(0, 0, -1)]
    /// Seconds between shots from the same hand.
    private let shotDelay: Float = 3.0
    private var tapCooldown: Float = 0

    private let palette: [UIColor] = [.systemPurple, .systemGreen, .systemIndigo, .systemTeal, .systemPink]

    override var allowsPalmSummon: Bool { false }
    override var panelDrop: Float { 0.42 }

    override init(core: XRCore) {
        super.init(core: core)
        for _ in 0..<2 {
            let g = SCNNode(geometry: SCNSphere(radius: 0.028))
            g.geometry?.firstMaterial = Mat.glow(UIColor(red: 0.75, green: 0.92, blue: 1, alpha: 1), alpha: 0.9)
            let halo = SCNNode(geometry: SCNSphere(radius: 0.055))
            halo.geometry?.firstMaterial = Mat.glow(UIColor(red: 0.4, green: 0.8, blue: 1, alpha: 1), alpha: 0.3)
            g.addChildNode(halo)
            g.castsShadow = false
            halo.castsShadow = false
            g.isHidden = true
            root.addChildNode(g)
            palmGlow.append(g)
        }
    }

    override func panelRows() -> [UIRow] {
        let heartText = String(repeating: "♥", count: max(0, hearts)) + String(repeating: "♡", count: max(0, 5 - hearts))
        var rows: [UIRow] = []
        if playing {
            rows.append([.label("rep.score", "Score \(score)", size: 18, width: 130, bold: true),
                         .label("rep.wave", "Wave \(wave)", size: 16, width: 90),
                         .label("rep.hearts", heartText, size: 18, width: 120),
                         .button("rep.stop", "Stop", symbol: "stop.fill") { [weak self] in self?.stop() }])
        } else {
            let title = gameOver ? "Game over: \(score) points" : "Repulsor"
            rows.append([.label("rep.title", title, size: 22, bold: true)])
            rows.append([.label("rep.help", "Open your hand wide, palm out, to fire a repulsor blast from your palm. It needs 3 seconds to recharge between shots (watch the glow). Invaders climb out onto your floor, tables and furniture: turn around to find them.", size: 13, width: 460)])
            rows.append([.button("rep.start", gameOver ? "Play again" : "Start", symbol: "play.fill", selected: true, tint: .systemYellow) { [weak self] in self?.start() },
                         .label("rep.best", "Best \(best)", size: 14, width: 100)])
        }
        return rows
    }

    override func enter() {
        if core.roomState != .ready {
            core.showHint("Tip: scan your room in the Lobby first so invaders run on your real floor and hide behind furniture.", seconds: 6)
        }
    }

    override func exit() {
        stop()
        palmGlow.forEach { $0.isHidden = true }
    }

    // MARK: Game flow

    func start() {
        clearEnemies()
        score = 0
        hearts = 5
        wave = 0
        gameOver = false
        playing = true
        nextWave()
        Synth.shared.play("start", volume: 0.7)
    }

    func stop() {
        playing = false
        clearEnemies()
    }

    private func nextWave() {
        wave += 1
        toSpawn = 4 + wave * 2
        spawnTimer = 0.5
        waveBreak = 0
        core.showHint("Wave \(wave)", seconds: 1.6)
    }

    private func endGame() {
        playing = false
        gameOver = true
        if score > best {
            best = score
            UserDefaults.standard.set(best, forKey: "CardboardXR.repulsor.best")
        }
        for e in enemies { burst(at: e.center, color: .systemRed, count: 30) }
        clearEnemies()
        Synth.shared.play("miss", volume: 0.9)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        core.showHint("Game over: \(score) points. Best \(best).", seconds: 4)
        core.ui.place()
    }

    private func clearEnemies() {
        enemies.forEach { $0.node.removeFromParentNode() }
        enemies.removeAll()
    }

    // MARK: Per frame

    override func update(dt: Float) {
        tapCooldown = max(0, tapCooldown - dt)
        updateHands(dt: dt)
        guard playing else { return }

        // Spawning
        if toSpawn > 0 {
            spawnTimer -= dt
            if spawnTimer <= 0 {
                spawn()
                toSpawn -= 1
                spawnTimer = max(0.35, 1.7 - Float(wave) * 0.12) * Float.random(in: 0.6...1.3)
            }
        } else if enemies.isEmpty {
            waveBreak += dt
            if waveBreak > 2.0 { nextWave() }
        }

        // Invaders run at you across the floor.
        let player = core.headPosition
        var reached: [Enemy] = []
        for e in enemies {
            e.phase += dt * 14 * max(0.6, e.speed / 0.4)
            var p = e.node.simdPosition
            let to = SIMD2<Float>(player.x - p.x, player.z - p.z)
            let dist = simd_length(to)
            if dist < 0.32 { reached.append(e); continue }
            let dir = to / max(dist, 1e-3)
            let side = SIMD2<Float>(-dir.y, dir.x) * sin(e.phase * 0.12) * e.wobble
            var step = (dir + side * 0.6)
            step /= max(simd_length(step), 1e-3)
            if e.turn != 0 {
                // Steering round something in the way.
                let c = cos(e.turn), s = sin(e.turn)
                step = SIMD2<Float>(step.x * c - step.y * s, step.x * s + step.y * c)
            }
            let sp = e.stun > 0 ? e.speed * 0.25 : e.speed
            e.stun = max(0, e.stun - dt)
            var next = p
            next.x += step.x * sp * dt
            next.z += step.y * sp * dt
            // Walk on the scanned room: find the surface under the next step.
            if let g = ground(at: next, from: p.y) {
                if g > p.y + 0.12 {
                    // A wall or something tall: turn and try another way.
                    e.turn = e.turn == 0 ? (Bool.random() ? 1.0 : -1.0) : min(2.4, abs(e.turn) + 0.4) * (e.turn > 0 ? 1 : -1)
                    next = p
                } else {
                    e.turn *= 0.97
                    if abs(e.turn) < 0.05 { e.turn = 0 }
                    if g < next.y - 0.01 {
                        e.fall += 9.8 * dt                       // walked off an edge: fall
                        next.y = max(g, next.y - e.fall * dt)
                    } else {
                        e.fall = 0
                        next.y = g
                    }
                }
            } else {
                e.fall += 9.8 * dt
                next.y = max(floorHeight, next.y - e.fall * dt)
            }
            p = next
            e.node.simdPosition = p
            e.node.simdOrientation = simd_quatf(angle: atan2(dir.x, dir.y), axis: SIMD3<Float>(0, 1, 0))
            let swing = sin(e.phase) * 0.7
            e.legs[0].simdEulerAngles = SIMD3<Float>(swing, 0, 0)
            e.legs[1].simdEulerAngles = SIMD3<Float>(-swing, 0, 0)
        }
        for e in reached { playerHit(by: e) }
    }

    private var floorHeight: Float {
        core.floorY ?? core.roomMesh.bounds?.min.y ?? (core.headPosition.y - 1.4)
    }

    /// Height of the scanned room surface under `p` (searching from just above `fromY`).
    private func ground(at p: SIMD3<Float>, from fromY: Float) -> Float? {
        let top = SIMD3<Float>(p.x, fromY + 0.15, p.z)
        let bottom = SIMD3<Float>(p.x, fromY - 2.5, p.z)
        let hits = core.scene.physicsWorld.rayTestWithSegment(
            from: SCNVector3(top), to: SCNVector3(bottom),
            options: [.collisionBitMask: PhysicsMask.room, .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue])
        guard let h = hits.first else { return nil }
        return Float(h.worldCoordinates.y)
    }

    /// A random spot on an upward-facing surface of the scanned room (floor, tables, bed, sofa...).
    private func surfaceSpawnPoint(player: SIMD3<Float>) -> SIMD3<Float>? {
        guard core.roomMesh.count > 0, let b = core.roomMesh.bounds else { return nil }
        let fwd = flatForward(core.headTransform.forward)
        for _ in 0..<60 {
            let x = Float.random(in: (b.min.x + 0.1)...max(b.min.x + 0.11, b.max.x - 0.1))
            let z = Float.random(in: (b.min.z + 0.1)...max(b.min.z + 0.11, b.max.z - 0.1))
            let flat = SIMD2<Float>(x - player.x, z - player.z)
            let d = simd_length(flat)
            guard d > 1.0, d < 5 else { continue }
            if wave <= 1 && simd_dot(flat / d, SIMD2<Float>(fwd.x, fwd.z)) < 0.2 { continue }  // first wave: in front
            // Every surface along a vertical line, keep the walkable ones below eye level.
            let hits = core.scene.physicsWorld.rayTestWithSegment(
                from: SCNVector3(x, b.max.y + 0.1, z), to: SCNVector3(x, b.min.y - 0.1, z),
                options: [.collisionBitMask: PhysicsMask.room, .searchMode: SCNPhysicsWorld.TestSearchMode.all.rawValue])
            let walkable = hits.filter {
                abs(Float($0.worldNormal.y)) > 0.75 && Float($0.worldCoordinates.y) < player.y - 0.3
            }
            if let h = walkable.randomElement() {
                return SIMD3<Float>(x, Float(h.worldCoordinates.y), z)
            }
        }
        return nil
    }

    private func spawn() {
        let player = core.headPosition
        var pos: SIMD3<Float>
        if let s = surfaceSpawnPoint(player: player) {
            pos = s
        } else {
            // No scan: a ring on the floor around you.
            let fwd = flatForward(core.headTransform.forward)
            let a = atan2(fwd.x, fwd.z) + Float.random(in: (wave <= 1 ? -1.2 : -Float.pi)...(wave <= 1 ? 1.2 : Float.pi))
            let r = Float.random(in: 1.8...3.5)
            pos = SIMD3<Float>(player.x + sin(a) * r, floorHeight, player.z + cos(a) * r)
        }
        let big = wave >= 3 && Float.random(in: 0...1) < 0.2
        let e = Enemy(color: palette.randomElement()!, big: big)
        e.speed = min(1.0, 0.3 + Float(wave) * 0.05) * Float.random(in: 0.85...1.2) * (big ? 0.7 : 1)
        e.node.simdPosition = pos
        e.node.simdScale = SIMD3<Float>(repeating: 0.01)
        e.node.runAction(.scale(to: 1, duration: 0.35))
        root.addChildNode(e.node)
        enemies.append(e)
        Synth.shared.play("pop", volume: 0.6, at: pos)
    }

    private func playerHit(by e: Enemy) {
        burst(at: e.center, color: .systemRed, count: 24)
        remove(e)
        hearts -= 1
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        Synth.shared.play("thud", volume: 0.9)
        if hearts <= 0 { endGame() } else { core.showHint("Ouch! " + String(repeating: "♥", count: hearts) + " left", seconds: 1.2) }
    }

    private func remove(_ e: Enemy) {
        e.node.removeFromParentNode()
        enemies.removeAll { $0 === e }
    }

    // MARK: Hands and firing

    private func updateHands(dt: Float) {
        let head = core.headTransform
        let right = simd_normalize(SIMD3<Float>(head.columns.0.x, head.columns.0.y, head.columns.0.z))
        for h in core.hands.hands {
            let i = h.index
            cooldown[i] = max(0, cooldown[i] - dt)
            guard h.visible, h.isOpenPalm else {
                charge[i] = max(0, charge[i] - dt * 4)
                palmGlow[i].isHidden = charge[i] <= 0.01
                palmGlow[i].simdScale = SIMD3<Float>(repeating: max(0.01, charge[i]))
                continue
            }
            // Aim: along your arm (shoulder → palm), steadied by your line of sight through the palm.
            let side: Float = i == 1 ? 0.17 : -0.17
            let shoulder = head.translation + right * side + SIMD3<Float>(0, -0.2, 0)
            let armDir = simd_normalize(h.palm - shoulder)
            let sightDir = simd_normalize(h.palm - head.translation)
            let target = simd_normalize(armDir * 0.55 + sightDir * 0.45)
            aim[i] = simd_normalize(aim[i] + (target - aim[i]) * min(1, dt * 18))

            charge[i] = min(1, charge[i] + dt * 7)
            let g = palmGlow[i]
            g.isHidden = false
            g.simdPosition = h.palm + aim[i] * 0.03
            // Glow grows back as the repulsor recharges.
            let ready = 1 - cooldown[i] / shotDelay
            g.simdScale = SIMD3<Float>(repeating: max(0.15, (0.3 + 0.7 * charge[i]) * ready))

            if charge[i] >= 1 && cooldown[i] <= 0 && (playing || core.currentDemo == .blaster) {
                cooldown[i] = shotDelay
                fire(from: h.palm + aim[i] * 0.04, direction: aim[i])
            }
        }
    }

    /// AR mode: tap the screen to fire from the phone (handy for a quick test).
    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        guard tapCooldown <= 0 else { return }
        tapCooldown = shotDelay
        fire(from: origin + direction * 0.1, direction: direction)
    }

    private func fire(from origin: SIMD3<Float>, direction dir: SIMD3<Float>) {
        let maxRange: Float = 9
        // Where the beam meets your real room (scanned mesh / surfaces).
        var wallDist = maxRange
        let end = origin + dir * maxRange
        let hits = core.scene.physicsWorld.rayTestWithSegment(from: SCNVector3(origin), to: SCNVector3(end),
                                                              options: [.collisionBitMask: PhysicsMask.room, .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue])
        if let h = hits.first { wallDist = simd_distance(SIMD3<Float>(h.worldCoordinates), origin) }

        // Invader in the line of fire (a little aim assist that grows with distance).
        var target: (Enemy, Float)?
        for e in enemies {
            let to = e.center - origin
            let along = simd_dot(to, dir)
            guard along > 0, along < wallDist + 0.15 else { continue }
            let miss = simd_length(to - dir * along)
            if miss < e.hitRadius + along * 0.04 {
                if target == nil || along < target!.1 { target = (e, along) }
            }
        }
        let beamLen = target?.1 ?? wallDist
        beam(from: origin, to: origin + dir * beamLen)
        Synth.shared.play("whoosh", volume: 0.3, at: origin + dir * min(beamLen, 1.5))
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)

        if let hit = target {
            let e = hit.0
            e.hp -= 1
            e.stun = 0.4
            if e.hp <= 0 {
                burst(at: e.center, color: UIColor(red: 0.6, green: 0.9, blue: 1, alpha: 1), count: 36)
                remove(e)
                score += 10 * max(1, wave)
                Synth.shared.play("perfect", volume: 0.8, at: e.center)
            } else {
                burst(at: e.center, color: .white, count: 10)
                e.node.simdPosition -= SIMD3<Float>(dir.x, 0, dir.z) * 0.12
                Synth.shared.play("good", volume: 0.7, at: e.center)
            }
        } else if wallDist < maxRange {
            burst(at: origin + dir * wallDist, color: UIColor(red: 0.7, green: 0.9, blue: 1, alpha: 1), count: 12)
        }
    }

    private func beam(from a: SIMD3<Float>, to b: SIMD3<Float>) {
        let len = max(0.05, simd_distance(a, b))
        let n = SCNNode()
        let inner = SCNNode(geometry: SCNCylinder(radius: 0.008, height: CGFloat(len)))
        inner.geometry?.firstMaterial = Mat.unlit(UIColor(red: 0.92, green: 0.98, blue: 1, alpha: 1))
        let halo = SCNNode(geometry: SCNCylinder(radius: 0.022, height: CGFloat(len)))
        halo.geometry?.firstMaterial = Mat.glow(UIColor(red: 0.35, green: 0.75, blue: 1, alpha: 1), alpha: 0.45)
        for c in [inner, halo] { c.castsShadow = false; n.addChildNode(c) }
        n.simdPosition = (a + b) / 2
        let d = simd_normalize(b - a)
        n.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: d)
        root.addChildNode(n)
        n.runAction(.sequence([.group([.fadeOut(duration: 0.14), .scale(to: 0.3, duration: 0.14)]), .removeFromParentNode()]))
    }

    private func burst(at p: SIMD3<Float>, color: UIColor, count: Int) {
        let holder = SCNNode()
        holder.simdPosition = p
        root.addChildNode(holder)
        let mat = Mat.glow(color, alpha: 1)
        for _ in 0..<min(count, 40) {
            let s = SCNNode(geometry: SCNSphere(radius: CGFloat(Float.random(in: 0.004...0.009))))
            s.geometry?.firstMaterial = mat
            s.castsShadow = false
            holder.addChildNode(s)
            var v = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -0.3...1.2), Float.random(in: -1...1))
            v = simd_normalize(v) * Float.random(in: 0.12...0.35)
            let t = Double.random(in: 0.25...0.5)
            s.runAction(.sequence([.group([.move(by: SCNVector3(v), duration: t), .fadeOut(duration: t)]), .removeFromParentNode()]))
        }
        holder.runAction(.sequence([.wait(duration: 0.6), .removeFromParentNode()]))
    }
}
