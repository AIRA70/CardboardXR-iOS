import SceneKit
import UIKit
import simd

/// Physics categories (SCNPhysicsBody.categoryBitMask / collisionBitMask).
enum PhysicsMask {
    static let room = 2        // scanned room mesh + detected surfaces
    static let object = 4      // things you can grab and throw (cubes, physics drawings)
    static let hand = 8        // your 3D hand
    static let anchored = 16   // fixed drawings that objects can rest / hang on

    static func configureObject(_ b: SCNPhysicsBody) {
        b.categoryBitMask = object
        b.collisionBitMask = room | object | hand | anchored
        b.contactTestBitMask = hand
    }

    static func configureRoom(_ b: SCNPhysicsBody) {
        b.categoryBitMask = room
        b.collisionBitMask = object
    }

    static func configureAnchored(_ b: SCNPhysicsBody) {
        b.categoryBitMask = anchored
        b.collisionBitMask = object
    }
}

// MARK: - 3D hand

/// A visible glassy 3D hand that follows your real hand, with solid sphere colliders on every joint
/// so it can push, flick and bat physics objects around.
final class PhysicsHand: NSObject, SCNPhysicsContactDelegate {
    let root = SCNNode()
    private var colliders: [[SCNNode]] = []    // [hand][joint]
    private var visualsJ: [[SCNNode]] = []
    private var visualsB: [[SCNNode]] = []
    private var palm: [SCNNode] = []
    private var velocity: [[SIMD3<Float>]] = []
    private var lastPos: [[SIMD3<Float>]] = []
    private let parked = SIMD3<Float>(0, -100, 0)
    var enabled = false {
        didSet { if !enabled { park(0); park(1); root.isHidden = true } }
    }
    /// The glassy 3D hand is only drawn when "Hand skeleton" is on; the colliders work either way.
    var showVisuals = false

    override init() {
        super.init()
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.65, green: 0.9, blue: 1.0, alpha: 0.55)
        mat.roughness.contents = 0.25
        mat.emission.contents = UIColor(red: 0.1, green: 0.25, blue: 0.35, alpha: 1)
        mat.transparencyMode = .dualLayer
        for _ in 0..<2 {
            var cs: [SCNNode] = [], vj: [SCNNode] = [], vb: [SCNNode] = []
            for j in HandJoint.allCases {
                let r: CGFloat = j.isTip ? 0.009 : (HandJoint.palm.contains(j) ? 0.013 : 0.010)
                let sphere = SCNSphere(radius: r)
                sphere.firstMaterial = Mat.invisible()
                let c = SCNNode(geometry: sphere)
                c.name = "handbone"
                let body = SCNPhysicsBody(type: .kinematic, shape: SCNPhysicsShape(geometry: sphere, options: nil))
                body.categoryBitMask = PhysicsMask.hand
                body.collisionBitMask = PhysicsMask.object
                body.contactTestBitMask = PhysicsMask.object
                body.friction = 0.8
                c.physicsBody = body
                c.simdPosition = parked
                c.castsShadow = false
                root.addChildNode(c)
                cs.append(c)

                let vs = SCNSphere(radius: r * 0.9)
                vs.segmentCount = 12
                vs.firstMaterial = mat
                let v = SCNNode(geometry: vs)
                v.castsShadow = false
                v.renderingOrder = 40
                root.addChildNode(v)
                vj.append(v)
            }
            for _ in HandJoint.bones {
                let cyl = SCNCylinder(radius: 0.0085, height: 1)
                cyl.radialSegmentCount = 10
                cyl.firstMaterial = mat
                let n = SCNNode(geometry: cyl)
                n.castsShadow = false
                n.renderingOrder = 40
                root.addChildNode(n)
                vb.append(n)
            }
            // Palm: one big collider in the middle of the hand.
            let ps = SCNSphere(radius: 0.032)
            ps.firstMaterial = Mat.invisible()
            let pn = SCNNode(geometry: ps)
            pn.name = "handbone"
            let pb = SCNPhysicsBody(type: .kinematic, shape: SCNPhysicsShape(geometry: ps, options: nil))
            pb.categoryBitMask = PhysicsMask.hand
            pb.collisionBitMask = PhysicsMask.object
            pb.contactTestBitMask = PhysicsMask.object
            pn.physicsBody = pb
            pn.simdPosition = parked
            root.addChildNode(pn)
            palm.append(pn)
            colliders.append(cs)
            visualsJ.append(vj)
            visualsB.append(vb)
            velocity.append(Array(repeating: .zero, count: HandJoint.count + 1))
            lastPos.append(Array(repeating: parked, count: HandJoint.count + 1))
        }
        root.isHidden = true
    }

    private func park(_ i: Int) {
        guard i < colliders.count else { return }
        for c in colliders[i] { c.simdPosition = parked }
        palm[i].simdPosition = parked
        for k in 0..<velocity[i].count { velocity[i][k] = .zero; lastPos[i][k] = parked }
    }

    /// `holding[i]` disables the colliders of a hand that is holding something (so it doesn't fight it).
    func update(hands: [TrackedHand], holding: [Bool], cameraPosition: SIMD3<Float>, dt: Float) {
        guard enabled else { return }
        root.isHidden = false
        for h in hands {
            let i = h.index
            let show = h.visible
            for n in visualsJ[i] { n.isHidden = !(show && showVisuals) }
            for n in visualsB[i] { n.isHidden = !(show && showVisuals) }
            guard show else { park(i); continue }
            // Visuals sit 2 cm towards you so your real hand never hides them.
            var vis = h.joints
            for k in 0..<vis.count {
                let toCam = cameraPosition - vis[k]
                let l = simd_length(toCam)
                if l > 1e-4 { vis[k] += toCam / l * 0.02 }
            }
            for (k, n) in visualsJ[i].enumerated() {
                let cur = n.simdPosition
                n.simdPosition = cur.y < -50 ? vis[k] : cur + (vis[k] - cur) * 0.55
            }
            for (b, pair) in HandJoint.bones.enumerated() {
                visualsB[i][b].stretch(from: visualsJ[i][pair.0.rawValue].simdPosition, to: visualsJ[i][pair.1.rawValue].simdPosition)
            }
            let active = !holding[i]
            for (k, c) in colliders[i].enumerated() {
                moveCollider(c, to: active ? h.joints[k] : parked, hand: i, slot: k, dt: dt)
            }
            moveCollider(palm[i], to: active ? h.palm : parked, hand: i, slot: HandJoint.count, dt: dt)
        }
    }

    private func moveCollider(_ c: SCNNode, to target: SIMD3<Float>, hand: Int, slot: Int, dt: Float) {
        let cur = c.simdWorldPosition
        let next = (cur.y < -50 || target.y < -50) ? target : cur + (target - cur) * 0.55
        c.simdWorldPosition = next
        let prev = lastPos[hand][slot]
        if prev.y > -50 && next.y > -50 && dt > 0 {
            let v = (next - prev) / dt
            velocity[hand][slot] = velocity[hand][slot] * 0.5 + v * 0.5
        } else {
            velocity[hand][slot] = .zero
        }
        lastPos[hand][slot] = next
    }

    private func handVelocity(of node: SCNNode) -> SIMD3<Float>? {
        for i in 0..<colliders.count {
            if let k = colliders[i].firstIndex(where: { $0 === node }) { return velocity[i][k] }
            if palm[i] === node { return velocity[i][HandJoint.count] }
        }
        return nil
    }

    // Give objects a proper knock when the hand hits them (kinematic contacts alone feel too soft).
    func physicsWorld(_ world: SCNPhysicsWorld, didBegin contact: SCNPhysicsContact) {
        let aIsHand = contact.nodeA.name == "handbone"
        let bIsHand = contact.nodeB.name == "handbone"
        guard aIsHand != bIsHand else { return }
        let handNode = aIsHand ? contact.nodeA : contact.nodeB
        let other = aIsHand ? contact.nodeB : contact.nodeA
        guard let body = other.physicsBody, body.type == .dynamic, let v = handVelocity(of: handNode) else { return }
        let speed = simd_length(v)
        guard speed > 0.15 else { return }
        let capped = speed > 5 ? v / speed * 5 : v
        let m = Float(body.mass)
        body.applyForce(SCNVector3(capped.x * m * 0.8, capped.y * m * 0.8, capped.z * m * 0.8), asImpulse: true)
    }
}

// MARK: - Grabbing

/// Pinch to grab: held objects are driven by velocity (not teleported), so they collide with and push
/// everything they touch, and keep their momentum when you let go (throwing). Pinch while pointing at a
/// far object to pull it to your hand.
final class GrabSystem {
    private unowned let core: XRCore
    private struct Held {
        let node: SCNNode
        var offset: SIMD3<Float>
        var pulling: Bool
        let gravity: Bool
    }
    private var held: [Int: Held] = [:]

    init(core: XRCore) { self.core = core }

    var holding: [Bool] { [held[0] != nil, held[1] != nil] }

    func isHolding(_ hand: Int) -> Bool { held[hand] != nil }

    private static func radius(_ n: SCNNode) -> Float {
        let (a, b) = n.boundingSphere
        _ = a
        return Float(b)
    }

    /// Returns true if something was grabbed.
    func pinchBegan(_ h: TrackedHand, candidates: [SCNNode], allowFar: Bool) -> Bool {
        let p = h.pinchPoint
        var best: (SCNNode, Float)?
        for n in candidates where n.physicsBody?.type == .dynamic && !held.values.contains(where: { $0.node === n }) {
            let d = simd_distance(n.presentation.simdWorldPosition, p) - GrabSystem.radius(n)
            if d < 0.06 && (best == nil || d < best!.1) { best = (n, d) }
        }
        var pulling = false
        if best == nil && allowFar {
            let (o, dir) = core.handRay(h)
            for n in candidates where n.physicsBody?.type == .dynamic {
                let to = n.presentation.simdWorldPosition - o
                let dist = simd_length(to)
                guard dist < 6, dist > 0.05 else { continue }
                let ang = acos(min(1, simd_dot(to / dist, dir)))
                if ang < 0.14 && (best == nil || ang < best!.1) { best = (n, ang) }
            }
            pulling = best != nil
        }
        guard let node = best?.0, let body = node.physicsBody else { return false }
        let pos = node.presentation.simdWorldPosition
        held[h.index] = Held(node: node, offset: pulling ? .zero : pos - p, pulling: pulling, gravity: body.isAffectedByGravity)
        body.isAffectedByGravity = false
        body.angularVelocity = SCNVector4(0, 0, 0, 0)
        Synth.shared.play("pop", volume: 0.3)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    func update(dt: Float) {
        for (i, g) in held {
            let h = core.hands.hands[i]
            guard h.visible, let body = g.node.physicsBody else { release(i); continue }
            let pos = g.node.presentation.simdWorldPosition
            var target = h.pinchPoint + g.offset
            if g.pulling {
                target = h.pinchPoint
                if simd_distance(pos, target) < 0.06 {
                    var ng = g
                    ng.pulling = false
                    ng.offset = pos - h.pinchPoint
                    held[i] = ng
                }
            }
            var v = (target - pos) / (g.pulling ? 0.18 : 0.05)
            let s = simd_length(v)
            if s > 9 { v = v / s * 9 }
            body.velocity = SCNVector3(v.x, v.y, v.z)
            let av = body.angularVelocity
            body.angularVelocity = SCNVector4(av.x, av.y, av.z, av.w * 0.85)
        }
    }

    /// Returns true if this hand was holding something (it's now thrown).
    @discardableResult
    func pinchEnded(_ hand: Int) -> Bool {
        guard held[hand] != nil else { return false }
        release(hand)
        return true
    }

    private func release(_ i: Int) {
        guard let g = held.removeValue(forKey: i), let body = g.node.physicsBody else { return }
        body.isAffectedByGravity = g.gravity
        // A little boost makes throws feel right (hand tracking smooths out the flick).
        let v = body.velocity
        body.velocity = SCNVector3(v.x * 1.25, v.y * 1.25, v.z * 1.25)
    }

    func releaseAll() {
        for i in Array(held.keys) { release(i) }
    }

    func forget(_ node: SCNNode) {
        for (i, g) in held where g.node === node { held[i] = nil }
    }
}
