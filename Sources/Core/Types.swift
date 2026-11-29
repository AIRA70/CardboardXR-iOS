import Foundation
import SwiftUI
import UIKit
import simd

// MARK: - Demos

enum DemoID: String, CaseIterable, Identifiable, Codable {
    case lobby, cubes, paint, portal, rush, video

    var id: String { rawValue }

    static var experiences: [DemoID] { [.cubes, .paint, .portal, .rush, .video] }

    var title: String {
        switch self {
        case .lobby: return "Lobby"
        case .cubes: return "Cube Sandbox"
        case .paint: return "Air Paint"
        case .portal: return "Portal"
        case .rush: return "Orb Rush"
        case .video: return "360 Video"
        }
    }

    var tagline: String {
        switch self {
        case .lobby: return "A quiet room to start from"
        case .cubes: return "Put cubes on your real tables and floor, and move them by hand"
        case .paint: return "Paint in the air with your hand"
        case .portal: return "A doorway on your floor into another world"
        case .rush: return "Hit the incoming orbs with your hand"
        case .video: return "360 and VR180 videos all around you"
        }
    }

    var details: String {
        switch self {
        case .lobby:
            return "Look around slowly so LiDAR can scan your room, then pick an experience."
        case .cubes:
            return "Your own room, through the camera. Look at a table or the floor and tap or pinch to put a cube there, then pick cubes up with your hand and move them. Cubes collide with the LiDAR room mesh."
        case .paint:
            return "Paint in the air around you with your hand, like Tilt Brush. Pinch to paint; point at the tool panel and pinch to change color, brush and size."
        case .portal:
            return "Open a doorway on your floor and walk through it into another world, then look back at your room through the door."
        case .rush:
            return "Orbs fly toward you: hit them with your hand as they reach the rings. A minute a round, getting faster."
        case .video:
            return "Watch 360 and VR180 videos, 2D or 3D, all around you. Tap the video for the controls. Plays videos copied to the phone or linked from Google Drive."
        }
    }

    var symbol: String {
        switch self {
        case .lobby: return "house.fill"
        case .cubes: return "cube.fill"
        case .paint: return "paintbrush.pointed.fill"
        case .portal: return "door.left.hand.open"
        case .rush: return "circle.hexagongrid.fill"
        case .video: return "pano.fill"
        }
    }

    var tint: Color {
        switch self {
        case .lobby: return .gray
        case .cubes: return .orange
        case .paint: return .pink
        case .portal: return .cyan
        case .rush: return .purple
        case .video: return .blue
        }
    }

    var uiTint: UIColor {
        switch self {
        case .lobby: return .systemGray
        case .cubes: return .systemOrange
        case .paint: return .systemPink
        case .portal: return .systemCyan
        case .rush: return .systemPurple
        case .video: return .systemBlue
        }
    }

    var wantsHands: Bool {
        switch self {
        case .cubes, .paint, .rush: return true
        default: return false
        }
    }
}

// MARK: - Modes / viewers

enum XRMode: String, Codable, CaseIterable {
    case handheld   // full-screen phone AR with touch + hand pointer
    case cardboard  // stereo split-screen for a Cardboard viewer
}

enum ViewerPreset: String, Codable, CaseIterable {
    case cardboardV1, cardboardV2, wideBox, custom

    var title: String {
        switch self {
        case .cardboardV1: return "Cardboard v1"
        case .cardboardV2: return "Cardboard v2"
        case .wideBox: return "Wide VR box"
        case .custom: return "Custom"
        }
    }

    /// k1, k2, screen-to-lens (m), inter-lens (m)
    var params: (Float, Float, Float, Float)? {
        switch self {
        case .cardboardV1: return (0.441, 0.156, 0.042, 0.060)
        case .cardboardV2: return (0.34, 0.55, 0.039, 0.064)
        case .wideBox: return (0.22, 0.24, 0.045, 0.062)
        case .custom: return nil
        }
    }

    var next: ViewerPreset {
        let all = ViewerPreset.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

// MARK: - Settings

struct XRSettings: Codable, Equatable {
    var mode: XRMode = .handheld
    var viewer: ViewerPreset = .cardboardV2
    var ipd: Float = 0.064
    var k1: Float = 0.34
    var k2: Float = 0.55
    var screenToLens: Float = 0.039
    var interLens: Float = 0.064
    var lensVertical: Float = 0          // metres, + moves lens centres down
    var passthroughZoom: Float = 1.0     // 1 = true scale
    var eyeDepth: Float = 0.0            // metres behind the camera
    var sixDof = true
    var predictMotion = true
    var showJoints = false
    var handOcclusion = true
    var envOcclusion = true
    var showMesh = false
    var realShadows = false
    var safetyPassthrough = true
    var dwellSelect = true
    var maxBrightness = true
    var hudScale: Float = 1.0          // floating panel size multiplier

    private static let key = "CardboardXR.settings.v2"

    static func load() -> XRSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(XRSettings.self, from: data) else { return XRSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: XRSettings.key)
        }
    }

    mutating func apply(preset: ViewerPreset) {
        viewer = preset
        if let p = preset.params {
            k1 = p.0; k2 = p.1; screenToLens = p.2; interLens = p.3
        }
    }
}

// MARK: - Scene categories (SceneKit categoryBitMask)

enum Category {
    static let base = 1
    static let leftEye = 2
    static let rightEye = 4
    static let roomMesh = 8
}

// MARK: - Math helpers

extension simd_float4x4 {
    var translation: SIMD3<Float> { SIMD3(columns.3.x, columns.3.y, columns.3.z) }
    var forward: SIMD3<Float> { -SIMD3(columns.2.x, columns.2.y, columns.2.z) }
    var up: SIMD3<Float> { SIMD3(columns.1.x, columns.1.y, columns.1.z) }
    var right: SIMD3<Float> { SIMD3(columns.0.x, columns.0.y, columns.0.z) }

    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
    }

    func transformPoint(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let r = self * SIMD4<Float>(p.x, p.y, p.z, 1)
        return SIMD3(r.x, r.y, r.z)
    }

    func transformDirection(_ d: SIMD3<Float>) -> SIMD3<Float> {
        let r = self * SIMD4<Float>(d.x, d.y, d.z, 0)
        return SIMD3(r.x, r.y, r.z)
    }
}

func flatForward(_ dir: SIMD3<Float>) -> SIMD3<Float> {
    var d = dir
    d.y = 0
    let l = simd_length(d)
    return l > 1e-4 ? d / l : SIMD3<Float>(0, 0, -1)
}

func clampf(_ v: Float, _ lo: Float, _ hi: Float) -> Float { min(max(v, lo), hi) }

func smoothstepf(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let t = clampf((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)
}

/// One Euro filter for 3D points (metres). Low jitter when still, low lag when moving.
struct OneEuro3 {
    var minCutoff: Float = 1.2
    var beta: Float = 4.0
    var dCutoff: Float = 1.0
    private var x: SIMD3<Float>?
    private var dx = SIMD3<Float>(repeating: 0)

    init(minCutoff: Float = 1.2, beta: Float = 4.0) {
        self.minCutoff = minCutoff
        self.beta = beta
    }

    private func alpha(_ cutoff: Float, _ dt: Float) -> Float {
        let tau = 1 / (2 * Float.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    mutating func filter(_ v: SIMD3<Float>, dt: Float) -> SIMD3<Float> {
        guard let prev = x, dt > 0 else { x = v; return v }
        let d = (v - prev) / dt
        dx = dx + alpha(dCutoff, dt) * (d - dx)
        let cutoff = minCutoff + beta * simd_length(dx)
        let r = prev + alpha(cutoff, dt) * (v - prev)
        x = r
        return r
    }

    mutating func reset() { x = nil; dx = SIMD3<Float>(repeating: 0) }
}

/// Shared stereo layout maths used by both the Metal renderer and the SwiftUI HUD.
enum StereoMath {
    /// Typical pixel density of every LiDAR iPhone (12 Pro … 17 Pro).
    static let nativePPI: Float = 460

    static var nativeScale: CGFloat { UIScreen.main.nativeScale }

    /// metres per point
    static var metresPerPoint: Float { 0.0254 / nativePPI * Float(nativeScale) }

    /// Lens centres (in points) for a full-screen view of `size` points.
    static func lensCentres(size: CGSize, settings: XRSettings) -> (CGPoint, CGPoint) {
        let mpp = metresPerPoint
        let halfLens = CGFloat(settings.interLens / 2 / mpp)
        let y = size.height / 2 + CGFloat(settings.lensVertical / mpp)
        let lx = min(max(size.width / 2 - halfLens, size.width * 0.15), size.width / 2 - 20)
        let rx = size.width - lx
        return (CGPoint(x: lx, y: y), CGPoint(x: rx, y: y))
    }

    /// Points on screen per unit of tangent (undistorted) for a lens.
    static func pointsPerTan(settings: XRSettings) -> CGFloat {
        CGFloat(settings.screenToLens / metresPerPoint)
    }

    /// HUD convergence shift in points so the HUD appears ~1.2 m away instead of at infinity.
    static func convergencePoints(settings: XRSettings) -> CGFloat {
        let hudDistance: Float = 1.2
        return CGFloat((settings.ipd / 2) / hudDistance) * pointsPerTan(settings: settings)
    }

    static let canvasSize = CGSize(width: 720, height: 420)
}
