import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Lobby

struct LobbyPanel: View {
    @ObservedObject var model: LobbyDemo
    @EnvironmentObject private var core: XRCore

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 3) {
                Text("CardboardXR")
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text(scanText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    ForEach(DemoID.experiences) { d in
                        DemoTile(demo: d) { core.open(d) }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var scanText: String {
        let s = core.status
        if !s.lidar { return "No LiDAR found: camera tracking only" }
        if s.meshAnchors < 8 { return "Scanning your room with LiDAR… look around slowly" }
        return "Room scanned · \(s.meshAnchors) mesh chunks · \(s.planes) surfaces"
    }
}

// MARK: - Cube Sandbox

struct CubesPanel: View {
    @ObservedObject var model: CubeSandboxDemo

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                GlassButton(id: "cubes.add", title: "Add cube", systemImage: "plus.square.fill") { model.addCubeAtGaze() }
                GlassToggle(id: "cubes.gravity", title: "Gravity", systemImage: "arrow.down.circle", isOn: model.gravityOn) { model.gravityOn.toggle() }
                GlassButton(id: "cubes.clear", title: "Clear", systemImage: "trash") { model.clear() }
                HUDLabel(text: "\(model.cubeCount) cubes")
            }
        }
    }
}

// MARK: - Air Paint

struct SwatchButton: View {
    let id: String
    let color: Color
    let selected: Bool
    let action: () -> Void
    @EnvironmentObject private var hover: HoverModel

    var body: some View {
        let hovered = hover.hoveredID == id
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: 26, height: 26)
                .overlay(Circle().stroke(Color.white, lineWidth: selected ? 3 : 0))
                .padding(6)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .overlay(DwellRing(id: id, shape: Circle()))
        .scaleEffect(hovered ? 1.15 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hovered)
        .hudTarget(id, action: action)
    }
}

struct PaintPanel: View {
    @ObservedObject var model: PaintDemo
    @Environment(\.hudCompact) private var compact

    var body: some View {
        VStack(spacing: 10) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(PaintDemo.colors.indices, id: \.self) { i in
                        SwatchButton(id: "paint.color.\(i)", color: Color(uiColor: PaintDemo.colors[i]), selected: model.colorIndex == i) {
                            model.colorIndex = i
                        }
                    }
                }
            }
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Brush.allCases) { b in
                        GlassButton(id: "paint.brush.\(b.rawValue)", title: compact ? nil : b.title, systemImage: b.symbol, selected: model.brush == b) {
                            model.brush = b
                        }
                    }
                    GlassButton(id: "paint.size", title: "Size \(PaintDemo.sizeNames[model.sizeIndex])", systemImage: "circle.dotted") { model.cycleSize() }
                    GlassButton(id: "paint.undo", systemImage: "arrow.uturn.backward") { model.undo() }
                    GlassButton(id: "paint.clear", systemImage: "trash") { model.clear() }
                    GlassToggle(id: "paint.room", title: compact ? "Dark" : "Dark room", systemImage: "moon", isOn: model.darkRoom) { model.darkRoom.toggle() }
                }
            }
        }
    }
}

// MARK: - Portal

struct PortalPanel: View {
    @ObservedObject var model: PortalDemo

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                HUDLabel(text: !model.placed ? "Look at the floor, then pinch or tap" : (model.inside ? "You're in the other world" : "Walk through the doorway"))
                if model.placed {
                    GlassButton(id: "portal.reset", title: "Move door", systemImage: "arrow.triangle.2.circlepath") { model.reset() }
                }
            }
        }
    }
}

// MARK: - Orb Rush

struct RushPanel: View {
    @ObservedObject var model: OrbRushDemo

    var body: some View {
        switch model.phase {
        case .idle:
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    GlassButton(id: "rush.start", title: "Start round", systemImage: "play.fill", tint: .purple) { model.start() }
                    HUDLabel(text: "Best \(model.best)")
                }
            }
        case .playing, .paused:
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    HUDLabel(text: "Score \(model.score)")
                    HUDLabel(text: "×\(model.multiplier)  combo \(model.combo)")
                    HUDLabel(text: String(format: "%.0fs", model.timeLeft))
                    GlassButton(id: "rush.pause", title: model.phase == .paused ? "Resume" : "Pause",
                                systemImage: model.phase == .paused ? "play.fill" : "pause.fill") { model.togglePause() }
                    if model.phase == .paused {
                        GlassButton(id: "rush.quit", title: "Quit", systemImage: "xmark") { model.quit() }
                    }
                }
            }
        case .results:
            VStack(spacing: 10) {
                VStack(spacing: 4) {
                    Text("Round over").font(.system(size: 20, weight: .heavy)).foregroundStyle(.white)
                    Text("Score \(model.score)  ·  Best \(model.best)").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    Text("Perfect \(model.perfects)  ·  Good \(model.goods)  ·  Miss \(model.misses)")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                }
                .glassPanel()
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        GlassButton(id: "rush.again", title: "Play again", systemImage: "arrow.clockwise", tint: .purple) { model.start() }
                        GlassButton(id: "rush.done", title: "Done", systemImage: "checkmark") { model.quit() }
                    }
                }
            }
        }
    }
}

// MARK: - Video

struct VideoPanel: View {
    @ObservedObject var model: VideoDemo
    @EnvironmentObject private var core: XRCore
    @State private var importing = false
    @State private var link = ""

    var body: some View {
        VStack(spacing: 10) {
            if model.showLibrary || model.current == nil {
                library
            } else if model.showControls {
                controls
            }
            if let status = model.downloadStatus {
                HintBanner(text: status)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { model.importFile(u) }
        }
    }

    private var library: some View {
        VStack(spacing: 10) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if model.items.isEmpty {
                        HUDLabel(text: "No videos yet")
                    }
                    ForEach(model.pageItems) { item in
                        GlassButton(id: "video.item.\(item.url.lastPathComponent)", title: item.title,
                                    systemImage: VideoFormat.guess(from: item.url.lastPathComponent).isFlat ? "film" : "pano",
                                    selected: model.current == item) { model.play(item) }
                    }
                    if model.pageCount > 1 {
                        GlassButton(id: "video.prev", systemImage: "chevron.left") { model.page = max(0, model.page - 1) }
                        GlassButton(id: "video.next", systemImage: "chevron.right") { model.page = min(model.pageCount - 1, model.page + 1) }
                    }
                }
            }
            if core.settings.mode == .handheld {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        GlassButton(id: "video.import", title: "Import", systemImage: "square.and.arrow.down") { importing = true }
                        TextField("Google Drive link", text: $link)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(width: 260)
                            .glassEffect(.regular, in: Capsule())
                        GlassButton(id: "video.paste", systemImage: "doc.on.clipboard") {
                            if let s = UIPasteboard.general.string { link = s }
                        }
                        GlassButton(id: "video.download", title: "Download", systemImage: "icloud.and.arrow.down") {
                            model.downloadFromDrive(link)
                        }
                        if model.current != nil {
                            GlassButton(id: "video.back", systemImage: "xmark") { model.showLibrary = false }
                        }
                    }
                }
            } else if model.current != nil {
                GlassButton(id: "video.back", title: "Back to video", systemImage: "xmark") { model.showLibrary = false }
            }
        }
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                GlassButton(id: "video.back10", systemImage: "gobackward.10") { model.seek(by: -10) }
                GlassButton(id: "video.play", systemImage: model.isPlaying ? "pause.fill" : "play.fill", tint: .blue) { model.togglePlay() }
                GlassButton(id: "video.fwd10", systemImage: "goforward.10") { model.seek(by: 10) }
                HUDLabel(text: "\(timeString(model.progress)) / \(timeString(model.duration))")
                GlassButton(id: "video.format", title: model.format.title, systemImage: "rectangle.3.group") { model.cycleFormat() }
                GlassButton(id: "video.library", systemImage: "list.bullet") { model.showLibrary = true }
                GlassButton(id: "video.hide", systemImage: "eye.slash") { model.showControls = false }
                GlassButton(id: "video.stop", systemImage: "stop.fill") { model.stop() }
            }
        }
    }

    private func timeString(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Settings

struct SettingsPanel: View {
    @EnvironmentObject private var core: XRCore
    @State private var tab = 0
    private let tabs = ["View", "Tracking", "Lens", "Info"]

    var body: some View {
        VStack(spacing: 10) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(tabs.indices, id: \.self) { i in
                        GlassButton(id: "settings.tab.\(i)", title: tabs[i], selected: tab == i) { tab = i }
                    }
                    GlassButton(id: "settings.close", systemImage: "xmark") { core.showSettings = false }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                switch tab {
                case 0: viewTab
                case 1: trackingTab
                case 2: lensTab
                default: infoTab
                }
            }
            .glassPanel()
        }
        .frame(maxHeight: .infinity)
    }

    private var s: XRSettings { core.settings }

    private var viewTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                GlassToggle(id: "set.joints", title: "Hand joints", systemImage: "hand.raised", isOn: s.showJoints) { core.settings.showJoints.toggle() }
                GlassToggle(id: "set.handocc", title: "Hand masking", systemImage: "hand.raised.slash", isOn: s.handOcclusion) { core.settings.handOcclusion.toggle() }
                GlassToggle(id: "set.envocc", title: "LiDAR occlusion", systemImage: "cube.transparent", isOn: s.envOcclusion) { core.settings.envOcclusion.toggle() }
            }
            HStack(spacing: 8) {
                GlassToggle(id: "set.mesh", title: "Room mesh", systemImage: "square.grid.3x3", isOn: s.showMesh) { core.settings.showMesh.toggle() }
                GlassToggle(id: "set.shadows", title: "Real shadows", systemImage: "shadow", isOn: s.realShadows) { core.settings.realShadows.toggle() }
                GlassToggle(id: "set.safety", title: "Safety passthrough", systemImage: "exclamationmark.shield", isOn: s.safetyPassthrough) { core.settings.safetyPassthrough.toggle() }
            }
            HStack(spacing: 8) {
                GlassStepper(id: "set.hud", label: "HUD size", value: String(format: "%.0f%%", s.hudScale * 100),
                             dec: { core.settings.hudScale = max(0.3, s.hudScale - 0.05) },
                             inc: { core.settings.hudScale = min(0.9, s.hudScale + 0.05) })
                GlassToggle(id: "set.bright", title: "Max brightness", systemImage: "sun.max", isOn: s.maxBrightness) { core.settings.maxBrightness.toggle() }
            }
        }
    }

    private var trackingTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                GlassToggle(id: "set.6dof", title: s.sixDof ? "6DoF" : "3DoF", systemImage: "move.3d", isOn: s.sixDof) { core.settings.sixDof.toggle() }
                GlassToggle(id: "set.predict", title: "Motion prediction", systemImage: "gyroscope", isOn: s.predictMotion) { core.settings.predictMotion.toggle() }
                GlassToggle(id: "set.dwell", title: "Gaze dwell select", systemImage: "eye", isOn: s.dwellSelect) { core.settings.dwellSelect.toggle() }
            }
            HStack(spacing: 8) {
                GlassStepper(id: "set.eyedepth", label: "Eye offset", value: String(format: "%.0f mm", s.eyeDepth * 1000),
                             dec: { core.settings.eyeDepth = max(0, s.eyeDepth - 0.01) },
                             inc: { core.settings.eyeDepth = min(0.12, s.eyeDepth + 0.01) })
                GlassButton(id: "set.rescan", title: "Rescan room", systemImage: "arrow.clockwise") { core.runSession(reset: true) }
            }
        }
    }

    private var lensTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                GlassButton(id: "set.viewer", title: s.viewer.title, systemImage: "eyeglasses") {
                    core.settings.apply(preset: s.viewer.next)
                }
                GlassStepper(id: "set.ipd", label: "IPD", value: String(format: "%.1f mm", s.ipd * 1000),
                             dec: { core.settings.ipd = max(0.050, s.ipd - 0.001) },
                             inc: { core.settings.ipd = min(0.080, s.ipd + 0.001) })
            }
            HStack(spacing: 8) {
                GlassStepper(id: "set.k1", label: "Distortion k1", value: String(format: "%.2f", s.k1),
                             dec: { core.settings.k1 = max(0, s.k1 - 0.02); core.settings.viewer = .custom },
                             inc: { core.settings.k1 = min(1.2, s.k1 + 0.02); core.settings.viewer = .custom })
                GlassStepper(id: "set.k2", label: "Distortion k2", value: String(format: "%.2f", s.k2),
                             dec: { core.settings.k2 = max(0, s.k2 - 0.02); core.settings.viewer = .custom },
                             inc: { core.settings.k2 = min(1.2, s.k2 + 0.02); core.settings.viewer = .custom })
            }
            HStack(spacing: 8) {
                GlassStepper(id: "set.lens", label: "Lens spacing", value: String(format: "%.1f mm", s.interLens * 1000),
                             dec: { core.settings.interLens = max(0.050, s.interLens - 0.001); core.settings.viewer = .custom },
                             inc: { core.settings.interLens = min(0.075, s.interLens + 0.001); core.settings.viewer = .custom })
                GlassStepper(id: "set.vert", label: "Lens height", value: String(format: "%+.1f mm", s.lensVertical * 1000),
                             dec: { core.settings.lensVertical = max(-0.015, s.lensVertical - 0.001) },
                             inc: { core.settings.lensVertical = min(0.015, s.lensVertical + 0.001) })
            }
            HStack(spacing: 8) {
                GlassStepper(id: "set.zoom", label: "Passthrough", value: String(format: "%.2f×", s.passthroughZoom),
                             dec: { core.settings.passthroughZoom = max(0.6, s.passthroughZoom - 0.05) },
                             inc: { core.settings.passthroughZoom = min(2.0, s.passthroughZoom + 0.05) })
                GlassStepper(id: "set.s2l", label: "Screen-lens", value: String(format: "%.1f mm", s.screenToLens * 1000),
                             dec: { core.settings.screenToLens = max(0.030, s.screenToLens - 0.001); core.settings.viewer = .custom },
                             inc: { core.settings.screenToLens = min(0.060, s.screenToLens + 0.001); core.settings.viewer = .custom })
            }
        }
    }

    private var infoTab: some View {
        let st = core.status
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(st.fps) fps · thermal \(st.thermal) · render \(Int(st.renderScale * 100))%")
            Text("Tracking: \(st.tracking)")
            Text("LiDAR: \(st.lidar ? "yes" : "no") · People segmentation: \(st.personSegmentation ? "yes" : "no")")
            Text("Room mesh chunks: \(st.meshAnchors) · Planes: \(st.planes)")
            Text("Hands: \(st.handsVisible ? "visible" : "not visible") · Open your palm for 1 s to toggle this menu")
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(.white)
    }
}
