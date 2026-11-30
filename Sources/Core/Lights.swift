import Foundation
import ARKit
import SceneKit
import simd

/// Finds the real light sources in your room while you scan it (lamps, ceiling lights, windows),
/// then places matching SceneKit lights there, so cubes and drawings cast shadows on the scanned
/// room in the same direction as real objects do.
///
/// How: a few times a second the camera image is checked for pixels far brighter than the rest of
/// the frame. Each one is turned into a 3D point (LiDAR depth when it reaches, otherwise the ceiling
/// or a typical distance), and the points are clustered in world space. A cluster that keeps
/// showing up from different viewpoints is a light.
final class LightFinder {
    struct Cluster {
        var sum: SIMD3<Float>
        var sumSq: SIMD3<Float> = .zero
        var weight: Float
        var views: Int
        var lastView: TimeInterval
        var position: SIMD3<Float> { sum / max(weight, 1e-3) }
        /// How scattered the hits are (m). A real light lands in the same place from every
        /// viewpoint; reflections and bright walls smear around.
        var spread: Float {
            let m = position
            let v = sumSq / max(weight, 1e-3) - m * m
            return sqrt(max(0, v.x) + max(0, v.y) + max(0, v.z))
        }
    }
    private var floorY: Float?

    private(set) var clusters: [Cluster] = []
    /// Glowing markers shown while scanning, one per light found so far.
    let markers = SCNNode()
    /// Lights placed after the scan.
    let lightsRoot = SCNNode()
    private(set) var placed: [SCNNode] = []

    private var lastRun: TimeInterval = 0
    private var busy = false
    private let queue = DispatchQueue(label: "cardboardxr.lights", qos: .utility)

    var foundCount: Int { strongClusters().count }

    func reset() {
        clusters.removeAll()
        markers.childNodes.forEach { $0.removeFromParentNode() }
        placed.forEach { $0.removeFromParentNode() }
        placed.removeAll()
    }

    // MARK: Scanning

    func observe(frame: ARFrame, floorY: Float?) {
        guard !busy, frame.timestamp - lastRun > 0.25 else { return }
        if case .normal = frame.camera.trackingState {} else { return }
        lastRun = frame.timestamp
        busy = true
        if let floorY { self.floorY = floorY }
        let image = frame.capturedImage
        let depth = frame.sceneDepth?.depthMap
        let conf = frame.sceneDepth?.confidenceMap
        let K = frame.camera.intrinsics
        let T = frame.camera.transform
        let stamp = frame.timestamp
        queue.async { [weak self] in
            let pts = LightFinder.brightPoints(image: image, depth: depth, conf: conf, K: K, T: T, floorY: floorY)
            DispatchQueue.main.async {
                guard let self else { return }
                self.merge(pts, at: stamp)
                self.updateMarkers()
                self.busy = false
            }
        }
    }

    private static func brightPoints(image: CVPixelBuffer, depth: CVPixelBuffer?, conf: CVPixelBuffer?,
                                     K: simd_float3x3, T: simd_float4x4, floorY: Float?) -> [SIMD3<Float>] {
        let bufs = [image, depth, conf].compactMap { $0 }
        bufs.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        defer { bufs.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) } }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return [] }
        let w = CVPixelBufferGetWidthOfPlane(image, 0), h = CVPixelBufferGetHeightOfPlane(image, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let step = 8

        // Frame brightness, to tell "a light" from "a bright room".
        var total = 0, n = 0
        for y in stride(from: 0, to: h, by: step * 2) {
            for x in stride(from: 0, to: w, by: step * 2) {
                total += Int(yBase.load(fromByteOffset: y * bpr + x, as: UInt8.self)); n += 1
            }
        }
        let mean = Float(total) / Float(max(1, n))
        // Only pixels that are blown out AND far brighter than the room: the light itself, not a
        // white wall or a sunny patch.
        let threshold = UInt8(min(253, max(249, mean * 3.0)))

        var px: [SIMD2<Int>] = []
        for y in stride(from: step / 2, to: h, by: step) {
            for x in stride(from: step / 2, to: w, by: step) where yBase.load(fromByteOffset: y * bpr + x, as: UInt8.self) >= threshold {
                px.append(SIMD2(x, y))
            }
        }
        // A frame that is mostly blown out (pointing at a window up close) still counts, but capped.
        // Most of the frame blown out = pointing at a bright area, not at a lamp: ignore the frame.
        if px.count > 2500 { return [] }
        if px.count > 600 { px = Array(px.shuffled().prefix(600)) }
        if px.isEmpty { return [] }

        let dBase = depth.flatMap { CVPixelBufferGetBaseAddress($0) }
        let dw = depth.map { CVPixelBufferGetWidth($0) } ?? 1
        let dh = depth.map { CVPixelBufferGetHeight($0) } ?? 1
        let dbpr = depth.map { CVPixelBufferGetBytesPerRow($0) } ?? 4
        let cBase = conf.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cbpr = conf.map { CVPixelBufferGetBytesPerRow($0) } ?? 1

        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
        let camPos = T.translation
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(px.count)
        for p in px {
            let rc = SIMD3<Float>((Float(p.x) - cx) / fx, -(Float(p.y) - cy) / fy, -1)
            let dirW = simd_normalize(T.transformDirection(rc))
            var z: Float = 0
            if let dBase {
                let dx = min(dw - 1, p.x * dw / w), dy = min(dh - 1, p.y * dh / h)
                let d = dBase.load(fromByteOffset: dy * dbpr + dx * 4, as: Float32.self)
                let c = cBase.map { $0.load(fromByteOffset: dy * cbpr + dx, as: UInt8.self) } ?? 2
                if d > 0.3 && d < 4.5 && c >= 1 { z = d }
            }
            var world: SIMD3<Float>
            if z > 0 {
                world = T.transformPoint(rc * z)
            } else if let fy0 = floorY, dirW.y > 0.25 {
                // Beyond LiDAR range and looking up: assume a ceiling ~2.6 m above the floor.
                let ceiling = max(fy0 + 2.6, camPos.y + 0.4)
                world = camPos + dirW * ((ceiling - camPos.y) / dirW.y)
            } else {
                world = camPos + dirW * 3.0
            }
            if let fy0 = floorY, world.y < fy0 + 0.45 { continue }   // glare on the floor isn't a light
            out.append(world)
        }
        return out
    }

    private func merge(_ pts: [SIMD3<Float>], at time: TimeInterval) {
        guard !pts.isEmpty else { return }
        var touched = Set<Int>()
        for p in pts {
            var best = -1
            var bestD: Float = 0.7
            for (i, c) in clusters.enumerated() {
                let d = simd_distance(c.position, p)
                if d < bestD { bestD = d; best = i }
            }
            if best >= 0 {
                clusters[best].sumSq += p * p
                clusters[best].sum += p
                clusters[best].weight += 1
                touched.insert(best)
            } else if clusters.count < 32 {
                clusters.append(Cluster(sum: p, sumSq: p * p, weight: 1, views: 0, lastView: 0))
                touched.insert(clusters.count - 1)
            }
        }
        for i in touched where time - clusters[i].lastView > 0.2 {
            clusters[i].views += 1
            clusters[i].lastView = time
        }
        // Merge clusters that drifted together.
        var i = 0
        while i < clusters.count {
            var j = i + 1
            while j < clusters.count {
                if simd_distance(clusters[i].position, clusters[j].position) < 0.5 {
                    clusters[i].sum += clusters[j].sum
                    clusters[i].sumSq += clusters[j].sumSq
                    clusters[i].weight += clusters[j].weight
                    clusters[i].views = max(clusters[i].views, clusters[j].views)
                    clusters.remove(at: j)
                } else { j += 1 }
            }
            i += 1
        }
    }

    /// Clusters seen from several moments of the scan, strongest first (at most 3).
    /// The room's real lights: the dominant one, plus others only if they are nearly as strong.
    /// Seen from several moments of the scan, tightly clustered, and lights up high count extra
    /// (glare on a desk or floor doesn't).
    func strongClusters() -> [Cluster] {
        let fy = floorY
        func score(_ c: Cluster) -> Float {
            var s = c.weight * Float(min(c.views, 20))
            if let fy {
                let h = c.position.y - fy
                if h > 1.7 { s *= 2.0 } else if h < 1.0 { s *= 0.3 }
            }
            return s
        }
        let sorted = clusters.filter { $0.views >= 5 && $0.weight >= 20 && $0.spread < 0.35 }
            .sorted { score($0) > score($1) }
        guard let top = sorted.first else { return [] }
        let topScore = score(top)
        var out = [top]
        for c in sorted.dropFirst() where score(c) >= topScore * 0.6 && out.count < 2 {
            if out.allSatisfy({ simd_distance($0.position, c.position) > 1.2 }) { out.append(c) }
        }
        return out
    }

    private func updateMarkers() {
        let strong = strongClusters()
        while markers.childNodes.count < strong.count {
            let s = SCNSphere(radius: 0.05)
            s.firstMaterial = Mat.glow(UIColor(red: 1, green: 0.9, blue: 0.55, alpha: 1), alpha: 0.9)
            let n = SCNNode(geometry: s)
            n.castsShadow = false
            let halo = SCNNode(geometry: SCNSphere(radius: 0.11))
            halo.geometry?.firstMaterial = Mat.glow(UIColor(red: 1, green: 0.85, blue: 0.4, alpha: 1), alpha: 0.25)
            halo.castsShadow = false
            n.addChildNode(halo)
            markers.addChildNode(n)
        }
        for (i, n) in markers.childNodes.enumerated() {
            if i < strong.count {
                n.isHidden = false
                n.simdPosition = strong[i].position
            } else {
                n.isHidden = true
            }
        }
    }

    // MARK: After the scan

    /// Places a shadow-casting spot light at each light found, aimed into the room.
    @discardableResult
    func placeLights(roomCenter: SIMD3<Float>, shadows: Bool) -> Int {
        placed.forEach { $0.removeFromParentNode() }
        placed.removeAll()
        markers.isHidden = true
        let strong = strongClusters()
        for (i, c) in strong.enumerated() {
            let l = SCNLight()
            l.type = .spot
            l.intensity = i == 0 ? 900 : 450
            l.spotInnerAngle = 60
            l.spotOuterAngle = 125
            l.attenuationStartDistance = 0
            l.attenuationEndDistance = 0
            l.castsShadow = shadows
            l.shadowMode = .forward
            l.shadowColor = UIColor(white: 0, alpha: i == 0 ? 0.6 : 0.3)
            l.shadowRadius = 3
            l.shadowSampleCount = 16
            l.shadowMapSize = CGSize(width: 2048, height: 2048)
            l.zNear = 0.05
            l.zFar = 12
            let n = SCNNode()
            n.light = l
            // Pull it a little into the room so it isn't buried in the wall / ceiling mesh.
            var pos = c.position
            let toRoom = roomCenter + SIMD3<Float>(0, 1.0, 0) - pos
            if simd_length(toRoom) > 0.3 { pos += simd_normalize(toRoom) * 0.15 }
            n.simdPosition = pos
            // Aim at the room: straight down for ceiling lights, across the room for windows/lamps.
            var target = roomCenter
            if c.position.y > roomCenter.y + 1.6 {
                target = SIMD3<Float>(c.position.x, roomCenter.y, c.position.z) * 0.6 + roomCenter * 0.4
            }
            if simd_distance(target, c.position) < 0.2 { target = c.position - SIMD3<Float>(0, 1, 0) }
            n.simdLook(at: target, up: abs(simd_normalize(target - c.position).y) > 0.95 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0),
                       localFront: SIMD3<Float>(0, 0, -1))
            lightsRoot.addChildNode(n)
            placed.append(n)
        }
        return placed.count
    }

    func setShadows(_ on: Bool) {
        for n in placed where n.light?.castsShadow != on { n.light?.castsShadow = on }
    }

    func setIntensity(scale k: CGFloat, temperature: CGFloat) {
        for (i, n) in placed.enumerated() {
            n.light?.intensity = (i == 0 ? 900 : 450) * k
            n.light?.temperature = temperature
        }
    }
}
