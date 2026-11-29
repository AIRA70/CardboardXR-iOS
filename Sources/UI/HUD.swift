import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Screen overlay. Phone AR mode: a Liquid Glass top bar, hints, and the finger cursor
/// (everything else floats in the room as 3D glass panels). Cardboard VR mode: nothing on screen,
/// the whole UI lives in 3D so it renders correctly in both eyes.
struct HUDRoot: View {
    @EnvironmentObject private var core: XRCore

    var body: some View {
        GeometryReader { geo in
            if core.settings.mode == .handheld {
                ZStack {
                    HUDCanvas(size: geo.size)
                        .coordinateSpace(.named("hud"))
                        .environment(\.hudPrimary, true)
                        .modifier(HandMaskModifier())
                    PointerCursor()
                }
            }
        }
        .ignoresSafeArea()
    }
}

struct HUDCanvas: View {
    let size: CGSize
    @EnvironmentObject private var core: XRCore

    var body: some View {
        VStack(spacing: 10) {
            TopBar()
            if let hint = core.hint {
                HintBanner(text: hint)
            }
            Spacer(minLength: 0)
            if core.currentDemo == .video && !core.showSettings {
                VideoImportBar(model: core.video)
            }
        }
        .padding(.leading, 58)
        .padding(.trailing, 22)
        .padding(.vertical, 14)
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
                    GlassButton(id: "top.panel", title: "Panel", systemImage: "rectangle.on.rectangle") { core.ui.place() }
                    GlassButton(id: "top.recenter", systemImage: "scope") { core.recenter() }
                    GlassButton(id: "top.mode", title: "Cardboard VR", systemImage: "eyeglasses") { core.toggleMode() }
                    GlassButton(id: "top.settings", systemImage: "gearshape.fill", selected: core.showSettings) {
                        core.showSettings.toggle()
                        core.ui.place()
                    }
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
            .allowsHitTesting(false)
    }
}

/// Import from Files / Google Drive link (needs the keyboard, so it stays on screen).
struct VideoImportBar: View {
    @ObservedObject var model: VideoDemo
    @State private var importing = false
    @State private var link = ""

    var body: some View {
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
                    .frame(width: 240)
                    .glassEffect(.regular, in: Capsule())
                GlassButton(id: "video.paste", systemImage: "doc.on.clipboard") {
                    if let s = UIPasteboard.general.string { link = s }
                }
                GlassButton(id: "video.download", title: "Download", systemImage: "icloud.and.arrow.down") {
                    model.downloadFromDrive(link)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { model.importFile(u) }
        }
    }
}

/// Liquid Glass cursor that follows your index finger in phone AR mode.
struct PointerCursor: View {
    @EnvironmentObject private var pointer: PointerModel

    var body: some View {
        if let p = pointer.position {
            Circle()
                .fill(pointer.pressed ? Color.white.opacity(0.85) : Color.white.opacity(0.05))
                .frame(width: 22, height: 22)
                .glassEffect(.regular, in: Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                .position(p)
                .allowsHitTesting(false)
        }
    }
}

/// Cuts the on-screen glass wherever your hand is in front of it (ARKit people segmentation + depth).
struct HandMaskModifier: ViewModifier {
    @EnvironmentObject private var mask: HandMaskModel
    @EnvironmentObject private var core: XRCore

    func body(content: Content) -> some View {
        let rect = core.monoImageRect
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
