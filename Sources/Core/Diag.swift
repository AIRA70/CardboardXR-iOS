import Foundation
import QuartzCore

/// Startup diagnostics. Writes Documents/diagnostics.txt (visible in Files → On My iPhone → CardboardXR)
/// and runs a watchdog thread that notes where the main thread got stuck, even if the app is frozen.
/// If the previous launch never showed a picture, this launch runs in safe mode.
enum Diag {
    private static let lock = NSLock()
    private static var _stage = "launch"
    private static var _beat = CACurrentMediaTime()
    private static var reported = Set<String>()
    private static var started = false
    private static let cleanKey = "CardboardXR.diag.cleanStart"
    private static let safeKey = "CardboardXR.diag.safeMode"

    /// True when the previous launch failed to show a frame: simple renderer, no glass/UI pass, no hand physics.
    static private(set) var safeMode = false
    static private(set) var firstFrameShown = false
    /// Last renderer problem (shown on screen in every mode).
    static var problem: String?

    static let url: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("diagnostics.txt")
    }()

    static func start() {
        guard !started else { return }
        started = true
        let ud = UserDefaults.standard
        let previousClean = ud.object(forKey: cleanKey) == nil ? true : ud.bool(forKey: cleanKey)
        let wasSafe = ud.bool(forKey: safeKey)
        // Failed last time → safe mode now. Safe mode that also failed → try full again (it isn't the renderer).
        safeMode = !previousClean && !wasSafe
        ud.set(false, forKey: cleanKey)
        ud.set(safeMode, forKey: safeKey)
        ud.synchronize()

        let info = Bundle.main.infoDictionary
        let v = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        try? "".write(to: url, atomically: true, encoding: .utf8)
        log("CardboardXR \(v) launch. previousLaunchShowedPicture=\(previousClean) safeMode=\(safeMode)")

        let t = Thread {
            var stalledAt: String?
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                lock.lock()
                let gap = CACurrentMediaTime() - _beat
                let st = _stage
                lock.unlock()
                if gap > 2.0 {
                    if stalledAt != st {
                        stalledAt = st
                        log(String(format: "MAIN THREAD STUCK for %.1fs at stage: %@", gap, st))
                    }
                } else if stalledAt != nil {
                    log("main thread recovered (was stuck at \(stalledAt!))")
                    stalledAt = nil
                }
            }
        }
        t.name = "CardboardXR.watchdog"
        t.qualityOfService = .utility
        t.start()
    }

    /// Cheap: call often. Also counts as a main-thread heartbeat.
    static func stage(_ s: String) {
        lock.lock()
        _stage = s
        _beat = CACurrentMediaTime()
        lock.unlock()
    }

    /// Log a line once per distinct key.
    static func once(_ key: String, _ text: String? = nil) {
        lock.lock()
        let isNew = reported.insert(key).inserted
        lock.unlock()
        if isNew { log(text ?? key) }
    }

    static func frameShown(_ n: Int) {
        guard !firstFrameShown, n >= 30 else { return }
        firstFrameShown = true
        UserDefaults.standard.set(true, forKey: cleanKey)
        UserDefaults.standard.synchronize()
        log("30 frames shown OK")
    }

    static func log(_ text: String) {
        let line = String(format: "[%.2f] ", CACurrentMediaTime()) + text + "\n"
        NSLog("CardboardXR: %@", text)
        lock.lock(); defer { lock.unlock() }
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}
