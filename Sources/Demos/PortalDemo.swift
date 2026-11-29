import Foundation
import SceneKit
import UIKit
import simd

final class PortalDemo: DemoBase {
    @Published private(set) var placed = false
    @Published private(set) var inside = false

    private let doorW: Float = 0.9
    private let doorH: Float = 2.0
    private let portal = SCNNode()          // origin: bottom centre of the door; +Z faces the room side
    private let worldBack = SCNNode()       // world content behind the door plane (z < 0)
    private let worldFront = SCNNode()      // world content on the room side, only shown once inside
    private let occluder = SCNNode()        // depth-only wall with a door-shaped hole
    private let window = SCNNode()          // shows the room through the door from inside
    private let preview = SCNNode()
    private var lastSide: Float = 1
    private var floatingOrbs: [SCNNode] = []
    private var t: Float = 0

    override var environmentOcclusion: Bool { !placed }
    override var usesRoomMesh: Bool { false }

    override init(core: XRCore) {
        super.init(core: core)
        buildPortal()
        buildPreview()
        root.addChildNode(preview)
    }

    // MARK: Build

    private func buildPreview() {
        let ring = SCNTorus(ringRadius: 0.45, pipeRadius: 0.008)
        ring.firstMaterial = Mat.glow(.systemCyan, alpha: 0.8)
        let n = SCNNode(geometry: ring)
        preview.addChildNode(n)
        let arrow = SCNCone(topRadius: 0, bottomRadius: 0.05, height: 0.12)
        arrow.firstMaterial = Mat.glow(.systemCyan, alpha: 0.8)
        let a = SCNNode(geometry: arrow)
        a.simdEulerAngles = SIMD3<Float>(-.pi / 2, 0, 0)
        a.simdPosition = SIMD3<Float>(0, 0.01, -0.3)
        preview.addChildNode(a)
        preview.isHidden = true
    }

    private func buildPortal() {
        let R: Float = 14
        // Sky domes (inside-facing)
        let skyImage = GeometryBuilder.gradientImage(colors: [
            UIColor(red: 0.05, green: 0.02, blue: 0.20, alpha: 1),
            UIColor(red: 0.25, green: 0.10, blue: 0.45, alpha: 1),
            UIColor(red: 0.95, green: 0.45, blue: 0.40, alpha: 1),
            UIColor(red: 1.00, green: 0.75, blue: 0.45, alpha: 1),
            UIColor(red: 0.10, green: 0.12, blue: 0.20, alpha: 1)])
        func sky(_ from: Float, _ to: Float) -> SCNNode {
            let g = GeometryBuilder.sphere(radius: R, lonFrom: from, lonTo: to, segments: 64, rings: 24)
            let m = Mat.unlit(.white, doubleSided: true)
            m.diffuse.contents = skyImage
            g.firstMaterial = m
            return SCNNode(geometry: g)
        }
        worldBack.addChildNode(sky(-.pi / 2, .pi / 2))     // centred on -Z
        worldFront.addChildNode(sky(.pi / 2, 3 * .pi / 2)) // centred on +Z

        // Ground halves
        let groundImage = GeometryBuilder.gridImage(line: UIColor(red: 0.3, green: 0.9, blue: 0.8, alpha: 0.5),
                                                    background: UIColor(red: 0.04, green: 0.10, blue: 0.12, alpha: 1), cells: 4)
        func ground(z: Float) -> SCNNode {
            let p = SCNPlane(width: CGFloat(2 * R), height: CGFloat(R))
            let m = Mat.unlit(.white, doubleSided: true)
            m.diffuse.contents = groundImage
            m.diffuse.wrapS = .repeat
            m.diffuse.wrapT = .repeat
            m.diffuse.contentsTransform = SCNMatrix4MakeScale(Float(2 * R), Float(R), 1)
            p.firstMaterial = m
            let n = SCNNode(geometry: p)
            n.simdEulerAngles = SIMD3<Float>(-.pi / 2, 0, 0)
            n.simdPosition = SIMD3<Float>(0, -0.002, z)
            return n
        }
        worldBack.addChildNode(ground(z: -R / 2))
        worldFront.addChildNode(ground(z: R / 2))

        // Scenery: crystals, trees, floating orbs, stars.
        var rng = SystemRandomNumberGenerator()
        let crystalColors: [UIColor] = [.systemCyan, .systemPink, .systemPurple, .systemTeal]
        for i in 0..<26 {
            let back = i < 18
            let ang = Float.random(in: -1.3...1.3, using: &rng) + (back ? 0 : .pi)
            let dist = Float.random(in: 2.5...10, using: &rng)
            let pos = SIMD3<Float>(sin(ang) * dist, 0, -cos(ang) * dist)
            let node: SCNNode
            if i % 3 == 0 {
                let trunk = SCNCylinder(radius: 0.08, height: 1.2)
                trunk.firstMaterial = Mat.pbr(UIColor(red: 0.35, green: 0.22, blue: 0.15, alpha: 1))
                let crown = SCNCone(topRadius: 0, bottomRadius: 0.7, height: 1.8)
                crown.firstMaterial = Mat.pbr(UIColor(red: 0.10, green: 0.55, blue: 0.45, alpha: 1), roughness: 0.8)
                node = SCNNode()
                let tn = SCNNode(geometry: trunk); tn.simdPosition = SIMD3<Float>(0, 0.6, 0)
                let cn = SCNNode(geometry: crown); cn.simdPosition = SIMD3<Float>(0, 1.9, 0)
                node.addChildNode(tn); node.addChildNode(cn)
            } else {
                let h = CGFloat(Float.random(in: 0.6...2.4, using: &rng))
                let crystal = SCNPyramid(width: h * 0.35, height: h, length: h * 0.35)
                let c = crystalColors[i % crystalColors.count]
                let m = Mat.pbr(c, roughness: 0.15, metalness: 0.2)
                m.emission.contents = c.withAlphaComponent(0.6)
                crystal.firstMaterial = m
                node = SCNNode(geometry: crystal)
                node.simdEulerAngles = SIMD3<Float>(Float.random(in: -0.2...0.2, using: &rng), Float.random(in: 0...3, using: &rng), 0)
            }
            node.simdPosition = pos
            (back ? worldBack : worldFront).addChildNode(node)
        }
        let orbGeo = SCNSphere(radius: 0.12)
        orbGeo.firstMaterial = Mat.glow(UIColor(red: 1, green: 0.8, blue: 0.5, alpha: 1))
        for i in 0..<12 {
            let n = SCNNode(geometry: orbGeo)
            let back = i < 8
            let ang = Float(i) * 0.7 + (back ? 0 : .pi)
            n.simdPosition = SIMD3<Float>(sin(ang) * Float(2 + i % 4), 1.2 + Float(i % 3) * 0.6, -cos(ang) * Float(2 + i % 4))
            (back ? worldBack : worldFront).addChildNode(n)
            floatingOrbs.append(n)
        }
        let starGeo = SCNSphere(radius: 0.04)
        starGeo.segmentCount = 6
        starGeo.firstMaterial = Mat.unlit(.white)
        for _ in 0..<90 {
            let th = Float.random(in: -.pi ... .pi, using: &rng)
            let ph = Float.random(in: 0.35...1.45, using: &rng)
            let p = SIMD3<Float>(R * 0.95 * cos(ph) * sin(th), R * 0.95 * sin(ph), -R * 0.95 * cos(ph) * cos(th))
            let n = SCNNode(geometry: starGeo)
            n.simdPosition = p
            (p.z < 0 ? worldBack : worldFront).addChildNode(n)
        }
        let worldLight = SCNNode()
        worldLight.light = SCNLight()
        worldLight.light?.type = .omni
        worldLight.light?.color = UIColor(red: 1, green: 0.8, blue: 0.7, alpha: 1)
        worldLight.light?.intensity = 900
        worldLight.simdPosition = SIMD3<Float>(0, 4, -4)
        worldBack.addChildNode(worldLight)

        // Occluder wall around the door (depth only) – hides the world except through the doorway.
        let big: Float = 40
        let occMat = Mat.occluder()
        func occPlane(w: Float, h: Float, x: Float, y: Float) -> SCNNode {
            let p = SCNPlane(width: CGFloat(w), height: CGFloat(h))
            p.firstMaterial = occMat
            let n = SCNNode(geometry: p)
            n.simdPosition = SIMD3<Float>(x, y, 0)
            n.renderingOrder = -100
            return n
        }
        let hw = doorW / 2
        occluder.addChildNode(occPlane(w: big, h: big, x: -hw - big / 2, y: doorH / 2))            // left
        occluder.addChildNode(occPlane(w: big, h: big, x: hw + big / 2, y: doorH / 2))             // right
        occluder.addChildNode(occPlane(w: doorW, h: big, x: 0, y: doorH + big / 2))                // top
        occluder.addChildNode(occPlane(w: doorW, h: big, x: 0, y: -big / 2))                       // below floor

        // Window back to the room (seen from inside).
        let wp = SCNPlane(width: CGFloat(doorW), height: CGFloat(doorH))
        wp.firstMaterial = Mat.passthroughWindow()
        window.geometry = wp
        window.simdPosition = SIMD3<Float>(0, doorH / 2, 0)
        window.renderingOrder = -100

        // Glowing frame
        let frame = SCNNode()
        let glow = UIColor(red: 0.3, green: 0.95, blue: 1, alpha: 1)
        let fm = Mat.pbr(UIColor(white: 0.9, alpha: 1), roughness: 0.2, metalness: 0.6)
        fm.emission.contents = glow
        let t: CGFloat = 0.06
        let side = SCNBox(width: t, height: CGFloat(doorH) + t, length: 0.06, chamferRadius: 0.01)
        side.firstMaterial = fm
        let top = SCNBox(width: CGFloat(doorW) + 2 * t, height: t, length: 0.06, chamferRadius: 0.01)
        top.firstMaterial = fm
        let l = SCNNode(geometry: side); l.simdPosition = SIMD3<Float>(-hw - Float(t) / 2, doorH / 2, 0.04)
        let r = SCNNode(geometry: side); r.simdPosition = SIMD3<Float>(hw + Float(t) / 2, doorH / 2, 0.04)
        let tp = SCNNode(geometry: top); tp.simdPosition = SIMD3<Float>(0, doorH + Float(t) / 2, 0.04)
        [l, r, tp].forEach { $0.castsShadow = true; frame.addChildNode($0) }
        let halo = SCNPlane(width: CGFloat(doorW) + 0.5, height: CGFloat(doorH) + 0.4)
        halo.firstMaterial = Mat.glow(glow, alpha: 0.12)
        let hn = SCNNode(geometry: halo)
        hn.simdPosition = SIMD3<Float>(0, doorH / 2, 0.07)
        frame.addChildNode(hn)

        portal.addChildNode(worldBack)
        portal.addChildNode(worldFront)
        portal.addChildNode(occluder)
        portal.addChildNode(window)
        portal.addChildNode(frame)
        portal.isHidden = true
        root.addChildNode(portal)
        applyInside(false, animated: false)
    }

    override func panelRows() -> [UIRow] {
        let text = !placed ? "Look at the floor, then pinch or tap" : (inside ? "You're in the other world" : "Walk through the doorway")
        var row: UIRow = [.label("portal.status", text, size: 15)]
        if placed { row.append(.button("portal.reset", "Move door", symbol: "arrow.triangle.2.circlepath") { [weak self] in self?.reset() }) }
        return [row]
    }

    // MARK: Logic

    override func enter() {
        if !placed { core.showHint("Look at the floor and pinch or tap to open a doorway.", seconds: 5) }
    }

    override func update(dt: Float) {
        t += dt
        for (i, o) in floatingOrbs.enumerated() {
            o.simdPosition.y += sin(t * 1.2 + Float(i)) * 0.002
        }
        if !placed {
            let (o, d) = core.gazeRay
            if let hit = core.raycastReal(origin: o, direction: d, alignment: .horizontal), hit.normal.y > 0.8 {
                preview.isHidden = false
                preview.simdPosition = hit.position + SIMD3<Float>(0, 0.005, 0)
                let head = core.headPosition
                preview.simdLook(at: SIMD3<Float>(head.x, hit.position.y + 0.005, head.z), up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
            } else {
                preview.isHidden = true
            }
            return
        }
        // Crossing detection in portal space.
        let local = portal.simdConvertPosition(core.headPosition, from: nil)
        let side: Float = local.z >= 0 ? 1 : -1
        if side != lastSide {
            if abs(local.x) < doorW / 2 + 0.15 && local.y > -0.5 && local.y < doorH + 0.8 {
                applyInside(!inside, animated: true)
            }
            lastSide = side
        }
        // Walked around the back without going through: hide the world.
        if !inside { worldBack.isHidden = local.z < -0.05 }
    }

    private func applyInside(_ isInside: Bool, animated: Bool) {
        inside = isInside
        worldFront.isHidden = !isInside
        worldBack.isHidden = false
        occluder.isHidden = isInside
        window.isHidden = !isInside
        if animated {
            Synth.shared.play("whoosh", volume: 0.7)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func place(at p: SIMD3<Float>) {
        portal.simdPosition = p
        let head = core.headPosition
        portal.simdLook(at: SIMD3<Float>(head.x, p.y, head.z), up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
        portal.isHidden = false
        preview.isHidden = true
        placed = true
        lastSide = 1
        applyInside(false, animated: false)
        Synth.shared.play("start", volume: 0.6)
        core.showHint("Walk through the doorway — then turn around and look back at your room.", seconds: 5)
    }

    private func tryPlace(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        guard !placed else { return }
        if let hit = core.raycastReal(origin: origin, direction: direction, alignment: .horizontal), hit.normal.y > 0.8 {
            place(at: hit.position)
        } else if let fy = core.floorY {
            let f = flatForward(core.headTransform.forward)
            place(at: SIMD3<Float>(core.headPosition.x, fy, core.headPosition.z) + f * 1.5)
        }
    }

    override func pinchBegan(_ hand: TrackedHand) {
        let (o, d) = core.gazeRay
        tryPlace(origin: o, direction: d)
    }

    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        tryPlace(origin: origin, direction: direction)
    }

    func reset() {
        placed = false
        portal.isHidden = true
        applyInside(false, animated: false)
        core.showHint("Look at the floor and pinch or tap to open a doorway.", seconds: 4)
    }
}
