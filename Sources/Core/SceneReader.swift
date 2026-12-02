import Foundation
import ARKit
import SceneKit
import Vision
import NaturalLanguage
import Translation
import UIKit
import simd

/// Reads the room through the camera twice a second:
///  - **Clocks:** finds an analogue clock by its numerals (1–12 or Roman), reads the hands, and
///    floats a digital time ("8:34 PM") right beside it.
///  - **Text:** any text that isn't English is translated on the phone (Apple Translation) and the
///    English floats right beside it.
final class SceneReader {
    // Settings (stored separately so older saved settings keep working).
    var readClocks: Bool {
        get { UserDefaults.standard.object(forKey: "CardboardXR.readClocks") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "CardboardXR.readClocks") }
    }
    var translateText: Bool {
        get { UserDefaults.standard.object(forKey: "CardboardXR.translateText") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "CardboardXR.translateText") }
    }

    let overlay = SCNNode()
    let translator = Translator()

    private let queue = DispatchQueue(label: "cardboardxr.reader", qos: .userInitiated)
    private var busy = false
    private var lastRun: TimeInterval = 0

    // MARK: Results

    struct SeenText {
        let text: String
        let language: NLLanguage
        let anchor: SIMD3<Float>      // right edge of the text, middle
        let height: Float             // text height in metres
    }

    struct SeenClock {
        let hour: Int                 // 0...11
        let minute: Int
        let center: SIMD3<Float>
        let radius: Float
    }

    private final class Label {
        let node = SCNNode()
        var text = ""
        var lastSeen: TimeInterval = 0
        var width: Float = 0
    }

    private var labels: [String: Label] = [:]
    private var lastClock: (h: Int, m: Int, time: TimeInterval)?

    // MARK: Per frame

    func submit(frame: ARFrame, cameraTransform: simd_float4x4) {
        guard readClocks || translateText else {
            if !labels.isEmpty { labels.values.forEach { $0.node.removeFromParentNode() }; labels.removeAll() }
            return
        }
        guard !busy, frame.timestamp - lastRun > 0.5 else { return }
        if case .normal = frame.camera.trackingState {} else { return }
        busy = true
        lastRun = frame.timestamp
        let image = frame.capturedImage
        let depth = frame.sceneDepth?.depthMap
        let conf = frame.sceneDepth?.confidenceMap
        let K = frame.camera.intrinsics
        let T = frame.camera.transform
        let doClock = readClocks, doText = translateText
        let stamp = frame.timestamp
        queue.async { [weak self] in
            let r = SceneReader.analyze(image: image, depth: depth, conf: conf, K: K, T: T, clocks: doClock, texts: doText)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.show(texts: r.0, clock: r.1, at: stamp, camera: T)
            }
        }
    }

    /// Hides labels that haven't been seen for a while; keeps them facing you.
    func tick(now: TimeInterval, head: simd_float4x4) {
        var gone: [String] = []
        for (k, l) in labels {
            let age = now - l.lastSeen
            l.node.isHidden = age > 2.5
            if age > 10 { gone.append(k) }
            if !l.node.isHidden {
                l.node.simdLook(at: head.translation, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, 1))
            }
        }
        for k in gone { labels[k]?.node.removeFromParentNode(); labels[k] = nil }
    }

    // MARK: Showing results

    private func show(texts: [SeenText], clock: SeenClock?, at time: TimeInterval, camera: simd_float4x4) {
        let right = simd_normalize(SIMD3<Float>(camera.columns.0.x, camera.columns.0.y, camera.columns.0.z))

        if let c = clock {
            // Only show a reading the camera agrees with twice in a row (within a minute).
            let total = c.hour * 60 + c.minute
            var agrees = false
            if let last = lastClock {
                let diff = abs((last.h * 60 + last.m) - total) % 720
                agrees = min(diff, 720 - diff) <= 1
            }
            if agrees {
                let text = SceneReader.format(hour12: c.hour, minute: c.minute)
                let h = min(0.09, max(0.03, c.radius * 0.42))
                let l = label("clock", text: text, height: h, symbol: "clock.fill", tint: UIColor.systemTeal)
                let target = c.center + right * (c.radius * 1.1 + 0.03 + l.width / 2)
                place(l, at: target, time: time)
            }
            lastClock = (c.hour, c.minute, time)
        } else if let last = lastClock, time - last.time > 3 {
            lastClock = nil
        }

        for t in texts.prefix(12) {
            if let tr = translator.lookup(t.text) {
                guard !tr.isEmpty, tr.lowercased() != t.text.lowercased() else { continue }
                let h = min(0.08, max(0.018, t.height * 1.05))
                let l = label("t:" + t.text, text: tr, height: h, symbol: "globe", tint: UIColor.systemIndigo)
                place(l, at: t.anchor + right * (0.015 + l.width / 2), time: time)
            } else {
                translator.request(t.text, language: t.language)
            }
        }
    }

    private func place(_ l: Label, at p: SIMD3<Float>, time: TimeInterval) {
        if l.lastSeen == 0 || time - l.lastSeen > 2.5 {
            l.node.simdPosition = p
        } else {
            l.node.simdPosition += (p - l.node.simdPosition) * 0.5
        }
        l.lastSeen = time
        l.node.isHidden = false
    }

    private func label(_ key: String, text: String, height: Float, symbol: String, tint: UIColor) -> Label {
        let l: Label
        if let existing = labels[key] { l = existing } else {
            if labels.count >= 16, let oldest = labels.min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
                oldest.value.node.removeFromParentNode()
                labels[oldest.key] = nil
            }
            l = Label()
            l.node.castsShadow = false
            l.node.renderingOrder = 250
            overlay.addChildNode(l.node)
            labels[key] = l
        }
        if l.text != text || l.node.geometry == nil || abs(Float((l.node.geometry as? SCNPlane)?.height ?? 0) - height) > height * 0.2 {
            l.text = text
            let img = SceneReader.pill(text: text, symbol: symbol, tint: tint)
            let aspect = Float(img.size.width / img.size.height)
            let plane = SCNPlane(width: CGFloat(height * aspect), height: CGFloat(height))
            let m = SCNMaterial()
            m.diffuse.contents = img
            m.lightingModel = .constant
            m.isDoubleSided = true
            m.readsFromDepthBuffer = false
            m.writesToDepthBuffer = false
            m.blendMode = .alpha
            plane.firstMaterial = m
            l.node.geometry = plane
            l.width = height * aspect
        }
        return l
    }

    static func format(hour12 h: Int, minute m: Int) -> String {
        // AM or PM: whichever is closer to the phone's own time.
        let cal = Calendar.current
        let now = Date()
        let nowMin = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
        let am = (h % 12) * 60 + m, pm = am + 720
        func dist(_ a: Int) -> Int { let d = abs(a - nowMin) % 1440; return min(d, 1440 - d) }
        let isPM = dist(pm) < dist(am)
        let shown = h % 12 == 0 ? 12 : h % 12
        return String(format: "%d:%02d %@", shown, m, isPM ? "PM" : "AM")
    }

    private static func pill(text: String, symbol: String, tint: UIColor) -> UIImage {
        let font = UIFont.systemFont(ofSize: 44, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let maxW: CGFloat = 900
        let ts = (text as NSString).boundingRect(with: CGSize(width: maxW, height: 400), options: [.usesLineFragmentOrigin], attributes: attrs, context: nil).size
        let icon = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .semibold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        let padX: CGFloat = 26, padY: CGFloat = 14, gap: CGFloat = 14
        let iw = icon?.size.width ?? 0
        let size = CGSize(width: ceil(ts.width + iw + gap + padX * 2), height: ceil(max(ts.height, 50) + padY * 2))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.5
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { c in
            let rect = CGRect(origin: .zero, size: size)
            let r = min(size.height / 2, 40)
            UIDraw.glass(c.cgContext, rect: rect, radius: r, tint: tint, strength: 1.4)
            UIColor(white: 0, alpha: 0.35).setFill()
            UIBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: r).fill()
            UIDraw.glass(c.cgContext, rect: rect, radius: r, tint: tint, strength: 0.9)
            if let icon {
                icon.draw(at: CGPoint(x: padX, y: (size.height - icon.size.height) / 2))
            }
            (text as NSString).draw(with: CGRect(x: padX + iw + gap, y: (size.height - ts.height) / 2, width: ts.width + 2, height: ts.height),
                                    options: [.usesLineFragmentOrigin], attributes: attrs, context: nil)
        }
    }

    // MARK: Analysis (background)

    private struct Frame {
        let yBase: UnsafeRawPointer
        let w: Int, h: Int, bpr: Int
        let dBase: UnsafeRawPointer?
        let dw: Int, dh: Int, dbpr: Int
        let cBase: UnsafeRawPointer?
        let cbpr: Int
        let K: simd_float3x3
        let T: simd_float4x4

        func lum(_ x: Float, _ y: Float) -> Float? {
            let xi = Int(x), yi = Int(y)
            guard xi >= 0, yi >= 0, xi < w, yi < h else { return nil }
            return Float(yBase.load(fromByteOffset: yi * bpr + xi, as: UInt8.self))
        }

        /// LiDAR depth (camera z, metres) near an image pixel: median of the good samples around it.
        func depth(_ x: Float, _ y: Float) -> Float? {
            guard let dBase else { return nil }
            let cx = Int(x * Float(dw) / Float(w)), cy = Int(y * Float(dh) / Float(h))
            var vals: [Float] = []
            for dy in -2...2 {
                for dx in -2...2 {
                    let px = cx + dx, py = cy + dy
                    guard px >= 0, py >= 0, px < dw, py < dh else { continue }
                    let d = dBase.load(fromByteOffset: py * dbpr + px * 4, as: Float32.self)
                    let c = cBase.map { $0.load(fromByteOffset: py * cbpr + px, as: UInt8.self) } ?? 2
                    if d > 0.1 && d < 6 && c >= 1 { vals.append(d) }
                }
            }
            guard !vals.isEmpty else { return nil }
            vals.sort()
            return vals[vals.count / 2]
        }

        func world(_ x: Float, _ y: Float, depth z: Float) -> SIMD3<Float> {
            let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
            let rc = SIMD3<Float>((x - cx) / fx * z, -(y - cy) / fy * z, -z)
            return T.transformPoint(rc)
        }
    }

    private static func analyze(image: CVPixelBuffer, depth: CVPixelBuffer?, conf: CVPixelBuffer?,
                                K: simd_float3x3, T: simd_float4x4, clocks: Bool, texts: Bool) -> ([SeenText], SeenClock?) {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        req.minimumTextHeight = 0.012
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up, options: [:])
        do { try handler.perform([req]) } catch { return ([], nil) }
        let obs = req.results ?? []
        if obs.isEmpty { return ([], nil) }

        let bufs = [image, depth, conf].compactMap { $0 }
        bufs.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        defer { bufs.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) } }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return ([], nil) }
        let f = Frame(yBase: UnsafeRawPointer(yBase),
                      w: CVPixelBufferGetWidthOfPlane(image, 0), h: CVPixelBufferGetHeightOfPlane(image, 0),
                      bpr: CVPixelBufferGetBytesPerRowOfPlane(image, 0),
                      dBase: depth.flatMap { CVPixelBufferGetBaseAddress($0) }.map { UnsafeRawPointer($0) },
                      dw: depth.map { CVPixelBufferGetWidth($0) } ?? 1, dh: depth.map { CVPixelBufferGetHeight($0) } ?? 1,
                      dbpr: depth.map { CVPixelBufferGetBytesPerRow($0) } ?? 4,
                      cBase: conf.flatMap { CVPixelBufferGetBaseAddress($0) }.map { UnsafeRawPointer($0) },
                      cbpr: conf.map { CVPixelBufferGetBytesPerRow($0) } ?? 1,
                      K: K, T: T)
        let W = Float(f.w), H = Float(f.h)
        func px(_ p: CGPoint) -> SIMD2<Float> { SIMD2<Float>(Float(p.x) * W, Float(1 - p.y) * H) }

        // ---- Text to translate ----
        var seen: [SeenText] = []
        if texts {
            let recog = NLLanguageRecognizer()
            for o in obs {
                guard let cand = o.topCandidates(1).first, cand.confidence > 0.4 else { continue }
                let s = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
                guard letters >= 3 else { continue }
                recog.reset()
                recog.processString(s)
                let hyp = recog.languageHypotheses(withMaximum: 2)
                guard let (lang, p) = hyp.max(by: { $0.value < $1.value }), lang != .english, lang != .undetermined else { continue }
                // Short words are easy to mislabel: ask for more certainty.
                guard p > (letters < 8 ? 0.85 : 0.6) else { continue }
                let b = o.boundingBox
                let tl = px(CGPoint(x: b.minX, y: b.maxY)), br = px(CGPoint(x: b.maxX, y: b.minY))
                let mid = (tl + br) / 2
                guard let z = f.depth(mid.x, mid.y) else { continue }
                let anchor = f.world(br.x, mid.y, depth: z)
                let height = (br.y - tl.y) * z / K[1][1]
                seen.append(SeenText(text: s, language: lang, anchor: anchor, height: height))
            }
        }

        // ---- Clock ----
        var clock: SeenClock?
        if clocks {
            var marks: [(value: Int, p: SIMD2<Float>)] = []
            for o in obs {
                guard let cand = o.topCandidates(1).first else { continue }
                let s = cand.string
                var idx = s.startIndex
                while idx < s.endIndex {
                    while idx < s.endIndex, s[idx].isWhitespace { idx = s.index(after: idx) }
                    var end = idx
                    while end < s.endIndex, !s[end].isWhitespace { end = s.index(after: end) }
                    if idx < end, let v = numeral(String(s[idx..<end])),
                       let box = try? cand.boundingBox(for: idx..<end)?.boundingBox {
                        marks.append((v, px(CGPoint(x: box.midX, y: box.midY))))
                    }
                    idx = end
                }
            }
            if marks.count >= 3, let c = readClock(marks: marks, frame: f) { clock = c }
        }
        return (seen, clock)
    }

    private static let roman: [String: Int] = ["I": 1, "II": 2, "III": 3, "IIII": 4, "IV": 4, "V": 5, "VI": 6, "VII": 7,
                                               "VIII": 8, "IX": 9, "X": 10, "XI": 11, "XII": 12]

    private static func numeral(_ raw: String) -> Int? {
        let s = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        if let n = Int(s), (1...12).contains(n) { return n }
        return roman[s]
    }

    /// Fits the clock face from where its numerals are, then reads the hands.
    private static func readClock(marks all: [(value: Int, p: SIMD2<Float>)], frame f: Frame) -> SeenClock? {
        // Ideal face: numeral n sits at angle n*30° clockwise from the top, radius 1 (y up).
        func ideal(_ v: Int) -> SIMD2<Float> {
            let a = Float(v) * .pi / 6
            return SIMD2<Float>(sin(a), cos(a))
        }
        // Least-squares affine map ideal → image (handles a tilted clock), dropping outliers.
        var marks = all
        var M = simd_float2x2(), c = SIMD2<Float>.zero
        while true {
            guard Set(marks.map { $0.value }).count >= 3 else { return nil }
            var A = simd_double3x3()
            var bx = SIMD3<Double>.zero, by = SIMD3<Double>.zero
            for m in marks {
                let q = ideal(m.value)
                let r = SIMD3<Double>(Double(q.x), Double(q.y), 1)
                A += simd_double3x3(rows: [r * r.x, r * r.y, r * r.z])
                bx += r * Double(m.p.x)
                by += r * Double(m.p.y)
            }
            guard abs(A.determinant) > 1e-9 else { return nil }
            let inv = A.inverse
            let sx = inv * bx, sy = inv * by
            M = simd_float2x2(columns: (SIMD2<Float>(Float(sx.x), Float(sy.x)), SIMD2<Float>(Float(sx.y), Float(sy.y))))
            c = SIMD2<Float>(Float(sx.z), Float(sy.z))
            let scale = sqrt(abs(M.determinant))
            var worst = -1
            var worstErr: Float = 0
            for (i, m) in marks.enumerated() {
                let e = simd_distance(M * ideal(m.value) + c, m.p)
                if e > worstErr { worstErr = e; worst = i }
            }
            if worstErr < 0.18 * scale { break }
            marks.remove(at: worst)
        }
        // Sanity: a real (not mirrored, not squashed flat) face of a sensible size, numerals around it.
        let det = M.determinant
        let radiusPx = (simd_length(M.columns.0) + simd_length(M.columns.1)) / 2
        guard det < 0, radiusPx > 25, radiusPx < 1400 else { return nil }
        let r0 = simd_length(M.columns.0), r1 = simd_length(M.columns.1)
        guard max(r0, r1) / max(1, min(r0, r1)) < 3 else { return nil }
        let angles = Set(marks.map { $0.value }).sorted()
        var maxGap = 0
        for (i, v) in angles.enumerated() {
            let next = i + 1 < angles.count ? angles[i + 1] : angles[0] + 12
            maxGap = max(maxGap, next - v)
        }
        guard maxGap <= 7 else { return nil }

        // ---- Hands: walk outwards from the centre at every angle ----
        let steps = 180                        // every 2°
        let samples = 38
        func pt(_ theta: Float, _ t: Float) -> SIMD2<Float> { M * (SIMD2<Float>(sin(theta), cos(theta)) * t) + c }
        var ring: [Float] = []
        for i in stride(from: 0, to: steps, by: 3) {
            let th = Float(i) * 2 * .pi / Float(steps)
            for t in stride(from: Float(0.35), through: 0.8, by: 0.09) {
                let p = pt(th, t)
                if let l = f.lum(p.x, p.y) { ring.append(l) }
            }
        }
        guard ring.count > 50 else { return nil }
        ring.sort()
        let bg = ring[ring.count / 2]
        let thr: Float = 42
        var L = [Float](repeating: 0, count: steps)
        for i in 0..<steps {
            let th = Float(i) * 2 * .pi / Float(steps)
            var started = false, gap = 0
            var last: Float = 0
            for k in 0..<samples {
                let t = 0.06 + Float(k) * 0.0225
                let p = pt(th, t)
                guard let l = f.lum(p.x, p.y) else { break }
                let isHand = abs(l - bg) > thr
                if isHand {
                    if !started && k > 4 { break }
                    started = true
                    gap = 0
                    last = t
                } else if started {
                    gap += 1
                    if gap > 2 { break }
                }
            }
            L[i] = last
        }
        // Thin lines (second hand, tick marks) vanish when a hand must be a few degrees wide.
        var Lw = [Float](repeating: 0, count: steps)
        for i in 0..<steps { Lw[i] = min(L[(i + steps - 1) % steps], L[i], L[(i + 1) % steps]) }

        func refine(_ i: Int) -> Float {
            var sx: Float = 0, sy: Float = 0
            for d in -3...3 {
                let j = (i + d + steps) % steps
                let w = Lw[j] * Lw[j]
                let th = Float(j) * 2 * .pi / Float(steps)
                sx += sin(th) * w
                sy += cos(th) * w
            }
            var a = atan2(sx, sy)
            if a < 0 { a += 2 * .pi }
            return a
        }

        guard let mi = Lw.indices.max(by: { Lw[$0] < Lw[$1] }), Lw[mi] >= 0.42 else { return nil }
        let thetaM = refine(mi)
        var hi: Int?
        for i in 0..<steps {
            let d = abs(i - mi), circ = min(d, steps - d)
            guard circ >= 9 else { continue }                       // ≥ 18° away from the minute hand
            if Lw[i] >= 0.25 && Lw[i] <= Lw[mi] * 0.95 && (hi == nil || Lw[i] > Lw[hi!]) { hi = i }
        }
        let thetaH = hi.map { refine($0) } ?? thetaM               // overlapping hands

        let deg = Float(180 / Double.pi)
        let minute = Int((thetaM * deg / 6).rounded()) % 60
        var hour = Int(((thetaH * deg - Float(minute) * 0.5) / 30).rounded()) % 12
        if hour < 0 { hour += 12 }

        let center = f.depth(c.x, c.y)
            ?? marks.compactMap { f.depth($0.p.x, $0.p.y) }.sorted().first
        guard let z = center else { return nil }
        let world = f.world(c.x, c.y, depth: z)
        let radius = radiusPx * 1.15 * z / f.K[0][0]
        return SeenClock(hour: hour, minute: minute, center: world, radius: radius)
    }
}

// MARK: - Translation

/// On-device translation to English (Apple's Translation framework). Language packs download
/// the first time a language is seen (iOS asks once).
final class Translator: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    private var cache: [String: String] = [:]
    private var pending: [String: Locale.Language] = [:]
    private var failed = Set<Locale.Language>()
    private var running = false

    func lookup(_ s: String) -> String? { cache[s] }

    func request(_ s: String, language: NLLanguage) {
        let lang = Locale.Language(identifier: language.rawValue)
        guard cache[s] == nil, pending[s] == nil, !failed.contains(lang) else { return }
        if pending.count > 40 { return }
        pending[s] = lang
        kick()
    }

    private func kick() {
        guard !running, let lang = pending.first?.value else { return }
        running = true
        if configuration?.source == lang {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: lang, target: Locale.Language(identifier: "en"))
        }
    }

    /// Called by the SwiftUI `.translationTask` host with a session for `configuration`.
    func run(_ session: TranslationSession) async {
        let (src, batch): (Locale.Language?, [String]) = await MainActor.run {
            guard let src = self.configuration?.source else { return (nil, []) }
            let b = Array(self.pending.filter { $0.value == src }.keys.prefix(12))
            for s in b { self.pending[s] = nil }
            return (src, b)
        }
        guard src != nil else { await MainActor.run { self.running = false }; return }
        var results: [String: String] = [:]
        var ok = true
        if !batch.isEmpty {
            let reqs = batch.map { TranslationSession.Request(sourceText: $0, clientIdentifier: $0) }
            do {
                let res = try await session.translations(from: reqs)
                for r in res { if let id = r.clientIdentifier { results[id] = r.targetText } }
            } catch {
                ok = false
            }
        }
        await MainActor.run {
            for s in batch { self.cache[s] = results[s] ?? "" }
            if !ok, let src {
                // Unsupported pair or download declined: stop asking for this language.
                self.failed.insert(src)
                self.pending = self.pending.filter { $0.value != src }
            }
            self.running = false
            if !self.pending.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.kick() }
            }
        }
    }
}
