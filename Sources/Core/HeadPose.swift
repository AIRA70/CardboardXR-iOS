import Foundation
import CoreMotion
import simd

/// 200 Hz gyro history in ARKit camera axes, so the head pose can be advanced from the last camera
/// frame (60 Hz) to the moment each 120 Hz display frame is shown.
final class GyroHistory {
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var samples: [(t: TimeInterval, w: SIMD3<Float>)] = []

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        manager.deviceMotionUpdateInterval = 1.0 / 200.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] dm, _ in
            guard let self, let dm else { return }
            let r = dm.rotationRate
            // CoreMotion device axes -> ARKit landscape-right camera axes.
            let w = SIMD3<Float>(Float(-r.y), Float(r.x), Float(r.z))
            self.lock.lock()
            self.samples.append((dm.timestamp, w))
            if self.samples.count > 400 { self.samples.removeFirst(self.samples.count - 400) }
            self.lock.unlock()
        }
    }

    private static func quat(_ w: SIMD3<Float>, _ dt: Float) -> simd_quatf {
        let l = simd_length(w)
        guard l > 1e-6, dt > 0 else { return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1) }
        return simd_quatf(angle: l * dt, axis: w / l)
    }

    /// Body-frame rotation accumulated between two uptime timestamps (extrapolated past the last sample).
    func rotation(from t0: TimeInterval, to t1: TimeInterval) -> simd_quatf {
        lock.lock()
        let s = samples
        lock.unlock()
        var q = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        guard t1 > t0, !s.isEmpty else { return q }
        var prev = t0
        for sm in s where sm.t > t0 {
            let end = min(sm.t, t1)
            q = q * GyroHistory.quat(sm.w, Float(end - prev))
            prev = end
            if sm.t >= t1 { break }
        }
        if prev < t1 {
            let n = min(4, s.count)
            let avg = s.suffix(n).reduce(SIMD3<Float>(repeating: 0)) { $0 + $1.w } / Float(n)
            q = q * GyroHistory.quat(avg, Float(min(0.03, t1 - prev)))
        }
        return simd_normalize(q)
    }
}

/// Adaptive smoothing: rock steady when you hold still, no lag when you move.
struct PoseSmoother {
    private var rot: simd_quatf?
    private var pos = OneEuro3(minCutoff: 1.5, beta: 6)

    mutating func reset() { rot = nil; pos.reset() }

    mutating func filter(_ m: simd_float4x4, dt: Float) -> simd_float4x4 {
        let q = simd_normalize(simd_quatf(m))
        var out: simd_quatf
        if let prev = rot {
            var target = q
            if simd_dot(prev.vector, target.vector) < 0 { target = simd_quatf(vector: -target.vector) }
            let angle = 2 * acos(min(1, abs(simd_dot(prev.vector, target.vector))))
            let speed = angle / max(dt, 1e-3)              // rad/s
            let cutoff = 4 + 40 * speed                     // Hz: low when still, very high when turning
            let alpha = 1 / (1 + 1 / (2 * Float.pi * cutoff * max(dt, 1e-3)))
            out = simd_slerp(prev, target, min(1, alpha))
        } else {
            out = q
        }
        rot = out
        let p = pos.filter(m.translation, dt: max(dt, 1e-3))
        var r = simd_float4x4(out)
        r.columns.3 = SIMD4<Float>(p.x, p.y, p.z, 1)
        return r
    }
}
