import SwiftUI
import UIKit
import AVFoundation

final class OrientationController {
    static let shared = OrientationController()
    var orientationMask: UIInterfaceOrientationMask = .portrait

    func setLandscape(_ landscape: Bool, leftHand: Bool) {
        if landscape {
            orientationMask = leftHand ? .landscapeLeft : .landscapeRight
        } else {
            orientationMask = .portrait
        }

        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first else { return }

            if #available(iOS 16.0, *) {
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: self.orientationMask)
                scene.requestGeometryUpdate(prefs) { _ in }
                scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            } else {
                let target: UIInterfaceOrientation = landscape
                    ? (leftHand ? .landscapeLeft : .landscapeRight)
                    : .portrait
                UIDevice.current.setValue(target.rawValue, forKey: "orientation")
                UIViewController.attemptRotationToDeviceOrientation()
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.isIdleTimerDisabled = true
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationController.shared.orientationMask
    }
}

@main
struct SpatialPlayApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            MainFeedView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .statusBarHidden(store.isCleanMode || store.isLandscapeMode)
                .task {
                    await store.bootstrap()
                }
        }
    }
}
