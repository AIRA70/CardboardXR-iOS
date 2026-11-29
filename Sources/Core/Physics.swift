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

// MARK: - Physical hand

/// Rotation needed to turn `from` into `to`, as an angular velocity (rad/s) reaching it in `tau` seconds.
func angularDrive(from: simd_quatf, to: simd_quatf, tau: Float) -> SCNVector4 {
    var d = to * from.inverse
    if d.real < 0 { d = simd_quatf(vector: -d.vector) }
    let angle = d.angle
    guard angle > 1e-4 else { return SCNVector4(0, 1, 0, 0) }
    let axis = simd_normalize(d.axis)
    return SCNVector4(axis.x, axis.y, axis.z, min(angle / tau, 25))
}

/// Your hand as solid physics: a palm plate plus a sphere on every finger joint. They are dynamic
/// bodies steered by velocity (not teleported), so objects can rest on your palm, get nudged gently,
/// or get swatted, all with real contact physics. Shown as a glassy 3D hand only when "Hand skeleton" is on.
final class PhysicsHand: NSObject, SCNPhysicsContactDelegate {
    let root = SCNNode()
    private var fingers: [[SCNNode]] = []   // [hand][joint] colliders
    private var palms: [SCNNode] = []
    private var visualsJ: [[SCNNode]] = []
    private var visualsB: [[SCNNode]] = []
    private var visualPalm: [SCNNode] = []
    private var active = [false, false]
    private let parked = SIMD3<Float>(0, -100, 0)
    var enabled = false {
        didSet { if !enabled { park(0); park(1); root.isHidden = true } }
    }
    var showVisuals = false

    private static func body(_ shape: SCNPhysicsShape) -> SCNPhysicsBody {
        let b = SCNPhysicsBody(type: .dynamic, shape: shape)
        b.mass = 4
        b.isAffectedByGravity = false
        b.friction = 1.0
        b.rollingFriction = 0.6
        b.restitution = 0.0
        b.damping = 0
        b.angularDamping = 0.9
        b.allowsResting = false
        b.categoryBitMask = PhysicsMask.hand
        b.collisionBitMask = PhysicsMask.object
        b.contactTestBitMask = PhysicsMask.object
        b.continuousCollisionDetectionThreshold = 0.01
        return b
    }

    override init() {
        super.init()
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.65, green: 0.9, blue: 1.0, alpha: 0.55)
        mat.roughness.contents = 0.25
        mat.emission.contents = UIColor(red: 0.1, green: 0.25, blue: 0.35, alpha: 1)
        mat.transparencyMode = .dualLayer
        for _ in 0..<2 {
            var fs: [SCNNode] = [], vj: [SCNNode] = [], vb: [SCNNode] = []
            for j in HandJoint.allCases {
                let r: CGFloat = j.isTip ? 0.0095 : 0.0105
                let sphere = SCNSphere(radius: r)
                sphere.firstMaterial = Mat.invisible()
                let c = SCNNode(geometry: sphere)
                c.name = "handbone"
                let b = PhysicsHand.body(SCNPhysicsShape(geometry: sphere, options: nil))
                b.angularVelocityFactor = SCNVector3(0, 0, 0)
                c.physicsBody = b
                c.simdPosition = parked
                c.castsShadow = false
                root.addChildNode(c)
                fs.append(c)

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
            // Palm plate: a thin rounded box you can balance things on.
            let box = SCNBox(width: 0.085, height: 0.022, length: 0.095, chamferRadius: 0.009)
            box.firstMaterial = Mat.invisible()
            let pn = SCNNode(geometry: box)
            pn.name = "handbone"
            pn.physicsBody = PhysicsHand.body(SCNPhysicsShape(geometry: box, options: nil))
            pn.simdPosition = parked
            pn.castsShadow = false
            root.addChildNode(pn)
            palms.append(pn)

            let vbox = SCNBox(width: 0.08, height: 0.016, length: 0.09, chamferRadius: 0.008)
            vbox.firstMaterial = mat
            let vp = SCNNode(geometry: vbox)
            vp.castsShadow = false
            vp.renderingOrder = 40
            root.addChildNode(vp)
            visualPalm.append(vp)

            fingers.append(fs)
            visualsJ.append(vj)
            visualsB.append(vb)
        }
        root.isHidden = true
    }

    private func teleport(_ n: SCNNode, _ p: SIMD3<Float>) {
        n.simdWorldPosition = p
        n.physicsBody?.velocity = SCNVector3(0, 0, 0)
        n.physicsBody?.angularVelocity = SCNVector4(0, 1, 0, 0)
        n.physicsBody?.resetTransform()
    }

    private func park(_ i: Int) {
        guard i < fingers.count, active[i] else { return }
        active[i] = false
        for c in fingers[i] { teleport(c, parked) }
        teleport(palms[i], parked)
    }

    /// Steer a collider towards its target with a velocity (time constant ~25 ms).
    private func drive(_ n: SCNNode, to target: SIMD3<Float>) {
        let pos = n.presentation.simdWorldPosition
        if simd_distance(pos, target) > 0.25 { teleport(n, target); return }
        var v = (target - pos) / 0.025
        let s = simd_length(v)
        if s > 6 { v = v / s * 6 }
        n.physicsBody?.velocity = SCNVector3(v.x, v.y, v.z)
    }

    /// `holding[i]` turns off the colliders of a hand that is holding something (so it doesn't fight it).
    func update(hands: [TrackedHand], holding: [Bool], cameraPosition: SIMD3<Float>, dt: Float) {
        guard enabled else { return }
        root.isHidden = false
        for h in hands {
            let i = h.index
            let show = h.visible && showVisuals
            for n in visualsJ[i] { n.isHidden = !show }
            for n in visualsB[i] { n.isHidden = !show }
            visualPalm[i].isHidden = !show
            if show {
                // Visuals sit 2 cm towards you so your real hand never hides them.
                var vis = h.joints
                for k in 0..<vis.count {
                    let toCam = cameraPosition - vis[k]
                    let l = simd_length(toCam)
                    if l > 1e-4 { vis[k] += toCam / l * 0.02 }
                }
                for (k, n) in visualsJ[i].enumerated() { n.simdPosition = vis[k] }
                for (b, pair) in HandJoint.bones.enumerated() {
                    visualsB[i][b].stretch(from: vis[pair.0.rawValue], to: vis[pair.1.rawValue])
                }
                visualPalm[i].simdPosition = h.palm + simd_normalize(cameraPosition - h.palm) * 0.02
                visualPalm[i].simdOrientation = h.palmRotation
            }
            guard h.visible, !holding[i] else { park(i); continue }
            if !active[i] {
                active[i] = true
                for (k, c) in fingers[i].enumerated() { teleport(c, h.joints[k]) }
                teleport(palms[i], h.palm)
                palms[i].simdOrientation = h.palmRotation
                palms[i].physicsBody?.resetTransform()
                continue
            }
            for (k, c) in fingers[i].enumerated() { drive(c, to: h.joints[k]) }
            drive(palms[i], to: h.palm)
            palms[i].physicsBody?.angularVelocity = angularDrive(from: palms[i].presentation.simdWorldOrientation, to: h.palmRotation, tau: 0.04)
        }
    }

    // Fast swats get a little extra kick; slow contact is pure physics (so things can rest on your hand).
    func physicsWorld(_ world: SCNPhysicsWorld, didBegin contact: SCNPhysicsContact) {
        let aIsHand = contact.nodeA.name == "handbone"
        let bIsHand = contact.nodeB.name == "handbone"
        guard aIsHand != bIsHand else { return }
        let handNode = aIsHand ? contact.nodeA : contact.nodeB
        let other = aIsHand ? contact.nodeB : contact.nodeA
        guard let body = other.physicsBody, body.type == .dynamic, let hv = handNode.physicsBody?.velocity else { return }
        let v = SIMD3<Float>(hv.x, hv.y, hv.z)
        let speed = simd_length(v)
        guard speed > 1.2 else { return }
        let capped = speed > 5 ? v / speed * 5 : v
        let m = Float(body.mass) * 0.3
        body.applyForce(SCNVector3(capped.x * m, capped.y * m, capped.z * m), asImpulse: true)
    }
}

// MARK: - Grabbing

/// Close your whole hand around an object to grab it. Held objects are steered by velocity (not
/// teleported), follow your hand's rotation, collide with and push everything, and keep their momentum
/// when you open your hand (throwing). Grip while pointing at a far object to pull it to your hand.
final class GrabSystem {
    private unowned let core: XRCore
    private struct Held {
        let node: SCNNode
        var offset: SIMD3<Float>          // in palm space
        var rotOffset: simd_quatf         // object rotation relative to the palm
        var pulling: Bool
        let gravity: Bool
    }
    private var held: [Int: Held] = [:]

    init(core: XRCore) { self.core = core }

    var holding: [Bool] { [held[0] != nil, held[1] != nil] }

    func isHolding(_ hand: Int) -> Bool { held[hand] != nil }

    private static func radius(_ n: SCNNode) -> Float { Float(n.boundingSphere.radius) }

    /// Grip anchor: centre of the closed hand.
    private func gripPoint(_ h: TrackedHand) -> SIMD3<Float> {
        (h.palm * 2 + h.joint(.middlePIP) + h.joint(.indexPIP)) / 4
    }

    /// Returns true if something was grabbed.
    func gripBegan(_ h: TrackedHand, candidates: [SCNNode], allowFar: Bool) -> Bool {
        let p = gripPoint(h)
        var best: (SCNNode, Float)?
        for n in candidates where n.physicsBody?.type == .dynamic && !held.values.contains(where: { $0.node === n }) {
            let d = simd_distance(n.presentation.simdWorldPosition, p) - GrabSystem.radius(n)
            if d < 0.07 && (best == nil || d < best!.1) { best = (n, d) }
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
        let inv = h.palmRotation.inverse
        held[h.index] = Held(node: node,
                             offset: pulling ? .zero : inv.act(pos - p),
                             rotOffset: inv * node.presentation.simdWorldOrientation,
                             pulling: pulling,
                             gravity: body.isAffectedByGravity)
        body.isAffectedByGravity = false
        Synth.shared.play("pop", volume: 0.3)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    func update(dt: Float) {
        for (i, g) in held {
            let h = core.hands.hands[i]
            guard h.visible, let body = g.node.physicsBody else { release(i); continue }
            let pos = g.node.presentation.simdWorldPosition
            let grip = gripPoint(h)
            var target = grip + h.palmRotation.act(g.offset)
            if g.pulling {
                target = grip
                if simd_distance(pos, target) < 0.06 {
                    var ng = g
                    ng.pulling = false
                    ng.offset = h.palmRotation.inverse.act(pos - grip)
                    ng.rotOffset = h.palmRotation.inverse * g.node.presentation.simdWorldOrientation
                    held[i] = ng
                }
            }
            var v = (target - pos) / (g.pulling ? 0.18 : 0.06)
            let s = simd_length(v)
            if s > 5 { v = v / s * 5 }
            body.velocity = SCNVector3(v.x, v.y, v.z)
            if !g.pulling {
                body.angularVelocity = angularDrive(from: g.node.presentation.simdWorldOrientation, to: h.palmRotation * g.rotOffset, tau: 0.08)
            }
        }
    }

    /// Returns true if this hand was holding something (it's now released / thrown).
    @discardableResult
    func gripEnded(_ hand: Int) -> Bool {
        guard held[hand] != nil else { return false }
        release(hand)
        return true
    }

    private func release(_ i: Int) {
        guard let g = held.removeValue(forKey: i), let body = g.node.physicsBody else { return }
        body.isAffectedByGravity = g.gravity
        let v = body.velocity
        body.velocity = SCNVector3(v.x * 1.2, v.y * 1.2, v.z * 1.2)
    }

    func releaseAll() {
        for i in Array(held.keys) { release(i) }
    }

    func forget(_ node: SCNNode) {
        for (i, g) in held where g.node === node { held[i] = nil }
    }
}
