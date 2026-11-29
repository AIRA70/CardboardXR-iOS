import SceneKit
import UIKit
import simd

// MARK: - Item model

/// One element of a floating panel.
struct UIItem {
    enum Kind: Hashable {
        case button(title: String?, symbol: String?, selected: Bool, tint: UIColor?)
        case label(String, size: CGFloat, width: CGFloat?, bold: Bool)
        case swatch(UIColor, selected: Bool)
        case tile(title: String, subtitle: String, symbol: String, tint: UIColor)
    }

    let id: String
    let kind: Kind
    var action: (() -> Void)?

    static func button(_ id: String, _ title: String? = nil, symbol: String? = nil, selected: Bool = false,
                       tint: UIColor? = nil, action: @escaping () -> Void) -> UIItem {
        UIItem(id: id, kind: .button(title: title, symbol: symbol, selected: selected, tint: tint), action: action)
    }

    static func label(_ id: String, _ text: String, size: CGFloat = 14, width: CGFloat? = nil, bold: Bool = false) -> UIItem {
        UIItem(id: id, kind: .label(text, size: size, width: width, bold: bold), action: nil)
    }

    static func swatch(_ id: String, _ color: UIColor, selected: Bool, action: @escaping () -> Void) -> UIItem {
        UIItem(id: id, kind: .swatch(color, selected: selected), action: action)
    }

    static func tile(_ id: String, title: String, subtitle: String, symbol: String, tint: UIColor, action: @escaping () -> Void) -> UIItem {
        UIItem(id: id, kind: .tile(title: title, subtitle: subtitle, symbol: symbol, tint: tint), action: action)
    }

    var interactive: Bool { action != nil }
}

typealias UIRow = [UIItem]

/// Stepper row helper: label, −, value, +.
func stepperRow(_ id: String, _ label: String, _ value: String, dec: @escaping () -> Void, inc: @escaping () -> Void) -> UIRow {
    [.label(id + ".l", label, size: 13, width: 130),
     .button(id + ".dec", symbol: "minus", action: dec),
     .label(id + ".v", value, size: 14, width: 86, bold: true),
     .button(id + ".inc", symbol: "plus", action: inc)]
}

// MARK: - Drawing (glass look; the compositor frosts the camera behind translucent pixels)

enum UIDraw {
    static let scale: CGFloat = 2.5

    static func font(_ size: CGFloat, bold: Bool) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: bold ? .bold : .semibold)
        if let d = base.fontDescriptor.withDesign(.rounded) { return UIFont(descriptor: d, size: size) }
        return base
    }

    static func symbolImage(_ name: String, size: CGFloat) -> UIImage? {
        let cfg = UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        return UIImage(systemName: name, withConfiguration: cfg)?.withTintColor(.white, renderingMode: .alwaysOriginal)
    }

    static func size(of kind: UIItem.Kind) -> CGSize {
        switch kind {
        case .button(let title, let symbol, _, _):
            var w: CGFloat = 24
            if symbol != nil { w += 20 }
            if let title {
                if symbol != nil { w += 7 }
                w += (title as NSString).size(withAttributes: [.font: font(15, bold: false)]).width
            }
            return CGSize(width: max(46, ceil(w)), height: 44)
        case .label(let text, let size, let width, let bold):
            let f = font(size, bold: bold)
            let maxW = width ?? 560
            let r = (text as NSString).boundingRect(with: CGSize(width: maxW, height: 400), options: [.usesLineFragmentOrigin],
                                                    attributes: [.font: f], context: nil)
            return CGSize(width: width ?? ceil(r.width) + 8, height: max(28, ceil(r.height) + 8))
        case .swatch:
            return CGSize(width: 40, height: 40)
        case .tile:
            return CGSize(width: 128, height: 150)
        }
    }

    private static func renderer(_ size: CGSize) -> UIGraphicsImageRenderer {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt)
    }

    /// Frosted glass slab with a bright rim and a soft top highlight.
    static func glass(_ ctx: CGContext, rect: CGRect, radius: CGFloat, tint: UIColor?, strength: CGFloat) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        ctx.saveGState()
        path.addClip()
        let base = (tint ?? UIColor.white).withAlphaComponent((tint == nil ? 0.16 : 0.5) * strength)
        base.setFill()
        ctx.fill(rect)
        let colors = [UIColor(white: 1, alpha: 0.30 * strength).cgColor, UIColor(white: 1, alpha: 0.0).cgColor] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.55), options: [])
        }
        ctx.restoreGState()
        UIColor(white: 1, alpha: 0.55 * strength).setStroke()
        let rim = UIBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: radius)
        rim.lineWidth = 1.5
        rim.stroke()
    }

    static func panelBackground(size: CGSize) -> UIImage {
        renderer(size).image { c in
            glass(c.cgContext, rect: CGRect(origin: .zero, size: size), radius: 30, tint: nil, strength: 0.8)
        }
    }

    /// Content only (icons, text, colour dots). The liquid glass itself is drawn by the compositor.
    static func image(for kind: UIItem.Kind) -> UIImage {
        let sz = size(of: kind)
        return renderer(sz).image { c in
            let rect = CGRect(origin: .zero, size: sz)
            switch kind {
            case .button(let title, let symbol, _, _):
                var x: CGFloat = 12
                if let symbol, let img = symbolImage(symbol, size: 17) {
                    let w: CGFloat = title == nil ? sz.width - 24 : 20
                    img.draw(in: CGRect(x: x + (w - img.size.width) / 2, y: (sz.height - img.size.height) / 2, width: img.size.width, height: img.size.height))
                    x += 27
                }
                if let title {
                    let attrs: [NSAttributedString.Key: Any] = [.font: font(15, bold: false), .foregroundColor: UIColor.white]
                    let ts = (title as NSString).size(withAttributes: attrs)
                    let tx = symbol == nil ? (sz.width - ts.width) / 2 : x
                    (title as NSString).draw(at: CGPoint(x: tx, y: (sz.height - ts.height) / 2), withAttributes: attrs)
                }
            case .label(let text, let size, _, let bold):
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [.font: font(size, bold: bold), .foregroundColor: UIColor.white, .paragraphStyle: p]
                (text as NSString).draw(with: rect.insetBy(dx: 4, dy: 4), options: [.usesLineFragmentOrigin], attributes: attrs, context: nil)
            case .swatch(let color, let selected):
                color.setFill()
                UIBezierPath(ovalIn: rect.insetBy(dx: 8, dy: 8)).fill()
                if selected {
                    UIColor.white.setStroke()
                    let ring = UIBezierPath(ovalIn: rect.insetBy(dx: 4.5, dy: 4.5))
                    ring.lineWidth = 2.5
                    ring.stroke()
                }
            case .tile(let title, let subtitle, let symbol, let tint):
                let circle = CGRect(x: (sz.width - 58) / 2, y: 14, width: 58, height: 58)
                tint.withAlphaComponent(0.55).setFill()
                UIBezierPath(ovalIn: circle).fill()
                UIColor(white: 1, alpha: 0.5).setStroke()
                let rim = UIBezierPath(ovalIn: circle.insetBy(dx: 0.75, dy: 0.75))
                rim.lineWidth = 1.5
                rim.stroke()
                if let img = symbolImage(symbol, size: 26) {
                    img.draw(in: CGRect(x: circle.midX - img.size.width / 2, y: circle.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
                }
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                (title as NSString).draw(with: CGRect(x: 6, y: 82, width: sz.width - 12, height: 20), options: [.usesLineFragmentOrigin],
                                         attributes: [.font: font(14, bold: true), .foregroundColor: UIColor.white, .paragraphStyle: p], context: nil)
                (subtitle as NSString).draw(with: CGRect(x: 8, y: 103, width: sz.width - 16, height: 42), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                            attributes: [.font: font(10, bold: false), .foregroundColor: UIColor(white: 1, alpha: 0.85), .paragraphStyle: p], context: nil)
            }
        }
    }
}

// MARK: - Panel

/// A floating liquid-glass panel that lives at a fixed place in the room (move it by its grab bar).
final class WorldPanel {
    let node = SCNNode()
    private let content = SCNNode()

    struct GlassItem {
        let rect: CGRect      // panel-local metres, origin bottom-left, y up
        let tint: SIMD4<Float>
        let id: String
    }
    private struct Entry {
        let item: UIItem
        let node: SCNNode
        let rect: CGRect
    }
    private var entries: [Entry] = []
    private var signature = 0
    private(set) var size = CGSize.zero // metres
    private(set) var glassItems: [GlassItem] = []
    var metresPerPoint: Float = 0.0007

    /// Grab bar under the panel (panel-local metres).
    var handleRect: CGRect {
        let w: CGFloat = 0.09, h: CGFloat = 0.014
        return CGRect(x: -w / 2, y: -size.height / 2 - 0.012 - h, width: w, height: h)
    }

    init() {
        node.addChildNode(content)
        node.name = "worldPanel"
    }

    private static func material(_ image: UIImage) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = image
        m.isDoubleSided = true
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        return m
    }

    private static func rgba(_ c: UIColor, _ amount: Float) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        // linear-ish for the compositor
        return SIMD4(Float(r * r), Float(g * g), Float(b * b), amount)
    }

    /// Rebuild only if the content changed; otherwise just refresh the actions.
    func update(rows: [UIRow]) {
        var h = Hasher()
        h.combine(metresPerPoint)
        for r in rows {
            h.combine(r.count)
            for i in r { h.combine(i.id); h.combine(i.kind) }
        }
        let sig = h.finalize()
        if sig == signature {
            let flat = rows.flatMap { $0 }
            for (idx, e) in entries.enumerated() {
                if let fresh = flat.first(where: { $0.id == e.item.id }) {
                    entries[idx] = Entry(item: fresh, node: e.node, rect: e.rect)
                }
            }
            return
        }
        signature = sig
        rebuild(rows)
    }

    private func rebuild(_ rows: [UIRow]) {
        content.childNodes.forEach { $0.removeFromParentNode() }
        entries.removeAll()
        glassItems.removeAll()
        let pad: CGFloat = 16, gap: CGFloat = 8, rowGap: CGFloat = 10
        let rowSizes: [(CGFloat, CGFloat, [CGSize])] = rows.map { r in
            let sizes = r.map { UIDraw.size(of: $0.kind) }
            let w = sizes.reduce(0) { $0 + $1.width } + gap * CGFloat(max(0, sizes.count - 1))
            let h = sizes.map { $0.height }.max() ?? 0
            return (w, h, sizes)
        }
        let W = (rowSizes.map { $0.0 }.max() ?? 100) + pad * 2
        let H = rowSizes.reduce(0) { $0 + $1.1 } + rowGap * CGFloat(max(0, rows.count - 1)) + pad * 2
        let k = CGFloat(metresPerPoint)
        size = CGSize(width: W * k, height: H * k)

        var y = pad
        for (ri, row) in rows.enumerated() {
            let (rw, rh, sizes) = rowSizes[ri]
            var x = (W - rw) / 2
            for (ii, item) in row.enumerated() {
                let s = sizes[ii]
                let cx = x + s.width / 2, cy = y + rh / 2
                let plane = SCNPlane(width: s.width * k, height: s.height * k)
                plane.firstMaterial = WorldPanel.material(UIDraw.image(for: item.kind))
                let n = SCNNode(geometry: plane)
                n.simdPosition = SIMD3<Float>(Float((cx - W / 2) * k), Float((H / 2 - cy) * k), 0.0015)
                n.renderingOrder = 101
                content.addChildNode(n)
                let rect = CGRect(x: (x - W / 2) * k, y: (H / 2 - (y + rh / 2) - s.height / 2) * k, width: s.width * k, height: s.height * k)
                entries.append(Entry(item: item, node: n, rect: rect))
                if item.interactive {
                    var tint = SIMD4<Float>(0, 0, 0, 0)
                    switch item.kind {
                    case .button(_, _, let selected, let t):
                        if selected { tint = WorldPanel.rgba(t ?? .systemBlue, 0.65) }
                        else if let t { tint = WorldPanel.rgba(t, 0.25) }
                    default: break
                    }
                    glassItems.append(GlassItem(rect: rect, tint: tint, id: item.id))
                }
                x += s.width + gap
            }
            y += rh + rowGap
        }
        node.enumerateHierarchy { n, _ in
            n.castsShadow = false
            n.categoryBitMask = Category.ui
        }
    }

    /// Intersect a world ray with the panel plane. Returns local point (metres) and distance.
    func intersect(origin: SIMD3<Float>, direction: SIMD3<Float>, includeHandle: Bool = true) -> (SIMD2<Float>, Float)? {
        guard !node.isHidden else { return nil }
        let lo = node.simdConvertPosition(origin, from: nil)
        let ld = node.simdConvertVector(direction, from: nil)
        guard abs(ld.z) > 1e-5 else { return nil }
        let t = -lo.z / ld.z
        guard t > 0 else { return nil }
        let p = SIMD2<Float>(lo.x + ld.x * t, lo.y + ld.y * t)
        guard contains(p) || (includeHandle && onHandle(p)) else { return nil }
        return (p, t)
    }

    func localPoint(_ world: SIMD3<Float>) -> SIMD3<Float> { node.simdConvertPosition(world, from: nil) }

    func item(at p: SIMD2<Float>) -> UIItem? {
        let pt = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        return entries.first { $0.item.interactive && $0.rect.insetBy(dx: -0.004, dy: -0.004).contains(pt) }?.item
    }

    func contains(_ p: SIMD2<Float>) -> Bool {
        abs(p.x) <= Float(size.width) / 2 + 0.005 && abs(p.y) <= Float(size.height) / 2 + 0.005
    }

    func onHandle(_ p: SIMD2<Float>) -> Bool {
        handleRect.insetBy(dx: -0.03, dy: -0.018).contains(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
    }

    func setHover(_ id: String?) {
        for e in entries where e.item.interactive {
            e.node.simdScale = SIMD3<Float>(repeating: e.item.id == id ? 1.06 : 1)
        }
    }

    func fire(_ id: String) {
        entries.first { $0.item.id == id }?.item.action?()
    }
}

// MARK: - Controller

/// Owns the floating panel: placement, moving it by its grab bar, gaze / hand / poke / tap selection,
/// dwell, the VR reticle, and the data the compositor needs to draw the liquid glass.
final class WorldUIController {
    private unowned let core: XRCore
    let panel = WorldPanel()
    let root = SCNNode()
    private let reticle = SCNNode()
    private let dwellRing = SCNNode()
    private let cursor = SCNNode()
    private(set) var hoveredID: String?
    private var dwellStart: TimeInterval = 0
    private var dwellFired = false
    private var pokeArmed = [true, true]
    private var lastRows: TimeInterval = 0
    private var placed = false

    private enum Drag {
        case gaze(distance: Float)                     // VR: panel rides on your gaze
        case hand(index: Int, offset: SIMD3<Float>)    // panel follows your pinch
        case touch(distance: Float, offset: SIMD3<Float>)
    }
    private var drag: Drag?
    var isDragging: Bool { drag != nil }

    var hidden = false { didSet { panel.node.isHidden = hidden } }

    init(core: XRCore) {
        self.core = core
        root.addChildNode(panel.node)

        let ring = SCNTorus(ringRadius: 0.006, pipeRadius: 0.0012)
        ring.firstMaterial = Mat.unlit(.white)
        ring.firstMaterial?.readsFromDepthBuffer = false
        reticle.geometry = ring
        reticle.renderingOrder = 300
        reticle.isHidden = true
        root.addChildNode(reticle)

        let ring2 = SCNTorus(ringRadius: 0.0095, pipeRadius: 0.0013)
        ring2.firstMaterial = Mat.unlit(UIColor.white.withAlphaComponent(0.9))
        ring2.firstMaterial?.readsFromDepthBuffer = false
        dwellRing.geometry = ring2
        dwellRing.renderingOrder = 300
        reticle.addChildNode(dwellRing)

        let dot = SCNSphere(radius: 0.004)
        dot.firstMaterial = Mat.unlit(.white)
        dot.firstMaterial?.readsFromDepthBuffer = false
        cursor.geometry = dot
        cursor.renderingOrder = 300
        cursor.isHidden = true
        root.addChildNode(cursor)
        for n in [reticle, dwellRing, cursor] {
            n.castsShadow = false
            n.categoryBitMask = Category.ui
        }
    }

    /// Put the panel in front of you (yaw only), at a fixed spot in the room.
    func place() {
        let head = core.headTransform
        let f = flatForward(head.forward)
        let demo = core.activeDemo
        let lowered = core.currentDemo != .lobby && !core.showSettings
        let distance: Float = lowered ? 0.55 : 0.7
        let drop: Float = lowered ? demo.panelDrop : 0.1
        let pos = head.translation + f * distance + SIMD3<Float>(0, -drop, 0)
        panel.node.simdPosition = pos
        face()
        placed = true
        hidden = false
    }

    private func face() {
        panel.node.simdLook(at: core.headPosition, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
    }

    func summon() {
        let d = simd_distance(panel.node.simdWorldPosition, core.headPosition)
        let toPanel = simd_normalize(panel.node.simdWorldPosition - core.headPosition)
        let facing = simd_dot(toPanel, simd_normalize(core.headTransform.forward)) > 0.6
        if hidden || d > 1.5 || !facing { place() } else { hidden = true }
    }

    // MARK: Glass data for the compositor

    /// Packed exactly like `GlassUniforms` in Shaders.metal (412 floats).
    func glassUniforms(headTransform: simd_float4x4) -> [Float] {
        var out = [Float](repeating: 0, count: 412)
        guard !panel.node.isHidden, panel.size.width > 0 else { return out }
        let m = panel.node.simdWorldTransform.inverse * headTransform
        for c in 0..<4 { for r in 0..<4 { out[c * 4 + r] = m[c][r] } }
        guard out[0..<16].allSatisfy({ $0.isFinite }) else { return [Float](repeating: 0, count: 412) }
        let k = Float(panel.metresPerPoint)
        out[16] = Float(panel.size.width) / 2
        out[17] = Float(panel.size.height) / 2
        out[18] = 30 * k
        out[19] = 1
        let hr = panel.handleRect
        out[20] = Float(hr.midX); out[21] = Float(hr.midY); out[22] = Float(hr.width) / 2; out[23] = Float(hr.height) / 2
        let items = Array(panel.glassItems.prefix(48))
        out[24] = Float(items.count)
        out[25] = Float(items.firstIndex { $0.id == hoveredID } ?? -1)
        for (i, it) in items.enumerated() {
            let b = 28 + i * 4
            out[b] = Float(it.rect.midX); out[b + 1] = Float(it.rect.midY)
            out[b + 2] = Float(it.rect.width) / 2; out[b + 3] = Float(it.rect.height) / 2
            let tb = 28 + 48 * 4 + i * 4
            out[tb] = it.tint.x; out[tb + 1] = it.tint.y; out[tb + 2] = it.tint.z; out[tb + 3] = it.tint.w
        }
        return out
    }

    // MARK: Per frame

    func tick(now: TimeInterval) {
        if !placed, case .normal = core.trackingState { place() }

        if now - lastRows > 0.15 {
            lastRows = now
            panel.metresPerPoint = 0.0007 * max(0.6, min(1.6, core.settings.hudScale))
            panel.update(rows: core.panelRows())
        }

        updateDrag()

        let vr = core.settings.mode == .cardboard
        var hover: String?
        var hitPoint: SIMD3<Float>?

        if vr {
            let (o, d) = core.gazeRay
            if let (p, t) = panel.intersect(origin: o, direction: d) {
                hover = panel.item(at: p)?.id ?? (panel.onHandle(p) ? "__handle" : nil)
                hitPoint = o + d * t
            }
            reticle.isHidden = false
            let at = hitPoint ?? (o + d * 1.2)
            reticle.simdPosition = at - d * 0.004
            reticle.simdLook(at: o, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 1, 0))
            reticle.simdScale = SIMD3<Float>(repeating: (hitPoint != nil ? 1.0 : 0.8) * max(0.6, simd_distance(at, o) / 0.7))
            cursor.isHidden = true
        } else {
            reticle.isHidden = true
            cursor.isHidden = true
            if let i = core.hands.primaryIndex {
                let (o, d) = fingerRay(core.hands.hands[i])
                if let (p, t) = panel.intersect(origin: o, direction: d) {
                    hover = panel.item(at: p)?.id ?? (panel.onHandle(p) ? "__handle" : nil)
                    hitPoint = o + d * t
                    cursor.isHidden = false
                    cursor.simdPosition = hitPoint! - d * 0.004
                }
            }
        }
        if drag != nil { hover = "__handle" }

        if hover != hoveredID {
            hoveredID = hover
            dwellStart = now
            dwellFired = false
        }
        var dwell: Float = 0
        if let id = hover, id != "__handle", vr, core.settings.dwellSelect, !dwellFired {
            dwell = Float(min(1, (now - dwellStart) / 1.3))
            if dwell >= 1 {
                dwellFired = true
                dwell = 0
                fire(id)
            }
        }
        dwellRing.isHidden = dwell <= 0.02
        dwellRing.simdScale = SIMD3<Float>(repeating: 0.4 + 0.6 * dwell)
        panel.setHover(hover)

        // Poke: touch a button with your index fingertip.
        for h in core.hands.hands {
            guard h.visible, !panel.node.isHidden else { pokeArmed[h.index] = true; continue }
            let lp = panel.localPoint(h.joint(.indexTip))
            let p2 = SIMD2<Float>(lp.x, lp.y)
            if abs(lp.z) < 0.018, let item = panel.item(at: p2) {
                if pokeArmed[h.index] {
                    pokeArmed[h.index] = false
                    fire(item.id)
                }
            } else if abs(lp.z) > 0.035 || !panel.contains(p2) {
                pokeArmed[h.index] = true
            }
        }
    }

    private func updateDrag() {
        guard let d = drag else { return }
        switch d {
        case .gaze(let distance):
            let (o, dir) = core.gazeRay
            let target = o + dir * distance + SIMD3<Float>(0, 0.05, 0)
            panel.node.simdPosition += (target - panel.node.simdPosition) * 0.35
        case .hand(let i, let offset):
            let h = core.hands.hands[i]
            guard h.visible else { drag = nil; return }
            let target = h.pinchPoint + offset
            panel.node.simdPosition += (target - panel.node.simdPosition) * 0.35
        case .touch:
            break // moved by touchMoved
        }
        face()
    }

    /// Ray from the camera through your fingertip: what the fingertip visually points at.
    private func fingerRay(_ h: TrackedHand) -> (SIMD3<Float>, SIMD3<Float>) {
        let o = core.cameraTransform.translation
        let tip = h.isPinching ? h.pinchPoint : h.joint(.indexTip)
        return (o, simd_normalize(tip - o))
    }

    func fire(_ id: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Synth.shared.play("pop", volume: 0.35)
        panel.fire(id)
        lastRows = 0
    }

    /// Pinch: selects a button, or grabs the bar under the panel (or its empty glass) to move it.
    func handlePinchBegan(_ hand: TrackedHand) -> Bool {
        let vr = core.settings.mode == .cardboard
        let (o, d) = vr ? core.gazeRay : fingerRay(hand)
        guard let (p, t) = panel.intersect(origin: o, direction: d) else { return false }
        if let item = panel.item(at: p) {
            fire(item.id)
            return true
        }
        // Grab bar or empty glass: move the panel.
        if vr {
            drag = .gaze(distance: t * simd_length(d))
        } else {
            drag = .hand(index: hand.index, offset: panel.node.simdPosition - hand.pinchPoint)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        return true
    }

    /// Returns true if this pinch was moving the panel.
    func handlePinchEnded(_ hand: TrackedHand) -> Bool {
        guard let d = drag else { return false }
        switch d {
        case .gaze, .hand:
            drag = nil
            return true
        case .touch:
            return false
        }
    }

    // Touch (phone AR): tap buttons; drag the grab bar or empty glass to move the panel.
    func touchBegan(origin: SIMD3<Float>, direction: SIMD3<Float>) -> Bool {
        guard let (p, t) = panel.intersect(origin: origin, direction: direction) else { return false }
        if panel.item(at: p) == nil {
            let hit = origin + direction * t
            drag = .touch(distance: t, offset: panel.node.simdPosition - hit)
        }
        return true
    }

    func touchMoved(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        guard case .touch(let distance, let offset)? = drag else { return }
        panel.node.simdPosition = origin + direction * distance + offset
        face()
    }

    func touchEnded(origin: SIMD3<Float>, direction: SIMD3<Float>, isTap: Bool) {
        if case .touch? = drag { drag = nil; return }
        if isTap, let (p, _) = panel.intersect(origin: origin, direction: direction), let item = panel.item(at: p) {
            fire(item.id)
        }
    }

    /// Viewer button (VR) on whatever you're looking at.
    func handleTap(origin: SIMD3<Float>, direction: SIMD3<Float>) -> Bool {
        if core.settings.mode == .cardboard, let id = hoveredID, id != "__handle" { fire(id); return true }
        if let (p, _) = panel.intersect(origin: origin, direction: direction) {
            if let item = panel.item(at: p) { fire(item.id) }
            return true
        }
        return false
    }
}
