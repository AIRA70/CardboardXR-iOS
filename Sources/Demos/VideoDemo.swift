import Foundation
import SceneKit
import AVFoundation
import CoreVideo
import Metal
import UIKit
import simd

enum VideoFormat: String, CaseIterable, Identifiable {
    case mono360, stereo360TB, mono180, stereo180SBS, flat2D, flat3DSBS
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mono360: return "360°"
        case .stereo360TB: return "360° 3D (TB)"
        case .mono180: return "180°"
        case .stereo180SBS: return "VR180 3D (SBS)"
        case .flat2D: return "Flat 2D"
        case .flat3DSBS: return "Flat 3D (SBS)"
        }
    }
    var isFlat: Bool { self == .flat2D || self == .flat3DSBS }

    static func guess(from name: String) -> VideoFormat {
        let n = name.lowercased()
        let is180 = n.contains("180")
        let sbs = n.contains("sbs") || n.contains("_lr") || n.contains("3dh")
        let tb = n.contains("_tb") || n.contains("_ou") || n.contains("3dv") || n.contains("topbottom")
        if n.contains("flat") || n.contains("2d") { return sbs ? .flat3DSBS : .flat2D }
        if is180 { return sbs ? .stereo180SBS : .mono180 }
        if tb { return .stereo360TB }
        return .mono360
    }

    var next: VideoFormat {
        let all = VideoFormat.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

struct VideoItem: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let title: String
    let bundled: Bool
}

final class VideoDemo: DemoBase {
    @Published private(set) var items: [VideoItem] = []
    @Published private(set) var current: VideoItem?
    @Published private(set) var isPlaying = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var showControls = true
    @Published var showLibrary = true
    @Published var format: VideoFormat = .mono360 { didSet { rebuildGeometry() } }
    @Published var page = 0
    @Published var downloadStatus: String?

    private let player = AVPlayer()
    private var output: AVPlayerItemVideoOutput?
    private var textureCache: CVMetalTextureCache?
    private var currentTexture: CVMetalTexture?
    private let videoRoot = SCNNode()
    private let leftMat = Mat.unlit(.black, doubleSided: true)
    private let rightMat = Mat.unlit(.black, doubleSided: true)
    private let monoMat = Mat.unlit(.black, doubleSided: true)
    private var yaw: Float = 0
    private var videoAspect: Float = 16.0 / 9.0
    private var endObserver: NSObjectProtocol?
    private var tickCount = 0

    static let pageSize = 4

    override var passthroughOpacity: Float { current == nil ? 1 : (format.isFlat ? 0.18 : 0) }
    override var environmentOcclusion: Bool { false }
    override var usesRoomMesh: Bool { false }

    override init(core: XRCore) {
        super.init(core: core)
        CVMetalTextureCacheCreate(nil, nil, core.device, nil, &textureCache)
        for m in [leftMat, rightMat, monoMat] {
            m.diffuse.wrapS = .clamp
            m.diffuse.wrapT = .clamp
            m.writesToDepthBuffer = true
        }
        root.addChildNode(videoRoot)
        videoRoot.isHidden = true
        player.actionAtItemEnd = .none
        rebuildGeometry()
    }

    var documentsURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    override func enter() {
        refreshLibrary()
        recenter()
    }

    override func exit() {
        player.pause()
        isPlaying = false
    }

    func refreshLibrary() {
        var list: [VideoItem] = []
        for name in ["Sample_360", "Sample_180_sbs"] {
            if let u = Bundle.main.url(forResource: name, withExtension: "mp4") ?? Bundle.main.url(forResource: name, withExtension: "mp4", subdirectory: "Videos") {
                list.append(VideoItem(url: u, title: name.replacingOccurrences(of: "_", with: " "), bundled: true))
            }
        }
        let exts = ["mp4", "mov", "m4v"]
        if let files = try? FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where exts.contains(f.pathExtension.lowercased()) {
                list.append(VideoItem(url: f, title: f.deletingPathExtension().lastPathComponent, bundled: false))
            }
        }
        items = list
        page = min(page, max(0, (items.count - 1) / VideoDemo.pageSize))
    }

    var pageItems: [VideoItem] {
        let start = page * VideoDemo.pageSize
        guard start < items.count else { return [] }
        return Array(items[start..<min(items.count, start + VideoDemo.pageSize)])
    }

    var pageCount: Int { max(1, (items.count + VideoDemo.pageSize - 1) / VideoDemo.pageSize) }

    override var panelDrop: Float { 0.3 }

    override func panelRows() -> [UIRow] {
        var rows: [UIRow] = []
        if showLibrary || current == nil {
            var list: UIRow = pageItems.map { item in
                UIItem.button("video.item.\(item.url.lastPathComponent)", item.title,
                              symbol: VideoFormat.guess(from: item.url.lastPathComponent).isFlat ? "film" : "pano",
                              selected: current == item) { [weak self] in self?.play(item) }
            }
            if items.isEmpty { list = [.label("video.empty", "No videos yet", size: 14)] }
            rows.append(list)
            var nav: UIRow = []
            if pageCount > 1 {
                nav.append(.button("video.prev", symbol: "chevron.left") { [weak self] in guard let self else { return }; self.page = max(0, self.page - 1) })
                nav.append(.label("video.page", "\(page + 1) / \(pageCount)", size: 13, width: 60))
                nav.append(.button("video.next", symbol: "chevron.right") { [weak self] in guard let self else { return }; self.page = min(self.pageCount - 1, self.page + 1) })
            }
            nav.append(.button("video.refresh", "Refresh", symbol: "arrow.clockwise") { [weak self] in self?.refreshLibrary() })
            if current != nil { nav.append(.button("video.back", "Back to video", symbol: "xmark") { [weak self] in self?.showLibrary = false }) }
            rows.append(nav)
        } else if showControls {
            let t = "\(VideoDemo.time(progress)) / \(VideoDemo.time(duration))"
            rows.append([.button("video.back10", symbol: "gobackward.10") { [weak self] in self?.seek(by: -10) },
                         .button("video.play", symbol: isPlaying ? "pause.fill" : "play.fill", selected: true, tint: .systemBlue) { [weak self] in self?.togglePlay() },
                         .button("video.fwd10", symbol: "goforward.10") { [weak self] in self?.seek(by: 10) },
                         .label("video.time", t, size: 14, width: 110)])
            rows.append([.button("video.format", format.title, symbol: "rectangle.3.group") { [weak self] in self?.cycleFormat() },
                         .button("video.library", "Library", symbol: "list.bullet") { [weak self] in self?.showLibrary = true },
                         .button("video.hide", "Hide", symbol: "eye.slash") { [weak self] in self?.showControls = false },
                         .button("video.stop", symbol: "stop.fill") { [weak self] in self?.stop() }])
        } else {
            rows.append([.label("video.hint", "Tap or pinch to show controls", size: 13)])
        }
        if let st = downloadStatus { rows.append([.label("video.status", st, size: 12, width: 420)]) }
        return rows
    }

    static func time(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    override func pinchBegan(_ hand: TrackedHand) {
        if current != nil && !showControls { showControls = true }
    }

    // MARK: Playback

    func play(_ item: VideoItem) {
        let asset = AVURLAsset(url: item.url)
        let playerItem = AVPlayerItem(asset: asset)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        playerItem.add(out)
        output = out
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main) { [weak self] _ in
            self?.player.seek(to: .zero)
            self?.player.play()
        }
        player.replaceCurrentItem(with: playerItem)
        current = item
        format = VideoFormat.guess(from: item.url.lastPathComponent)
        videoRoot.isHidden = false
        showLibrary = false
        showControls = true
        recenter()
        player.play()
        isPlaying = true
        Task { [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let size = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform) else { return }
            let s = size.applying(transform)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.videoAspect = Float(abs(s.width) / max(1, abs(s.height)))
                self.rebuildGeometry()
            }
        }
    }

    func togglePlay() {
        guard current != nil else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }

    func seek(by seconds: Double) {
        guard let item = player.currentItem else { return }
        let t = max(0, min(item.duration.seconds.isFinite ? item.duration.seconds : 0, player.currentTime().seconds + seconds))
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        isPlaying = false
        videoRoot.isHidden = true
        showLibrary = true
        currentTexture = nil
    }

    func cycleFormat() { format = format.next }

    override func recenter() {
        yaw = atan2(-core.headTransform.forward.x, -core.headTransform.forward.z)
        videoRoot.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
    }

    override func trigger(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        guard current != nil else { return }
        showControls.toggle()
    }

    override func update(dt: Float) {
        guard current != nil else { return }
        // Spheres stay centred on your head (no parallax on 360 content); flat screens stay put.
        if !format.isFlat { videoRoot.simdPosition = core.headPosition }

        if let out = output {
            let t = out.itemTime(forHostTime: CACurrentMediaTime())
            if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
               let cache = textureCache {
                var cvTex: CVMetalTexture?
                let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
                if CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm_srgb, w, h, 0, &cvTex) == kCVReturnSuccess,
                   let cvTex, let tex = CVMetalTextureGetTexture(cvTex) {
                    currentTexture = cvTex
                    for m in [leftMat, rightMat, monoMat] { m.diffuse.contents = tex }
                }
            }
        }
        tickCount += 1
        if tickCount % 15 == 0, let item = player.currentItem {
            let d = item.duration.seconds
            duration = d.isFinite ? d : 0
            progress = player.currentTime().seconds
        }
    }

    // MARK: Geometry

    private static func uvTransform(sx: Float, sy: Float, tx: Float, ty: Float) -> SCNMatrix4 {
        var m = SCNMatrix4MakeScale(sx, sy, 1)
        m.m41 = tx
        m.m42 = ty
        return m
    }

    private func rebuildGeometry() {
        videoRoot.childNodes.forEach { $0.removeFromParentNode() }
        let R: Float = 30
        func node(_ g: SCNGeometry, _ m: SCNMaterial, category: Int) -> SCNNode {
            g.firstMaterial = m
            let n = SCNNode(geometry: g)
            n.categoryBitMask = category
            n.renderingOrder = -50
            videoRoot.addChildNode(n)
            return n
        }
        let identity = VideoDemo.uvTransform(sx: 1, sy: 1, tx: 0, ty: 0)
        switch format {
        case .mono360:
            monoMat.diffuse.contentsTransform = identity
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi, lonTo: .pi), monoMat, category: Category.base)
        case .stereo360TB:
            leftMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 1, sy: 0.5, tx: 0, ty: 0)
            rightMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 1, sy: 0.5, tx: 0, ty: 0.5)
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi, lonTo: .pi), leftMat, category: Category.leftEye)
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi, lonTo: .pi), rightMat, category: Category.rightEye)
        case .mono180:
            monoMat.diffuse.contentsTransform = identity
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi / 2, lonTo: .pi / 2), monoMat, category: Category.base)
        case .stereo180SBS:
            leftMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 0.5, sy: 1, tx: 0, ty: 0)
            rightMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 0.5, sy: 1, tx: 0.5, ty: 0)
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi / 2, lonTo: .pi / 2), leftMat, category: Category.leftEye)
            _ = node(GeometryBuilder.sphere(radius: R, lonFrom: -.pi / 2, lonTo: .pi / 2), rightMat, category: Category.rightEye)
        case .flat2D, .flat3DSBS:
            let sbs = format == .flat3DSBS
            let aspect = sbs ? videoAspect / 2 : videoAspect
            let width: Float = 3.2
            let height = width / max(0.3, aspect)
            func screen(_ m: SCNMaterial, _ cat: Int) {
                let p = SCNPlane(width: CGFloat(width), height: CGFloat(height))
                let n = node(p, m, category: cat)
                n.simdPosition = SIMD3<Float>(0, 0, -3)
            }
            if sbs {
                leftMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 0.5, sy: 1, tx: 0, ty: 0)
                rightMat.diffuse.contentsTransform = VideoDemo.uvTransform(sx: 0.5, sy: 1, tx: 0.5, ty: 0)
                screen(leftMat, Category.leftEye)
                screen(rightMat, Category.rightEye)
            } else {
                monoMat.diffuse.contentsTransform = identity
                screen(monoMat, Category.base)
            }
            videoRoot.simdPosition = core.headPosition
        }
    }

    // MARK: Import & Google Drive

    func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dest = documentsURL.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            refreshLibrary()
            if let item = items.first(where: { $0.url.lastPathComponent == dest.lastPathComponent }) { play(item) }
        } catch {
            downloadStatus = "Import failed: \(error.localizedDescription)"
        }
    }

    func downloadFromDrive(_ link: String) {
        guard let id = DriveDownloader.fileID(from: link) else {
            downloadStatus = "That doesn't look like a Google Drive link."
            return
        }
        downloadStatus = "Downloading…"
        DriveDownloader.download(id: id, to: documentsURL) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url):
                self.downloadStatus = "Saved \(url.lastPathComponent)"
                self.refreshLibrary()
                if let item = self.items.first(where: { $0.url.lastPathComponent == url.lastPathComponent }) { self.play(item) }
            case .failure(let err):
                self.downloadStatus = err.localizedDescription
            }
        }
    }

    func delete(_ item: VideoItem) {
        guard !item.bundled else { return }
        if current == item { stop() }
        try? FileManager.default.removeItem(at: item.url)
        refreshLibrary()
    }
}

enum DriveDownloader {
    struct DriveError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func fileID(from link: String) -> String? {
        let s = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = ["/d/([A-Za-z0-9_-]{10,})", "[?&]id=([A-Za-z0-9_-]{10,})"]
        for p in patterns {
            if let r = try? NSRegularExpression(pattern: p),
               let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
               let range = Range(m.range(at: 1), in: s) {
                return String(s[range])
            }
        }
        if s.range(of: "^[A-Za-z0-9_-]{20,}$", options: .regularExpression) != nil { return s }
        return nil
    }

    static func download(id: String, to dir: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        var comps = URLComponents(string: "https://drive.usercontent.google.com/download")!
        comps.queryItems = [URLQueryItem(name: "id", value: id),
                            URLQueryItem(name: "export", value: "download"),
                            URLQueryItem(name: "confirm", value: "t")]
        let task = URLSession.shared.downloadTask(with: comps.url!) { tmp, response, error in
            let finish: (Result<URL, Error>) -> Void = { r in DispatchQueue.main.async { completion(r) } }
            if let error { finish(.failure(error)); return }
            guard let tmp, let http = response as? HTTPURLResponse else { finish(.failure(DriveError(message: "No response from Google Drive."))); return }
            guard http.statusCode == 200 else { finish(.failure(DriveError(message: "Google Drive returned HTTP \(http.statusCode)."))); return }
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if type.contains("text/html") {
                finish(.failure(DriveError(message: "Drive returned a web page. Share the file as \"Anyone with the link\" and try again.")))
                return
            }
            var name = "drive-\(id).mp4"
            if let cd = http.value(forHTTPHeaderField: "Content-Disposition") {
                if let r = cd.range(of: "filename\\*=UTF-8''([^;]+)", options: .regularExpression) {
                    let raw = String(cd[r]).replacingOccurrences(of: "filename*=UTF-8''", with: "")
                    name = raw.removingPercentEncoding ?? raw
                } else if let r = cd.range(of: "filename=\"([^\"]+)\"", options: .regularExpression) {
                    name = String(cd[r]).replacingOccurrences(of: "filename=", with: "").replacingOccurrences(of: "\"", with: "")
                }
            }
            name = name.replacingOccurrences(of: "/", with: "_")
            if URL(fileURLWithPath: name).pathExtension.isEmpty { name += ".mp4" }
            let dest = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: tmp, to: dest)
                finish(.success(dest))
            } catch {
                finish(.failure(error))
            }
        }
        task.resume()
    }
}
