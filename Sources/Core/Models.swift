import Foundation
import Combine
import CoreGraphics

/// Fast-changing pointer state (hand cursor in AR mode, gaze in VR mode). Kept separate so only
/// the cursor views re-render at frame rate.
final class PointerModel: ObservableObject {
    @Published private(set) var position: CGPoint?
    @Published private(set) var pressed = false

    func set(_ p: CGPoint?, pressed: Bool) {
        if let p, let old = position, abs(p.x - old.x) < 0.75, abs(p.y - old.y) < 0.75, pressed == self.pressed { return }
        if p == nil && position == nil && pressed == self.pressed { return }
        position = p
        self.pressed = pressed
    }
}

/// Offset (points, per eye) of the world-anchored stereo HUD relative to the lens centre.
final class HUDOffsetModel: ObservableObject {
    @Published private(set) var offset = CGSize.zero

    func set(_ o: CGSize) {
        if abs(o.width - offset.width) < 0.4 && abs(o.height - offset.height) < 0.4 { return }
        offset = o
    }
}

/// Which HUD element the pointer/gaze is over and the gaze-dwell progress.
final class HoverModel: ObservableObject {
    @Published var hoveredID: String?
    @Published var dwell: Double = 0
}

/// Hand/person mask used to cut the floating UI wherever your hand is in front of it.
final class HandMaskModel: ObservableObject {
    @Published var image: CGImage?
    var enabled = true
}

/// Low-frequency status shown in the settings panel.
struct CoreStatus: Equatable {
    var fps: Int = 0
    var thermal: String = "Nominal"
    var tracking: String = "Starting…"
    var lidar = false
    var personSegmentation = false
    var meshAnchors = 0
    var planes = 0
    var handsVisible = false
    var renderScale: Float = 1
}

/// Registry of gaze/hand-selectable HUD elements, in the "hud" coordinate space.
final class HUDRegistry {
    private struct Entry { var frame: CGRect; var action: () -> Void; var owner: UUID }
    private var entries: [String: Entry] = [:]

    func register(_ id: String, frame: CGRect, owner: UUID, action: @escaping () -> Void) {
        entries[id] = Entry(frame: frame, action: action, owner: owner)
    }

    func updateFrame(_ id: String, frame: CGRect, owner: UUID) {
        guard var e = entries[id], e.owner == owner else { return }
        e.frame = frame
        entries[id] = e
    }

    func updateAction(_ id: String, owner: UUID, action: @escaping () -> Void) {
        guard var e = entries[id], e.owner == owner else { return }
        e.action = action
        entries[id] = e
    }

    func remove(_ id: String, owner: UUID) {
        if entries[id]?.owner == owner { entries[id] = nil }
    }

    func removeAll() { entries.removeAll() }

    func hit(_ p: CGPoint) -> String? {
        var best: (String, CGFloat)?
        for (id, e) in entries where e.frame.insetBy(dx: -8, dy: -8).contains(p) {
            let area = e.frame.width * e.frame.height
            if best == nil || area < best!.1 { best = (id, area) }
        }
        return best?.0
    }

    func fire(_ id: String) { entries[id]?.action() }
}
