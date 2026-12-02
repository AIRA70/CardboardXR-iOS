import SwiftUI
import UIKit
import ARKit
import SceneKit
import CoreMotion
import Combine
import Metal

/// Per-frame layout produced by the renderer and used for input mapping.
struct FrameLayout {
    var stereo = false
    var eyeTan = SIMD2<Float>(0.6, 0.3)   // half-extent tangents of each eye view
    var viewSize = CGSize(width: 1, height: 1) // points
}

/// Owns the AR session, the SceneKit world, hand tracking, input routing and the demos.
final class XRCore: ObservableObject {
    // MARK: Published UI state
    @Published var settings: XRSettings = .load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            settingsChanged(from: oldValue)
        }
    }
    @Published private(set) var currentDemo: DemoID = .lobby
    @Published var showSettings = false
    enum RoomState: Equatable { case scanning, building, ready }
    @Published private(set) var roomBuildProgress: Float = 0
    /// Starts by scanning the room; "OK" locks the scanned mesh in as the room's physics skeleton.
    @Published private(set) var roomState: RoomState = .scanning
    @Published var hint: String?
    /// On-screen keyboard bar (web address / typing into a page).
    @Published var textEntry: TextEntry?
    @Published private(set) var status = CoreStatus()

    let pointer = PointerModel()
    let hover = HoverModel()
    let mask = HandMaskModel()
    let registry = HUDRegistry()

    // MARK: AR / scene
    let device: MTLDevice = MTLCreateSystemDefaultDevice()!
    let session = ARSession()
    let scene = SCNScene()
    let contentRoot = SCNNode()
    let headNode = SCNNode()
    let eyeL = SCNNode()
    let eyeR = SCNNode()
    let eyeMono = SCNNode()
    let ambientLight = SCNNode()
    let sunLight = SCNNode()
    let roomMesh = RoomMesh()
    let planeColliders = PlaneColliders()
    let physicsHand = PhysicsHand()
    let handVisuals = HandVisuals()
    let hands = HandTracker()
    let lights = LightFinder()
    let reader = SceneReader()
    private let gyro = GyroHistory()
    private var smoother = PoseSmoother()

    private(set) var headTransform = matrix_identity_float4x4
    private(set) var cameraTransform = matrix_identity_float4x4
    private(set) var intrinsics = matrix_identity_float3x3
    private(set) var imageSize = SIMD2<Float>(1920, 1440)
    private(set) var layout = FrameLayout()
    private(set) var floorY: Float?
    private(set) var time: TimeInterval = 0
    private var lockedPosition: SIMD3<Float>?
    private var started = false
    private var frameIndex = 0
    private var fpsCount = 0
    private var fpsStamp: CFTimeInterval = 0
    private var safetyFade: Float = 0
    private var trackingFade: Float = 0
    private var uiPinch: [Bool] = [false, false]
    private var dwellStart: TimeInterval = 0
    private var dwellFired = false
    private var touchActive = false
    private var touchStart = CGPoint.zero
    private var touchTravelled: CGFloat = 0
    private var touchOnPanel = false
    private var lastHandSeen: TimeInterval = 0
    private var originalBrightness: CGFloat?
    private var hintToken = 0
    private(set) var trackingState: ARCamera.TrackingState = .notAvailable
    var settingsTab = 0
    private var meshAnchorCount = 0
    var renderScale: Float = 1

    // MARK: Demos
    lazy var ui = WorldUIController(core: self)
    lazy var grab = GrabSystem(core: self)
    lazy var lobby = LobbyDemo(core: self)
    lazy var cubes = CubeSandboxDemo(core: self)
    lazy var paint = PaintDemo(core: self)
    lazy var portal = PortalDemo(core: self)
    lazy var video = VideoDemo(core: self)
    lazy var blaster = RepulsorDemo(core: self)

    func demo(_ id: DemoID) -> DemoBase {
        switch id {
        case .lobby: return lobby
        case .cubes: return cubes
        case .paint: return paint
        case .portal: return portal
        case .video: return video
        case .blaster: return blaster
        }
    }

    var activeDemo: DemoBase { demo(currentDemo) }

    // MARK: Setup

    init() {
        scene.background.contents = UIColor.clear
        scene.physicsWorld.gravity = SCNVector3(0, -9.8, 0)
        scene.physicsWorld.timeStep = 1.0 / 120.0
        scene.rootNode.addChildNode(contentRoot)
        scene.rootNode.addChildNode(roomMesh.root)
        scene.rootNode.addChildNode(planeColliders.root)
        scene.rootNode.addChildNode(physicsHand.root)
        scene.physicsWorld.contactDelegate = physicsHand
        scene.rootNode.addChildNode(handVisuals.root)
        scene.rootNode.addChildNode(lights.markers)
        scene.rootNode.addChildNode(reader.overlay)
        scene.rootNode.addChildNode(lights.lightsRoot)
        scene.rootNode.addChildNode(headNode)
        for n in [eyeL, eyeR, eyeMono] {
            let c = SCNCamera()
            c.zNear = 0.01
            c.zFar = 200
            c.projectionDirection = .horizontal
            c.fieldOfView = 60
            n.camera = c
            headNode.addChildNode(n)
        }

        let amb = SCNLight()
        amb.type = .ambient
        amb.intensity = 500
        ambientLight.light = amb
        scene.rootNode.addChildNode(ambientLight)

        let sun = SCNLight()
        sun.type = .directional
        sun.intensity = 900
        sun.castsShadow = false
        sun.shadowMode = .forward
        sun.shadowColor = UIColor(white: 0, alpha: 0.45)
        sun.shadowRadius = 6
        sun.shadowSampleCount = 8
        sun.shadowMapSize = CGSize(width: 2048, height: 2048)
        sun.automaticallyAdjustsShadowProjection = true
        sun.maximumShadowDistance = 6
        sunLight.light = sun
        sunLight.simdEulerAngles = SIMD3<Float>(-1.1, 0.5, 0)
        scene.rootNode.addChildNode(sunLight)

        hands.onMask = { [weak self] img in
            guard let self else { return }
            self.mask.image = self.mask.enabled ? img : nil
        }
        updateCameraMasks()
    }

    func start() {
        guard !started else { return }
        started = true
        runSession(reset: true)
        gyro.start()
        scene.rootNode.addChildNode(ui.root)
        let d = activeDemo
        contentRoot.addChildNode(d.root)
        d.enter()
        applyBrightness()
    }

    func runSession(reset: Bool) {
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        config.isAutoFocusEnabled = true
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        var semantics: ARConfiguration.FrameSemantics = []
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { semantics.insert(.sceneDepth) }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) { semantics.insert(.smoothedSceneDepth) }
        // No people segmentation: masking is off, and the phone skips that neural network every frame
        // (hands get their depth from LiDAR instead).
        config.frameSemantics = semantics
        // 60 fps, full-resolution 4:3 camera (sharpest passthrough that still tracks at 60 Hz).
        if let fmt = ARWorldTrackingConfiguration.supportedVideoFormats
            .filter({ abs($0.imageResolution.width / $0.imageResolution.height - 4.0 / 3.0) < 0.01 })
            .filter({ $0.imageResolution.width <= 2000 })
            .max(by: { ($0.framesPerSecond, $0.imageResolution.width) < ($1.framesPerSecond, $1.imageResolution.width) }) {
            config.videoFormat = fmt
        }
        status.lidar = semantics.contains(.sceneDepth)
        status.personSegmentation = semantics.contains(.personSegmentationWithDepth)
        session.run(config, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
        smoother.reset()
    }

    // MARK: Demo switching

    func open(_ id: DemoID) {
        guard id != currentDemo else { return }
        let old = activeDemo
        grab.releaseAll()
        old.exit()
        old.root.removeFromParentNode()
        currentDemo = id
        showSettings = false
        hover.hoveredID = nil
        let d = activeDemo
        contentRoot.addChildNode(d.root)
        d.enter()
        updateCameraMasks()
        ui.place()
        if id != .lobby { showHint(id.details, seconds: 6) }
    }

    func showHint(_ text: String, seconds: Double = 4) {
        hintToken += 1
        let token = hintToken
        hint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.hintToken == token else { return }
            self.hint = nil
        }
    }

    func recenter() {
        if !settings.sixDof { lockedPosition = cameraTransform.translation }
        activeDemo.recenter()
        ui.place()
        showHint("Recentered", seconds: 1.2)
    }

    func toggleMode() {
        settings.mode = settings.mode == .handheld ? .cardboard : .handheld
    }

    private func settingsChanged(from old: XRSettings) {
        if old.mode != settings.mode {
            registry.removeAll()
            hover.hoveredID = nil
            applyBrightness()
            ui.place()
            if settings.mode == .cardboard { showHint("Put the phone in your viewer. Look at a button and pinch, tap the screen, or hold your gaze to select.", seconds: 6) }
        }
        if old.maxBrightness != settings.maxBrightness { applyBrightness() }
        if old.handOcclusion != settings.handOcclusion { mask.enabled = settings.handOcclusion; if !mask.enabled { mask.image = nil } }
    }

    private func applyBrightness() {
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen else { return }
        if settings.mode == .cardboard && settings.maxBrightness {
            if originalBrightness == nil { originalBrightness = screen.brightness }
            screen.brightness = 1.0
        } else if let b = originalBrightness {
            screen.brightness = b
            originalBrightness = nil
        }
    }

    /// Which categories each eye renders (stereo video halves, room mesh shadows/occlusion).
    func updateCameraMasks() {
        let meshBit = activeDemo.usesRoomMesh ? Category.roomMesh : 0
        eyeL.camera?.categoryBitMask = Category.base | Category.leftEye | meshBit
        eyeR.camera?.categoryBitMask = Category.base | Category.rightEye | meshBit
        eyeMono.camera?.categoryBitMask = Category.base | Category.leftEye | meshBit
    }

    // MARK: Frame tick (called by the renderer every display frame, on the main thread)

    func tick(frame: ARFrame, now: TimeInterval, dt: Float, layout: FrameLayout) {
        self.layout = layout
        time = frame.timestamp
        frameIndex += 1
        cameraTransform = frame.camera.transform
        intrinsics = frame.camera.intrinsics
        imageSize = SIMD2(Float(frame.camera.imageResolution.width), Float(frame.camera.imageResolution.height))

        // Head pose: ARKit VIO (LiDAR-assisted) + gyro prediction for display latency.
        var head = cameraTransform
        if !settings.sixDof {
            if lockedPosition == nil { lockedPosition = head.translation }
            head.columns.3 = SIMD4<Float>(lockedPosition!, 1)
        } else {
            lockedPosition = nil
        }
        // 120 Hz: advance the 60 Hz camera pose with integrated gyro up to when this frame is shown.
        if settings.predictMotion {
            let showTime = now + 0.008
            let dq = gyro.rotation(from: frame.timestamp, to: min(showTime, frame.timestamp + 0.06))
            head = head * simd_float4x4(dq)
        }
        head = smoother.filter(head, dt: dt)
        headTransform = head
        headNode.simdTransform = head
        let half = settings.ipd / 2
        eyeL.simdPosition = SIMD3<Float>(-half, 0, settings.eyeDepth)
        eyeR.simdPosition = SIMD3<Float>(half, 0, settings.eyeDepth)
        eyeMono.simdPosition = .zero

        // Hands
        // The on-screen UI is never masked (only the 3D panels are, by the compositor), so no 2D mask.
        hands.submit(frame: frame, wantMask: false, maskMaxDepth: 1.0)
        let events = hands.update(now: frame.timestamp)
        handVisuals.update(hands: hands.hands, show: settings.showJoints, cameraPosition: head.translation)
        physicsHand.enabled = activeDemo.usesPhysicsHands
        physicsHand.showVisuals = settings.showJoints
        physicsHand.update(hands: hands.hands, holding: grab.holding, cameraPosition: cameraTransform.translation, dt: dt)
        grab.update(dt: dt)
        if hands.anyVisible { lastHandSeen = frame.timestamp }

        trackingState = frame.camera.trackingState
        updatePointer(now: frame.timestamp)
        route(events)
        ui.tick(now: frame.timestamp)

        // Room understanding
        if frameIndex % 12 == 0 { updateAnchors(frame) }
        if roomState == .scanning { lights.observe(frame: frame, floorY: floorY) }
        reader.submit(frame: frame, cameraTransform: frame.camera.transform)
        reader.tick(now: frame.timestamp, head: headTransform)
        Synth.shared.setListener(headTransform)
        updateLighting(frame)
        if frameIndex % 3 == 0 { updateSafety(frame) }
        updateMeshAppearance()

        stepRoomBuild()
        activeDemo.update(dt: dt)

        // Stats
        fpsCount += 1
        if now - fpsStamp > 0.5 {
            var s = status
            s.fps = Int(Double(fpsCount) / max(0.001, now - fpsStamp) + 0.5)
            fpsCount = 0
            fpsStamp = now
            s.thermal = ["Nominal", "Fair", "Serious", "Critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)]
            s.tracking = trackingText(frame.camera.trackingState)
            s.meshAnchors = meshAnchorCount
            s.planes = frame.anchors.filter { ($0 as? ARPlaneAnchor)?.alignment == .horizontal }.count
            s.handsVisible = frame.timestamp - lastHandSeen < 1.5
            s.renderScale = renderScale
            if s != status { status = s }
        }
    }

    private func trackingText(_ t: ARCamera.TrackingState) -> String {
        switch t {
        case .normal: return "Tracking"
        case .notAvailable: return "Not available"
        case .limited(let r):
            switch r {
            case .initializing: return "Initializing"
            case .excessiveMotion: return "Slow down"
            case .insufficientFeatures: return "Low detail"
            case .relocalizing: return "Relocalizing"
            @unknown default: return "Limited"
            }
        }
    }

    // MARK: Pointer, hover and dwell

    /// Gaze point inside the primary stereo HUD canvas (in canvas coordinates).
    /// Camera-image pixel -> HUD point in phone AR mode.
    func imageToScreen(_ px: SIMD2<Float>) -> CGPoint {
        let K = intrinsics
        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
        let tx = (px.x - cx) / fx, ty = (px.y - cy) / fy
        let u = (tx / layout.eyeTan.x + 1) / 2
        let v = (ty / layout.eyeTan.y + 1) / 2
        return CGPoint(x: CGFloat(u) * layout.viewSize.width, y: CGFloat(v) * layout.viewSize.height)
    }

    /// Where the camera image sits in HUD points (phone AR mode), for the hand mask.
    var monoImageRect: CGRect {
        let K = intrinsics
        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
        let W = layout.viewSize.width, H = layout.viewSize.height
        let tanX = CGFloat(layout.eyeTan.x), tanY = CGFloat(layout.eyeTan.y)
        let left = W * (CGFloat(-cx / fx) / tanX + 1) / 2
        let top = H * (CGFloat(-cy / fy) / tanY + 1) / 2
        let width = W * CGFloat(imageSize.x / fx) / (2 * tanX)
        let height = H * CGFloat(imageSize.y / fy) / (2 * tanY)
        return CGRect(x: left, y: top, width: width, height: height)
    }

    private func updatePointer(now: TimeInterval) {
        var p: CGPoint?
        var pressed = false
        if settings.mode == .handheld {
            if let i = hands.primaryIndex {
                let h = hands.hands[i]
                p = imageToScreen(h.isPinching ? h.pinchImg : h.image(.indexTip))
                pressed = h.isPinching
            }
        }
        pointer.set(p, pressed: pressed)

        let hit = p.flatMap { registry.hit($0) }
        if hit != hover.hoveredID {
            hover.hoveredID = hit
            hover.dwell = 0
            dwellStart = now
            dwellFired = false
        } else if let id = hit, settings.mode == .cardboard, settings.dwellSelect, !dwellFired {
            let progress = min(1, (now - dwellStart) / 1.3)
            if progress >= 1 {
                dwellFired = true
                hover.dwell = 0
                fireUI(id)
            } else if abs(progress - hover.dwell) > 0.04 {
                hover.dwell = progress
            }
        }
    }

    private func fireUI(_ id: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        registry.fire(id)
    }

    private func route(_ events: [HandEvent]) {
        for e in events {
            let hand = hands.hands[e.hand]
            switch e.kind {
            case .pinchBegan:
                if settings.mode == .handheld, e.hand == hands.primaryIndex, let id = hover.hoveredID {
                    uiPinch[e.hand] = true
                    fireUI(id)
                } else if ui.handlePinchBegan(hand) {
                    uiPinch[e.hand] = true
                } else {
                    uiPinch[e.hand] = false
                    activeDemo.pinchBegan(hand)
                }
            case .pinchMoved:
                if uiPinch[e.hand] { ui.handlePinchMoved(hand) } else { activeDemo.pinchMoved(hand) }
            case .pinchEnded:
                ui.handlePinchEnded(hand)
                if !uiPinch[e.hand] { activeDemo.pinchEnded(hand) }
                uiPinch[e.hand] = false
            case .palmSummon:
                if activeDemo.allowsPalmSummon { ui.summon() }
            }
        }
    }

    // MARK: Touch (screen tap = Cardboard button in VR mode)

    func touchChanged(_ p: CGPoint) {
        if !touchActive {
            touchActive = true
            touchStart = p
            touchTravelled = 0
            touchOnPanel = false
            if settings.mode == .handheld {
                let r = screenRay(p)
                touchOnPanel = ui.touchBegan(origin: r.0, direction: r.1)
                if !touchOnPanel { activeDemo.touchBegan(origin: r.0, direction: r.1) }
            }
            return
        }
        touchTravelled = max(touchTravelled, hypot(p.x - touchStart.x, p.y - touchStart.y))
        if settings.mode == .handheld {
            let r = screenRay(p)
            if touchOnPanel { ui.touchMoved(origin: r.0, direction: r.1) }
            else { activeDemo.touchMoved(origin: r.0, direction: r.1) }
        }
    }

    func touchEnded(_ p: CGPoint) {
        guard touchActive else { return }
        touchActive = false
        let isTap = touchTravelled < 14
        if settings.mode == .handheld {
            let r = screenRay(p)
            if touchOnPanel {
                ui.touchEnded(origin: r.0, direction: r.1, isTap: isTap)
            } else {
                activeDemo.touchEnded(origin: r.0, direction: r.1)
                if isTap { activeDemo.trigger(origin: r.0, direction: r.1) }
            }
        } else if isTap {
            let g = gazeRay
            if !ui.handleTap(origin: g.0, direction: g.1) {
                activeDemo.trigger(origin: g.0, direction: g.1)
            }
        }
    }

    // MARK: Rays & raycasts

    var headPosition: SIMD3<Float> { headTransform.translation }
    var gazeRay: (SIMD3<Float>, SIMD3<Float>) { (headTransform.translation, simd_normalize(headTransform.forward)) }

    func screenRay(_ p: CGPoint) -> (SIMD3<Float>, SIMD3<Float>) {
        let u = Float(p.x / max(1, layout.viewSize.width)), v = Float(p.y / max(1, layout.viewSize.height))
        let tx = (2 * u - 1) * layout.eyeTan.x
        let ty = (1 - 2 * v) * layout.eyeTan.y
        let dir = simd_normalize(headTransform.transformDirection(SIMD3<Float>(tx, ty, -1)))
        return (headTransform.translation, dir)
    }

    /// Ray from an estimated shoulder through the palm, for far pointing with a hand.
    func handRay(_ h: TrackedHand) -> (SIMD3<Float>, SIMD3<Float>) {
        let side: Float = h.index == 1 ? 1 : -1
        let right = simd_normalize(SIMD3<Float>(headTransform.right.x, 0, headTransform.right.z))
        let shoulder = headTransform.translation + SIMD3<Float>(0, -0.18, 0) + right * (0.17 * side)
        let target = (h.palm + h.joint(.indexMCP)) / 2
        return (target, simd_normalize(target - shoulder))
    }

    /// LiDAR-backed raycast against real surfaces.
    func raycastReal(origin: SIMD3<Float>, direction: SIMD3<Float>,
                     alignment: ARRaycastQuery.TargetAlignment = .any) -> (position: SIMD3<Float>, normal: SIMD3<Float>)? {
        let q = ARRaycastQuery(origin: origin, direction: direction, allowing: .estimatedPlane, alignment: alignment)
        if let r = session.raycast(q).first {
            return (r.worldTransform.translation, simd_normalize(r.worldTransform.up))
        }
        if let fy = floorY, direction.y < -0.05, alignment != .vertical {
            let t = (fy - origin.y) / direction.y
            if t > 0 && t < 10 { return (origin + direction * t, SIMD3<Float>(0, 1, 0)) }
        }
        return nil
    }

    /// Nearest virtual node under `rootNode` hit by a ray, filtered by a predicate on the node.
    func hitVirtual(origin: SIMD3<Float>, direction: SIMD3<Float>, under root: SCNNode, maxDistance: Float = 10,
                    where accept: (SCNNode) -> Bool) -> (SCNNode, SIMD3<Float>)? {
        let to = origin + direction * maxDistance
        let results = root.hitTestWithSegment(from: SCNVector3(root.simdConvertPosition(origin, from: nil)),
                                              to: SCNVector3(root.simdConvertPosition(to, from: nil)),
                                              options: [SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue])
        var best: (SCNNode, SIMD3<Float>, Float)?
        for r in results {
            var n: SCNNode? = r.node
            while let cur = n, !accept(cur) { n = cur.parent }
            guard let node = n else { continue }
            let wp = r.simdWorldCoordinates
            let d = simd_distance(wp, origin)
            if best == nil || d < best!.2 { best = (node, wp, d) }
        }
        return best.map { ($0.0, $0.1) }
    }

    // MARK: Room understanding

    private func updateAnchors(_ frame: ARFrame) {
        let meshes = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        meshAnchorCount = meshes.count
        // While scanning, the LiDAR mesh is built live so you can see coverage; after OK it's frozen.
        if roomState == .scanning { roomMesh.update(anchors: meshes, maxRebuilds: 3) }
        let allPlanes = frame.anchors.compactMap { $0 as? ARPlaneAnchor }
        planeColliders.update(planes: allPlanes)
        let planes = allPlanes.filter { $0.alignment == .horizontal }
        let headY = headTransform.translation.y
        let floors = planes.filter { p in
            if case .floor = p.classification { return true }
            return false
        }
        let candidates = floors.isEmpty ? planes.filter { $0.transform.translation.y < headY - 0.7 } : floors
        if let lowest = candidates.map({ $0.transform.translation.y }).min() {
            floorY = lowest
        }
    }

    private func updateMeshAppearance() {
        let scanningView = roomState == .scanning && currentDemo == .lobby
        roomMesh.setAppearance(settings.showMesh || scanningView ? .debug : (settings.realShadows ? .shadows : .invisible))
        let shadows = settings.realShadows && activeDemo.usesRoomMesh && roomState == .ready
        // Shadows land on the scanned room mesh; detected surfaces only catch them if there is no mesh.
        planeColliders.shadows = shadows && roomMesh.count == 0
        // Real light sources found during the scan cast the shadows; otherwise light from above.
        let sunShadows = shadows && lights.placed.isEmpty
        if sunLight.light?.castsShadow != sunShadows { sunLight.light?.castsShadow = sunShadows }
        lights.setShadows(shadows)
        lights.markers.isHidden = roomState != .scanning
    }

    private func updateLighting(_ frame: ARFrame) {
        guard let est = frame.lightEstimate else { return }
        let k = CGFloat(est.ambientIntensity / 1000)
        ambientLight.light?.intensity = 420 * k
        ambientLight.light?.temperature = est.ambientColorTemperature
        sunLight.light?.intensity = (lights.placed.isEmpty ? 850 : 300) * k
        sunLight.light?.temperature = est.ambientColorTemperature
        lights.setIntensity(scale: k, temperature: est.ambientColorTemperature)
        sunLight.simdPosition = headTransform.translation
    }

    /// LiDAR safety: if an obstacle is very close while the view is not see-through, fade passthrough in.
    /// Typical distance of the room and of your hand, for the per-eye passthrough layers.
    private(set) var roomDepth: Float = 1.5
    private(set) var handDepth: Float = 0

    /// One pass over the LiDAR + people-depth maps: room/hand distances and the safety fade.
    private func updateSafety(_ frame: ARFrame) {
        var target: Float = 0
        var room: [Float] = []
        var hand: [Float] = []
        var close = 0, total = 0
        if let depth = frame.sceneDepth?.depthMap {
            let seg = frame.segmentationBuffer
            let pdep = frame.estimatedDepthData
            let bufs = [depth, seg, pdep].compactMap { $0 }
            bufs.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
            defer { bufs.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) } }
            if let base = CVPixelBufferGetBaseAddress(depth) {
                let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
                let bpr = CVPixelBufferGetBytesPerRow(depth)
                let sbase = seg.flatMap { CVPixelBufferGetBaseAddress($0) }
                let sw = seg.map { CVPixelBufferGetWidth($0) } ?? 1
                let sh = seg.map { CVPixelBufferGetHeight($0) } ?? 1
                let sbpr = seg.map { CVPixelBufferGetBytesPerRow($0) } ?? 1
                let pbase = pdep.flatMap { CVPixelBufferGetBaseAddress($0) }
                let pw = pdep.map { CVPixelBufferGetWidth($0) } ?? 1
                let ph = pdep.map { CVPixelBufferGetHeight($0) } ?? 1
                let pbpr = pdep.map { CVPixelBufferGetBytesPerRow($0) } ?? 1
                for y in stride(from: 4, to: h - 4, by: 6) {
                    for x in stride(from: 4, to: w - 4, by: 6) {
                        let central = x > w / 5 && x < w * 4 / 5 && y > h / 5 && y < h * 4 / 5
                        if let sbase {
                            let sx = x * sw / w, sy = y * sh / h
                            if sbase.load(fromByteOffset: sy * sbpr + sx, as: UInt8.self) > 127 {
                                if let pbase {
                                    let px = min(pw - 1, x * pw / w), py = min(ph - 1, y * ph / h)
                                    let z = pbase.load(fromByteOffset: py * pbpr + px * 4, as: Float32.self)
                                    if z > 0.08 && z < 2.5 { hand.append(z) }
                                }
                                continue
                            }
                        }
                        let z = base.load(fromByteOffset: y * bpr + x * 4, as: Float32.self)
                        guard z > 0.05 else { continue }
                        room.append(z)
                        if central {
                            total += 1
                            if z < 0.55 { close += 1 }
                        }
                    }
                }
            }
        }
        if !room.isEmpty {
            room.sort()
            roomDepth += (room[room.count / 2] - roomDepth) * 0.15
        }
        // Hand layer depth: the nearest tracked hand's palm, in camera space.
        hand.removeAll()
        let toCam = frame.camera.transform.inverse
        for h in hands.hands where h.visible {
            let c = toCam * SIMD4<Float>(h.palm, 1)
            if -c.z > 0.08 && -c.z < 1.2 { hand.append(-c.z) }
        }
        if let m = hand.min() {
            handDepth = handDepth == 0 ? m : handDepth + (m - handDepth) * 0.6
        } else {
            handDepth = 0
        }
        if settings.safetyPassthrough, activeDemo.passthroughOpacity < 0.9, total > 0, Float(close) / Float(total) > 0.18 { target = 0.85 }
        safetyFade += (target - safetyFade) * 0.25
        let limited: Bool
        if case .normal = frame.camera.trackingState { limited = false } else { limited = true }
        let tTarget: Float = (limited && activeDemo.passthroughOpacity < 0.9) ? 0.7 : 0
        trackingFade += (tTarget - trackingFade) * 0.2
    }

    // MARK: Room scan

    func confirmRoom() {
        guard roomState == .scanning else { return }
        let meshes = session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        roomMesh.beginFreeze(anchors: meshes)
        roomBuildProgress = 0
        roomState = .building
    }

    private func stepRoomBuild() {
        guard roomState == .building else { return }
        let p = roomMesh.stepFreeze()
        if abs(p - roomBuildProgress) > 0.04 || p >= 1 { roomBuildProgress = p }
        if p >= 1 {
            roomState = .ready
            Synth.shared.play("start", volume: 0.6)
            var center = headPosition
            if let b = roomMesh.bounds { center = (b.min + b.max) / 2 }
            center.y = floorY ?? roomMesh.bounds?.min.y ?? (headPosition.y - 1.4)
            let n = lights.placeLights(roomCenter: center, shadows: settings.realShadows)
            let lightText = n == 0 ? "No bright lights found, using light from above." : (n == 1 ? "1 light source placed." : "\(n) light sources placed.")
            showHint(roomMesh.count == 0 ? "No LiDAR mesh: using detected surfaces only. " + lightText : "Room locked in. " + lightText, seconds: 4)
        }
    }

    func rescanRoom() {
        roomMesh.clear()
        lights.reset()
        lights.markers.isHidden = false
        roomState = .scanning
        showSettings = false
        if currentDemo != .lobby { open(.lobby) } else { ui.place() }
    }

    /// A random spot on a real surface in the scanned room (for dropping things in), else in front of you.
    func randomSpawnPoint(maxDistance: Float = 1.5) -> SIMD3<Float> {
        let head = headPosition
        let planes = (session.currentFrame?.anchors ?? []).compactMap { $0 as? ARPlaneAnchor }.filter {
            $0.alignment == .horizontal && $0.planeExtent.width * $0.planeExtent.height > 0.08
                && simd_distance($0.transform.translation, head) < 4 && $0.transform.translation.y < head.y - 0.2
        }
        // Try a few random spots on real surfaces that are within reach.
        for _ in 0..<30 where !planes.isEmpty {
            let p = planes.randomElement()!
            let e = p.planeExtent
            var local = SIMD3<Float>(Float.random(in: -0.45...0.45) * e.width, 0, Float.random(in: -0.45...0.45) * e.height)
            local = simd_quatf(angle: e.rotationOnYAxis, axis: SIMD3<Float>(0, 1, 0)).act(local) + p.center
            let w = p.transform.transformPoint(local)
            let flat = SIMD2<Float>(w.x - head.x, w.z - head.z)
            if simd_length(flat) < maxDistance && simd_length(flat) > 0.25 { return w + SIMD3<Float>(0, 0.35, 0) }
        }
        if !planes.isEmpty && maxDistance > 3 {
            let areas = planes.map { $0.planeExtent.width * $0.planeExtent.height }
            var pick = Float.random(in: 0..<areas.reduce(0, +))
            var chosen = planes[0]
            for (p, a) in zip(planes, areas) {
                if pick < a { chosen = p; break }
                pick -= a
            }
            let e = chosen.planeExtent
            var local = SIMD3<Float>(Float.random(in: -0.4...0.4) * e.width, 0, Float.random(in: -0.4...0.4) * e.height)
            let r = simd_quatf(angle: e.rotationOnYAxis, axis: SIMD3<Float>(0, 1, 0))
            local = r.act(local) + chosen.center
            return chosen.transform.transformPoint(local) + SIMD3<Float>(0, 0.45, 0)
        }
        let f = flatForward(headTransform.forward)
        return head + f * Float.random(in: 0.5...0.9) + SIMD3<Float>(Float.random(in: -0.2...0.2), -0.1, 0)
    }

    // MARK: Floating panel content

    /// A new floating web browser in front of you.
    func addBrowser(_ url: String = "https://www.google.com/") {
        guard let u = URL(string: url) else { return }
        let b = BrowserWindow(core: self, url: u)
        ui.open(b.window)
    }

    /// A new floating countdown timer in front of you.
    func addTimer() {
        let t = TimerWidget(ui: ui)
        ui.open(t.window)
    }

    func panelRows() -> [UIRow] {
        var rows: [UIRow] = []
        if settings.mode == .cardboard {
            var nav: UIRow = []
            if currentDemo != .lobby { nav.append(.button("nav.home", symbol: "chevron.left") { [weak self] in self?.open(.lobby) }) }
            nav.append(.label("nav.title", currentDemo.title, size: 17, bold: true))
            nav.append(.button("nav.recenter", symbol: "scope") { [weak self] in self?.recenter() })
            nav.append(.button("nav.timer", symbol: "timer") { [weak self] in self?.addTimer() })
            nav.append(.button("nav.web", symbol: "safari") { [weak self] in self?.addBrowser() })
            nav.append(.button("nav.mode", "Phone AR", symbol: "iphone") { [weak self] in self?.toggleMode() })
            nav.append(.button("nav.settings", symbol: "gearshape.fill", selected: showSettings) { [weak self] in self?.showSettings.toggle() })
            nav.append(.button("nav.hide", symbol: "eye.slash") { [weak self] in self?.ui.hidden = true })
            rows.append(nav)
            if let hint { rows.append([.label("hint", hint, size: 13, width: 480)]) }
        }
        rows += showSettings ? settingsRows() : activeDemo.panelRows()
        return rows
    }

    private func toggle(_ id: String, _ title: String, _ symbol: String, _ on: Bool, _ flip: @escaping (inout XRSettings) -> Void) -> UIItem {
        .button(id, title, symbol: on ? "checkmark.circle.fill" : symbol, selected: on) { [weak self] in
            guard let self else { return }
            var s = self.settings
            flip(&s)
            self.settings = s
        }
    }

    private func setting(_ change: @escaping (inout XRSettings) -> Void) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            var s = self.settings
            change(&s)
            self.settings = s
        }
    }

    private func settingsRows() -> [UIRow] {
        let s = settings
        let tabs = ["View", "Tracking", "Lens", "Info"]
        var rows: [UIRow] = []
        var tabRow: UIRow = tabs.indices.map { i in
            UIItem.button("set.tab.\(i)", tabs[i], selected: settingsTab == i) { [weak self] in self?.settingsTab = i }
        }
        tabRow.append(.button("set.close", symbol: "xmark") { [weak self] in self?.showSettings = false })
        rows.append(tabRow)
        switch settingsTab {
        case 0:
            rows.append([toggle("set.safety", "Safety view", "exclamationmark.shield", s.safetyPassthrough) { $0.safetyPassthrough.toggle() },
                         .button("set.clocks", "Read clocks", symbol: reader.readClocks ? "checkmark.circle.fill" : "clock", selected: reader.readClocks) { [weak self] in
                             guard let self else { return }
                             self.reader.readClocks.toggle()
                         },
                         .button("set.translate", "Translate text", symbol: reader.translateText ? "checkmark.circle.fill" : "globe", selected: reader.translateText) { [weak self] in
                             guard let self else { return }
                             self.reader.translateText.toggle()
                         }])
            rows.append([toggle("set.shadows", "Real shadows", "shadow", s.realShadows) { $0.realShadows.toggle() },
                         toggle("set.mesh", "Room mesh", "square.grid.3x3", s.showMesh) { $0.showMesh.toggle() },
                         toggle("set.joints", "Hand skeleton", "hand.raised", s.showJoints) { $0.showJoints.toggle() }])
            rows.append(stepperRow("set.ui", "Panel size", String(format: "%.0f%%", s.hudScale * 100),
                                   dec: setting { $0.hudScale = max(0.6, $0.hudScale - 0.1) },
                                   inc: setting { $0.hudScale = min(1.6, $0.hudScale + 0.1) })
                        + [toggle("set.bright", "Max brightness", "sun.max", s.maxBrightness) { $0.maxBrightness.toggle() }])
        case 1:
            rows.append([toggle("set.6dof", s.sixDof ? "6DoF" : "3DoF", "move.3d", s.sixDof) { $0.sixDof.toggle() },
                         toggle("set.predict", "Motion prediction", "gyroscope", s.predictMotion) { $0.predictMotion.toggle() },
                         toggle("set.dwell", "Gaze dwell", "eye", s.dwellSelect) { $0.dwellSelect.toggle() }])
            rows.append(stepperRow("set.eyedepth", "Eye offset", String(format: "%.0f mm", s.eyeDepth * 1000),
                                   dec: setting { $0.eyeDepth = max(0, $0.eyeDepth - 0.01) },
                                   inc: setting { $0.eyeDepth = min(0.12, $0.eyeDepth + 0.01) })
                        + [.button("set.rescan", "Rescan room", symbol: "arrow.clockwise") { [weak self] in self?.rescanRoom() }])
        case 2:
            rows.append([.button("set.viewer", s.viewer.title, symbol: "eyeglasses") { [weak self] in
                guard let self else { return }
                var n = self.settings
                n.apply(preset: n.viewer.next)
                self.settings = n
            }] + stepperRow("set.ipd", "Eye distance", String(format: "%.1f mm", s.ipd * 1000),
                            dec: setting { $0.ipd = max(0.050, $0.ipd - 0.001) },
                            inc: setting { $0.ipd = min(0.080, $0.ipd + 0.001) }))
            rows.append(stepperRow("set.k1", "Distortion k1", String(format: "%.2f", s.k1),
                                   dec: setting { $0.k1 = max(0, $0.k1 - 0.02); $0.viewer = .custom },
                                   inc: setting { $0.k1 = min(1.2, $0.k1 + 0.02); $0.viewer = .custom })
                        + stepperRow("set.k2", "Distortion k2", String(format: "%.2f", s.k2),
                                     dec: setting { $0.k2 = max(0, $0.k2 - 0.02); $0.viewer = .custom },
                                     inc: setting { $0.k2 = min(1.2, $0.k2 + 0.02); $0.viewer = .custom }))
            rows.append(stepperRow("set.lens", "Lens spacing", String(format: "%.1f mm", s.interLens * 1000),
                                   dec: setting { $0.interLens = max(0.050, $0.interLens - 0.001); $0.viewer = .custom },
                                   inc: setting { $0.interLens = min(0.075, $0.interLens + 0.001); $0.viewer = .custom })
                        + stepperRow("set.vert", "Lens height", String(format: "%+.1f mm", s.lensVertical * 1000),
                                     dec: setting { $0.lensVertical = max(-0.015, $0.lensVertical - 0.001) },
                                     inc: setting { $0.lensVertical = min(0.015, $0.lensVertical + 0.001) }))
            rows.append(stepperRow("set.zoom", "Passthrough", String(format: "%.2f×", s.passthroughZoom),
                                   dec: setting { $0.passthroughZoom = max(0.6, $0.passthroughZoom - 0.05) },
                                   inc: setting { $0.passthroughZoom = min(2.0, $0.passthroughZoom + 0.05) })
                        + stepperRow("set.s2l", "Screen–lens", String(format: "%.1f mm", s.screenToLens * 1000),
                                     dec: setting { $0.screenToLens = max(0.030, $0.screenToLens - 0.001); $0.viewer = .custom },
                                     inc: setting { $0.screenToLens = min(0.060, $0.screenToLens + 0.001); $0.viewer = .custom }))
        default:
            let st = status
            let info = "\(st.fps) fps · thermal \(st.thermal) · render \(Int(st.renderScale * 100))%\n"
                + "Tracking: \(st.tracking) · LiDAR: \(st.lidar ? "yes" : "no") · People segmentation: \(st.personSegmentation ? "yes" : "no")\n"
                + "Surfaces: \(st.planes) · Mesh chunks: \(st.meshAnchors) · Hands: \(st.handsVisible ? "visible" : "not visible")\n"
                + "Hold an open palm up for 1 s to bring this panel in front of you"
            rows.append([.label("set.info", info, size: 13, width: 520)])
        }
        return rows
    }

    /// Final passthrough opacity for the compositor.
    var effectivePassthrough: Float {
        max(activeDemo.passthroughOpacity, max(safetyFade, trackingFade))
    }
}
