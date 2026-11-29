import SwiftUI

/// Root overlay. Phone AR mode: one full-screen HUD driven by touch and your hand.
/// Cardboard mode: the same HUD rendered once per eye, selected by gaze.
struct HUDRoot: View {
    @EnvironmentObject private var core: XRCore

    var body: some View {
        GeometryReader { geo in
            if core.settings.mode == .cardboard {
                StereoHUD(size: geo.size)
            } else {
                ZStack {
                    HUDCanvas(size: geo.size)
                        .coordinateSpace(.named("hud"))
                        .environment(\.hudPrimary, true)
                        .environment(\.hudCompact, false)
                        .modifier(HandMaskModifier(placement: .mono))
                    PointerCursor()
                }
            }
        }
        .ignoresSafeArea()
    }
}

struct StereoHUD: View {
    let size: CGSize
    @EnvironmentObject private var core: XRCore

    var body: some View {
        let lens = StereoMath.lensCentres(size: size, settings: core.settings)
        let half = size.width / 2
        HStack(spacing: 0) {
            EyeHUDCopy(primary: true, lensLocal: lens.0, size: CGSize(width: half, height: size.height))
            EyeHUDCopy(primary: false, lensLocal: CGPoint(x: lens.1.x - half, y: lens.1.y), size: CGSize(width: half, height: size.height))
        }
        .allowsHitTesting(false)
    }
}

struct EyeHUDCopy: View {
    let primary: Bool
    let lensLocal: CGPoint
    let size: CGSize
    @EnvironmentObject private var core: XRCore
    @EnvironmentObject private var hudOffset: HUDOffsetModel

    var body: some View {
        let s = CGFloat(max(0.25, core.settings.hudScale))
        let conv = StereoMath.convergencePoints(settings: core.settings)
        let c = StereoMath.canvasSize
        let o = hudOffset.offset
        ZStack(alignment: .topLeading) {
            HUDCanvas(size: c)
                .frame(width: c.width, height: c.height)
                .coordinateSpace(.named("hud"))
                .environment(\.hudPrimary, primary)
                .environment(\.hudCompact, true)
                .scaleEffect(s)
                .position(x: lensLocal.x + (primary ? conv : -conv) + o.width, y: lensLocal.y + o.height)
            // Fixed reticle at the HUD depth straight ahead of your head.
            Reticle()
                .position(x: lensLocal.x + (primary ? conv : -conv), y: lensLocal.y)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .modifier(HandMaskModifier(placement: .eye(lensLocal: lensLocal)))
    }
}

/// Everything shown on the HUD, laid out for `size`.
struct HUDCanvas: View {
    let size: CGSize
    @EnvironmentObject private var core: XRCore
    @Environment(\.hudCompact) private var compact

    var body: some View {
        VStack(spacing: 10) {
            TopBar()
            if let hint = core.hint {
                HintBanner(text: hint)
            } else if core.currentDemo.wantsHands && !core.status.handsVisible && core.settings.mode == .cardboard {
                HintBanner(text: "Raise your hand into view to pinch")
            }
            Group {
                if core.showSettings { SettingsPanel() } else { DemoPanelHost() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .padding(.leading, compact ? 12 : 58)
        .padding(.trailing, compact ? 12 : 22)
        .padding(.vertical, compact ? 10 : 14)
        .frame(width: size.width, height: size.height)
    }
}

struct TopBar: View {
    @EnvironmentObject private var core: XRCore

    var body: some View {
        HStack(spacing: 10) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if core.currentDemo != .lobby {
                        GlassButton(id: "top.home", systemImage: "chevron.left") { core.open(.lobby) }
                    }
                    HUDLabel(text: core.currentDemo.title)
                }
            }
            Spacer(minLength: 0)
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    GlassButton(id: "top.recenter", systemImage: "scope") { core.recenter() }
                    GlassButton(id: "top.mode",
                                title: core.settings.mode == .cardboard ? "Phone AR" : "Cardboard VR",
                                systemImage: core.settings.mode == .cardboard ? "iphone" : "eyeglasses") { core.toggleMode() }
                    GlassButton(id: "top.settings", systemImage: "gearshape.fill", selected: core.showSettings) { core.showSettings.toggle() }
                }
            }
        }
    }
}

struct HintBanner: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 520)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .transition(.opacity)
    }
}

struct DemoPanelHost: View {
    @EnvironmentObject private var core: XRCore

    var body: some View {
        switch core.currentDemo {
        case .lobby: LobbyPanel(model: core.lobby)
        case .cubes: CubesPanel(model: core.cubes)
        case .paint: PaintPanel(model: core.paint)
        case .portal: PortalPanel(model: core.portal)
        case .rush: RushPanel(model: core.rush)
        case .video: VideoPanel(model: core.video)
        }
    }
}

// MARK: - Pointers

/// Liquid Glass cursor that follows your index finger in phone AR mode.
struct PointerCursor: View {
    @EnvironmentObject private var pointer: PointerModel

    var body: some View {
        if let p = pointer.position {
            Circle()
                .fill(pointer.pressed ? Color.white.opacity(0.85) : Color.white.opacity(0.05))
                .frame(width: 24, height: 24)
                .glassEffect(.regular, in: Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                .position(p)
                .allowsHitTesting(false)
        }
    }
}

/// Gaze reticle at the centre of each eye's HUD canvas.
struct Reticle: View {
    @EnvironmentObject private var pointer: PointerModel
    @EnvironmentObject private var hover: HoverModel

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.9), lineWidth: 2)
                .frame(width: hover.hoveredID == nil ? 10 : 22, height: hover.hoveredID == nil ? 10 : 22)
            Circle()
                .fill(Color.white)
                .frame(width: pointer.pressed ? 8 : 4, height: pointer.pressed ? 8 : 4)
        }
        .animation(.easeOut(duration: 0.15), value: hover.hoveredID)
        .allowsHitTesting(false)
    }
}

// MARK: - Hand mask

/// Cuts the HUD wherever a hand/person is in front of it, using ARKit people segmentation + depth.
struct HandMaskModifier: ViewModifier {
    enum Placement {
        case mono
        case eye(lensLocal: CGPoint)
    }

    let placement: Placement
    @EnvironmentObject private var mask: HandMaskModel
    @EnvironmentObject private var core: XRCore

    private func imageRect() -> CGRect {
        switch placement {
        case .mono:
            return core.monoImageRect
        case .eye(let lens):
            let K = core.intrinsics
            let fx = CGFloat(K[0][0]), fy = CGFloat(K[1][1]), cx = CGFloat(K[2][0]), cy = CGFloat(K[2][1])
            let k = StereoMath.pointsPerTan(settings: core.settings) * CGFloat(max(0.5, core.settings.passthroughZoom))
            let W = CGFloat(core.imageSize.x), H = CGFloat(core.imageSize.y)
            return CGRect(x: lens.x - cx / fx * k, y: lens.y - cy / fy * k, width: W / fx * k, height: H / fy * k)
        }
    }

    func body(content: Content) -> some View {
        let rect = imageRect()
        let img = core.settings.handOcclusion ? mask.image : nil
        return content.mask {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.white)
                if let img {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: rect.width, height: rect.height)
                        .blur(radius: 3)
                        .offset(x: rect.minX, y: rect.minY)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
        }
    }
}
