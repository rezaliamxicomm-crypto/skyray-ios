import UIKit
import BackgroundTasks
import SkyRayCore

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppTheme.applyNavigationBar()
        SubscriptionImporter.installAppHooks()   // 3.1.0: the fetch is shared with the tunnel; what follows a stored subscription in the app (the next background refresh) is set here, before any fetch
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Etha.refreshTaskID, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            RefreshScheduler.handle(refresh)
        }
        return true
    }
}
