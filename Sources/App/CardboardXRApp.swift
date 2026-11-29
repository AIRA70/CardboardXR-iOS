import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Diag.start()
        Diag.stage("didFinishLaunching")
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
            if let text = core.diagText {
                VStack {
                    Spacer()
                    Text(text)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, 24)
                        .padding(.horizontal, 60)
                }
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .onAppear { Diag.stage("RootView.onAppear → core.start"); core.start(); Diag.stage("core.start done") }
    }
}
