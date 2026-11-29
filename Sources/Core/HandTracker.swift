import ARKit
import Vision
import CoreGraphics
import simd

// MARK: - Joints

enum HandJoint: Int, CaseIterable {
    case wrist = 0
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip

    static let count = 21

    var visionName: VNHumanHandPoseObservation.JointName {
        switch self {
        case .wrist: return .wrist
        case .thumbCMC: return .thumbCMC
        case .thumbMP: return .thumbMP
        case .thumbIP: return .thumbIP
        case .thumbTip: return .thumbTip
        case .indexMCP: return .indexMCP
        case .indexPIP: return .indexPIP
        case .indexDIP: return .indexDIP
        case .indexTip: return .indexTip
        case .middleMCP: return .middleMCP
        case .middlePIP: return .middlePIP
        case .middleDIP: return .middleDIP
        case .middleTip: return .middleTip
        case .ringMCP: return .ringMCP
        case .ringPIP: return .ringPIP
        case .ringDIP: return .ringDIP
        case .ringTip: return .ringTip
        case .littleMCP: return .littleMCP
        case .littlePIP: return .littlePIP
        case .littleDIP: return .littleDIP
        case .littleTip: return .littleTip
        }
    }

    var isTip: Bool { [.thumbTip, .indexTip, .middleTip, .ringTip, .littleTip].contains(self) }

    static let bones: [(HandJoint, HandJoint)] = [
        (.wrist, .thumbCMC), (.thumbCMC, .thumbMP), (.thumbMP, .thumbIP), (.thumbIP, .thumbTip),
        (.wrist, .indexMCP), (.indexMCP, .indexPIP), (.indexPIP, .indexDIP), (.indexDIP, .indexTip),
        (.middleMCP, .middlePIP), (.middlePIP, .middleDIP), (.middleDIP, .middleTip),
        (.ringMCP, .ringPIP), (.ringPIP, .ringDIP), (.ringDIP, .ringTip),
        (.wrist, .littleMCP), (.littleMCP, .littlePIP), (.littlePIP, .littleDIP), (.littleDIP, .littleTip),
        (.indexMCP, .middleMCP), (.middleMCP, .ringMCP), (.ringMCP, .littleMCP)
    ]

    static let palm: [HandJoint] = [.wrist, .indexMCP, .middleMCP, .ringMCP, .littleMCP]
}

// MARK: - Background worker (no shared state)

struct HandInput: @unchecked Sendable {
    let image: CVPixelBuffer
    let depth: CVPixelBuffer?
    let confidence: CVPixelBuffer?
    let segmentation: CVPixelBuffer?
    let personDepth: CVPixelBuffer?
    let intrinsics: simd_float3x3
    let imageSize: SIMD2<Float>
    let cameraTransform: simd_float4x4
    let timestamp: TimeInterval
    let wantMask: Bool
    let maskMaxDepth: Float
}

struct RawHand {
    var chirality: Int // -1 left, 1 right, 0 unknown
    var img = [SIMD2<Float>](repeating: .zero, count: HandJoint.count)
    var world = [SIMD3<Float>](repeating: .zero, count: HandJoint.count)
    var conf = [Float](repeating: 0, count: HandJoint.count)
}

struct HandBatch: @unchecked Sendable {
    var hands: [RawHand] = []
    var mask: CGImage?
    var timestamp: TimeInterval = 0
}

private struct PlaneReader {
    let base: UnsafeRawPointer
    let w: Int
    let h: Int
    let bpr: Int

    init?(_ pb: CVPixelBuffer?) {
        guard let pb, let b = CVPixelBufferGetBaseAddress(pb) else { return nil }
        base = UnsafeRawPointer(b)
        w = CVPixelBufferGetWidth(pb)
        h = CVPixelBufferGetHeight(pb)
        bpr = CVPixelBufferGetBytesPerRow(pb)
    }

    @inline(__always) func f32(_ x: Int, _ y: Int) -> Float {
        base.loadUnaligned(fromByteOffset: y * bpr + x * 4, as: Float32.self)
    }

    @inline(__always) func u8(_ x: Int, _ y: Int) -> UInt8 {
        base.loadUnaligned(fromByteOffset: y * bpr + x, as: UInt8.self)
    }
}

enum HandWorker {
    static func process(_ input: HandInput) -> HandBatch {
        var batch = HandBatch()
        batch.timestamp = input.timestamp

        let buffers = [input.depth, input.confidence, input.segmentation, input.personDepth].compactMap { $0 }
        for b in buffers { CVPixelBufferLockBaseAddress(b, .readOnly) }
        defer { for b in buffers { CVPixelBufferUnlockBaseAddress(b, .readOnly) } }

        let depth = PlaneReader(input.depth)
        let conf = PlaneReader(input.confidence)
        let seg = PlaneReader(input.segmentation)
        let pdepth = PlaneReader(input.personDepth)

        // 1. Vision hand pose on the full-resolution camera image.
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: input.image, orientation: .up, options: [:])
        try? handler.perform([request])
        let observations = request.results ?? []

        let W = input.imageSize.x, H = input.imageSize.y
        let K = input.intrinsics
        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]

        for obs in observations {
            guard let points = try? obs.recognizedPoints(.all) else { continue }
            var hand = RawHand(chirality: 0)
            switch obs.chirality {
            case .left: hand.chirality = -1
            case .right: hand.chirality = 1
            default: hand.chirality = 0
            }
            var validCount = 0
            for j in HandJoint.allCases {
                if let p = points[j.visionName], p.confidence > 0.25 {
                    hand.img[j.rawValue] = SIMD2(Float(p.location.x) * W, (1 - Float(p.location.y)) * H)
                    hand.conf[j.rawValue] = Float(p.confidence)
                    validCount += 1
                }
            }
            guard validCount >= 8 else { continue }

            // 2. LiDAR / person depth per joint.
            var d = [Float](repeating: 0, count: HandJoint.count)
            for j in 0..<HandJoint.count where hand.conf[j] > 0 {
                d[j] = sampleDepth(at: hand.img[j], imageSize: input.imageSize,
                                   depth: depth, conf: conf, seg: seg, personDepth: pdepth)
            }
            let palmSamples = HandJoint.palm.map { d[$0.rawValue] }.filter { $0 > 0.05 }
            let allSamples = d.filter { $0 > 0.05 }
            let palmDepth: Float
            if let m = median(palmSamples) { palmDepth = m }
            else if let m = median(allSamples) { palmDepth = m }
            else { palmDepth = 0.42 } // no depth at all: assume arm's length

            for j in 0..<HandJoint.count where hand.conf[j] > 0 {
                var z = d[j] > 0.05 ? d[j] : palmDepth
                z = clampf(z, palmDepth - 0.12, palmDepth + 0.05)
                let px = hand.img[j]
                let x = (px.x - cx) / fx * z
                let y = -(px.y - cy) / fy * z
                hand.world[j] = input.cameraTransform.transformPoint(SIMD3(x, y, -z))
            }
            // Joints Vision could not see: copy their nearest neighbour so the skeleton stays intact.
            for j in 0..<HandJoint.count where hand.conf[j] == 0 {
                let fallback = j == 0 ? HandJoint.middleMCP.rawValue : j - 1
                hand.world[j] = hand.world[fallback]
                hand.img[j] = hand.img[fallback]
            }
            batch.hands.append(hand)
        }

        // 3. Hand mask for the HUD (person segmentation in front of the floating UI).
        if input.wantMask {
            batch.mask = makeMask(seg: seg, personDepth: pdepth, depth: depth, maxDepth: input.maskMaxDepth)
        }
        return batch
    }

    private static func median(_ v: [Float]) -> Float? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s[s.count / 2]
    }

    private static func sampleDepth(at px: SIMD2<Float>, imageSize: SIMD2<Float>,
                                    depth: PlaneReader?, conf: PlaneReader?,
                                    seg: PlaneReader?, personDepth: PlaneReader?) -> Float {
        let u = px.x / imageSize.x, v = px.y / imageSize.y
        guard u >= 0, u < 1, v >= 0, v < 1 else { return 0 }

        // Person-segmentation depth is computed for human pixels: best for hands.
        if let seg, let pd = personDepth {
            var vals: [Float] = []
            let sx = Int(u * Float(seg.w)), sy = Int(v * Float(seg.h))
            for oy in -3...3 {
                for ox in -3...3 {
                    let x = sx + ox, y = sy + oy
                    guard x >= 0, y >= 0, x < seg.w, y < seg.h, seg.u8(x, y) > 127 else { continue }
                    let dx = min(pd.w - 1, x * pd.w / seg.w), dy = min(pd.h - 1, y * pd.h / seg.h)
                    let z = pd.f32(dx, dy)
                    if z > 0.05 && z < 3 { vals.append(z) }
                }
            }
            if vals.count >= 3 { return vals.sorted()[vals.count / 2] }
        }
        // LiDAR depth: keep confident samples, bias towards the near cluster (the hand).
        if let depth {
            var vals: [Float] = []
            let sx = Int(u * Float(depth.w)), sy = Int(v * Float(depth.h))
            for oy in -3...3 {
                for ox in -3...3 {
                    let x = sx + ox, y = sy + oy
                    guard x >= 0, y >= 0, x < depth.w, y < depth.h else { continue }
                    if let conf, conf.u8(min(conf.w - 1, x), min(conf.h - 1, y)) < 1 { continue }
                    let z = depth.f32(x, y)
                    if z > 0.05 && z < 3 { vals.append(z) }
                }
            }
            if !vals.isEmpty {
                let s = vals.sorted()
                return s[Int(Float(s.count - 1) * 0.3)]
            }
        }
        return 0
    }

    /// RGBA image where alpha = 255 on people/hands that are closer than `maxDepth`.
    private static func makeMask(seg: PlaneReader?, personDepth: PlaneReader?, depth: PlaneReader?, maxDepth: Float) -> CGImage? {
        let w: Int, h: Int
        if let seg { w = seg.w; h = seg.h }
        else if let depth { w = depth.w; h = depth.h }
        else { return nil }

        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                var on = false
                if let seg {
                    if seg.u8(x, y) > 127 {
                        on = true
                        if let pd = personDepth {
                            let z = pd.f32(min(pd.w - 1, x * pd.w / w), min(pd.h - 1, y * pd.h / h))
                            if z > maxDepth { on = false }
                        }
                    }
                } else if let depth {
                    // No people segmentation: anything very close to the phone is treated as a hand.
                    let z = depth.f32(x, y)
                    on = z > 0.05 && z < min(maxDepth, 0.6)
                }
                if on {
                    let i = (y * w + x) * 4
                    bytes[i] = 255; bytes[i + 1] = 255; bytes[i + 2] = 255; bytes[i + 3] = 255
                }
            }
        }
        let data = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: data),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Main-thread tracked hands

struct TrackedHand {
    let index: Int                 // 0 = left slot, 1 = right slot
    var visible = false
    var joints = [SIMD3<Float>](repeating: .zero, count: HandJoint.count)
    var img = [SIMD2<Float>](repeating: .zero, count: HandJoint.count)
    var isPinching = false
    var pinchPoint = SIMD3<Float>(repeating: 0)
    var pinchImg = SIMD2<Float>(repeating: 0)
    var palm = SIMD3<Float>(repeating: 0)
    var palmVelocity = SIMD3<Float>(repeating: 0)
    var isOpenPalm = false
    /// Whole-hand grab (fist / all fingers closed).
    var isGripping = false
    /// Palm orientation: x across the knuckles, y = palm normal, z along the hand.
    var palmRotation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var lastSeen: TimeInterval = 0

    func joint(_ j: HandJoint) -> SIMD3<Float> { joints[j.rawValue] }
    func image(_ j: HandJoint) -> SIMD2<Float> { img[j.rawValue] }

    /// Points that count as "the hand" for hitting things.
    var strikePoints: [SIMD3<Float>] { [palm, joint(.indexTip), joint(.middleTip), joint(.ringTip), joint(.thumbTip)] }
}

enum HandEventKind { case pinchBegan, pinchMoved, pinchEnded, gripBegan, gripMoved, gripEnded, palmSummon }

struct HandEvent {
    let hand: Int
    let kind: HandEventKind
}

final class HandTracker {
    private let queue = DispatchQueue(label: "cardboardxr.hands", qos: .userInteractive)
    private var busy = false
    private(set) var hands: [TrackedHand] = [TrackedHand(index: 0), TrackedHand(index: 1)]
    private var filters: [[OneEuro3]] = Array(repeating: Array(repeating: OneEuro3(), count: HandJoint.count), count: 2)
    private var lastBatchTime: [TimeInterval] = [0, 0]
    private var palmHold: [Float] = [0, 0]
    private var pendingEvents: [HandEvent] = []
    var onMask: ((CGImage?) -> Void)?

    var anyVisible: Bool { hands.contains { $0.visible } }

    /// Kick off hand tracking on a background queue if the previous frame is done.
    private var lastSubmit: TimeInterval = 0

    func submit(frame: ARFrame, wantMask: Bool, maskMaxDepth: Float) {
        // ~30 Hz is plenty for hands and halves the Vision load.
        guard !busy, frame.timestamp - lastSubmit > 0.03 else { return }
        busy = true
        lastSubmit = frame.timestamp
        let input = HandInput(
            image: frame.capturedImage,
            depth: frame.sceneDepth?.depthMap,
            confidence: frame.sceneDepth?.confidenceMap,
            segmentation: frame.segmentationBuffer,
            personDepth: frame.estimatedDepthData,
            intrinsics: frame.camera.intrinsics,
            imageSize: SIMD2(Float(frame.camera.imageResolution.width), Float(frame.camera.imageResolution.height)),
            cameraTransform: frame.camera.transform,
            timestamp: frame.timestamp,
            wantMask: wantMask,
            maskMaxDepth: maskMaxDepth)
        queue.async { [weak self] in
            let batch = HandWorker.process(input)
            Task { @MainActor [weak self] in self?.receive(batch) }
        }
    }

    private func receive(_ batch: HandBatch) {
        busy = false
        onMask?(batch.mask)

        // Assign raw hands to left/right slots.
        var assigned: [Int: RawHand] = [:]
        var unknown: [RawHand] = []
        for h in batch.hands {
            let slot = h.chirality < 0 ? 0 : (h.chirality > 0 ? 1 : -1)
            if slot >= 0 && assigned[slot] == nil { assigned[slot] = h } else { unknown.append(h) }
        }
        for h in unknown {
            let free = [0, 1].filter { assigned[$0] == nil }
            guard !free.isEmpty else { break }
            let best = free.min { a, b in
                simd_distance(hands[a].image(.wrist), h.img[0]) < simd_distance(hands[b].image(.wrist), h.img[0])
            }!
            assigned[best] = h
        }

        for slot in 0..<2 {
            guard let raw = assigned[slot] else { continue }
            var hand = hands[slot]
            let dt = Float(lastBatchTime[slot] > 0 ? min(0.2, batch.timestamp - lastBatchTime[slot]) : 1.0 / 30)
            lastBatchTime[slot] = batch.timestamp
            if !hand.visible { for j in 0..<HandJoint.count { filters[slot][j].reset() } }

            for j in 0..<HandJoint.count {
                hand.joints[j] = filters[slot][j].filter(raw.world[j], dt: max(dt, 1.0 / 120))
                hand.img[j] = raw.img[j]
            }
            let newPalm = HandJoint.palm.reduce(SIMD3<Float>(repeating: 0)) { $0 + hand.joint($1) } / Float(HandJoint.palm.count)
            hand.palmVelocity = hand.visible ? (newPalm - hand.palm) / max(dt, 1.0 / 120) : .zero
            hand.palm = newPalm
            hand.visible = true
            hand.lastSeen = batch.timestamp

            // Pinch: 3D LiDAR distance + 2D distance normalised by hand size, with hysteresis.
            let size2D = max(20, simd_distance(hand.image(.wrist), hand.image(.middleMCP)))
            let n2D = simd_distance(hand.image(.thumbTip), hand.image(.indexTip)) / size2D
            let d3 = simd_distance(hand.joint(.thumbTip), hand.joint(.indexTip))
            let wasPinching = hand.isPinching
            if !wasPinching && n2D < 0.22 && d3 < 0.05 { hand.isPinching = true }
            else if wasPinching && (n2D > 0.34 || d3 > 0.075) { hand.isPinching = false }
            hand.pinchPoint = (hand.joint(.thumbTip) + hand.joint(.indexTip)) / 2
            hand.pinchImg = (hand.image(.thumbTip) + hand.image(.indexTip)) / 2
            if hand.isPinching && !wasPinching { pendingEvents.append(HandEvent(hand: slot, kind: .pinchBegan)) }
            if !hand.isPinching && wasPinching { pendingEvents.append(HandEvent(hand: slot, kind: .pinchEnded)) }

            // Open palm (all fingers extended) held still for a second summons the settings.
            let w = hand.image(.wrist)
            let fingers: [(HandJoint, HandJoint)] = [(.indexTip, .indexMCP), (.middleTip, .middleMCP), (.ringTip, .ringMCP), (.littleTip, .littleMCP)]
            let extended = fingers.allSatisfy { simd_distance(hand.image($0.0), w) > 1.65 * simd_distance(hand.image($0.1), w) }
            let thumbOut = simd_distance(hand.image(.thumbTip), hand.image(.indexMCP)) > 0.55 * size2D
            hand.isOpenPalm = extended && thumbOut && !hand.isPinching
            if hand.isOpenPalm && simd_length(hand.palmVelocity) < 0.2 {
                palmHold[slot] += dt
                if palmHold[slot] > 1.1 {
                    palmHold[slot] = -2.0 // cooldown
                    pendingEvents.append(HandEvent(hand: slot, kind: .palmSummon))
                }
            } else if palmHold[slot] > 0 {
                palmHold[slot] = 0
            } else {
                palmHold[slot] = min(0, palmHold[slot] + dt)
            }
            // Palm frame (for holding things and the palm collider).
            let acrossRaw = hand.joint(.indexMCP) - hand.joint(.littleMCP)
            let alongRaw = hand.joint(.middleMCP) - hand.joint(.wrist)
            if simd_length(acrossRaw) > 1e-3 && simd_length(alongRaw) > 1e-3 {
                let along = simd_normalize(alongRaw)
                let normal = simd_normalize(simd_cross(simd_normalize(acrossRaw), along))
                let x = simd_normalize(simd_cross(along, normal))
                let m = simd_float3x3(x, normal, simd_cross(x, normal))
                let q = simd_quatf(m)
                if q.vector.x.isFinite && q.vector.y.isFinite && q.vector.z.isFinite && q.vector.w.isFinite {
                hand.palmRotation = hand.visible ? simd_slerp(hand.palmRotation, q, 0.6) : q
                }
            }

            // Grip: most fingertips folded back towards the wrist (image-space ratios are robust).
            let curl: [Float] = [(HandJoint.indexTip, HandJoint.indexMCP), (.middleTip, .middleMCP), (.ringTip, .ringMCP), (.littleTip, .littleMCP)].map {
                simd_distance(hand.image($0.0), w) / max(1, simd_distance(hand.image($0.1), w))
            }
            let wasGripping = hand.isGripping
            if !wasGripping {
                if curl.filter({ $0 < 1.3 }).count >= 3 && curl[1] < 1.35 { hand.isGripping = true }
            } else if curl.filter({ $0 < 1.5 }).count <= 1 {
                hand.isGripping = false
            }
            if hand.isGripping && !wasGripping { pendingEvents.append(HandEvent(hand: slot, kind: .gripBegan)) }
            if !hand.isGripping && wasGripping { pendingEvents.append(HandEvent(hand: slot, kind: .gripEnded)) }
            hands[slot] = hand
        }
    }

    /// Called every render frame: handles timeouts and emits pinchMoved for pinching hands.
    func update(now: TimeInterval) -> [HandEvent] {
        var events = pendingEvents
        pendingEvents.removeAll()
        for slot in 0..<2 where hands[slot].visible {
            if now - hands[slot].lastSeen > 0.3 {
                if hands[slot].isPinching { events.append(HandEvent(hand: slot, kind: .pinchEnded)) }
                if hands[slot].isGripping { events.append(HandEvent(hand: slot, kind: .gripEnded)) }
                hands[slot].visible = false
                hands[slot].isPinching = false
                hands[slot].isGripping = false
                hands[slot].isOpenPalm = false
            } else {
                if hands[slot].isPinching { events.append(HandEvent(hand: slot, kind: .pinchMoved)) }
                if hands[slot].isGripping { events.append(HandEvent(hand: slot, kind: .gripMoved)) }
            }
        }
        return events
    }

    /// Right hand preferred for pointing.
    var primaryIndex: Int? {
        if hands[1].visible { return 1 }
        if hands[0].visible { return 0 }
        return nil
    }
}
