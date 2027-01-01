import Foundation

/// The last known state of several environments, problems first.
struct WidgetOverview: Hashable, Sendable {
    enum Health: Int, Sendable {
        case offline, unhealthy, unknown, healthy
    }

    struct Item: Hashable, Sendable, Identifiable {
        var target: WidgetTarget
        var name: String
        var serverName: String
        /// `nil` when nothing was ever loaded for this environment.
        var status: WidgetStatus?
        var isStale: Bool

        var id: WidgetTarget { target }

        var health: Health {
            guard let status else { return .unknown }
            if !status.online { return .offline }
            return status.unhealthy > 0 ? .unhealthy : .healthy
        }
    }

    /// Set when the widget shows a single server.
    let serverName: String?
    let items: [Item]
    let showsServerNames: Bool

    init(serverName: String?, items: [Item]) {
        self.serverName = serverName
        self.items = items.sorted { lhs, rhs in
            if lhs.health != rhs.health { return lhs.health.rawValue < rhs.health.rawValue }
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.target.rawValue < rhs.target.rawValue : order == .orderedAscending
        }
        showsServerNames = Set(items.map(\.target.profileID)).count > 1
    }

    private var statuses: [WidgetStatus] { items.compactMap(\.status) }

    var online: Int { statuses.count(where: \.online) }
    var offline: Int { statuses.count { !$0.online } }
    var unknown: Int { items.count(where: { $0.status == nil }) }
    /// Containers, unlike `needingAttention`, which counts environments.
    var unhealthy: Int { statuses.reduce(0) { $0 + $1.unhealthy } }
    var needingAttention: Int { items.count { $0.health == .offline || $0.health == .unhealthy } }
    var running: Int { statuses.reduce(0) { $0 + $1.running } }
    var total: Int { statuses.reduce(0) { $0 + $1.total } }
    var pendingUpdates: Int { statuses.reduce(0) { $0 + $1.pendingUpdates } }
    var stale: Int { items.count(where: \.isStale) }
    var isStale: Bool { stale > 0 }
    /// Nothing could be updated, so no figure describes the current state.
    var isDisconnected: Bool { items.allSatisfy { $0.isStale || $0.status == nil } }
    /// The oldest one, so the age shown is never better than the data.
    var updatedAt: Date? { statuses.map(\.updatedAt).min() }
}

enum WidgetOverviewContent: Hashable, Sendable {
    /// No server has been added in the app yet.
    case needsServer
    /// The configured server was removed.
    case serverRemoved
    /// Nothing was ever loaded.
    case unavailable
    case overview(WidgetOverview)

    var needsRetry: Bool {
        switch self {
        case .unavailable: true
        // One server that stays out of reach must not use up the refreshes that
        // iOS grants, so only retry sooner when nothing could be updated.
        case .overview(let overview): overview.isDisconnected
        case .needsServer, .serverRemoved: false
        }
    }
}

enum WidgetOverviewLoader {
    /// - Parameter serverID: `nil` shows the environments of every server.
    static func cached(_ serverID: String?, store: WidgetSharedStore) -> WidgetOverviewContent {
        content(serverID, store: store) { _, _ in false }
    }

    static func load(
        _ serverID: String?,
        store: WidgetSharedStore,
        now: Date = .now,
        reachabilityLimit: Duration = WidgetReachability.limit,
        statusLimit: Duration = .seconds(20),
        connection: (String) -> WidgetConnection? = WidgetCredentialStore.read(profileID:),
        environments: @escaping @Sendable (WidgetConnection) async throws -> [WidgetEnvironment] = {
            try await WidgetStatusClient.fetchEnvironments($0)
        },
        fetch: @escaping @Sendable (WidgetConnection, Int) async throws -> WidgetStatus = {
            try await WidgetStatusClient.fetchStatus($0, environmentID: $1)
        }
    ) async -> WidgetOverviewContent {
        func isFresh(_ status: WidgetStatus) -> Bool {
            abs(now.timeIntervalSince(status.updatedAt)) < WidgetStatusLoader.freshness
        }

        let servers = store.servers.filter { serverID == nil || $0.id == serverID }
        let requests = servers.compactMap { server -> ServerRequest? in
            guard let connection = connection(server.id), connection.baseURL == server.baseURL else { return nil }
            let fresh = server.environments.filter { environment in
                store.status(for: .init(profileID: server.id, environmentID: environment.id)).map(isFresh) ?? false
            }
            // Everything is recent, so there is nothing to ask this server.
            guard server.environments.isEmpty || fresh.count < server.environments.count else { return nil }
            return ServerRequest(server: server, connection: connection, freshIDs: Set(fresh.map(\.id)))
        }

        let responses = await withTaskGroup(of: ServerResponse?.self) { group in
            for request in requests {
                group.addTask {
                    await request.run(
                        limit: reachabilityLimit, statusLimit: statusLimit, environments: environments, fetch: fetch
                    )
                }
            }
            return await group.reduce(into: [ServerResponse]()) { result, response in
                if let response { result.append(response) }
            }
        }

        var live: [String: [WidgetEnvironment]] = [:]
        var refreshed: Set<WidgetTarget> = []
        for response in responses {
            let id = response.server.id
            // The server may have been edited or removed while the requests were running.
            guard store.server(id)?.baseURL == response.server.baseURL else { continue }
            live[id] = response.environments
            let ids = Set(response.environments.map(\.id))
            store.removeStatuses { $0.profileID == id && !ids.contains($0.environmentID) }
            for (environmentID, status) in response.statuses {
                let target = WidgetTarget(profileID: id, environmentID: environmentID)
                store.saveStatus(status, for: target)
                refreshed.insert(target)
            }
        }
        return content(serverID, store: store, live: live) { target, status in
            !refreshed.contains(target) && !isFresh(status)
        }
    }

    private static func content(
        _ serverID: String?,
        store: WidgetSharedStore,
        live: [String: [WidgetEnvironment]] = [:],
        isStale: (WidgetTarget, WidgetStatus) -> Bool
    ) -> WidgetOverviewContent {
        let all = store.servers
        guard !all.isEmpty else { return .needsServer }
        let servers = all.filter { serverID == nil || $0.id == serverID }
        guard !servers.isEmpty else { return .serverRemoved }

        let items = servers.flatMap { server in
            (live[server.id] ?? knownEnvironments(server, store: store)).map { environment in
                let target = WidgetTarget(profileID: server.id, environmentID: environment.id)
                let status = store.status(for: target)
                return WidgetOverview.Item(
                    target: target,
                    name: environment.name,
                    serverName: server.name,
                    status: status,
                    isStale: status.map { isStale(target, $0) } ?? false
                )
            }
        }
        guard items.contains(where: { $0.status != nil }) else { return .unavailable }
        return .overview(WidgetOverview(serverName: servers.count == 1 ? servers[0].name : nil, items: items))
    }

    /// The app saves the environments of servers it has opened. The others are
    /// only known through what this extension loaded before.
    private static func knownEnvironments(_ server: WidgetServer, store: WidgetSharedStore) -> [WidgetEnvironment] {
        guard server.environments.isEmpty else { return server.environments }
        return store.statuses(profileID: server.id).map { WidgetEnvironment(id: $0.key, name: $0.value.environmentName) }
    }
}

private struct ServerResponse: Sendable {
    let server: WidgetServer
    let environments: [WidgetEnvironment]
    let statuses: [Int: WidgetStatus]
}

private struct ServerRequest: Sendable {
    let server: WidgetServer
    let connection: WidgetConnection
    let freshIDs: Set<Int>

    /// Keeps memory low on servers with many environments.
    private static let maximumRequests = 6

    /// `nil` when the server does not answer. Its environments are not tried
    /// then, because the extension has little time to wait for more timeouts.
    func run(
        limit: Duration,
        statusLimit: Duration,
        environments: @escaping @Sendable (WidgetConnection) async throws -> [WidgetEnvironment],
        fetch: @escaping @Sendable (WidgetConnection, Int) async throws -> WidgetStatus
    ) async -> ServerResponse? {
        let connection = connection
        // Dockhand answers this from its own database, so it is quick to load.
        guard let current = try? await WidgetReachability.withDeadline(limit, { try await environments(connection) }) else {
            return nil
        }
        let statuses = await withTaskGroup(of: (Int, WidgetStatus?)?.self) { group in
            var pending = current.lazy.map(\.id).filter { !freshIDs.contains($0) }.makeIterator()
            func addNext() {
                guard let id = pending.next() else { return }
                group.addTask { (id, try? await fetch(connection, id)) }
            }
            // Requests wait for their turn, so their own timeouts add up. This
            // limits all of them together and keeps what has arrived.
            group.addTask {
                try? await Task.sleep(for: statusLimit)
                return nil
            }
            for _ in 0..<Self.maximumRequests { addNext() }
            defer { group.cancelAll() }

            var remaining = current.count { !freshIDs.contains($0.id) }
            var result: [Int: WidgetStatus] = [:]
            while remaining > 0, case let (id, status)?? = await group.next() {
                result[id] = status
                remaining -= 1
                addNext()
            }
            return result
        }
        return ServerResponse(server: server, environments: current, statuses: statuses)
    }
}
