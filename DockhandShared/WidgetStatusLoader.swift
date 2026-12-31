import DockhandAPI
import Foundation

/// A server behind a VPN that is off does not refuse the connection, it just
/// never answers. Reaching the server gets this short limit, so the longer
/// request timeout only applies to servers that are known to be there.
enum WidgetReachability {
    static let limit: Duration = .seconds(5)

    static func withDeadline<Value: Sendable>(
        _ limit: Duration,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    /// Runs the operation and the probe together, so a reachable server costs no
    /// extra time, and gives up as soon as the probe fails.
    static func whileReachable<Value: Sendable>(
        limit: Duration = limit,
        probe: @escaping @Sendable () async throws -> Void,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await withDeadline(limit, probe)
                return nil
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
            }
            throw CancellationError()
        }
    }
}

/// Minimal read-only client. The extension runs with little memory and time, so
/// it does not link the app's full service layer.
enum WidgetStatusClient {
    enum ClientError: Error {
        case unexpectedStatus(Int)
        case invalidResponse
        case environmentRemoved
    }

    private static let session: URLSession = {
        let configuration = DockhandHTTPSession.makeConfiguration()
        // A widget has seconds to answer, but remote environments can take over
        // ten on their first request. This is the limit the app uses too.
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration, delegate: DockhandRedirectGuard(), delegateQueue: nil)
    }()

    static func fetchStatus(
        _ connection: WidgetConnection,
        environmentID: Int,
        session: URLSession? = nil
    ) async throws -> WidgetStatus {
        let url = connection.baseURL
            .appending(path: "/api/dashboard/stats")
            .appending(queryItems: [URLQueryItem(name: "env", value: String(environmentID))])
        let requestedAt = Date.now
        let object: Any
        do {
            object = try await json(url, connection: connection, session: session)
        } catch ClientError.unexpectedStatus(404) {
            // Some proxies also answer 404 while the server is down, so only
            // trust it when the server's own list lacks the environment.
            let current = try await fetchEnvironments(connection, session: session)
            throw current.contains { $0.id == environmentID } ? ClientError.unexpectedStatus(404) : .environmentRemoved
        }
        guard let payload = object as? [String: Any],
              let status = decodeStatus(payload, updatedAt: requestedAt) else {
            throw ClientError.invalidResponse
        }
        return status
    }

    /// Fails early when the server itself cannot be reached.
    static func fetchStatusIfReachable(_ connection: WidgetConnection, environmentID: Int) async throws -> WidgetStatus {
        try await WidgetReachability.whileReachable {
            var request = URLRequest(url: connection.baseURL.appending(path: "/api/health"))
            request.applyDockhandCustomHeaders(connection.headers)
            // Any answer, even an error, proves that the server is there.
            _ = try await session.data(for: request)
        } operation: {
            try await fetchStatus(connection, environmentID: environmentID)
        }
    }

    static func fetchEnvironments(
        _ connection: WidgetConnection,
        session: URLSession? = nil
    ) async throws -> [WidgetEnvironment] {
        let object = try await json(connection.baseURL.appending(path: "/api/environments"), connection: connection, session: session)
        guard let payload = object as? [[String: Any]] else { throw ClientError.invalidResponse }
        // Environments missing from this list lose their saved data, so an
        // entry that cannot be read must not look like a removed environment.
        return try payload.map { item in
            guard let id = (item["id"] as? NSNumber)?.intValue, let name = item["name"] as? String else {
                throw ClientError.invalidResponse
            }
            return WidgetEnvironment(id: id, name: name)
        }
    }

    static func decodeStatus(_ object: [String: Any], updatedAt: Date) -> WidgetStatus? {
        guard object["id"] is NSNumber, let name = object["name"] as? String else { return nil }

        func number(_ group: String, _ key: String) -> NSNumber? {
            (object[group] as? [String: Any])?[key] as? NSNumber
        }
        func count(_ group: String, _ key: String) -> Int { number(group, key)?.intValue ?? 0 }

        return WidgetStatus(
            environmentName: name,
            online: object["online"] as? Bool ?? false,
            running: count("containers", "running"),
            total: count("containers", "total"),
            unhealthy: count("containers", "unhealthy"),
            pendingUpdates: count("containers", "pendingUpdates"),
            stacksRunning: count("stacks", "running"),
            stacksTotal: count("stacks", "total"),
            cpuPercent: number("metrics", "cpuPercent")?.doubleValue ?? 0,
            memoryPercent: number("metrics", "memoryPercent")?.doubleValue ?? 0,
            updatedAt: updatedAt
        )
    }

    private static func json(_ url: URL, connection: WidgetConnection, session: URLSession?) async throws -> Any {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !connection.token.isEmpty {
            request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        }
        request.applyDockhandCustomHeaders(connection.headers)

        let (data, response) = try await (session ?? Self.session).data(for: request)
        if let challenge = DockhandProxyChallenge.detect(response) { throw challenge }
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw ClientError.unexpectedStatus(response.statusCode)
        }
        return try JSONSerialization.jsonObject(with: data)
    }
}

enum WidgetContent: Hashable, Sendable {
    /// No server has been added in the app yet.
    case needsServer
    /// The configured server was removed, or nothing is selected.
    case needsEnvironment
    /// The environment was deleted on the server.
    case environmentRemoved
    /// Nothing was ever loaded for this environment.
    case unavailable(WidgetTarget)
    /// `isStale` means the last refresh failed and older data is shown.
    case status(WidgetStatus, WidgetTarget, isStale: Bool)

    var target: WidgetTarget? {
        switch self {
        case .needsServer, .needsEnvironment, .environmentRemoved: nil
        case .unavailable(let target), .status(_, let target, _): target
        }
    }

    var needsRetry: Bool {
        switch self {
        case .unavailable, .status(_, _, isStale: true): true
        default: false
        }
    }
}

enum WidgetStatusLoader {
    /// Data this recent is reused, so the reload that follows an app refresh, or
    /// several widgets showing one environment, do not repeat the request.
    static let freshness: TimeInterval = 60

    static func cached(_ configured: WidgetTarget?, store: WidgetSharedStore) -> WidgetContent {
        switch resolve(configured, store: store) {
        case .failure(let content): return content.value
        case .success(let target):
            guard let status = store.status(for: target) else { return .unavailable(target) }
            return .status(status, target, isStale: false)
        }
    }

    static func load(
        _ configured: WidgetTarget?,
        store: WidgetSharedStore,
        now: Date = .now,
        connection: (String) -> WidgetConnection? = WidgetCredentialStore.read(profileID:),
        fetch: (WidgetConnection, Int) async throws -> WidgetStatus = { try await WidgetStatusClient.fetchStatusIfReachable($0, environmentID: $1) }
    ) async -> WidgetContent {
        let target: WidgetTarget
        switch resolve(configured, store: store) {
        case .failure(let content): return content.value
        case .success(let resolved): target = resolved
        }

        if let status = store.status(for: target), abs(now.timeIntervalSince(status.updatedAt)) < freshness {
            return .status(status, target, isStale: false)
        }

        if let current = connection(target.profileID),
           current.baseURL == store.server(target.profileID)?.baseURL {
            // The server may be edited or removed while the request is running.
            func isCurrent() -> Bool { store.server(target.profileID)?.baseURL == current.baseURL }
            do {
                let status = try await fetch(current, target.environmentID)
                guard isCurrent() else { return cached(configured, store: store) }
                store.saveStatus(status, for: target)
                return .status(status, target, isStale: false)
            } catch WidgetStatusClient.ClientError.environmentRemoved {
                guard isCurrent() else { return cached(configured, store: store) }
                store.removeStatuses { $0 == target }
                return .environmentRemoved
            } catch {
                // Falls back to the last known data below.
            }
        }

        guard let status = store.status(for: target) else { return .unavailable(target) }
        return .status(status, target, isStale: true)
    }

    private struct Unresolved: Error { let value: WidgetContent }

    private static func resolve(_ configured: WidgetTarget?, store: WidgetSharedStore) -> Result<WidgetTarget, Unresolved> {
        let servers = store.servers
        guard !servers.isEmpty else { return .failure(Unresolved(value: .needsServer)) }
        guard let target = configured ?? store.selection,
              servers.contains(where: { $0.id == target.profileID }) else {
            return .failure(Unresolved(value: .needsEnvironment))
        }
        return .success(target)
    }
}
