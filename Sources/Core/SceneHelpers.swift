import SceneKit
import QuartzCore
import ARKit
import UIKit
import simd

// MARK: - Materials

enum Mat {
    static func pbr(_ color: UIColor, roughness: CGFloat = 0.4, metalness: CGFloat = 0.0) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = color
        m.roughness.contents = roughness
        m.metalness.contents = metalness
        return m
    }

    static func unlit(_ color: UIColor, doubleSided: Bool = false) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = color
        m.isDoubleSided = doubleSided
        return m
    }

    static func glow(_ color: UIColor, alpha: CGFloat = 1) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = color.withAlphaComponent(alpha)
        m.emission.contents = color
        m.blendMode = .add
        m.writesToDepthBuffer = false
        m.isDoubleSided = true
        return m
    }

    /// Writes depth only: hides virtual content behind it (portal mask).
    static func occluder() -> SCNMaterial {
        let m = SCNMaterial()
        m.colorBufferWriteMask = []
        m.writesToDepthBuffer = true
        m.readsFromDepthBuffer = true
        m.isDoubleSided = true
        m.lightingModel = .constant
        return m
    }

    /// Writes transparent black + depth: punches a hole to the camera passthrough.
    static func passthroughWindow() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor(white: 0, alpha: 0)
        m.blendMode = .replace
        m.writesToDepthBuffer = true
        m.isDoubleSided = true
        return m
    }

    static func shadowCatcher() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .shadowOnly
        m.isDoubleSided = false
        // Shadows only: the frozen scan no longer hides things behind it. Live LiDAR does the
        // masking every frame instead (it sees what's really there right now, hands included).
        m.writesToDepthBuffer = false
        return m
    }

    static func wire(_ color: UIColor) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = color
        m.fillMode = .lines
        m.isDoubleSided = true
        return m
    }

    static func invisible() -> SCNMaterial {
        let m = SCNMaterial()
        m.colorBufferWriteMask = []
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        return m
    }
}

extension SCNNode {
    func setCategory(_ mask: Int, recursive: Bool = true) {
        categoryBitMask = mask
        if recursive { childNodes.forEach { $0.setCategory(mask, recursive: true) } }
    }

    /// Place a Y-axis cylinder/box between two points.
    func stretch(from a: SIMD3<Float>, to b: SIMD3<Float>, baseLength: Float = 1) {
        let d = b - a
        let len = simd_length(d)
        simdPosition = (a + b) / 2
        if len > 1e-5 {
            simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: d / len)
        }
        simdScale = SIMD3<Float>(1, max(len, 1e-4) / baseLength, 1)
    }
}

// MARK: - Geometry builders

enum GeometryBuilder {
    /// Partial sphere seen from the inside. θ = 0 points to -Z (forward), positive θ to the right.
    /// u runs left→right across the longitude range, v top→bottom (matches equirect images).
    static func sphere(radius: Float, lonFrom: Float, lonTo: Float, segments: Int = 64, rings: Int = 32) -> SCNGeometry {
        var verts: [SCNVector3] = []
        var uvs: [CGPoint] = []
        var normals: [SCNVector3] = []
        var idx: [UInt32] = []
        let lonSegs = max(8, Int(Float(segments) * (lonTo - lonFrom) / (2 * .pi)))
        for r in 0...rings {
            let v = Float(r) / Float(rings)
            let phi = Float.pi / 2 - v * .pi
            for s in 0...lonSegs {
                let u = Float(s) / Float(lonSegs)
                let theta = lonFrom + u * (lonTo - lonFrom)
                let x = radius * cos(phi) * sin(theta)
                let y = radius * sin(phi)
                let z = -radius * cos(phi) * cos(theta)
                verts.append(SCNVector3(x, y, z))
                normals.append(SCNVector3(-x / radius, -y / radius, -z / radius))
                uvs.append(CGPoint(x: CGFloat(u), y: CGFloat(v)))
            }
        }
        let row = lonSegs + 1
        for r in 0..<rings {
            for s in 0..<lonSegs {
                let a = UInt32(r * row + s), b = UInt32(r * row + s + 1)
                let c = UInt32((r + 1) * row + s), d = UInt32((r + 1) * row + s + 1)
                idx += [a, c, b, b, c, d]
            }
        }
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts),
                                        SCNGeometrySource(normals: normals),
                                        SCNGeometrySource(textureCoordinates: uvs)],
                              elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
        return geo
    }

    /// Build SceneKit geometry + a static physics shape from a LiDAR mesh anchor.
    static func mesh(from anchor: ARMeshAnchor) -> SCNGeometry? {
        let g = anchor.geometry
        let vs = g.vertices
        guard vs.count > 0, g.faces.count > 0 else { return nil }
        var verts = [SCNVector3]()
        verts.reserveCapacity(vs.count)
        let vptr = vs.buffer.contents().advanced(by: vs.offset)
        for i in 0..<vs.count {
            let p = vptr.advanced(by: i * vs.stride).assumingMemoryBound(to: Float.self)
            verts.append(SCNVector3(p[0], p[1], p[2]))
        }
        let faces = g.faces
        let byteCount = faces.count * faces.indexCountPerPrimitive * faces.bytesPerIndex
        let data = Data(bytes: faces.buffer.contents(), count: byteCount)
        let element = SCNGeometryElement(data: data, primitiveType: .triangles,
                                         primitiveCount: faces.count, bytesPerIndex: faces.bytesPerIndex)
        return SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [element])
    }

    static func gradientImage(colors: [UIColor], size: CGSize = CGSize(width: 8, height: 512)) -> UIImage {
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { ctx in
            let cgColors = colors.map { $0.cgColor } as CFArray
            let space = CGColorSpaceCreateDeviceRGB()
            if let grad = CGGradient(colorsSpace: space, colors: cgColors, locations: nil) {
                ctx.cgContext.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
        }
    }

    static func gridImage(line: UIColor, background: UIColor, cells: Int = 8, size: Int = 512) -> UIImage {
        let s = CGSize(width: size, height: size)
        return UIGraphicsImageRenderer(size: s).image { ctx in
            background.setFill()
            ctx.fill(CGRect(origin: .zero, size: s))
            line.setStroke()
            let step = CGFloat(size) / CGFloat(cells)
            let path = UIBezierPath()
            for i in 0...cells {
                let p = CGFloat(i) * step
                path.move(to: CGPoint(x: p, y: 0)); path.addLine(to: CGPoint(x: p, y: s.height))
                path.move(to: CGPoint(x: 0, y: p)); path.addLine(to: CGPoint(x: s.width, y: p))
            }
            path.lineWidth = 3
            path.stroke()
        }
    }

    static func textNode(_ text: String, color: UIColor, size: CGFloat = 0.06) -> SCNNode {
        let t = SCNText(string: text, extrusionDepth: 0)
        t.font = UIFont.systemFont(ofSize: 10, weight: .heavy)
        t.flatness = 0.2
        t.firstMaterial = Mat.unlit(color, doubleSided: true)
        let n = SCNNode(geometry: t)
        let (minB, maxB) = t.boundingBox
        let scale = Float(size) / 10
        n.pivot = SCNMatrix4MakeTranslation((minB.x + maxB.x) / 2, (minB.y + maxB.y) / 2, 0)
        n.simdScale = SIMD3<Float>(repeating: scale)
        let holder = SCNNode()
        holder.addChildNode(n)
        let bb = SCNBillboardConstraint()
        bb.freeAxes = .all
        holder.constraints = [bb]
        return holder
    }
}

// MARK: - Hand skeleton visuals

final class HandVisuals {
    let root = SCNNode()
    private var joints: [[SCNNode]] = []
    private var bones: [[SCNNode]] = []

    init() {
        let jointGeo = SCNSphere(radius: 0.0055)
        jointGeo.segmentCount = 12
        jointGeo.firstMaterial = Mat.unlit(UIColor(white: 1, alpha: 0.85))
        let tipGeo = SCNSphere(radius: 0.0075)
        tipGeo.segmentCount = 12
        tipGeo.firstMaterial = Mat.unlit(UIColor.systemCyan)
        let boneGeo = SCNCylinder(radius: 0.0025, height: 1)
        boneGeo.radialSegmentCount = 6
        boneGeo.firstMaterial = Mat.unlit(UIColor(white: 1, alpha: 0.55))

        for _ in 0..<2 {
            var js: [SCNNode] = []
            for j in HandJoint.allCases {
                let n = SCNNode(geometry: j.isTip ? tipGeo : jointGeo)
                n.renderingOrder = 50
                root.addChildNode(n)
                js.append(n)
            }
            joints.append(js)
            var bs: [SCNNode] = []
            for _ in HandJoint.bones {
                let n = SCNNode(geometry: boneGeo)
                n.renderingOrder = 50
                root.addChildNode(n)
                bs.append(n)
            }
            bones.append(bs)
        }
        root.isHidden = true
    }

    func update(hands: [TrackedHand], show: Bool, cameraPosition: SIMD3<Float>) {
        root.isHidden = !show
        guard show else { return }
        for h in hands {
            let hidden = !h.visible
            // Pull the visuals 2.5 cm towards the camera so the real hand doesn't occlude them.
            var p = h.joints
            for i in 0..<p.count {
                let toCam = cameraPosition - p[i]
                let l = simd_length(toCam)
                if l > 1e-4 { p[i] += toCam / l * 0.025 }
            }
            for (i, n) in joints[h.index].enumerated() {
                n.isHidden = hidden
                if !hidden {
                    n.simdPosition = p[i]
                    let s: Float = h.isPinching && (i == HandJoint.thumbTip.rawValue || i == HandJoint.indexTip.rawValue) ? 1.6 : 1
                    n.simdScale = SIMD3<Float>(repeating: s)
                }
            }
            for (i, b) in HandJoint.bones.enumerated() {
                let n = bones[h.index][i]
                n.isHidden = hidden
                if !hidden { n.stretch(from: p[b.0.rawValue], to: p[b.1.rawValue]) }
            }
        }
    }
}

// MARK: - LiDAR room mesh

enum MeshAppearance: Equatable { case invisible, shadows, debug }

final class RoomMesh {
    let root = SCNNode()
    private var nodes: [UUID: (node: SCNNode, geometry: ObjectIdentifier)] = [:]
    private(set) var appearance: MeshAppearance = .invisible
    private let materials: [MeshAppearance: SCNMaterial] = [
        .invisible: Mat.invisible(),
        .shadows: Mat.shadowCatcher(),
        .debug: Mat.wire(UIColor.systemTeal.withAlphaComponent(0.6))
    ]

    var count: Int { nodes.count }
    private(set) var frozen = false

    func setAppearance(_ a: MeshAppearance) {
        guard a != appearance else { return }
        appearance = a
        let m = materials[a]!
        for (_, v) in nodes { v.node.geometry?.firstMaterial = m }
    }

    func update(anchors: [ARMeshAnchor], maxRebuilds: Int = 4) {
        guard !frozen else { return }
        var rebuilt = 0
        var seen = Set<UUID>()
        for a in anchors {
            seen.insert(a.identifier)
            let gid = ObjectIdentifier(a.geometry)
            if let existing = nodes[a.identifier] {
                existing.node.simdTransform = a.transform
                if existing.geometry == gid || rebuilt >= maxRebuilds { continue }
            } else if rebuilt >= maxRebuilds {
                continue
            }
            guard let geo = GeometryBuilder.mesh(from: a) else { continue }
            geo.firstMaterial = materials[appearance]!
            let node = nodes[a.identifier]?.node ?? SCNNode()
            node.geometry = geo
            node.simdTransform = a.transform
            node.setCategory(Category.roomMesh, recursive: false)
            node.castsShadow = false
            if node.parent == nil { root.addChildNode(node) }
            nodes[a.identifier] = (node, gid)
            rebuilt += 1
        }
        for (id, v) in nodes where !seen.contains(id) {
            v.node.removeFromParentNode()
            nodes[id] = nil
        }
    }

    func clear() {
        for (_, v) in nodes { v.node.removeFromParentNode() }
        nodes.removeAll()
        frozen = false
        freezeQueue.removeAll()
    }

    private var freezeQueue: [ARMeshAnchor] = []
    private var freezeTotal = 0

    /// Start locking the scanned room in. The work is spread over frames by `stepFreeze`, so the app
    /// never stalls (building collision shapes for a whole room at once froze it).
    func beginFreeze(anchors: [ARMeshAnchor]) {
        frozen = true            // stop live updates
        freezeQueue = anchors
        freezeTotal = max(1, anchors.count)
        let keep = Set(anchors.map { $0.identifier })
        for (id, v) in nodes where !keep.contains(id) {
            v.node.removeFromParentNode()
            nodes[id] = nil
        }
    }

    /// Process a few chunks within a time budget. Returns progress 0…1 (1 = done).
    func stepFreeze(budget: CFTimeInterval = 0.004) -> Float {
        let start = CACurrentMediaTime()
        while let a = freezeQueue.first, CACurrentMediaTime() - start < budget {
            freezeQueue.removeFirst()
            guard let geo = GeometryBuilder.mesh(from: a) else { continue }
            geo.firstMaterial = materials[appearance]!
            let node = nodes[a.identifier]?.node ?? SCNNode()
            node.geometry = geo
            node.simdTransform = a.transform
            node.setCategory(Category.roomMesh, recursive: false)
            node.castsShadow = false
            let shape = SCNPhysicsShape(geometry: geo, options: [.type: SCNPhysicsShape.ShapeType.concavePolyhedron])
            let body = SCNPhysicsBody(type: .static, shape: shape)
            body.friction = 0.9
            body.restitution = 0.15
            PhysicsMask.configureRoom(body)
            node.physicsBody = body
            if node.parent == nil { root.addChildNode(node) }
            nodes[a.identifier] = (node, ObjectIdentifier(a.geometry))
        }
        return freezeQueue.isEmpty ? 1 : 1 - Float(freezeQueue.count) / Float(freezeTotal)
    }

    /// Bounding box of the scanned room (world space).
    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        var any = false
        for (_, v) in nodes {
            let (a, b) = v.node.boundingBox
            for corner in [SIMD3<Float>(a.x, a.y, a.z), SIMD3<Float>(b.x, b.y, b.z)] {
                let w = v.node.simdConvertPosition(corner, to: nil)
                lo = simd_min(lo, w); hi = simd_max(hi, w); any = true
            }
        }
        return any ? (lo, hi) : nil
    }
}

// MARK: - LiDAR-detected surfaces as physics colliders (cheap, stable)

final class PlaneColliders {
    let root = SCNNode()
    private var nodes: [UUID: (node: SCNNode, extent: SIMD2<Float>)] = [:]
    private let invisible = Mat.invisible()
    private let shadow = Mat.shadowCatcher()
    var shadows = false {
        didSet {
            guard shadows != oldValue else { return }
            for (_, v) in nodes { v.node.geometry?.firstMaterial = shadows ? shadow : invisible }
        }
    }

    func update(planes: [ARPlaneAnchor]) {
        var seen = Set<UUID>()
        for p in planes {
            seen.insert(p.identifier)
            let ext = SIMD2<Float>(max(0.1, p.planeExtent.width), max(0.1, p.planeExtent.height))
            let centre = simd_float4x4(translation: p.center)
            let spin = simd_float4x4(simd_quatf(angle: p.planeExtent.rotationOnYAxis, axis: SIMD3<Float>(0, 1, 0)))
            let sink = simd_float4x4(translation: SIMD3<Float>(0, -0.02, 0))
            let local = centre * spin * sink
            let world = p.transform * local
            if let e = nodes[p.identifier], simd_distance(e.extent, ext) < 0.08 {
                e.node.simdTransform = world
                e.node.physicsBody?.resetTransform()
                continue
            }
            nodes[p.identifier]?.node.removeFromParentNode()
            let box = SCNBox(width: CGFloat(ext.x), height: 0.04, length: CGFloat(ext.y), chamferRadius: 0)
            box.firstMaterial = shadows ? shadow : invisible
            let n = SCNNode(geometry: box)
            n.simdTransform = world
            n.categoryBitMask = Category.roomMesh
            n.castsShadow = false
            let body = SCNPhysicsBody(type: .static, shape: SCNPhysicsShape(geometry: box, options: nil))
            body.friction = 0.9
            body.restitution = 0.15
            PhysicsMask.configureRoom(body)
            n.physicsBody = body
            root.addChildNode(n)
            nodes[p.identifier] = (n, ext)
        }
        for (id, v) in nodes where !seen.contains(id) {
            v.node.removeFromParentNode()
            nodes[id] = nil
        }
    }
}
