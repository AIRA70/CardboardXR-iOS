import MetalKit
import ARKit
import SceneKit
import SwiftUI
import UIKit

struct CompositeUniforms {
    var tanAndImage: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var params: SIMD4<Float>
    var flags: SIMD4<Float>
    var extra: SIMD4<Float>
    var rot0: SIMD4<Float>   // camera-frame <- render-head rotation (timewarp), columns
    var rot1: SIMD4<Float>
    var rot2: SIMD4<Float>
}

struct DistortUniforms {
    var lens: SIMD4<Float>
    var k: SIMD4<Float>
}

/// Metal compositor: camera passthrough + SceneKit content per eye, LiDAR/people occlusion,
/// and Cardboard lens pre-distortion.
final class XRRenderer: NSObject, MTKViewDelegate {
    private unowned let core: XRCore
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let scn: SCNRenderer
    private let compositePSO: MTLRenderPipelineState
    private let distortPSO: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private let dummyR8: MTLTexture
    private let dummyR32: MTLTexture
    private let dummyRG8: MTLTexture

    private struct EyeTarget {
        let color: MTLTexture
        let depth: MTLTexture
        let uiColor: MTLTexture
        let uiDepth: MTLTexture
        let output: MTLTexture?
    }
    private var targets: [EyeTarget] = []
    private var targetKey = ""
    private var lastTime: CFTimeInterval = 0
    private var gpuTimeAvg: Double = 0
    private var dynamicScale: Float = 1
    private var lastScaleChange: CFTimeInterval = 0

    static let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
    private var useGlass = true
    private var framesDone = 0
    private var drawCalls = 0

    init?(core: XRCore, view: MTKView) {
        self.core = core
        let dev = core.device
        device = dev
        guard let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary() else {
            Diag.log("no Metal command queue / shader library")
            return nil
        }
        queue = q

        var errors: [String] = []
        func pipeline(_ frag: String) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "fullscreenVertex")
            guard let f = lib.makeFunction(name: frag) else { errors.append("\(frag): missing"); return nil }
            d.fragmentFunction = f
            d.colorAttachments[0].pixelFormat = XRRenderer.colorFormat
            do { return try dev.makeRenderPipelineState(descriptor: d) }
            catch { errors.append("\(frag): \(error.localizedDescription)"); return nil }
        }
        Diag.stage("renderer: pipelines")
        let full = Diag.safeMode ? nil : pipeline("compositeFragment")
        guard let c = full ?? pipeline("compositeFragmentLite"), let d = pipeline("distortFragment") else {
            let msg = "Renderer failed: " + errors.joined(separator: " | ")
            Diag.log(msg)
            DispatchQueue.main.async { core.diagText = String(msg.prefix(400)) }
            return nil
        }
        if full == nil {
            if !Diag.safeMode {
                let msg = "Using simple renderer (liquid glass off): " + errors.joined(separator: " | ")
                Diag.log(msg)
                DispatchQueue.main.async { core.diagText = String(msg.prefix(400)) }
            }
        }
        useGlass = full != nil
        Diag.log("renderer: pipelines ok, glass=\(full != nil)")
        compositePSO = c
        distortPSO = d

        func dummy(_ fmt: MTLPixelFormat, bytes: [UInt8]) -> MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: 1, height: 1, mipmapped: false)
            td.usage = .shaderRead
            let t = dev.makeTexture(descriptor: td)!
            bytes.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: bytes.count) }
            return t
        }
        dummyR8 = dummy(.r8Unorm, bytes: [0])
        dummyRG8 = dummy(.rg8Unorm, bytes: [128, 128])
        dummyR32 = dummy(.r32Float, bytes: [0, 0, 0, 0])

        let renderer = SCNRenderer(device: dev, options: nil)
        renderer.scene = core.scene
        renderer.usesReverseZ = false
        renderer.autoenablesDefaultLighting = false
        renderer.isPlaying = true   // advance physics, actions and animations every frame
        scn = renderer
        super.init()
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &textureCache)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        targetKey = ""
    }

    // MARK: Layout

    private func computeLayout(drawable: CGSize, scale: CGFloat, frame: ARFrame) -> (FrameLayout, CGSize, DistortUniforms?, DistortUniforms?) {
        let s = core.settings
        var layout = FrameLayout()
        layout.viewSize = CGSize(width: drawable.width / scale, height: drawable.height / scale)
        let K = frame.camera.intrinsics
        let fx = K[0][0]
        let imgW = Float(frame.camera.imageResolution.width)
        let W = Float(drawable.width), H = Float(drawable.height)
        let rs = core.renderScale

        if s.mode == .handheld {
            let tanX = (imgW / 2) / fx * 0.97
            layout.stereo = false
            layout.eyeTan = SIMD2(tanX, tanX * H / W)
            let size = CGSize(width: CGFloat(Int(W * rs)), height: CGFloat(Int(H * rs)))
            return (layout, size, nil, nil)
        }

        // Cardboard: lens geometry in drawable pixels.
        let mpp = 0.0254 / StereoMath.nativePPI * Float(StereoMath.nativeScale / scale)
        let (lpt, rpt) = StereoMath.lensCentres(size: layout.viewSize, settings: s)
        let lx = Float(lpt.x * scale), rx = Float(rpt.x * scale), ly = Float(lpt.y * scale)

        func distort(_ dx: Float, _ dy: Float) -> SIMD2<Float> {
            let t = SIMD2<Float>(dx, dy) * mpp / s.screenToLens
            let r2 = simd_dot(t, t)
            return t * (1 + s.k1 * r2 + s.k2 * r2 * r2)
        }
        var tanX: Float = 0, tanY: Float = 0
        for (cx, x0, x1) in [(lx, Float(0), W / 2), (rx, W / 2, W)] {
            for x in [x0, x1] {
                for y in [Float(0), ly, H] {
                    let t = distort(x - cx, y - ly)
                    tanX = max(tanX, abs(t.x))
                    tanY = max(tanY, abs(t.y))
                }
            }
            for y in [Float(0), H] {
                tanY = max(tanY, abs(distort(0, y - ly).y))
            }
        }
        tanX = clampf(tanX, 0.4, 1.6)
        tanY = clampf(tanY, 0.4, 1.6)
        layout.stereo = true
        layout.eyeTan = SIMD2(tanX, tanY)
        let w = min(2048, Int(W / 2 * 1.4 * rs))
        let h = max(64, Int(Float(w) * tanY / tanX))
        let left = DistortUniforms(lens: SIMD4(lx, ly, mpp, s.screenToLens), k: SIMD4(s.k1, s.k2, tanX, tanY))
        let right = DistortUniforms(lens: SIMD4(rx, ly, mpp, s.screenToLens), k: SIMD4(s.k1, s.k2, tanX, tanY))
        return (layout, CGSize(width: w, height: h), left, right)
    }

    private func ensureTargets(stereo: Bool, size: CGSize) {
        let key = "\(stereo)-\(Int(size.width))x\(Int(size.height))"
        guard key != targetKey else { return }
        targetKey = key
        targets = (0..<(stereo ? 2 : 1)).map { _ in
            let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: XRRenderer.colorFormat, width: Int(size.width), height: Int(size.height), mipmapped: false)
            cd.usage = [.renderTarget, .shaderRead]
            cd.storageMode = .private
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: Int(size.width), height: Int(size.height), mipmapped: false)
            dd.usage = [.renderTarget, .shaderRead]
            dd.storageMode = .private
            let out: MTLTexture? = stereo ? device.makeTexture(descriptor: cd) : nil
            return EyeTarget(color: device.makeTexture(descriptor: cd)!, depth: device.makeTexture(descriptor: dd)!,
                             uiColor: device.makeTexture(descriptor: cd)!, uiDepth: device.makeTexture(descriptor: dd)!, output: out)
        }
    }

    private func texture(_ pb: CVPixelBuffer?, _ format: MTLPixelFormat, plane: Int) -> (MTLTexture, CVMetalTexture)? {
        guard let pb, let cache = textureCache else { return nil }
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format, w, h, plane, &cvTex)
        guard r == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        return (tex, cvTex)
    }

    /// Fit SceneKit's depth curve (z = A + B / d) so the shader can recover metric depth.
    private func depthCalibration(eye: SCNNode) -> SIMD2<Float> {
        let cam = eye.camera!
        let n = Float(cam.zNear), f = Float(cam.zFar)
        var A = f / (f - n), B = -f * n / (f - n)
        let d1: Float = 0.5, d2: Float = 4
        let p1 = eye.simdConvertPosition(SIMD3<Float>(0, 0, -d1), to: nil)
        let p2 = eye.simdConvertPosition(SIMD3<Float>(0, 0, -d2), to: nil)
        let z1 = Float(scn.projectPoint(SCNVector3(p1)).z)
        let z2 = Float(scn.projectPoint(SCNVector3(p2)).z)
        if z1.isFinite, z2.isFinite, abs(z1 - z2) > 1e-6 {
            let b = (z1 - z2) / (1 / d1 - 1 / d2)
            let a = z1 - b / d1
            // Accept the fit only if it looks like a standard (b < 0, a ≈ 1) or reversed (b > 0, a ≈ 0) depth curve.
            let standard = b < 0 && a > 0.5 && a < 1.5
            let reversed = b > 0 && abs(a) < 0.1
            if a.isFinite && b.isFinite && (standard || reversed) { A = a; B = b }
        }
        return SIMD2(A, B)
    }

    // MARK: Draw

    func draw(in view: MTKView) {
        drawCalls += 1
        Diag.stage("draw: waiting for AR frame")
        guard let frame = core.session.currentFrame else {
            if drawCalls == 240 { Diag.log("no AR frame after 240 draws (camera not running?) tracking=\(core.trackingState)") }
            return
        }
        Diag.once("firstARFrame", "first AR frame \(Int(frame.camera.imageResolution.width))x\(Int(frame.camera.imageResolution.height))")
        Diag.stage("draw: currentDrawable")
        guard let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        Diag.stage("draw: layout")
        let now = CACurrentMediaTime()
        let dt = Float(lastTime == 0 ? 1.0 / 60 : min(0.1, now - lastTime))
        lastTime = now

        // Adaptive resolution: hold 120 Hz by trading resolution for GPU time, and back off when hot.
        if now - lastScaleChange > 1.0 {
            let budget = 1.0 / Double(max(60, view.preferredFramesPerSecond))
            if gpuTimeAvg > budget * 0.85 { dynamicScale = max(0.65, dynamicScale - 0.05); lastScaleChange = now }
            else if gpuTimeAvg < budget * 0.6 && dynamicScale < 1.0 { dynamicScale = min(1.0, dynamicScale + 0.05); lastScaleChange = now }
        }
        var thermalCap: Float = 1
        switch ProcessInfo.processInfo.thermalState {
        case .serious: thermalCap = 0.8
        case .critical: thermalCap = 0.6
        default: break
        }
        core.renderScale = min(dynamicScale, thermalCap)

        let (layout, eyeSize, distortL, distortR) = computeLayout(drawable: view.drawableSize, scale: view.contentScaleFactor, frame: frame)
        ensureTargets(stereo: layout.stereo, size: eyeSize)
        let fovDeg = CGFloat(2 * atan(layout.eyeTan.x) * 180 / .pi)
        for e in [core.eyeL, core.eyeR, core.eyeMono] { e.camera?.fieldOfView = fovDeg }

        Diag.stage("draw: core.tick")
        core.tick(frame: frame, now: now, dt: dt, layout: layout)
        Diag.stage("draw: encode")

        guard let y = texture(frame.capturedImage, .r8Unorm, plane: 0),
              let cbcr = texture(frame.capturedImage, .rg8Unorm, plane: 1) else { return }
        let seg = texture(frame.segmentationBuffer, .r8Unorm, plane: 0)
        let pdepth = texture(frame.estimatedDepthData, .r32Float, plane: 0)
        let sdepth = texture((frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap, .r32Float, plane: 0)
        var keepAlive: [CVMetalTexture] = [y.1, cbcr.1]
        if let seg { keepAlive.append(seg.1) }
        if let pdepth { keepAlive.append(pdepth.1) }
        if let sdepth { keepAlive.append(sdepth.1) }

        let s = core.settings
        let demo = core.activeDemo
        let K = frame.camera.intrinsics
        let intr = SIMD4<Float>(K[0][0], K[1][1], K[2][0], K[2][1])
        let imgSize = SIMD2<Float>(Float(frame.camera.imageResolution.width), Float(frame.camera.imageResolution.height))
        let eyes = layout.stereo ? [core.eyeL, core.eyeR] : [core.eyeMono]
        // Rotation from the (predicted, smoothed) render head to the camera that took this frame:
        // re-aims the 60 Hz camera image at every 120 Hz frame so the room never lags the 3D content.
        func upper(_ m: simd_float4x4) -> simd_float3x3 {
            simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                          SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                          SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        }
        let warp = upper(frame.camera.transform).transpose * upper(core.headTransform)
        let glass = useGlass ? core.ui.glassUniforms(headTransform: core.headTransform) : [Float](repeating: 0, count: 412)

        // SceneKit counts every render() call as a frame and allows only ~3 in flight, so each SceneKit
        // pass gets its own command buffer, committed straight away (queue order keeps them before the
        // composite). Putting all four passes in one uncommitted buffer deadlocked on the 4th.
        func sceneKitPass(_ body: (MTLCommandBuffer) -> Void) {
            guard let scb = queue.makeCommandBuffer() else { return }
            body(scb)
            scb.commit()
        }

        for (i, eye) in eyes.enumerated() {
            let t = targets[i]
            scn.pointOfView = eye
            let calib = depthCalibration(eye: eye)

            // 1. SceneKit content into this eye's colour + depth targets.
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = t.color
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rpd.colorAttachments[0].storeAction = .store
            rpd.depthAttachment.texture = t.depth
            rpd.depthAttachment.loadAction = .clear
            rpd.depthAttachment.clearDepth = 1.0
            rpd.depthAttachment.storeAction = .store
            Diag.stage("draw: SceneKit eye \(i)")
            sceneKitPass { scn.render(atTime: now, viewport: CGRect(x: 0, y: 0, width: t.color.width, height: t.color.height),
                                      commandBuffer: $0, passDescriptor: rpd) }
            Diag.stage("draw: UI layer eye \(i)")

            // Panel icons/text render in their own layer so the glass can sit between world and UI.
            let worldMask = eye.camera?.categoryBitMask ?? Category.base
            if useGlass {
            eye.camera?.categoryBitMask = Category.ui
            let upd = MTLRenderPassDescriptor()
            upd.colorAttachments[0].texture = t.uiColor
            upd.colorAttachments[0].loadAction = .clear
            upd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            upd.colorAttachments[0].storeAction = .store
            upd.depthAttachment.texture = t.uiDepth
            upd.depthAttachment.loadAction = .clear
            upd.depthAttachment.clearDepth = 1.0
            upd.depthAttachment.storeAction = .dontCare
            sceneKitPass { scn.render(atTime: now, viewport: CGRect(x: 0, y: 0, width: t.uiColor.width, height: t.uiColor.height),
                                      commandBuffer: $0, passDescriptor: upd) }
            eye.camera?.categoryBitMask = worldMask
            } else {
                // Simple renderer: panel content stays in the world layer.
                eye.camera?.categoryBitMask = worldMask | Category.ui
                if let enc = cb.makeRenderCommandEncoder(descriptor: { let d = MTLRenderPassDescriptor(); d.colorAttachments[0].texture = t.uiColor; d.colorAttachments[0].loadAction = .clear; d.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0); d.colorAttachments[0].storeAction = .store; return d }()) { enc.endEncoding() }
            }
            Diag.stage("draw: composite eye \(i)")

            // 2. Composite with passthrough and occlusion.
            let out = MTLRenderPassDescriptor()
            out.colorAttachments[0].texture = layout.stereo ? t.output : drawable.texture
            out.colorAttachments[0].loadAction = .dontCare
            out.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: out) else { continue }
            enc.setRenderPipelineState(compositePSO)
            enc.setFragmentTexture(y.0, index: 0)
            enc.setFragmentTexture(cbcr.0, index: 1)
            enc.setFragmentTexture(t.color, index: 2)
            enc.setFragmentTexture(t.depth, index: 3)
            enc.setFragmentTexture(seg?.0 ?? dummyR8, index: 4)
            enc.setFragmentTexture(pdepth?.0 ?? dummyR32, index: 5)
            enc.setFragmentTexture(sdepth?.0 ?? dummyR32, index: 6)
            enc.setFragmentTexture(t.uiColor, index: 7)
            enc.setFragmentBytes(glass, length: glass.count * MemoryLayout<Float>.stride, index: 1)
            let zoom = layout.stereo ? max(0.5, s.passthroughZoom) : 1
            var u = CompositeUniforms(
                tanAndImage: SIMD4(layout.eyeTan.x, layout.eyeTan.y, imgSize.x, imgSize.y),
                intrinsics: intr,
                params: SIMD4(1 / zoom, core.effectivePassthrough, calib.x, calib.y),
                flags: SIMD4(s.handOcclusion ? 1 : 0,
                             (s.envOcclusion && demo.environmentOcclusion) ? 1 : 0,
                             (seg != nil && pdepth != nil) ? 1 : 0,
                             sdepth != nil ? 1 : 0),
                extra: SIMD4(0.03, layout.stereo ? (i == 0 ? -s.ipd / 2 : s.ipd / 2) : 0, core.roomDepth, core.handDepth),
                rot0: SIMD4(warp.columns.0, s.eyeDepth),
                rot1: SIMD4(warp.columns.1, 0),
                rot2: SIMD4(warp.columns.2, 0))
            enc.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // 3. Cardboard: lens pre-distortion of each eye into its half of the screen.
        if layout.stereo, let dl = distortL, let dr = distortR {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rpd.colorAttachments[0].storeAction = .store
            if let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
                enc.setRenderPipelineState(distortPSO)
                let W = Double(view.drawableSize.width), H = Double(view.drawableSize.height)
                for (i, eyeUniforms) in [dl, dr].enumerated() {
                    guard let tex = targets[i].output else { continue }
                    var du = eyeUniforms
                    enc.setViewport(MTLViewport(originX: i == 0 ? 0 : W / 2, originY: 0, width: W / 2, height: H, znear: 0, zfar: 1))
                    enc.setFragmentTexture(tex, index: 0)
                    enc.setFragmentBytes(&du, length: MemoryLayout<DistortUniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                enc.endEncoding()
            }
        }

        cb.addCompletedHandler { [weak self] buffer in
            _ = keepAlive
            if let err = buffer.error {
                let msg = "GPU error: \(err.localizedDescription)"
                Diag.once("gpuerr:" + msg, msg)
                DispatchQueue.main.async { self?.core.diagText = String(msg.prefix(300)) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.framesDone += 1
                Diag.frameShown(self.framesDone)
            }
            let t = buffer.gpuEndTime - buffer.gpuStartTime
            DispatchQueue.main.async {
                guard let self, t > 0, t < 0.2 else { return }
                self.gpuTimeAvg = self.gpuTimeAvg * 0.9 + t * 0.1
            }
        }
        cb.present(drawable)
        cb.commit()
        Diag.stage("draw: committed")
    }
}

/// SwiftUI wrapper around the Metal view.
struct XRMetalView: UIViewRepresentable {
    let core: XRCore

    final class Coordinator {
        var renderer: XRRenderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: core.device)
        v.colorPixelFormat = XRRenderer.colorFormat
        v.depthStencilPixelFormat = .invalid
        v.framebufferOnly = true
        v.preferredFramesPerSecond = 120   // ProMotion
        v.contentScaleFactor = StereoMath.nativeScale
        v.enableSetNeedsDisplay = false
        v.isPaused = false
        v.backgroundColor = .black
        Diag.stage("makeUIView: renderer init")
        let r = XRRenderer(core: core, view: v)
        Diag.log(r == nil ? "renderer init FAILED" : "renderer init ok")
        context.coordinator.renderer = r
        v.delegate = r
        return v
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
