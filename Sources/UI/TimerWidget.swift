import Foundation
import UIKit

/// A countdown timer that floats in the room. Pinch (or drag) its glass to move it anywhere;
/// open as many as you like.
final class TimerWidget {
    let window: FloatingWindow
    private weak var ui: WorldUIController?
    private var duration: TimeInterval = 5 * 60
    private var endDate: Date?
    private var pausedRemaining: TimeInterval?
    private var ringing = false
    private var lastRing: TimeInterval = 0
    private static var count = 0

    init(ui: WorldUIController) {
        TimerWidget.count += 1
        self.ui = ui
        window = FloatingWindow(id: "timer\(TimerWidget.count)", rows: { [] })
        window.rows = { [weak self] in self?.rows() ?? [] }
        window.onTick = { [weak self] now in self?.tick(now) }
        window.owner = self
    }

    private var remaining: TimeInterval {
        if let endDate { return max(0, endDate.timeIntervalSinceNow) }
        return pausedRemaining ?? duration
    }

    private var running: Bool { endDate != nil }

    private func text(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.up))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func rows() -> [UIRow] {
        let id = window.id
        if ringing {
            return [
                [.label("\(id).title", "⏰  Time's up!", size: 24, bold: true)],
                [.button("\(id).stop", "Stop", symbol: "stop.fill", selected: true, tint: .systemRed) { [weak self] in self?.stopRinging() },
                 .button("\(id).again", "Again", symbol: "arrow.clockwise") { [weak self] in self?.stopRinging(); self?.start() },
                 .button("\(id).close", symbol: "xmark") { [weak self] in self?.close() }],
            ]
        }
        let canEdit = !running
        var adjust: UIRow = []
        if canEdit {
            adjust = [
                .button("\(id).m10", "−1m", symbol: nil) { [weak self] in self?.add(-60) },
                .button("\(id).m1", "−10s", symbol: nil) { [weak self] in self?.add(-10) },
                .button("\(id).p1", "+10s", symbol: nil) { [weak self] in self?.add(10) },
                .button("\(id).p10", "+1m", symbol: nil) { [weak self] in self?.add(60) },
                .button("\(id).p5", "+5m", symbol: nil) { [weak self] in self?.add(300) },
            ]
        }
        var rows: [UIRow] = [
            [.label("\(id).icon", "⏱", size: 20),
             .label("\(id).time", text(remaining), size: 40, width: 190, bold: true),
             .button("\(id).close", symbol: "xmark") { [weak self] in self?.close() }],
        ]
        if !adjust.isEmpty { rows.append(adjust) }
        rows.append([
            running
                ? .button("\(id).pause", "Pause", symbol: "pause.fill", selected: true, tint: .systemOrange) { [weak self] in self?.pause() }
                : .button("\(id).start", pausedRemaining == nil ? "Start" : "Resume", symbol: "play.fill", selected: true, tint: .systemGreen) { [weak self] in self?.start() },
            .button("\(id).reset", "Reset", symbol: "arrow.counterclockwise") { [weak self] in self?.reset() },
        ])
        rows.append([.label("\(id).hint", "Pinch or drag the glass to move it", size: 11)])
        return rows
    }

    private func add(_ s: TimeInterval) {
        let base = pausedRemaining ?? duration
        let v = min(24 * 3600, max(10, base + s))
        if pausedRemaining != nil { pausedRemaining = v } else { duration = v }
    }

    private func start() {
        let t = pausedRemaining ?? duration
        endDate = Date().addingTimeInterval(t)
        pausedRemaining = nil
    }

    private func pause() {
        pausedRemaining = remaining
        endDate = nil
    }

    private func reset() {
        endDate = nil
        pausedRemaining = nil
    }

    private func stopRinging() {
        ringing = false
        reset()
    }

    private func close() {
        ringing = false
        if let ui { ui.close(window) }
    }

    private func tick(_ now: TimeInterval) {
        if let endDate, endDate.timeIntervalSinceNow <= 0 {
            self.endDate = nil
            pausedRemaining = nil
            ringing = true
            lastRing = 0
        }
        if ringing && now - lastRing > 0.9 {
            lastRing = now
            Synth.shared.play("alarm", volume: 1.0, at: window.panel.node.simdWorldPosition)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }
}
