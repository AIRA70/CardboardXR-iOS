import SwiftUI

extension EnvironmentValues {
    /// Only the primary (left-eye / mono) HUD copy registers gaze targets.
    @Entry var hudPrimary: Bool = true
    /// Compact layout for the stereo canvas.
    @Entry var hudCompact: Bool = false
}

/// Registers a view as a gaze / hand-pointer target in the "hud" coordinate space.
struct HUDTarget: ViewModifier {
    let id: String
    let action: () -> Void
    @EnvironmentObject private var core: XRCore
    @Environment(\.hudPrimary) private var primary
    @State private var token = UUID()

    func body(content: Content) -> some View {
        // Keep the stored action fresh (closures may capture changing values).
        if primary { core.registry.updateAction(id, owner: token, action: action) }
        return content
            .background(
                GeometryReader { g in
                    let r = g.frame(in: .named("hud"))
                    Color.clear
                        .onAppear { if primary { core.registry.register(id, frame: r, owner: token, action: action) } }
                        .onChange(of: r) { _, nr in if primary { core.registry.updateFrame(id, frame: nr, owner: token) } }
                }
            )
            .onDisappear { if primary { core.registry.remove(id, owner: token) } }
    }
}

extension View {
    func hudTarget(_ id: String, action: @escaping () -> Void) -> some View {
        modifier(HUDTarget(id: id, action: action))
    }

    /// Liquid Glass panel.
    func glassPanel(radius: CGFloat = 26, padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Liquid Glass button usable by touch, hand pinch (AR) or gaze + pinch/tap/dwell (VR).
struct GlassButton: View {
    let id: String
    var title: String? = nil
    var systemImage: String? = nil
    var selected: Bool = false
    var tint: Color? = nil
    let action: () -> Void

    @EnvironmentObject private var hover: HoverModel

    var body: some View {
        let hovered = hover.hoveredID == id
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 16, weight: .semibold))
                }
                if let title {
                    Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, title == nil ? 11 : 15)
            .padding(.vertical, 10)
            .frame(minWidth: 42, minHeight: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(glass(hovered: hovered), in: Capsule())
        .overlay(DwellRing(id: id, shape: Capsule()))
        .scaleEffect(hovered ? 1.08 : 1.0)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hovered)
        .hudTarget(id, action: action)
    }

    private func glass(hovered: Bool) -> Glass {
        let g = Glass.regular.interactive()
        if selected { return g.tint((tint ?? .accentColor).opacity(0.6)) }
        if let tint { return g.tint(tint.opacity(0.3)) }
        if hovered { return g.tint(Color.white.opacity(0.2)) }
        return g
    }
}

/// Outline that fills while gaze-dwelling on an element.
struct DwellRing<S: Shape>: View {
    let id: String
    let shape: S
    @EnvironmentObject private var hover: HoverModel

    var body: some View {
        let on = hover.hoveredID == id
        shape
            .trim(from: 0, to: on ? CGFloat(hover.dwell) : 0)
            .stroke(Color.white.opacity(on ? 0.95 : 0), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .allowsHitTesting(false)
    }
}

/// Large glass tile for the app library.
struct DemoTile: View {
    let demo: DemoID
    let action: () -> Void
    @EnvironmentObject private var hover: HoverModel
    @Environment(\.hudCompact) private var compact

    var body: some View {
        let id = "tile.\(demo.rawValue)"
        let hovered = hover.hoveredID == id
        let size: CGFloat = compact ? 118 : 132
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: demo.symbol)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 58)
                    .glassEffect(.regular.tint(demo.tint.opacity(0.55)), in: Circle())
                Text(demo.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                Text(demo.tagline)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(10)
            .frame(width: size, height: size + 26)
            .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive().tint(hovered ? Color.white.opacity(0.15) : nil), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(DwellRing(id: id, shape: RoundedRectangle(cornerRadius: 24, style: .continuous)))
        .scaleEffect(hovered ? 1.06 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hovered)
        .hudTarget(id, action: action)
    }
}

/// − value + control that works with gaze (sliders don't).
struct GlassStepper: View {
    let id: String
    let label: String
    let value: String
    let dec: () -> Void
    let inc: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 92, alignment: .leading)
            GlassButton(id: id + ".dec", systemImage: "minus", action: dec)
            Text(value)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 58)
            GlassButton(id: id + ".inc", systemImage: "plus", action: inc)
        }
    }
}

/// Toggle chip.
struct GlassToggle: View {
    let id: String
    let title: String
    let systemImage: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        GlassButton(id: id, title: title, systemImage: isOn ? "checkmark.circle.fill" : systemImage, selected: isOn, action: action)
    }
}

struct HUDLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: Capsule())
    }
}
