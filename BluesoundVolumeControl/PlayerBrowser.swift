import Darwin
import Foundation
import Observation
import WidgetKit

@MainActor
@Observable
final class PlayerBrowser {
    var players: [BluesoundPlayer] = []
    var selected: BluesoundPlayer?
    var statusMessage = "No saved players. Tap Scan to search this network."
    var isScanning = false

    private var displayNames: [String: String] = [:]
    private var scanID = UUID()
    private var scanTask: Task<Void, Never>?

    init() {
        players = PlayerStore.knownPlayers().sorted(by: Self.ordered)
        selected = PlayerStore.selectedPlayer()
        displayNames = PlayerStore.displayNames()
        if !players.isEmpty {
            statusMessage = ""
        }
    }

    /// Loads the saved players. A search runs only when `force` is true.
    func start(force: Bool = false) {
        if selected == nil {
            selected = PlayerStore.selectedPlayer()
        }
        loadCache()
        adoptSelection()
        guard force else { return }
        guard !isScanning else { return }

        let scan = UUID()
        scanID = scan
        isScanning = true
        statusMessage = "Searching this network…"
        scanTask = Task { @MainActor in
            await self.runScan(scan)
        }
    }

    private func loadCache() {
        let cached = PlayerStore.knownPlayers()
        guard !cached.isEmpty else { return }
        var byID: [String: BluesoundPlayer] = [:]
        for player in players {
            byID[player.id] = player
        }
        for player in cached where byID[player.id] == nil {
            byID[player.id] = player
        }
        players = byID.values.sorted(by: Self.ordered)
        if !players.isEmpty, !isScanning {
            statusMessage = ""
        }
    }

    private func runScan(_ scan: UUID) async {
        let hosts = LocalAddresses.slash24Hosts()
        guard !hosts.isEmpty else {
            finish(scan, message: "This device doesn't have a local network address to search.")
            return
        }

        let found = await SubnetScan.collect(hosts: hosts)
        guard !Task.isCancelled, scanID == scan else { return }
        publish(found)
        finish(scan, message: players.isEmpty ? "No players found on this network." : "")
    }

    private func finish(_ scan: UUID, message: String) {
        guard scanID == scan else { return }
        isScanning = false
        statusMessage = message
        scanTask = nil
    }

    var listedPlayers: [BluesoundPlayer] {
        players.sorted { lhs, rhs in
            let order = displayName(for: lhs).localizedCaseInsensitiveCompare(displayName(for: rhs))
            if order == .orderedSame {
                return lhs.port < rhs.port
            }
            return order == .orderedAscending
        }
    }

    func displayName(for player: BluesoundPlayer) -> String {
        if let custom = displayNames[player.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return player.name
    }

    func setDisplayName(_ name: String, for player: BluesoundPlayer) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = displayNames[player.id]
        if trimmed.isEmpty || trimmed == player.name {
            guard current != nil else { return }
            displayNames.removeValue(forKey: player.id)
            PlayerStore.saveDisplayName(nil, for: player.id)
        } else {
            guard current != trimmed else { return }
            displayNames[player.id] = trimmed
            PlayerStore.saveDisplayName(trimmed, for: player.id)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
    }

    private func publish(_ incoming: [BluesoundPlayer]) {
        guard !incoming.isEmpty else { return }
        var byID: [String: BluesoundPlayer] = [:]
        for player in players {
            byID[player.id] = player
        }
        for player in incoming {
            if let existing = byID[player.id] {
                byID[player.id] = preferred(existing, player)
            } else {
                byID[player.id] = player
            }
        }
        let sorted = byID.values.sorted(by: Self.ordered)
        let changed = sorted != players
        players = sorted
        if changed {
            PlayerStore.save(knownPlayers: players)
        }
        adoptSelection()
    }

    private func preferred(_ existing: BluesoundPlayer, _ incoming: BluesoundPlayer) -> BluesoundPlayer {
        let incomingIsAddress = incoming.name.isEmpty || incoming.name == incoming.host
        let keepExisting = incomingIsAddress && !existing.name.isEmpty && existing.name != existing.host
        let name = keepExisting ? existing.name : incoming.name
        return BluesoundPlayer(name: name, host: incoming.host, port: incoming.port)
    }

    /// Keeps the saved player when its address changes, and picks the only player found.
    private func adoptSelection() {
        guard let selected else {
            if players.count == 1, let only = players.first {
                self.selected = only
                PlayerStore.save(player: only)
                WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
            }
            return
        }

        if let match = players.first(where: { $0.id == selected.id }) {
            replaceSelection(with: match, previous: selected)
            return
        }

        let nameMatches = players.filter { $0.name == selected.name }
        if nameMatches.count == 1, let match = nameMatches.first {
            replaceSelection(with: match, previous: selected)
        }
    }

    private func replaceSelection(with match: BluesoundPlayer, previous: BluesoundPlayer) {
        guard match != previous else { return }
        selected = match
        PlayerStore.save(player: match)
        WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
    }

    private nonisolated static func ordered(_ lhs: BluesoundPlayer, _ rhs: BluesoundPlayer) -> Bool {
        let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if order == .orderedSame {
            return lhs.port < rhs.port
        }
        return order == .orderedAscending
    }
}

/// IPv4 addresses on the device's own Ethernet or Wi-Fi, expanded to the /24 around each one.
nonisolated private enum LocalAddresses {
    nonisolated static func slash24Hosts() -> [String] {
        var prefixes: Set<String> = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            if let prefix = slash24Prefix(interface) {
                prefixes.insert(prefix)
            }
            cursor = interface.pointee.ifa_next
        }

        return prefixes.sorted().flatMap { prefix in
            (1...254).map { "\(prefix).\($0)" }
        }
    }

    nonisolated private static func slash24Prefix(_ interface: UnsafeMutablePointer<ifaddrs>) -> String? {
        let flags = Int32(interface.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { return nil }
        guard let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
        let name = String(cString: interface.pointee.ifa_name)
        guard name.hasPrefix("en") else { return nil }

        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(
            address,
            socklen_t(address.pointee.sa_len),
            &host,
            socklen_t(host.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard result == 0 else { return nil }
        return privateSlash24Prefix(String(cString: host))
    }

    nonisolated private static func privateSlash24Prefix(_ ip: String) -> String? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4,
              let first = UInt8(parts[0]),
              let second = UInt8(parts[1]),
              UInt8(parts[2]) != nil,
              UInt8(parts[3]) != nil else { return nil }
        let isPrivate = first == 10
            || (first == 172 && (16...31).contains(Int(second)))
            || (first == 192 && second == 168)
        guard isPrivate else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2])"
    }
}

/// Asks each address on ports 11000, 11010, 11020, and 11030 for its player name.
nonisolated private enum SubnetScan {
    nonisolated private static let ports = [11000, 11010, 11020, 11030]
    nonisolated private static let timeout: TimeInterval = 1
    nonisolated private static let hostLimit = 32

    nonisolated static func collect(hosts: [String]) async -> [BluesoundPlayer] {
        await withTaskGroup(of: [BluesoundPlayer].self) { group in
            var remaining = hosts.makeIterator()
            func enqueue() {
                guard let host = remaining.next() else { return }
                group.addTask {
                    await probe(host: host)
                }
            }
            for _ in 0..<hostLimit {
                enqueue()
            }

            var found: [BluesoundPlayer] = []
            for await players in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                found.append(contentsOf: players)
                enqueue()
            }
            return found
        }
    }

    nonisolated private static func probe(host: String) async -> [BluesoundPlayer] {
        await withTaskGroup(of: BluesoundPlayer?.self) { group in
            for port in ports {
                group.addTask {
                    if Task.isCancelled { return nil }
                    let candidate = BluesoundPlayer(name: host, host: host, port: port)
                    guard let name = await BluesoundClient.playerName(of: candidate, timeout: timeout),
                          !name.isEmpty else { return nil }
                    return BluesoundPlayer(name: name, host: host, port: port)
                }
            }

            var found: [BluesoundPlayer] = []
            for await player in group {
                if let player {
                    found.append(player)
                }
            }
            return found
        }
    }
}
