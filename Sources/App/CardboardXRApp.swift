import SwiftUI
import Translation
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.isIdleTimerDisabled = true
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // ARKit's camera image and intrinsics are native to landscape-right, and a
        // Cardboard viewer is used in landscape, so the whole app is locked to it.
        .landscapeRight
    }
}

@main
struct CardboardXRApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var core = XRCore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(core)
                .environmentObject(core.hover)
                .environmentObject(core.pointer)
                .environmentObject(core.mask)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var core: XRCore

    var body: some View {
        ZStack {
            Color.black
            XRMetalView(core: core)
                .allowsHitTesting(false)
            // Transparent touch layer: screen taps / Cardboard button / finger painting.
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in core.touchChanged(value.location) }
                        .onEnded { value in core.touchEnded(value.location) }
                )
            HUDRoot()
            TranslationHost(translator: core.reader.translator)
            if let entry = core.textEntry {
                TextEntryBar(entry: entry)
            }
        }
        .ignoresSafeArea()
        .onAppear { core.start() }
    }
}


/// Invisible view that gives the translator an on-device translation session whenever it asks.
struct TranslationHost: View {
    @ObservedObject var translator: Translator

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .translationTask(translator.configuration) { session in
                await translator.run(session)
            }
    }
}


/// Keyboard bar at the top of the screen for typing into a floating browser.
struct TextEntryBar: View {
    @EnvironmentObject var core: XRCore
    let entry: TextEntry
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack {
            HStack(spacing: 10) {
                Image(systemName: entry.isAddress ? "safari" : "keyboard")
                    .foregroundStyle(.white.opacity(0.8))
                TextField(entry.title, text: $text)
                    .focused($focused)
                    .textInputAutocapitalization(entry.isAddress ? .never : .sentences)
                    .autocorrectionDisabled(entry.isAddress)
                    .keyboardType(entry.isAddress ? .webSearch : .default)
                    .submitLabel(entry.isAddress ? .go : .send)
                    .foregroundStyle(.white)
                    .onChange(of: text) { _, v in entry.onChange(v) }
                    .onSubmit {
                        entry.onSubmit(text)
                        core.textEntry = nil
                    }
                Button("Done") { core.textEntry = nil }
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 80)
            .padding(.top, 14)
            Spacer()
        }
        .onAppear {
            text = entry.text
            focused = true
        }
    }
}
