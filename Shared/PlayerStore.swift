import Foundation

/// Players and recent volumes shared with Home Screen widgets through the app group.
nonisolated enum PlayerStore {
    nonisolated static let appGroupID = "group.com.seajack0.bluesoundcontrol"
    nonisolated static let widgetKind = "BluesoundVolume"

    nonisolated private static let playerKey = "selectedPlayer"
    nonisolated private static let knownPlayersKey = "knownPlayers"
    nonisolated private static let volumesKey = "volumesByPlayer"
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

    nonisolated static func saveVolume(_ level: Int, for playerID: String) {
        var volumes = volumeMap()
        volumes[playerID] = level
        guard let data = try? JSONEncoder().encode(volumes) else { return }
        defaults.set(data, forKey: volumesKey)
    }

    nonisolated static func lastVolume(for playerID: String) -> Int? {
        if let level = volumeMap()[playerID] { return level }
        guard let selected = selectedPlayer(), selected.id == playerID,
              defaults.object(forKey: legacyVolumeKey) != nil else { return nil }
        return defaults.integer(forKey: legacyVolumeKey)
    }

    nonisolated private static func volumeMap() -> [String: Int] {
        guard let data = defaults.data(forKey: volumesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }
}
