import SwiftUI
import UIKit
import BackgroundTasks

@main
@MainActor
struct YunCeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appDelegate.model)
                .tint(Theme.ink)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        model.dataAvailable()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppModel.processingID, using: .main) { [model] task in
            Task { @MainActor in model.runProcessing(task) }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == UploadSession.identifier else {
            completionHandler()
            return
        }
        model.wakeForTransfer()
        UploadSession.shared.handleEvents { [model] in
            Task { @MainActor in
                await model.flushUploads()
                completionHandler()
            }
        }
    }
}
