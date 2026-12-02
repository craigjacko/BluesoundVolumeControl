import BackgroundTasks
import Foundation
import UIKit
import WidgetKit

/// Reads the players on the local network and updates this device's widgets.
///
/// The player is the shared volume. Each phone reads it on its own schedule, so a
/// change made on one device shows up on the others. This does not follow the
/// player selected in the app.
nonisolated enum VolumeSync {
    nonisolated static let taskIdentifier = "com.seajack0.bluesoundcontrol.volume-refresh"
    private static var didRegister = false

    nonisolated static func register() {
        guard !didRegister else { return }
        didRegister = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refresh)
        }
    }

    nonisolated static func schedule() async {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: PlayerStore.volumeRefreshInterval)
        try? await BGTaskScheduler.shared.submitTaskRequest(request)
    }

    /// Finishes the player read after the app leaves the screen.
    nonisolated static func refreshAfterLeaving() {
        Task { @MainActor in
            let application = UIApplication.shared
            let completion = BackgroundCompletion()
            var identifier = UIBackgroundTaskIdentifier.invalid
            identifier = application.beginBackgroundTask(withName: "Bluesound volume") {
                if completion.finish() {
                    application.endBackgroundTask(identifier)
                }
            }
            Task {
                await refreshPlayers(forceReload: true)
                await MainActor.run {
                    guard completion.finish() else { return }
                    application.endBackgroundTask(identifier)
                }
            }
        }
    }

    /// Saves each level the players actually report. A missed player keeps its previous number.
    ///
    /// `pinned` wins over a read from the same pass, so a volume this device just set
    /// is the number widgets show. Widgets reload when a level changed, or when
    /// `forceReload` is set, so they match the snapshot the app is showing.
    @discardableResult
    nonisolated static func refreshPlayers(
        forceReload: Bool = false,
        pinned: [String: Int] = [:]
    ) async -> [String: Int] {
        let players = PlayerStore.knownPlayers().filter { pinned[$0.id] == nil }
        var levels = await readVolumes(of: players)
        for (id, level) in pinned {
            levels[id] = level
        }
        var changed = false
        for (id, level) in levels {
            if PlayerStore.saveVolume(level, for: id) {
                changed = true
            }
        }
        if changed || forceReload {
            WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
        }
        return levels
    }

    private nonisolated static func readVolumes(of players: [BluesoundPlayer]) async -> [String: Int] {
        guard !players.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Int)?.self) { group in
            for player in players {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    guard let level = try? await BluesoundClient.volume(of: player, timeout: 2),
                          (0...100).contains(level) else { return nil }
                    return (player.id, level)
                }
            }
            var found: [String: Int] = [:]
            for await item in group {
                if let (id, level) = item {
                    found[id] = level
                }
            }
            return found
        }
    }

    private nonisolated static func handle(_ task: BGAppRefreshTask) {
        let completion = BackgroundCompletion()
        let work = Task {
            await schedule()
            await refreshPlayers()
            if completion.finish() {
                task.setTaskCompleted(success: true)
            }
        }
        task.expirationHandler = {
            work.cancel()
            if completion.finish() {
                task.setTaskCompleted(success: false)
            }
        }
    }
}

/// Lets the background task complete from only one of the finish paths.
nonisolated private final class BackgroundCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}
