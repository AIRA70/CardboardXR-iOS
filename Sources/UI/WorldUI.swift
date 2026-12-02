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

    static func image(for kind: UIItem.Kind, hover: Bool) -> UIImage {
        let sz = size(of: kind)
        return renderer(sz).image { c in
            let ctx = c.cgContext
            let rect = CGRect(origin: .zero, size: sz)
            switch kind {
            case .button(let title, let symbol, let selected, let tint):
                if hover {
                    UIColor(white: 1, alpha: 0.35).setFill()
                    UIBezierPath(roundedRect: rect, cornerRadius: sz.height / 2).fill()
                    return
                }
                glass(ctx, rect: rect, radius: sz.height / 2, tint: selected ? (tint ?? .systemBlue) : tint?.withAlphaComponent(0.45), strength: 1)
                var x: CGFloat = 12
                if let symbol, let img = symbolImage(symbol, size: 17) {
                    let w: CGFloat = title == nil ? sz.width - 24 : 20
                    let r = CGRect(x: x + (w - img.size.width) / 2, y: (sz.height - img.size.height) / 2, width: img.size.width, height: img.size.height)
                    img.draw(in: r)
                    x += 27
                }
                if let title {
                    let attrs: [NSAttributedString.Key: Any] = [.font: font(15, bold: false), .foregroundColor: UIColor.white]
                    let ts = (title as NSString).size(withAttributes: attrs)
                    let tx = symbol == nil ? (sz.width - ts.width) / 2 : x
                    (title as NSString).draw(at: CGPoint(x: tx, y: (sz.height - ts.height) / 2), withAttributes: attrs)
                }
            case .label(let text, let size, _, let bold):
                if hover { return }
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [.font: font(size, bold: bold), .foregroundColor: UIColor.white, .paragraphStyle: p]
                (text as NSString).draw(with: rect.insetBy(dx: 4, dy: 4), options: [.usesLineFragmentOrigin], attributes: attrs, context: nil)
            case .swatch(let color, let selected):
                if hover {
                    UIColor(white: 1, alpha: 0.4).setFill()
                    UIBezierPath(ovalIn: rect).fill()
                    return
                }
                color.setFill()
                UIBezierPath(ovalIn: rect.insetBy(dx: 5, dy: 5)).fill()
                UIColor.white.withAlphaComponent(selected ? 1 : 0.5).setStroke()
                let ring = UIBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
                ring.lineWidth = selected ? 3 : 1.5
                ring.stroke()
            case .tile(let title, let subtitle, let symbol, let tint):
                if hover {
                    UIColor(white: 1, alpha: 0.3).setFill()
                    UIBezierPath(roundedRect: rect, cornerRadius: 26).fill()
                    return
                }
                glass(ctx, rect: rect, radius: 26, tint: nil, strength: 1)
                let circle = CGRect(x: (sz.width - 60) / 2, y: 14, width: 60, height: 60)
                glass(ctx, rect: circle, radius: 30, tint: tint, strength: 1)
                if let img = symbolImage(symbol, size: 26) {
                    img.draw(in: CGRect(x: circle.midX - img.size.width / 2, y: circle.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
                }
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                (title as NSString).draw(with: CGRect(x: 6, y: 82, width: sz.width - 12, height: 20), options: [.usesLineFragmentOrigin],
                                         attributes: [.font: font(14, bold: true), .foregroundColor: UIColor.white, .paragraphStyle: p], context: nil)
                (subtitle as NSString).draw(with: CGRect(x: 8, y: 103, width: sz.width - 16, height: 42), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                            attributes: [.font: font(10, bold: false), .foregroundColor: UIColor(white: 1, alpha: 0.8), .paragraphStyle: p], context: nil)
            }
        }
    }
}

// MARK: - Panel

/// A floating glass panel that lives at a fixed place in the room.
final class WorldPanel {
    let node = SCNNode()
    private let content = SCNNode()
    private let background = SCNNode()

    private struct Entry {
        let item: UIItem
        let node: SCNNode
        let hoverNode: SCNNode?
        let rect: CGRect // panel-local metres; origin bottom-left, y up
    }
    private var entries: [Entry] = []
    private var signature = 0
    private(set) var size = CGSize.zero // metres
    var metresPerPoint: Float = 0.0007

    init() {
        node.addChildNode(background)
        node.addChildNode(content)
        node.name = "worldPanel"
    }

    private static func material(_ image: UIImage) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = image
        m.isDoubleSided = true
        m.writesToDepthBuffer = true
        m.readsFromDepthBuffer = true
        return m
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
            // Same layout: refresh closures (they may capture new values).
            let flat = rows.flatMap { $0 }
            for (idx, e) in entries.enumerated() {
                if let fresh = flat.first(where: { $0.id == e.item.id }) {
                    entries[idx] = Entry(item: fresh, node: e.node, hoverNode: e.hoverNode, rect: e.rect)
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

        let bgPlane = SCNPlane(width: W * k, height: H * k)
        bgPlane.firstMaterial = WorldPanel.material(UIDraw.panelBackground(size: CGSize(width: W, height: H)))
        background.geometry = bgPlane
        background.renderingOrder = 100

        var y = pad
        for (ri, row) in rows.enumerated() {
            let (rw, rh, sizes) = rowSizes[ri]
            var x = (W - rw) / 2
            for (ii, item) in row.enumerated() {
                let s = sizes[ii]
                let cx = x + s.width / 2, cy = y + rh / 2
                let plane = SCNPlane(width: s.width * k, height: s.height * k)
                plane.firstMaterial = WorldPanel.material(UIDraw.image(for: item.kind, hover: false))
                let n = SCNNode(geometry: plane)
                n.simdPosition = SIMD3<Float>(Float((cx - W / 2) * k), Float((H / 2 - cy) * k), 0.003)
                n.renderingOrder = 101
                content.addChildNode(n)
                var hoverNode: SCNNode?
                if item.interactive {
                    let hp = SCNPlane(width: s.width * k, height: s.height * k)
                    hp.firstMaterial = WorldPanel.material(UIDraw.image(for: item.kind, hover: true))
                    let hn = SCNNode(geometry: hp)
                    hn.simdPosition = SIMD3<Float>(0, 0, 0.001)
                    hn.renderingOrder = 102
                    hn.opacity = 0
                    n.addChildNode(hn)
                    hoverNode = hn
                }
                let rect = CGRect(x: (x - W / 2) * k, y: (H / 2 - (y + rh / 2) - s.height / 2) * k, width: s.width * k, height: s.height * k)
                entries.append(Entry(item: item, node: n, hoverNode: hoverNode, rect: rect))
                x += s.width + gap
            }
            y += rh + rowGap
        }
        node.enumerateHierarchy { n, _ in n.castsShadow = false }
    }

    /// Intersect a world ray with the panel plane. Returns local point (metres) and distance.
    func intersect(origin: SIMD3<Float>, direction: SIMD3<Float>) -> (SIMD2<Float>, Float)? {
        guard !node.isHidden else { return nil }
        let lo = node.simdConvertPosition(origin, from: nil)
        let ld = node.simdConvertVector(direction, from: nil)
        guard abs(ld.z) > 1e-5 else { return nil }
        let t = -lo.z / ld.z
        guard t > 0 else { return nil }
        let p = lo + ld * t
        guard abs(p.x) <= Float(size.width) / 2 + 0.01, abs(p.y) <= Float(size.height) / 2 + 0.01 else { return nil }
        return (SIMD2(p.x, p.y), t)
    }

    func localPoint(_ world: SIMD3<Float>) -> SIMD3<Float> { node.simdConvertPosition(world, from: nil) }

    func item(at p: SIMD2<Float>) -> UIItem? {
        let pt = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        return entries.first { $0.item.interactive && $0.rect.insetBy(dx: -0.004, dy: -0.004).contains(pt) }?.item
    }

    func contains(_ p: SIMD2<Float>) -> Bool {
        abs(p.x) <= Float(size.width) / 2 && abs(p.y) <= Float(size.height) / 2
    }

    func setHover(_ id: String?, dwell: Float) {
        for e in entries {
            guard let hn = e.hoverNode else { continue }
            let on = e.item.id == id
            hn.opacity = on ? CGFloat(0.45 + 0.55 * dwell) : 0
            e.node.simdScale = SIMD3<Float>(repeating: on ? 1.06 : 1)
        }
    }

    func fire(_ id: String) {
        entries.first { $0.item.id == id }?.item.action?()
    }
}

// MARK: - Controller

/// Owns the floating panel: placement, gaze / hand / poke / tap selection, dwell and the VR reticle.
/// A floating panel in the room: the main menu, or a widget such as a timer.
final class FloatingWindow {
    let id: String
    let panel = WorldPanel()
    var rows: () -> [UIRow]
    /// Called every frame (timers count down here).
    var onTick: ((TimeInterval) -> Void)?
    /// Keeps the widget behind this window alive while it is open.
    var owner: AnyObject?
    /// Optional page under the toolbar (a browser).
    var surface: WindowSurface? {
        didSet {
            oldValue?.node.removeFromParentNode()
            if let surface { panel.node.addChildNode(surface.node) }
        }
    }
    var onClose: (() -> Void)?
    fileprivate var lastRows: TimeInterval = 0

    func markDirty() { lastRows = 0 }

    init(id: String, rows: @escaping () -> [UIRow]) {
        self.id = id
        self.rows = rows
    }
}

/// Owns every floating window: placement, moving them (pinch or drag their glass), gaze / finger /
/// poke / tap selection, dwell, and the VR reticle.
final class WorldUIController {
    private unowned let core: XRCore
    let main: FloatingWindow
    var panel: WorldPanel { main.panel }
    private(set) var windows: [FloatingWindow] = []
    let root = SCNNode()
    private let reticle = SCNNode()
    private let cursor = SCNNode()
    private(set) var hoveredID: String?
    private var hoveredWindow: FloatingWindow?
    private var dwellStart: TimeInterval = 0
    private var dwellFired = false
    private var pokeArmed = [true, true]
    private var placed = false

    private enum Drag {
        case gaze(distance: Float)                    // VR: the window rides on your gaze
        case hand(index: Int, offset: SIMD3<Float>)   // AR: follows your pinch
        case touch(distance: Float, offset: SIMD3<Float>)
    }
    private var drag: (FloatingWindow, Drag)?
    private var touchWindow: FloatingWindow?

    /// A pinch / touch / gaze-pinch on a page: moving scrolls it, letting go without moving taps.
    private enum GestureSource { case hand(Int), gaze, touch }
    private struct SurfaceGesture {
        let window: FloatingWindow
        let source: GestureSource
        let start: SIMD2<Float>
        var last: SIMD2<Float>
        var travelled: Float
    }
    private var surfaceGesture: SurfaceGesture?
    private var pokeSurfaceArmed = [true, true]

    var hidden = false { didSet { main.panel.node.isHidden = hidden } }

    init(core: XRCore) {
        self.core = core
        main = FloatingWindow(id: "main", rows: { [unowned core] in core.panelRows() })
        windows = [main]
        root.addChildNode(main.panel.node)

        let ring = SCNTorus(ringRadius: 0.006, pipeRadius: 0.0012)
        ring.firstMaterial = Mat.unlit(.white)
        ring.firstMaterial?.readsFromDepthBuffer = false
        reticle.geometry = ring
        reticle.renderingOrder = 300
        reticle.isHidden = true
        root.addChildNode(reticle)

        let dot = SCNSphere(radius: 0.004)
        dot.firstMaterial = Mat.unlit(.white)
        dot.firstMaterial?.readsFromDepthBuffer = false
        cursor.geometry = dot
        cursor.renderingOrder = 300
        cursor.isHidden = true
        root.addChildNode(cursor)
        reticle.castsShadow = false
        cursor.castsShadow = false
    }

    // MARK: Windows

    /// Adds a window floating in front of you, a little to the side of the menu.
    func open(_ w: FloatingWindow) {
        windows.append(w)
        root.addChildNode(w.panel.node)
        w.panel.metresPerPoint = main.panel.metresPerPoint
        w.panel.update(rows: w.rows())
        let head = core.headTransform
        let f = flatForward(head.forward)
        let right = simd_normalize(simd_cross(f, SIMD3<Float>(0, 1, 0)))
        let n = Float(windows.count - 2)
        let side: Float = n.truncatingRemainder(dividingBy: 2) == 0 ? 1 : -1
        var pos = head.translation + f * 0.6 + right * side * (0.28 + 0.06 * n) + SIMD3<Float>(0, 0.02 * n, 0)
        if let s = w.surface {
            // Browsers are big: further away, toolbar above eye level so the page is centred.
            let wide = s.size.x + 0.05
            let slot = Float(windows.filter { $0.surface != nil }.count - 1)
            let offset = (slot == 0 ? 0 : (slot.truncatingRemainder(dividingBy: 2) == 1 ? 1 : -1) * ceil(slot / 2) * wide)
            pos = head.translation + f * 0.85 + right * offset + SIMD3<Float>(0, s.size.y / 2 - 0.02, 0)
        }
        w.panel.node.simdPosition = pos
        face(w)
    }

    func close(_ w: FloatingWindow) {
        guard w !== main else { hidden = true; return }
        if drag?.0 === w { drag = nil }
        w.panel.node.removeFromParentNode()
        windows.removeAll { $0 === w }
        if let g = surfaceGesture, g.window === w { surfaceGesture = nil }
        w.onClose?()
        w.surface = nil
        w.owner = nil
    }

    private func face(_ w: FloatingWindow) {
        w.panel.node.simdLook(at: core.headPosition, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
    }

    /// Put the menu in front of you (yaw only), at a fixed spot in the room.
    func place() {
        let head = core.headTransform
        let f = flatForward(head.forward)
        let demo = core.activeDemo
        let lowered = core.currentDemo != .lobby && !core.showSettings
        let distance: Float = lowered ? 0.55 : 0.7
        let drop: Float = lowered ? demo.panelDrop : 0.1
        let pos = head.translation + f * distance + SIMD3<Float>(0, -drop, 0)
        main.panel.node.simdPosition = pos
        face(main)
        placed = true
        hidden = false
    }

    func summon() {
        let d = simd_distance(main.panel.node.simdWorldPosition, core.headPosition)
        let toPanel = simd_normalize(main.panel.node.simdWorldPosition - core.headPosition)
        let facing = simd_dot(toPanel, simd_normalize(core.headTransform.forward)) > 0.6
        // Only ever brings the menu back (it used to toggle it off, which looked like it vanished at random).
        if hidden || d > 1.5 || !facing { place() }
    }

    /// Nearest window hit by a ray.
    private func hit(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> (FloatingWindow, SIMD2<Float>, Float)? {
        var best: (FloatingWindow, SIMD2<Float>, Float)?
        for w in windows where !w.panel.node.isHidden {
            if let (p, t) = w.panel.intersect(origin: o, direction: d), t > 0, best == nil || t < best!.2 {
                best = (w, p, t)
            }
        }
        return best
    }

    /// Where a ray meets a window's page (uv 0...1 from top-left), even just outside it when `clamp`.
    private func surfaceUV(_ w: FloatingWindow, _ o: SIMD3<Float>, _ d: SIMD3<Float>, clamp: Bool = false) -> (SIMD2<Float>, Float)? {
        guard let s = w.surface, !w.panel.node.isHidden else { return nil }
        let lo = s.node.simdConvertPosition(o, from: nil)
        let ld = s.node.simdConvertVector(d, from: nil)
        guard abs(ld.z) > 1e-5 else { return nil }
        let t = -lo.z / ld.z
        guard t > 0 else { return nil }
        let p = lo + ld * t
        let uv = SIMD2<Float>(p.x / s.size.x + 0.5, 0.5 - p.y / s.size.y)
        if !clamp && (uv.x < 0 || uv.x > 1 || uv.y < 0 || uv.y > 1) { return nil }
        return (uv, t * simd_length(d))
    }

    private func surfaceHit(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> (FloatingWindow, SIMD2<Float>, Float)? {
        var best: (FloatingWindow, SIMD2<Float>, Float)?
        for w in windows {
            if let (uv, t) = surfaceUV(w, o, d), best == nil || t < best!.2 { best = (w, uv, t) }
        }
        return best
    }

    /// True if a page is nearer along this ray than any toolbar / panel.
    private func pageFirst(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> (FloatingWindow, SIMD2<Float>)? {
        guard let s = surfaceHit(o, d) else { return nil }
        if let p = hit(o, d), p.2 * simd_length(d) < s.2 - 0.002 { return nil }
        return (s.0, s.1)
    }

    private func moveSurfaceGesture(_ o: SIMD3<Float>, _ d: SIMD3<Float>) {
        guard var g = surfaceGesture, let (uv, _) = surfaceUV(g.window, o, d, clamp: true) else { return }
        let delta = uv - g.last
        g.travelled += simd_length(delta)
        g.last = uv
        surfaceGesture = g
        // Drag the page like on a phone: content follows your finger.
        if g.travelled > 0.015 { g.window.surface?.scroll(by: -delta) }
    }

    private func endSurfaceGesture() {
        guard let g = surfaceGesture else { return }
        surfaceGesture = nil
        if g.travelled <= 0.015 { g.window.surface?.tap(at: g.start) }
    }

    // MARK: Per frame

    func tick(now: TimeInterval) {
        if !placed, case .normal = core.trackingState { place() }

        let mpp = 0.0007 * max(0.6, min(1.6, core.settings.hudScale))
        for w in windows {
            w.onTick?(now)
            if now - w.lastRows > 0.15 {
                w.lastRows = now
                w.panel.metresPerPoint = mpp
                w.panel.update(rows: w.rows())
            }
            if let s = w.surface {
                // The page hangs just under its toolbar.
                s.node.simdPosition = SIMD3<Float>(0, -(Float(w.panel.size.height) / 2 + 0.008 + s.size.y / 2), 0)
                s.tick(now: now)
            }
        }
        // Gaze-pinch on a page scrolls as you move your head.
        if let g = surfaceGesture, case .gaze = g.source {
            let (o, d) = core.gazeRay
            moveSurfaceGesture(o, d)
        }

        updateDrag()

        let vr = core.settings.mode == .cardboard
        var hover: String?
        var hoverWin: FloatingWindow?
        var hitPoint: SIMD3<Float>?

        if vr {
            let (o, d) = core.gazeRay
            if let (w, p, t) = hit(o, d) {
                hover = w.panel.item(at: p)?.id
                hoverWin = w
                hitPoint = o + d * t
            }
            if hitPoint == nil, let (_, _, t) = surfaceHit(o, d) { hitPoint = o + d * t }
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
                if let (w, p, t) = hit(o, d) {
                    hover = w.panel.item(at: p)?.id
                    hoverWin = w
                    hitPoint = o + d * t
                    cursor.isHidden = false
                    cursor.simdPosition = hitPoint! - d * 0.004
                } else if let (_, _, t) = surfaceHit(o, d) {
                    cursor.isHidden = false
                    cursor.simdPosition = o + d * (t / simd_length(d)) - d * 0.004
                }
            }
        }
        if drag != nil { hover = nil }

        // Dwell (VR gaze only)
        if hover != hoveredID || hoverWin !== hoveredWindow {
            hoveredID = hover
            hoveredWindow = hoverWin
            dwellStart = now
            dwellFired = false
        }
        var dwell: Float = 0
        if let id = hover, let w = hoverWin, vr, core.settings.dwellSelect, !dwellFired {
            dwell = Float(min(1, (now - dwellStart) / 1.3))
            if dwell >= 1 {
                dwellFired = true
                dwell = 0
                fire(id, in: w)
            }
        }
        for w in windows { w.panel.setHover(w === hoverWin ? hover : nil, dwell: w === hoverWin ? dwell : 0) }

        // Poke: touch a button with your index fingertip.
        for h in core.hands.hands {
            guard h.visible else { pokeArmed[h.index] = true; continue }
            var touching: (FloatingWindow, UIItem)?
            var near = false
            for w in windows where !w.panel.node.isHidden {
                let lp = w.panel.localPoint(h.joint(.indexTip))
                let p2 = SIMD2<Float>(lp.x, lp.y)
                if abs(lp.z) < 0.018, let item = w.panel.item(at: p2) { touching = (w, item) }
                if abs(lp.z) <= 0.035 && w.panel.contains(p2) { near = true }
            }
            if let (w, item) = touching {
                if pokeArmed[h.index] {
                    pokeArmed[h.index] = false
                    fire(item.id, in: w)
                }
            } else if !near {
                pokeArmed[h.index] = true
            }
            // Poke a page with your fingertip to tap it.
            var onPage: (FloatingWindow, SIMD2<Float>)?
            for w in windows {
                guard let s = w.surface, !w.panel.node.isHidden else { continue }
                let lp = s.node.simdConvertPosition(h.joint(.indexTip), from: nil)
                let uv = SIMD2<Float>(lp.x / s.size.x + 0.5, 0.5 - lp.y / s.size.y)
                if abs(lp.z) < 0.015, uv.x >= 0, uv.x <= 1, uv.y >= 0, uv.y <= 1 { onPage = (w, uv) }
            }
            if let (w, uv) = onPage {
                if pokeSurfaceArmed[h.index] {
                    pokeSurfaceArmed[h.index] = false
                    w.surface?.tap(at: uv)
                }
            } else {
                pokeSurfaceArmed[h.index] = true
            }
        }
    }

    private func updateDrag() {
        guard let (w, d) = drag else { return }
        let node = w.panel.node
        switch d {
        case .gaze(let distance):
            let (o, dir) = core.gazeRay
            let target = o + dir * distance
            node.simdPosition += (target - node.simdPosition) * 0.35
        case .hand(let i, let offset):
            let h = core.hands.hands[i]
            guard h.visible else { drag = nil; return }
            let target = h.pinchPoint + offset
            node.simdPosition += (target - node.simdPosition) * 0.4
        case .touch:
            break
        }
        face(w)
    }

    /// Ray from the camera through your fingertip: what the fingertip visually points at.
    private func fingerRay(_ h: TrackedHand) -> (SIMD3<Float>, SIMD3<Float>) {
        let o = core.cameraTransform.translation
        let tip = h.isPinching ? h.pinchPoint : h.joint(.indexTip)
        return (o, simd_normalize(tip - o))
    }

    func fire(_ id: String, in w: FloatingWindow? = nil) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Synth.shared.play("pop", volume: 0.35)
        (w ?? main).panel.fire(id)
        (w ?? main).lastRows = 0 // refresh right away
    }

    // MARK: Gestures

    /// Pinch on a button selects it; pinch on a window's glass (not a button) picks the window up
    /// so you can move it. VR: what you're gazing at. Phone AR: what your finger points at.
    func handlePinchBegan(_ hand: TrackedHand) -> Bool {
        let vr = core.settings.mode == .cardboard
        let (o, d) = vr ? core.gazeRay : fingerRay(hand)
        if let (w, uv) = pageFirst(o, d) {
            surfaceGesture = SurfaceGesture(window: w, source: vr ? .gaze : .hand(hand.index), start: uv, last: uv, travelled: 0)
            return true
        }
        guard let (w, p, t) = hit(o, d) else { return false }
        if let item = w.panel.item(at: p) {
            fire(item.id, in: w)
            return true
        }
        if vr {
            drag = (w, .gaze(distance: t * simd_length(d)))
        } else {
            drag = (w, .hand(index: hand.index, offset: w.panel.node.simdPosition - hand.pinchPoint))
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        return true
    }

    func handlePinchMoved(_ hand: TrackedHand) {
        guard let g = surfaceGesture, case .hand(let i) = g.source, i == hand.index else { return }
        let (o, d) = fingerRay(hand)
        moveSurfaceGesture(o, d)
    }

    func handlePinchEnded(_ hand: TrackedHand) {
        if let g = surfaceGesture {
            switch g.source {
            case .hand(let i) where i == hand.index: endSurfaceGesture()
            case .gaze: endSurfaceGesture()
            default: break
            }
        }
        guard let (_, d) = drag else { return }
        switch d {
        case .gaze: drag = nil
        case .hand(let i, _): if i == hand.index { drag = nil }
        case .touch: break
        }
    }

    // Touch (phone AR): tap buttons; drag a window's glass to move it.
    func touchBegan(origin: SIMD3<Float>, direction: SIMD3<Float>) -> Bool {
        if let (w, uv) = pageFirst(origin, direction) {
            surfaceGesture = SurfaceGesture(window: w, source: .touch, start: uv, last: uv, travelled: 0)
            return true
        }
        guard let (w, p, t) = hit(origin, direction) else { return false }
        touchWindow = w
        if w.panel.item(at: p) == nil {
            drag = (w, .touch(distance: t, offset: w.panel.node.simdPosition - (origin + direction * t)))
        }
        return true
    }

    func touchMoved(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        if let g = surfaceGesture, case .touch = g.source { moveSurfaceGesture(origin, direction); return }
        guard let (w, d) = drag, case .touch(let distance, let offset) = d else { return }
        w.panel.node.simdPosition = origin + direction * distance + offset
        face(w)
    }

    func touchEnded(origin: SIMD3<Float>, direction: SIMD3<Float>, isTap: Bool) {
        if let g = surfaceGesture, case .touch = g.source { endSurfaceGesture(); return }
        if let (_, d) = drag, case .touch = d { drag = nil; touchWindow = nil; return }
        if isTap, let (w, p, _) = hit(origin, direction), let item = w.panel.item(at: p) { fire(item.id, in: w) }
        touchWindow = nil
    }

    /// Viewer button (VR) on whatever you're looking at.
    func handleTap(origin: SIMD3<Float>, direction: SIMD3<Float>) -> Bool {
        if core.settings.mode == .cardboard, let id = hoveredID { fire(id, in: hoveredWindow); return true }
        if let (w, uv) = pageFirst(origin, direction) { w.surface?.tap(at: uv); return true }
        if let (w, p, _) = hit(origin, direction) {
            if let item = w.panel.item(at: p) { fire(item.id, in: w) }
            return true
        }
        return false
    }
}
