import Foundation
import Network

nonisolated struct BluesoundPlayer: Identifiable, Codable, Hashable, Sendable {
    var name: String
    var host: String
    var port: Int

    var id: String { "\(host):\(port)" }
}

nonisolated enum BluesoundError: Error {
    case badURL
    case badResponse
}

/// Talks to a BluOS player over its local HTTP API.
nonisolated enum BluesoundClient {
    nonisolated static func volume(of player: BluesoundPlayer, timeout: TimeInterval = 4) async throws -> Int {
        let data = try await request(player: player, query: nil, timeout: timeout)
        return try parseLevel(data)
    }

    /// Moves by `delta`, then snaps to the nearest multiple of 5.
    nonisolated static func roundedStep(_ current: Int, delta: Int) -> Int {
        let shifted = current + delta
        let rounded = Int((Double(shifted) / 5).rounded()) * 5
        return min(100, max(0, rounded))
    }

    /// Sets an absolute level from 0 to 100. Grouped players follow along.
    nonisolated static func setVolume(_ level: Int, of player: BluesoundPlayer) async throws -> Int {
        let clamped = min(100, max(0, level))
        let data = try await request(player: player, query: "level=\(clamped)&tell_slaves=1")
        return (try? parseLevel(data)) ?? clamped
    }

    /// Zone name from `/SyncStatus`, so CI580 nodes on one IP stay distinct.
    nonisolated static func playerName(of player: BluesoundPlayer, timeout: TimeInterval = 4) async -> String? {
        guard let data = try? await request(player: player, path: "/SyncStatus", query: nil, timeout: timeout),
              let text = String(data: data, encoding: .utf8),
              let match = text.firstMatch(of: /<SyncStatus\b[^>]*\bname="([^"]*)"/) else {
            return nil
        }
        let name = unescape(String(match.output.1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    nonisolated private static func request(
        player: BluesoundPlayer,
        path: String = "/Volume",
        query: String?,
        timeout: TimeInterval = 4
    ) async throws -> Data {
        try await PlayerHTTP.get(
            host: player.host,
            port: player.port,
            path: path,
            query: query,
            timeout: timeout
        )
    }

    nonisolated private static func parseLevel(_ data: Data) throws -> Int {
        guard let text = String(data: data, encoding: .utf8),
              let match = text.firstMatch(of: /<volume\b[^>]*>\s*(-?\d+)/) else {
            throw BluesoundError.badResponse
        }
        guard let level = Int(match.output.1) else { throw BluesoundError.badResponse }
        return level
    }

    nonisolated private static func unescape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// One request at a time per player. These devices drop overlapping connections.
private actor PlayerLane {
    static let shared = PlayerLane()
    private var tails: [String: Task<Void, Never>] = [:]

    func run<T: Sendable>(_ key: String, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tails[key]
        let operationTask = Task { () throws -> T in
            await previous?.value
            return try await operation()
        }
        tails[key] = Task {
            _ = try? await operationTask.value
        }
        return try await operationTask.value
    }
}

/// HTTP on a plain TCP connection. The player often sends the XML and leaves the socket open,
/// so the reply is complete when the document ends, not when the connection closes.
nonisolated private enum PlayerHTTP {
    nonisolated static func get(
        host: String,
        port: Int,
        path: String,
        query: String?,
        timeout: TimeInterval
    ) async throws -> Data {
        try await PlayerLane.shared.run("\(host):\(port)") {
            try await open(host: host, port: port, path: path, query: query, timeout: timeout)
        }
    }

    nonisolated private static func open(
        host: String,
        port: Int,
        path: String,
        query: String?,
        timeout: TimeInterval
    ) async throws -> Data {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw BluesoundError.badURL
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let buffer = HTTPBuffer()
        return try await withCheckedThrowingContinuation { continuation in
            let gate = HTTPResume()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let target = query.map { "\(path)?\($0)" } ?? path
                    let hostHeader = host.contains(":") ? "[\(host)]:\(port)" : host
                    let message = "GET \(target) HTTP/1.0\r\nHost: \(hostHeader)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(message.utf8), completion: .contentProcessed { error in
                        if let error {
                            connection.cancel()
                            gate.resume(continuation, with: .failure(error))
                            return
                        }
                        receive(connection, buffer: buffer, gate: gate, continuation: continuation)
                    })
                case .failed(let error):
                    finish(connection, buffer: buffer, gate: gate, continuation: continuation, fallback: .failure(error))
                case .cancelled:
                    break
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                finish(connection, buffer: buffer, gate: gate, continuation: continuation, fallback: .failure(BluesoundError.badResponse))
            }
        }
    }

    nonisolated private static func receive(
        _ connection: NWConnection,
        buffer: HTTPBuffer,
        gate: HTTPResume,
        continuation: CheckedContinuation<Data, Error>
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let snapshot = buffer.append(data ?? Data())
            if let result = result(of: snapshot) {
                finish(connection, buffer: buffer, gate: gate, continuation: continuation, fallback: result)
                return
            }
            if let error {
                finish(connection, buffer: buffer, gate: gate, continuation: continuation, fallback: .failure(error))
                return
            }
            if isComplete {
                finish(connection, buffer: buffer, gate: gate, continuation: continuation, fallback: .failure(BluesoundError.badResponse))
                return
            }
            receive(connection, buffer: buffer, gate: gate, continuation: continuation)
        }
    }

    /// Uses a finished document when one is already buffered. `fallback` covers timeout and reset.
    nonisolated private static func finish(
        _ connection: NWConnection,
        buffer: HTTPBuffer,
        gate: HTTPResume,
        continuation: CheckedContinuation<Data, Error>,
        fallback: Result<Data, Error>
    ) {
        let result = result(of: buffer.copy()) ?? fallback
        guard gate.resume(continuation, with: result) else { return }
        connection.cancel()
    }

    nonisolated private static func result(of buffer: Data) -> Result<Data, Error>? {
        guard let text = String(data: buffer, encoding: .utf8) else { return nil }
        let hasDocument = text.contains("</volume>")
            || text.contains("</SyncStatus>")
            || text.contains("</status>")
        guard hasDocument else { return nil }
        if text.hasPrefix("HTTP/") {
            guard let code = statusCode(in: text) else { return nil }
            guard (200..<300).contains(code) else { return .failure(BluesoundError.badResponse) }
        }
        return .success(buffer)
    }

    nonisolated private static func statusCode(in text: String) -> Int? {
        let line = text.prefix { $0 != "\n" && $0 != "\r" }
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        return Int(fields[1])
    }
}

nonisolated private final class HTTPBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) -> Data {
        lock.lock()
        data.append(chunk)
        let copy = data
        lock.unlock()
        return copy
    }

    func copy() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

nonisolated private final class HTTPResume: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    /// Returns true for the first caller. Later callers are ignored so the socket is closed once.
    @discardableResult
    nonisolated func resume(
        _ continuation: CheckedContinuation<Data, Error>,
        with result: Result<Data, Error>
    ) -> Bool {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(with: result)
        }
        return shouldResume
    }
}
