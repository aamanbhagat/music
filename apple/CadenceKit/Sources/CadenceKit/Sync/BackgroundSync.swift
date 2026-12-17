#if os(iOS)
import BackgroundTasks
import CadenceShared
import CoreBindings
import Foundation

/// Lets iOS sync with the Mac while Cadence is closed: a short refresh now
/// and then, and a longer run when the phone is idle (usually overnight,
/// charging). Both continue where the last one stopped.
public enum BackgroundSync {
    static var refreshID: String { (Bundle.main.bundleIdentifier ?? "app.cadence.Cadence") + ".refresh" }
    static var syncID: String { (Bundle.main.bundleIdentifier ?? "app.cadence.Cadence") + ".sync" }

    /// Call once, while the app is launching.
    @MainActor
    public static func register() {
        for id in [refreshID, syncID] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                Task { @MainActor in await run(task) }
            }
        }
    }

    /// Ask iOS for the next chances to sync. Call when the app goes to the
    /// background.
    public static func schedule() {
        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        try? BGTaskScheduler.shared.submit(refresh)

        let long = BGProcessingTaskRequest(identifier: syncID)
        long.requiresNetworkConnectivity = true
        long.requiresExternalPower = false
        long.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        try? BGTaskScheduler.shared.submit(long)
    }

    @MainActor
    private static func run(_ task: BGTask) async {
        schedule()
        let model: AppModel
        do {
            model = try SharedModel.current ?? AppModel(libraryDirectory: AppModel.defaultLibraryDirectory())
            SharedModel.current = model
        } catch {
            task.setTaskCompleted(success: false)
            return
        }
        let core = model.core
        // iOS ends the task when its time is up; stop cleanly, keeping what arrived.
        task.expirationHandler = { core.cancelSync() }
        let ok = await model.syncInBackground()
        task.setTaskCompleted(success: ok)
    }
}
#endif
