import AppIntents
import WidgetKit

/// Runs in the app. A reload from the widget extension updates only the copy
/// that was tapped. The app refresh is what updates every copy, including HomeView.
struct AdjustVolumeIntent: AppIntent {
    static var title: LocalizedStringResource = "Adjust Bluesound Volume"
    static var description = IntentDescription("Raises or lowers one Bluesound player.")
    static var isDiscoverable: Bool = false
    static var openAppWhenRun: Bool = false
    static var supportedModes: IntentModes = .background
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Player")
    var playerID: String

    @Parameter(title: "Change")
    var delta: Int

    init() {
        playerID = ""
        delta = 0
    }

    init(playerID: String, delta: Int) {
        self.playerID = playerID
        self.delta = delta
    }

    func perform() async throws -> some IntentResult {
        guard let player = PlayerStore.player(id: playerID) else { return .result() }
        // The player is the household volume. A saved number on this phone can be
        // behind another phone, so never step from the local snapshot.
        guard let current = try? await BluesoundClient.volume(of: player),
              (0...100).contains(current) else {
            return .result()
        }
        guard let updated = try? await BluesoundClient.setVolume(
            BluesoundClient.roundedStep(current, delta: delta),
            of: player
        ) else {
            return .result()
        }
        PlayerStore.saveVolume(updated, for: player.id)
        WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
        return .result()
    }
}
