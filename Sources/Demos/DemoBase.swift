import Foundation
import Combine
import SceneKit
import AVFoundation
import simd

/// Base class for every experience. Subclasses override what they need.
class DemoBase: ObservableObject {
    unowned let core: XRCore
    let root = SCNNode()

    init(core: XRCore) { self.core = core }

    /// 1 = show the room through the camera, 0 = fully virtual.
    var passthroughOpacity: Float { 1 }
    /// Let real surfaces (LiDAR depth) hide virtual content behind them.
    var environmentOcclusion: Bool { true }
    /// Render the LiDAR room mesh (shadows / debug) for this demo.
    var usesRoomMesh: Bool { true }

    /// Controls shown on this demo's floating panel.
    func panelRows() -> [UIRow] { [] }
    /// How far below eye level the demo's panel floats (metres).
    var panelDrop: Float { 0.28 }
    /// Show the 3D collider hand and enable grabbing physics objects.
    var usesPhysicsHands: Bool { false }
    /// Holding an open palm still brings the panel back (off in games where an open hand does something).
    var allowsPalmSummon: Bool { true }

    func enter() {}
    func exit() {}
    func update(dt: Float) {}
    func recenter() {}

    func pinchBegan(_ hand: TrackedHand) {}
    func pinchMoved(_ hand: TrackedHand) {}
    func pinchEnded(_ hand: TrackedHand) {}

    /// Screen tap (AR mode) or Cardboard button / tap with gaze (VR mode).
    func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {}

    func touchBegan(origin: SIMD3<Float>, direction: SIMD3<Float>) {}
    func touchMoved(origin: SIMD3<Float>, direction: SIMD3<Float>) {}
    func touchEnded(origin: SIMD3<Float>, direction: SIMD3<Float>) {}
}

/// Tiny synthesiser so the app ships with no audio assets.
final class Synth {
    static let shared = Synth()
    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var buffers: [String: AVAudioPCMBuffer] = [:]
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private var next = 0
    // 3D sound: these voices are placed in the room and heard binaurally (HRTF) from your head.
    private let environment = AVAudioEnvironmentNode()
    private var spatial: [AVAudioPlayerNode] = []
    private var nextSpatial = 0

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        for _ in 0..<6 {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: engine.mainMixerNode, format: format)
            players.append(p)
        }
        engine.attach(environment)
        engine.connect(environment, to: engine.mainMixerNode, format: nil)
        environment.distanceAttenuationParameters.distanceAttenuationModel = .inverse
        environment.distanceAttenuationParameters.referenceDistance = 0.6
        environment.distanceAttenuationParameters.maximumDistance = 25
        environment.distanceAttenuationParameters.rolloffFactor = 0.8
        environment.reverbParameters.enable = true
        environment.reverbParameters.loadFactoryReverbPreset(.mediumRoom)
        environment.reverbParameters.level = -18
        for _ in 0..<8 {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: environment, format: format)
            p.renderingAlgorithm = .HRTFHQ
            p.sourceMode = .pointSource
            p.reverbBlend = 0.15
            spatial.append(p)
        }
        buffers["perfect"] = tone([1046, 1568], duration: 0.22, decay: 14)
        buffers["good"] = tone([784, 1175], duration: 0.18, decay: 18)
        buffers["thud"] = tone([110, 165], duration: 0.2, decay: 22, noise: 0.25)
        buffers["miss"] = tone([196], duration: 0.25, decay: 10, noise: 0.5, sweep: -0.6)
        buffers["whoosh"] = tone([300], duration: 0.7, decay: 4, noise: 0.8, sweep: 1.5)
        buffers["pop"] = tone([660], duration: 0.08, decay: 40)
        buffers["start"] = tone([523, 659, 784], duration: 0.5, decay: 6)
        buffers["alarm"] = tone([880, 1318], duration: 0.4, decay: 5)
        try? engine.start()
    }

    private func tone(_ freqs: [Float], duration: Float, decay: Float, noise: Float = 0, sweep: Float = 0) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(44100 * duration)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        let data = buf.floatChannelData![0]
        var phase = [Float](repeating: 0, count: freqs.count)
        var seed: UInt32 = 12345
        for i in 0..<Int(frames) {
            let t = Float(i) / 44100
            let env = exp(-t * decay) * min(1, t * 400)
            var s: Float = 0
            for (k, f) in freqs.enumerated() {
                let freq = f * (1 + sweep * t / duration)
                phase[k] += 2 * .pi * freq / 44100
                s += sin(phase[k])
            }
            s /= Float(max(1, freqs.count))
            seed = seed &* 1664525 &+ 1013904223
            let n = Float(seed >> 8) / Float(1 << 24) * 2 - 1
            data[i] = (s * (1 - noise) + n * noise) * env * 0.6
        }
        return buf
    }

    /// Plays a sound from a point in the room (world coordinates).
    func play(_ name: String, volume: Float = 0.8, at position: SIMD3<Float>) {
        guard let b = buffers[name] else { return }
        if !engine.isRunning { try? engine.start() }
        let p = spatial[nextSpatial]
        nextSpatial = (nextSpatial + 1) % spatial.count
        p.volume = volume
        p.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
        p.scheduleBuffer(b, at: nil, options: .interrupts, completionHandler: nil)
        if !p.isPlaying { p.play() }
    }

    /// Your head, for 3D sound (call every frame).
    func setListener(_ head: simd_float4x4) {
        let t = head.columns.3, f = -head.columns.2, u = head.columns.1
        environment.listenerPosition = AVAudio3DPoint(x: t.x, y: t.y, z: t.z)
        environment.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: f.x, y: f.y, z: f.z), up: AVAudio3DVector(x: u.x, y: u.y, z: u.z))
    }

    func play(_ name: String, volume: Float = 0.8) {
        guard let b = buffers[name] else { return }
        if !engine.isRunning { try? engine.start() }
        let p = players[next]
        next = (next + 1) % players.count
        p.volume = volume
        p.scheduleBuffer(b, at: nil, options: .interrupts, completionHandler: nil)
        if !p.isPlaying { p.play() }
    }
}
