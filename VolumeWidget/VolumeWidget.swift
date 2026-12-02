import AppIntents
import SwiftUI
import WidgetKit

struct PlayerEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Player")
    static var defaultQuery = PlayerEntityQuery()

    var id: String
    var name: String
    var host: String
    var port: Int

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(host):\(port)")
    }

    init(_ player: BluesoundPlayer) {
        id = player.id
        name = player.name
        host = player.host
        port = player.port
    }
}

struct PlayerEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [PlayerEntity.ID]) async throws -> [PlayerEntity] {
        identifiers.compactMap { id in
            PlayerStore.player(id: id).map { PlayerEntity(PlayerStore.applyingDisplayName($0)) }
        }
    }

    func suggestedEntities() async throws -> [PlayerEntity] {
        PlayerStore.knownPlayers()
            .map { PlayerStore.applyingDisplayName($0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { PlayerEntity($0) }
    }

    func entities(matching string: String) async throws -> [PlayerEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return PlayerStore.knownPlayers().filter { player in
            let shown = PlayerStore.applyingDisplayName(player)
            return query.isEmpty
                || shown.name.localizedCaseInsensitiveContains(query)
                || player.name.localizedCaseInsensitiveContains(query)
                || player.host.localizedCaseInsensitiveContains(query)
                || "\(player.port)".contains(query)
        }.map { PlayerEntity(PlayerStore.applyingDisplayName($0)) }
    }
}

struct SelectPlayerIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Bluesound Player"
    static var description = IntentDescription("Choose which player this widget controls.")

    @Parameter(title: "Player")
    var player: PlayerEntity?

    init() {}

    init(player: PlayerEntity?) {
        self.player = player
    }
}

struct VolumeEntry: TimelineEntry {
    let date: Date
    let playerID: String?
    let playerName: String?
    let volume: Int?
    let message: String?
}

struct VolumeProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> VolumeEntry {
        VolumeEntry(date: .now, playerID: nil, playerName: "Living Room", volume: 35, message: nil)
    }

    func snapshot(for configuration: SelectPlayerIntent, in context: Context) async -> VolumeEntry {
        if context.isPreview {
            return placeholder(in: context)
        }
        return await entry(for: configuration)
    }

    func timeline(for configuration: SelectPlayerIntent, in context: Context) async -> Timeline<VolumeEntry> {
        let current = await entry(for: configuration)
        let refresh = Date.now.addingTimeInterval(PlayerStore.widgetRefreshInterval)
        return Timeline(entries: [current], policy: .after(refresh))
    }

    func recommendations() -> [AppIntentRecommendation<SelectPlayerIntent>] {
        PlayerStore.knownPlayers().map { player in
            let shown = PlayerStore.applyingDisplayName(player)
            return AppIntentRecommendation(
                intent: SelectPlayerIntent(player: PlayerEntity(shown)),
                description: LocalizedStringResource(stringLiteral: shown.name)
            )
        }
    }

    private func entry(for configuration: SelectPlayerIntent) async -> VolumeEntry {
        let player = resolvedPlayer(configuration)
        guard let player else {
            return VolumeEntry(
                date: .now,
                playerID: nil,
                playerName: nil,
                volume: nil,
                message: "Open the app, then touch and hold to choose a player."
            )
        }

        // The level just written is what the tap should show. Reading the player
        // again holds up the widget and can still come back with the old level.
        if let saved = PlayerStore.lastVolume(for: player.id), PlayerStore.volumeIsFresh(player.id) {
            return VolumeEntry(date: .now, playerID: player.id, playerName: player.name, volume: saved, message: nil)
        }

        do {
            let level = try await BluesoundClient.volume(of: player)
            guard (0...100).contains(level) else {
                return VolumeEntry(date: .now, playerID: player.id, playerName: player.name, volume: nil, message: "Fixed volume")
            }
            PlayerStore.saveVolume(level, for: player.id, onlyIfStale: true)
            let shown = PlayerStore.lastVolume(for: player.id) ?? level
            return VolumeEntry(date: .now, playerID: player.id, playerName: player.name, volume: shown, message: nil)
        } catch {
            let saved = PlayerStore.lastVolume(for: player.id)
            return VolumeEntry(
                date: .now,
                playerID: player.id,
                playerName: player.name,
                volume: saved,
                message: saved == nil ? "Can't reach player" : nil
            )
        }
    }

    /// Only the player saved on this widget. Choosing a player in the app does not retarget it.
    private func resolvedPlayer(_ configuration: SelectPlayerIntent) -> BluesoundPlayer? {
        guard let chosen = configuration.player else { return nil }
        let player = PlayerStore.player(id: chosen.id)
            ?? BluesoundPlayer(name: chosen.name, host: chosen.host, port: chosen.port)
        return PlayerStore.applyingDisplayName(player)
    }
}

struct VolumeWidgetEntryView: View {
    var entry: VolumeEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hifispeaker.fill")
                Text(entry.playerName ?? "Bluesound")
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))

            Spacer(minLength: 0)

            if let volume = entry.volume, let playerID = entry.playerID {
                Text("\(volume)")
                    .font(.system(size: 36, weight: .medium, design: .rounded))
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)

                HStack(spacing: 8) {
                    volumeButton(playerID: playerID, delta: -5, systemName: "speaker.minus.fill")
                    volumeButton(playerID: playerID, delta: 5, systemName: "speaker.plus.fill")
                }

                if let message = entry.message {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text(entry.message ?? "Open the app, then touch and hold to choose a player.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func volumeButton(playerID: String, delta: Int, systemName: String) -> some View {
        Button(intent: AdjustVolumeIntent(playerID: playerID, delta: delta)) {
            Image(systemName: systemName)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.plain)
    }
}

struct VolumeWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: PlayerStore.widgetKind,
            intent: SelectPlayerIntent.self,
            provider: VolumeProvider()
        ) { entry in
            VolumeWidgetEntryView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Bluesound Volume")
        .description("Change the volume of one Bluesound player. Add a widget for each player.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

#Preview(as: .systemSmall) {
    VolumeWidget()
} timeline: {
    VolumeEntry(date: .now, playerID: "preview", playerName: "Living Room", volume: 42, message: nil)
}
