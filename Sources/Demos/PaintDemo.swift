import Foundation
import SceneKit
import UIKit
import simd

enum Brush: String, CaseIterable, Identifiable {
    case glow, tube, ribbon, taper
    var id: String { rawValue }
    var title: String {
        switch self {
        case .glow: return "Glow"
        case .tube: return "Tube"
        case .ribbon: return "Ribbon"
        case .taper: return "Taper"
        }
    }
    var symbol: String {
        switch self {
        case .glow: return "sparkles"
        case .tube: return "scribble"
        case .ribbon: return "wind"
        case .taper: return "pencil.tip"
        }
    }
}

final class PaintStroke {
    let node = SCNNode()
    let brush: Brush
    let color: UIColor
    let radius: Float
    var points: [SIMD3<Float>] = []
    var facing: [SIMD3<Float>] = []   // direction to the painter's head when each point was added

    init(brush: Brush, color: UIColor, radius: Float) {
        self.brush = brush
        self.color = color
        self.radius = radius
        node.castsShadow = brush != .glow
    }

    func add(_ p: SIMD3<Float>, head: SIMD3<Float>) -> Bool {
        if let last = points.last, simd_distance(last, p) < 0.005 { return false }
        points.append(p)
        facing.append(simd_normalize(head - p))
        return true
    }

    private(set) var isDynamic = false

    /// Turn the finished stroke into a physics object: a falling, grabbable one (dynamic) or a fixed
    /// anchor that other objects can rest on or hang from (static). The collider is a chain of spheres
    /// along the stroke, so it matches the shape you drew.
    func solidify(dynamic: Bool) {
        guard points.count >= 2 else { return }
        let c = points.reduce(SIMD3<Float>(repeating: 0), +) / Float(points.count)
        points = points.map { $0 - c }
        node.simdPosition = c
        rebuild()
        let r = max(radius * (brush == .ribbon ? 1.4 : 1.2), 0.008)
        var shapes: [SCNPhysicsShape] = []
        var transforms: [NSValue] = []
        var last: SIMD3<Float>?
        let step = max(0.012, r)
        for p in points {
            if let l = last, simd_distance(l, p) < step { continue }
            last = p
            shapes.append(SCNPhysicsShape(geometry: SCNSphere(radius: CGFloat(r)), options: nil))
            transforms.append(NSValue(scnMatrix4: SCNMatrix4MakeTranslation(p.x, p.y, p.z)))
            if shapes.count >= 90 { break }
        }
        guard !shapes.isEmpty else { return }
        let shape = SCNPhysicsShape(shapes: shapes, transforms: transforms)
        let body = SCNPhysicsBody(type: dynamic ? .dynamic : .static, shape: shape)
        body.friction = 0.7
        body.restitution = 0.2
        if dynamic {
            body.mass = CGFloat(min(2.0, max(0.05, Float(shapes.count) * 0.02)))
            body.angularDamping = 0.3
            body.continuousCollisionDetectionThreshold = CGFloat(r)
            PhysicsMask.configureObject(body)
        } else {
            PhysicsMask.configureAnchored(body)
        }
        node.physicsBody = body
        node.name = "stroke"
        isDynamic = dynamic
    }

    /// Smooth the hand-tracked path: a few Laplacian passes (keeps the ends) then Chaikin subdivision,
    /// so strokes come out as clean curves instead of jittery polylines.
    static func smoothPath(_ pts: [SIMD3<Float>], _ face: [SIMD3<Float>]) -> ([SIMD3<Float>], [SIMD3<Float>]) {
        guard pts.count >= 3 else { return (pts, face) }
        var p = pts
        for _ in 0..<3 {
            var q = p
            for i in 1..<(p.count - 1) { q[i] = p[i - 1] * 0.25 + p[i] * 0.5 + p[i + 1] * 0.25 }
            p = q
        }
        var outP: [SIMD3<Float>] = [p[0]]
        var outF: [SIMD3<Float>] = [face[0]]
        for i in 0..<(p.count - 1) {
            let a = p[i], b = p[i + 1]
            outP.append(a * 0.75 + b * 0.25)
            outP.append(a * 0.25 + b * 0.75)
            outF.append(face[i])
            outF.append(face[i + 1])
        }
        outP.append(p[p.count - 1])
        outF.append(face[face.count - 1])
        return (outP, outF)
    }

    func rebuild() {
        guard points.count >= 2 else { node.geometry = nil; return }
        let (points, facing) = PaintStroke.smoothPath(self.points, self.facing)
        let n = points.count
        var radii = [Float](repeating: radius, count: n)
        for i in 0..<n {
            let t = Float(i) / Float(n - 1)
            switch brush {
            case .taper:
                radii[i] = radius * pow(sin(.pi * t), 0.7) + radius * 0.05
            default:
                // Soft round ends.
                let endFade = min(1, Float(min(i, n - 1 - i)) / 2 + 0.35)
                radii[i] = radius * endFade
            }
        }
        switch brush {
        case .ribbon:
            node.geometry = StrokeMesh.ribbon(points: points, widths: radii.map { $0 * 2.6 }, facing: facing)
            let m = Mat.pbr(color, roughness: 0.5)
            m.isDoubleSided = true
            node.geometry?.firstMaterial = m
        case .glow:
            let core = StrokeMesh.tube(points: points, radii: radii.map { $0 * 0.55 }, sides: 6)
            core?.firstMaterial = Mat.unlit(color.blend(with: .white, amount: 0.55))
            let halo = StrokeMesh.tube(points: points, radii: radii.map { $0 * 1.9 }, sides: 8)
            halo?.firstMaterial = Mat.glow(color, alpha: 0.55)
            node.geometry = core
            let haloNode: SCNNode
            if let existing = node.childNodes.first { haloNode = existing } else { haloNode = SCNNode(); node.addChildNode(haloNode) }
            haloNode.geometry = halo
            haloNode.renderingOrder = 10
        case .tube, .taper:
            node.geometry = StrokeMesh.tube(points: points, radii: radii, sides: 8)
            node.geometry?.firstMaterial = Mat.pbr(color, roughness: 0.3, metalness: 0.1)
        }
    }
}

enum StrokeMesh {
    static func tube(points: [SIMD3<Float>], radii: [Float], sides: Int) -> SCNGeometry? {
        let n = points.count
        guard n >= 2 else { return nil }
        var verts: [SCNVector3] = []
        var normals: [SCNVector3] = []
        verts.reserveCapacity(n * sides)
        normals.reserveCapacity(n * sides)
        var normal = SIMD3<Float>(0, 1, 0)
        for i in 0..<n {
            let prev = points[max(0, i - 1)], next = points[min(n - 1, i + 1)]
            var t = next - prev
            if simd_length(t) < 1e-6 { t = SIMD3<Float>(0, 0, 1) }
            t = simd_normalize(t)
            if i == 0 {
                let a: SIMD3<Float> = abs(t.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                normal = simd_normalize(simd_cross(t, a))
            } else {
                // Parallel transport: remove the tangent component from the previous normal.
                var nn = normal - simd_dot(normal, t) * t
                if simd_length(nn) < 1e-5 { nn = simd_cross(t, SIMD3<Float>(1, 0, 0)) }
                normal = simd_normalize(nn)
            }
            let binormal = simd_cross(t, normal)
            for s in 0..<sides {
                let ang = Float(s) / Float(sides) * 2 * .pi
                let dir = cos(ang) * normal + sin(ang) * binormal
                let v = points[i] + dir * radii[i]
                verts.append(SCNVector3(v.x, v.y, v.z))
                normals.append(SCNVector3(dir.x, dir.y, dir.z))
            }
        }
        var idx: [UInt32] = []
        idx.reserveCapacity((n - 1) * sides * 6)
        for i in 0..<(n - 1) {
            for s in 0..<sides {
                let a = UInt32(i * sides + s), b = UInt32(i * sides + (s + 1) % sides)
                let c = UInt32((i + 1) * sides + s), d = UInt32((i + 1) * sides + (s + 1) % sides)
                idx += [a, b, c, b, d, c]
            }
        }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: normals)],
                           elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    }

    static func ribbon(points: [SIMD3<Float>], widths: [Float], facing: [SIMD3<Float>]) -> SCNGeometry? {
        let n = points.count
        guard n >= 2 else { return nil }
        var verts: [SCNVector3] = []
        var normals: [SCNVector3] = []
        for i in 0..<n {
            let prev = points[max(0, i - 1)], next = points[min(n - 1, i + 1)]
            var t = next - prev
            if simd_length(t) < 1e-6 { t = SIMD3<Float>(0, 0, 1) }
            t = simd_normalize(t)
            var side = simd_cross(t, facing[i])
            if simd_length(side) < 1e-5 { side = SIMD3<Float>(0, 1, 0) }
            side = simd_normalize(side)
            let nrm = simd_normalize(simd_cross(side, t))
            let a = points[i] + side * widths[i] / 2, b = points[i] - side * widths[i] / 2
            verts.append(SCNVector3(a.x, a.y, a.z)); verts.append(SCNVector3(b.x, b.y, b.z))
            normals.append(SCNVector3(nrm.x, nrm.y, nrm.z)); normals.append(SCNVector3(nrm.x, nrm.y, nrm.z))
        }
        var idx: [UInt32] = []
        for i in 0..<(n - 1) {
            let a = UInt32(i * 2), b = a + 1, c = a + 2, d = a + 3
            idx += [a, c, b, b, c, d]
        }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: normals)],
                           elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    }
}

extension UIColor {
    func blend(with other: UIColor, amount: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * amount, green: g1 + (g2 - g1) * amount, blue: b1 + (b2 - b1) * amount, alpha: a1)
    }
}

final class PaintDemo: DemoBase {
    static let colors: [UIColor] = [
        UIColor(red: 1.00, green: 0.25, blue: 0.35, alpha: 1), UIColor(red: 1.00, green: 0.55, blue: 0.10, alpha: 1),
        UIColor(red: 1.00, green: 0.88, blue: 0.20, alpha: 1), UIColor(red: 0.30, green: 0.90, blue: 0.40, alpha: 1),
        UIColor(red: 0.15, green: 0.85, blue: 0.95, alpha: 1), UIColor(red: 0.25, green: 0.45, blue: 1.00, alpha: 1),
        UIColor(red: 0.65, green: 0.35, blue: 1.00, alpha: 1), UIColor(red: 1.00, green: 0.40, blue: 0.85, alpha: 1),
        UIColor(white: 0.97, alpha: 1), UIColor(white: 0.12, alpha: 1)
    ]
    static let sizes: [Float] = [0.0025, 0.005, 0.009, 0.016]
    static let sizeNames = ["XS", "S", "M", "L"]

    @Published var brush: Brush = .tube
    @Published var colorIndex = 4
    @Published var sizeIndex = 1
    @Published var darkRoom = false { didSet { floorNode.isHidden = !darkRoom; core.updateCameraMasks() } }
    @Published private(set) var strokeCount = 0
    /// When on, finished drawings drop and become grabbable objects; when off they stay fixed in the air.
    @Published var physicsOn = false
    private var grabbing: Set<Int> = []

    private var strokes: [PaintStroke] = []
    private var active: [Int: PaintStroke] = [:]
    private var rebuildCounter: [Int: Int] = [:]
    private let cursors: [SCNNode]
    private let floorNode = SCNNode()
    private let touchKey = 100

    override var passthroughOpacity: Float { darkRoom ? 0 : 1 }
    override var environmentOcclusion: Bool { !darkRoom }
    override var usesRoomMesh: Bool { !darkRoom }
    override var usesPhysicsHands: Bool { true }

    override init(core: XRCore) {
        cursors = (0..<2).map { _ in
            let s = SCNSphere(radius: 0.006)
            s.firstMaterial = Mat.unlit(.white)
            let n = SCNNode(geometry: s)
            n.isHidden = true
            n.renderingOrder = 60
            n.castsShadow = false
            return n
        }
        super.init(core: core)
        cursors.forEach { root.addChildNode($0) }
        let plane = SCNPlane(width: 30, height: 30)
        let m = Mat.unlit(.white)
        m.diffuse.contents = GeometryBuilder.gridImage(line: UIColor(white: 1, alpha: 0.35), background: UIColor(red: 0.05, green: 0.06, blue: 0.1, alpha: 1))
        m.diffuse.wrapS = .repeat
        m.diffuse.wrapT = .repeat
        m.diffuse.contentsTransform = SCNMatrix4MakeScale(30, 30, 1)
        plane.firstMaterial = m
        floorNode.geometry = plane
        floorNode.simdEulerAngles = SIMD3<Float>(-.pi / 2, 0, 0)
        floorNode.isHidden = true
        root.addChildNode(floorNode)
    }

    var currentColor: UIColor { PaintDemo.colors[colorIndex] }

    override var panelDrop: Float { 0.32 }

    override func panelRows() -> [UIRow] {
        let swatches: UIRow = PaintDemo.colors.indices.map { i in
            UIItem.swatch("paint.color.\(i)", PaintDemo.colors[i], selected: colorIndex == i) { [weak self] in self?.colorIndex = i }
        }
        var tools: UIRow = Brush.allCases.map { b in
            UIItem.button("paint.brush.\(b.rawValue)", b.title, symbol: b.symbol, selected: brush == b) { [weak self] in self?.brush = b }
        }
        tools.append(.button("paint.size", "Size \(PaintDemo.sizeNames[sizeIndex])", symbol: "circle.dotted") { [weak self] in self?.cycleSize() })
        return [swatches,
                tools,
                [.button("paint.undo", "Undo", symbol: "arrow.uturn.backward") { [weak self] in self?.undo() },
                 .button("paint.clear", "Clear", symbol: "trash") { [weak self] in self?.clear() },
                 .button("paint.physics", "Physics", symbol: physicsOn ? "checkmark.square.fill" : "square", selected: physicsOn, tint: .systemGreen) { [weak self] in self?.physicsOn.toggle() },
                 .button("paint.room", "Dark room", symbol: "moon", selected: darkRoom) { [weak self] in self?.darkRoom.toggle() }]]
    }

    override func update(dt: Float) {
        // Physics drawings that fall out of the room are removed.
        let limit = (core.floorY ?? (core.headPosition.y - 2)) - 3
        if let idx = strokes.firstIndex(where: { $0.isDynamic && $0.node.presentation.simdWorldPosition.y < limit }) {
            core.grab.forget(strokes[idx].node)
            strokes[idx].node.removeFromParentNode()
            strokes.remove(at: idx)
            strokeCount = strokes.count
        }
        let fy = core.floorY ?? (core.headPosition.y - 1.5)
        floorNode.simdPosition = SIMD3<Float>(core.headPosition.x, fy, core.headPosition.z)
        for h in core.hands.hands {
            let c = cursors[h.index]
            c.isHidden = !h.visible
            guard h.visible else { continue }
            c.simdPosition = h.pinchPoint
            let r = PaintDemo.sizes[sizeIndex] / 0.006
            c.simdScale = SIMD3<Float>(repeating: max(0.6, r) * (h.isPinching ? 1.2 : 1))
            (c.geometry?.firstMaterial)?.diffuse.contents = currentColor
        }
    }

    private func begin(_ key: Int, at p: SIMD3<Float>) {
        let s = PaintStroke(brush: brush, color: currentColor, radius: PaintDemo.sizes[sizeIndex])
        _ = s.add(p, head: core.headPosition)
        root.addChildNode(s.node)
        active[key] = s
        rebuildCounter[key] = 0
    }

    private func extend(_ key: Int, to p: SIMD3<Float>) {
        guard let s = active[key] else { return }
        if s.add(p, head: core.headPosition) {
            // Long strokes rebuild every other point to stay smooth.
            let c = (rebuildCounter[key] ?? 0) + 1
            rebuildCounter[key] = c
            if s.points.count < 300 || c % 2 == 0 { s.rebuild() }
            if s.points.count > 1500 { finish(key); begin(key, at: p) }
        }
    }

    private func finish(_ key: Int) {
        guard let s = active.removeValue(forKey: key) else { return }
        if s.points.count < 2 { s.node.removeFromParentNode(); return }
        s.solidify(dynamic: physicsOn)
        strokes.append(s)
        strokeCount = strokes.count
    }

    private var dynamicNodes: [SCNNode] { strokes.filter { $0.isDynamic }.map { $0.node } }

    // Pinch paints; closing your whole hand grabs a physics drawing.
    override func pinchBegan(_ hand: TrackedHand) {
        if !grabbing.contains(hand.index) { begin(hand.index, at: hand.pinchPoint) }
    }
    override func pinchMoved(_ hand: TrackedHand) {
        if !grabbing.contains(hand.index) { extend(hand.index, to: hand.pinchPoint) }
    }
    override func pinchEnded(_ hand: TrackedHand) { finish(hand.index) }

    override func gripBegan(_ hand: TrackedHand) {
        if active[hand.index] != nil { finish(hand.index) }
        if core.grab.gripBegan(hand, candidates: dynamicNodes, allowFar: false) { grabbing.insert(hand.index) }
    }
    override func gripEnded(_ hand: TrackedHand) {
        if grabbing.remove(hand.index) != nil { core.grab.gripEnded(hand.index) }
    }

    // Finger painting on the screen in phone AR mode: paints 35 cm in front of the phone.
    override func touchBegan(origin: SIMD3<Float>, direction: SIMD3<Float>) { begin(touchKey, at: origin + direction * 0.35) }
    override func touchMoved(origin: SIMD3<Float>, direction: SIMD3<Float>) { extend(touchKey, to: origin + direction * 0.35) }
    override func touchEnded(origin: SIMD3<Float>, direction: SIMD3<Float>) { finish(touchKey) }

    func undo() {
        guard let s = strokes.popLast() else { return }
        core.grab.forget(s.node)
        s.node.removeFromParentNode()
        strokeCount = strokes.count
    }

    func clear() {
        core.grab.releaseAll()
        grabbing.removeAll()
        strokes.forEach { $0.node.removeFromParentNode() }
        strokes.removeAll()
        strokeCount = 0
    }

    func cycleSize() { sizeIndex = (sizeIndex + 1) % PaintDemo.sizes.count }
}
