import Foundation

/// Players and recent volumes shared with Home Screen widgets through the app group.
nonisolated enum PlayerStore {
    nonisolated static let appGroupID = "group.com.seajack0.bluesoundcontrol"
    nonisolated static let widgetKind = "BluesoundVolume"

    /// How often the app, in the background, re-reads the players.
    nonisolated static let volumeRefreshInterval: TimeInterval = 5 * 60

    /// How often a widget reads its player while the app is closed.
    nonisolated static let widgetRefreshInterval: TimeInterval = 60

    /// How often the open app re-reads players and pushes that snapshot to its widgets.
    nonisolated static let foregroundPollInterval: TimeInterval = 15

    /// A snapshot newer than this is shown as-is. Reading the player again can
    /// still return the previous level, and it delays the widget.
    nonisolated static let snapshotFreshInterval: TimeInterval = 30

    nonisolated private static let playerKey = "selectedPlayer"
    nonisolated private static let knownPlayersKey = "knownPlayers"
    nonisolated private static let volumesKey = "volumesByPlayer"
    nonisolated private static let volumeDatesKey = "volumeDates"
    nonisolated private static let legacyVolumeKey = "lastVolume"
    nonisolated private static let displayNamesKey = "displayNames"

    nonisolated private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    nonisolated static func selectedPlayer() -> BluesoundPlayer? {
        guard let data = defaults.data(forKey: playerKey) else { return nil }
        return try? JSONDecoder().decode(BluesoundPlayer.self, from: data)
    }

    nonisolated static func save(player: BluesoundPlayer) {
        guard let data = try? JSONEncoder().encode(player) else { return }
        defaults.set(data, forKey: playerKey)
    }

    nonisolated static func knownPlayers() -> [BluesoundPlayer] {
        guard let data = defaults.data(forKey: knownPlayersKey),
              let players = try? JSONDecoder().decode([BluesoundPlayer].self, from: data),
              !players.isEmpty else {
            if let selected = selectedPlayer() { return [selected] }
            return []
        }
        return players.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Adds to the saved list. A later scan that misses a static address must not erase it.
    nonisolated static func save(knownPlayers incoming: [BluesoundPlayer]) {
        guard !incoming.isEmpty else { return }
        var byID: [String: BluesoundPlayer] = [:]
        for player in knownPlayers() {
            byID[player.id] = player
        }
        for player in incoming {
            if let existing = byID[player.id],
               (player.name.isEmpty || player.name == player.host),
               !existing.name.isEmpty,
               existing.name != existing.host {
                continue
            }
            byID[player.id] = player
        }
        guard let data = try? JSONEncoder().encode(Array(byID.values)) else { return }
        defaults.set(data, forKey: knownPlayersKey)
    }

    nonisolated static func displayNames() -> [String: String] {
        guard let data = defaults.data(forKey: displayNamesKey),
              let names = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return names
    }

    /// Empty or whitespace clears the custom name and the widget uses the player name again.
    nonisolated static func saveDisplayName(_ name: String?, for playerID: String) {
        var names = displayNames()
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            names.removeValue(forKey: playerID)
        } else {
            names[playerID] = trimmed
        }
        guard let data = try? JSONEncoder().encode(names) else { return }
        defaults.set(data, forKey: displayNamesKey)
    }

    nonisolated static func applyingDisplayName(_ player: BluesoundPlayer) -> BluesoundPlayer {
        guard let name = displayNames()[player.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return player
        }
        return BluesoundPlayer(name: name, host: player.host, port: player.port)
    }

    /// Finds a player from the saved list, or from an `host:port` id.
    nonisolated static func player(id: String) -> BluesoundPlayer? {
        if let known = knownPlayers().first(where: { $0.id == id }) { return known }
        if let selected = selectedPlayer(), selected.id == id { return selected }
        guard let separator = id.lastIndex(of: ":"),
              let port = Int(id[id.index(after: separator)...]),
              port > 0 else { return nil }
        let host = String(id[..<separator])
        guard !host.isEmpty else { return nil }
        return BluesoundPlayer(name: host, host: host, port: port)
    }

    /// Stores the level a player reported. Returns true when that stored number changes.
    ///
    /// Pass `onlyIfStale` from a widget read so it cannot replace a level just set.
    @discardableResult
    nonisolated static func saveVolume(
        _ level: Int,
        for playerID: String,
        onlyIfStale: Bool = false
    ) -> Bool {
        if onlyIfStale, volumeIsFresh(playerID) { return false }
        var volumes = volumeMap()
        let changed = volumes[playerID] != level
        if changed {
            volumes[playerID] = level
            guard let data = try? JSONEncoder().encode(volumes) else { return false }
            defaults.set(data, forKey: volumesKey)
        }
        markFresh(playerID)
        flush()
        return changed
    }

    /// True when the app, or a recent player read, confirmed this level moments ago.
    nonisolated static func volumeIsFresh(
        _ playerID: String,
        within interval: TimeInterval = snapshotFreshInterval
    ) -> Bool {
        guard lastVolume(for: playerID) != nil, let date = volumeDates()[playerID] else { return false }
        return Date().timeIntervalSince(date) < interval
    }

    nonisolated static func lastVolume(for playerID: String) -> Int? {
        flush()
        if let level = volumeMap()[playerID] { return level }
        guard let selected = selectedPlayer(), selected.id == playerID,
              defaults.object(forKey: legacyVolumeKey) != nil else { return nil }
        return defaults.integer(forKey: legacyVolumeKey)
    }

    nonisolated private static func volumeMap() -> [String: Int] {
        guard let data = defaults.data(forKey: volumesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    nonisolated private static func volumeDates() -> [String: Date] {
        guard let data = defaults.data(forKey: volumeDatesKey),
              let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else {
            return [:]
        }
        return raw.mapValues { Date(timeIntervalSince1970: $0) }
    }

    nonisolated private static func markFresh(_ playerID: String) {
        var dates = volumeDates()
        dates[playerID] = Date()
        let raw = dates.mapValues { $0.timeIntervalSince1970 }
        guard let data = try? JSONEncoder().encode(raw) else { return }
        defaults.set(data, forKey: volumeDatesKey)
    }

    /// The timeline after a tap can run in a different process from the button.
    nonisolated private static func flush() {
        defaults.synchronize()
    }
}
