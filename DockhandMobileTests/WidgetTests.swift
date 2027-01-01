import DockhandAPI
import XCTest
@testable import DockhandMobile

final class WidgetTests: XCTestCase, @unchecked Sendable {
    private var defaults: UserDefaults!
    private var store: WidgetSharedStore!
    private let suite = "WidgetTests"
    private let home = WidgetServer(
        id: "home", name: "Home", baseURL: URL(string: "https://home.test")!, environments: [.init(id: 1, name: "Local")]
    )
    private let target = WidgetTarget(profileID: "home", environmentID: 1)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        store = WidgetSharedStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func status(running: Int = 3, cpu: Double = 10, updatedAt: Date) -> WidgetStatus {
        WidgetStatus(
            environmentName: "Local", online: true, running: running, total: 4, unhealthy: 0, pendingUpdates: 0,
            stacksRunning: 1, stacksTotal: 1, cpuPercent: cpu, memoryPercent: 20, updatedAt: updatedAt
        )
    }

    private func connection(_ url: String = "https://home.test") -> WidgetConnection {
        WidgetConnection(baseURL: URL(string: url)!, token: "secret", headers: [])
    }

    // MARK: Target and deep link

    func testTargetRoundTripsThroughRawValueAndURL() throws {
        let target = WidgetTarget(profileID: "a:b c&d", environmentID: 12)
        XCTAssertEqual(WidgetTarget(rawValue: target.rawValue), target)
        XCTAssertEqual(WidgetTarget(url: try XCTUnwrap(target.url)), target)
    }

    func testMalformedTargetsAreRejected() throws {
        for value in ["", ":1", "home", "home:", "home:x"] {
            XCTAssertNil(WidgetTarget(rawValue: value), value)
        }
        for value in [
            "https://environment?server=home&environment=1",
            "dockhand-mobile://settings?server=home&environment=1",
            "dockhand-mobile://environment?server=&environment=1",
            "dockhand-mobile://environment?server=home",
            "dockhand-mobile://environment?server=home&environment=x"
        ] {
            XCTAssertNil(WidgetTarget(url: try XCTUnwrap(URL(string: value))), value)
        }
    }

    // MARK: Store

    func testOlderStatusNeverReplacesNewerOne() {
        store.saveStatus(status(running: 3, updatedAt: now), for: target)
        store.saveStatus(status(running: 1, updatedAt: now.addingTimeInterval(-10)), for: target)
        XCTAssertEqual(store.status(for: target)?.running, 3)
    }

    @MainActor
    func testReloadsOnStateChangeOrAfterAWhile() {
        let shown = status(cpu: 10, updatedAt: now)
        XCTAssertTrue(WidgetPublisher.needsReload(from: nil, to: shown))
        XCTAssertFalse(WidgetPublisher.needsReload(from: shown, to: status(cpu: 60, updatedAt: now.addingTimeInterval(15))))
        XCTAssertTrue(WidgetPublisher.needsReload(from: shown, to: status(running: 2, updatedAt: now.addingTimeInterval(15))))
        XCTAssertTrue(WidgetPublisher.needsReload(from: shown, to: status(cpu: 10, updatedAt: now.addingTimeInterval(300))))
    }

    // MARK: Loader

    func testLoaderReportsMissingServerAndEnvironment() async {
        let empty = await WidgetStatusLoader.load(target, store: store, connection: { _ in nil })
        XCTAssertEqual(empty, .needsServer)

        store.servers = [home]
        let unselected = await WidgetStatusLoader.load(nil, store: store, connection: { _ in nil })
        XCTAssertEqual(unselected, .needsEnvironment)

        // A widget of a removed server must not fall back to the app's selection.
        store.selection = target
        let removed = await WidgetStatusLoader.load(.init(profileID: "gone", environmentID: 1), store: store, connection: { _ in nil })
        XCTAssertEqual(removed, .needsEnvironment)
    }

    func testLoaderFetchesSavesAndFollowsSelection() async {
        store.servers = [home]
        store.selection = target
        let fresh = status(updatedAt: now)
        let content = await WidgetStatusLoader.load(nil, store: store, now: now, connection: { _ in connection() }, fetch: { _, id in
            XCTAssertEqual(id, 1)
            return fresh
        })
        XCTAssertEqual(content, .status(fresh, target, isStale: false))
        XCTAssertEqual(store.status(for: target), fresh)
    }

    func testLoaderKeepsLastKnownDataWhenServerIsUnreachable() async {
        store.servers = [home]
        let failing: (WidgetConnection, Int) async throws -> WidgetStatus = { _, _ in throw URLError(.cannotConnectToHost) }
        let nothing = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection() }, fetch: failing)
        XCTAssertEqual(nothing, .unavailable(target))
        XCTAssertTrue(nothing.needsRetry)

        let old = status(updatedAt: now.addingTimeInterval(-3600))
        store.saveStatus(old, for: target)
        let stale = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection() }, fetch: failing)
        XCTAssertEqual(stale, .status(old, target, isStale: true))
    }

    func testLoaderReportsAnEnvironmentDeletedOnTheServer() async {
        store.servers = [home]
        store.saveStatus(status(updatedAt: now.addingTimeInterval(-3600)), for: target)
        let content = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection() }, fetch: { _, _ in
            throw WidgetStatusClient.ClientError.environmentRemoved
        })
        XCTAssertEqual(content, .environmentRemoved)
        XCTAssertFalse(content.needsRetry)
        XCTAssertNil(store.status(for: target))
    }

    func testLoaderReusesRecentDataWithoutARequest() async {
        store.servers = [home]
        let recent = status(updatedAt: now.addingTimeInterval(-30))
        store.saveStatus(recent, for: target)
        let content = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection() }, fetch: { _, _ in
            XCTFail("Unexpected request")
            throw URLError(.unknown)
        })
        XCTAssertEqual(content, .status(recent, target, isStale: false))
    }

    func testCredentialsAreNeverUsedForAnotherAddress() async {
        store.servers = [home]
        let content = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection("https://old.test") }, fetch: { _, _ in
            XCTFail("Unexpected request")
            throw URLError(.unknown)
        })
        XCTAssertEqual(content, .unavailable(target))
    }

    func testResponseIsDiscardedWhenServerChangesDuringRequest() async throws {
        store.servers = [home]
        let store = try XCTUnwrap(self.store)
        let fresh = status(updatedAt: now)
        let content = await WidgetStatusLoader.load(target, store: store, now: now, connection: { _ in connection() }, fetch: { _, _ in
            store.servers = []
            return fresh
        })
        XCTAssertEqual(content, .needsServer)
        XCTAssertNil(store.status(for: target))
    }

    // MARK: Overview

    private func named(
        _ name: String, online: Bool = true, unhealthy: Int = 0, updatedAt: Date
    ) -> WidgetStatus {
        WidgetStatus(
            environmentName: name, online: online, running: online ? 3 : 0, total: online ? 4 : 0, unhealthy: unhealthy,
            pendingUpdates: 1, stacksRunning: 1, stacksTotal: 1, cpuPercent: 0, memoryPercent: 0, updatedAt: updatedAt
        )
    }

    private func overview(_ content: WidgetOverviewContent) throws -> WidgetOverview {
        guard case .overview(let overview) = content else {
            XCTFail("Unexpected content: \(content)")
            throw CancellationError()
        }
        return overview
    }

    func testOverviewSumsEveryServerAndPutsProblemsFirst() async throws {
        let nas = WidgetServer(id: "nas", name: "NAS", baseURL: URL(string: "https://nas.test")!, environments: [])
        store.servers = [home, nas]
        let now = now
        let content = await WidgetOverviewLoader.load(
            nil, store: store, now: now,
            connection: { self.connection("https://\($0).test") },
            environments: { connection in
                connection.baseURL.host() == "nas.test"
                    ? [.init(id: 1, name: "Backup"), .init(id: 2, name: "Media")]
                    : [.init(id: 1, name: "Local"), .init(id: 5, name: "Alpha")]
            },
            fetch: { connection, id in
                switch (connection.baseURL.host(), id) {
                case ("nas.test", 1): self.named("Backup", unhealthy: 2, updatedAt: now)
                case ("nas.test", 2): self.named("Media", online: false, updatedAt: now)
                case (_, 1): self.named("Local", updatedAt: now)
                default: throw URLError(.timedOut)
                }
            }
        )
        let result = try overview(content)
        XCTAssertEqual(result.items.map(\.name), ["Media", "Backup", "Alpha", "Local"])
        XCTAssertEqual(result.items.map(\.health), [.offline, .unhealthy, .unknown, .healthy])
        XCTAssertEqual([result.online, result.offline, result.unknown, result.unhealthy, result.needingAttention], [2, 1, 1, 2, 2])
        XCTAssertEqual([result.running, result.total, result.pendingUpdates], [6, 8, 3])
        XCTAssertNil(result.serverName)
        XCTAssertTrue(result.showsServerNames)
        XCTAssertFalse(content.needsRetry)
        // The single environment widgets reuse what the overview loaded.
        XCTAssertNotNil(store.status(for: .init(profileID: "nas", environmentID: 1)))
        // A server the app never opened is still known without a connection.
        XCTAssertEqual(try overview(WidgetOverviewLoader.cached("nas", store: store)).items.count, 2)
    }

    func testOverviewKeepsOldDataOnlyForWhatFailed() async throws {
        var server = home
        server.environments = [.init(id: 1, name: "Local"), .init(id: 2, name: "Edge")]
        store.servers = [server]
        let now = now
        let old = now.addingTimeInterval(-3600)
        store.saveStatus(named("Local", updatedAt: old), for: target)
        store.saveStatus(named("Edge", updatedAt: old), for: .init(profileID: "home", environmentID: 2))

        let partial = try overview(await WidgetOverviewLoader.load(
            nil, store: store, now: now, connection: { _ in self.connection() },
            environments: { _ in [.init(id: 1, name: "Local"), .init(id: 2, name: "Edge")] },
            fetch: { _, id in
                guard id == 1 else { throw URLError(.timedOut) }
                return self.named("Local", updatedAt: now)
            }
        ))
        XCTAssertEqual(partial.items.map(\.name), ["Edge", "Local"])
        XCTAssertEqual(partial.items.map(\.isStale), [true, false])
        XCTAssertEqual(partial.updatedAt, old)
        XCTAssertEqual(partial.serverName, "Home")

        let down = try overview(await WidgetOverviewLoader.load(
            nil, store: store, now: now.addingTimeInterval(600), connection: { _ in self.connection() },
            environments: { _ in throw URLError(.cannotConnectToHost) },
            fetch: { _, _ in
                XCTFail("An unreachable server must not be asked again")
                throw URLError(.unknown)
            }
        ))
        XCTAssertEqual(down.items.map(\.isStale), [true, true])
        XCTAssertTrue(WidgetOverviewContent.overview(down).needsRetry)
    }

    func testUnresponsiveServerDoesNotHoldBackTheOthers() async throws {
        let vpn = WidgetServer(
            id: "vpn", name: "VPN", baseURL: URL(string: "https://vpn.test")!, environments: [.init(id: 1, name: "Remote")]
        )
        store.servers = [vpn, home]
        let now = now
        store.saveStatus(named("Remote", updatedAt: now.addingTimeInterval(-3600)), for: .init(profileID: "vpn", environmentID: 1))
        let started = ContinuousClock.now
        let result = try overview(await WidgetOverviewLoader.load(
            nil, store: store, now: now, reachabilityLimit: .milliseconds(200),
            connection: { self.connection("https://\($0).test") },
            environments: { connection in
                if connection.baseURL.host() == "vpn.test" { try await Task.sleep(for: .seconds(30)) }
                return [.init(id: 1, name: "Local")]
            },
            fetch: { _, _ in self.named("Local", updatedAt: now) }
        ))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(result.items.map(\.name), ["Local", "Remote"])
        XCTAssertEqual(result.items.map(\.isStale), [false, true])
        XCTAssertEqual(result.stale, 1)
        XCTAssertFalse(result.isDisconnected)
    }

    func testReachabilityProbeOnlyCutsOffUnreachableServers() async throws {
        let hang: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(30)) }
        let started = ContinuousClock.now
        do {
            try await WidgetReachability.whileReachable(limit: .milliseconds(100), probe: hang, operation: hang)
            XCTFail("Expected a timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))

        // A slow environment of a reachable server outlives the limit.
        let slow = try await WidgetReachability.whileReachable(limit: .milliseconds(100), probe: {}, operation: {
            try await Task.sleep(for: .milliseconds(400))
            return 7
        })
        XCTAssertEqual(slow, 7)
    }

    func testOverviewReusesRecentDataAndDropsRemovedEnvironments() async throws {
        store.servers = [home]
        store.saveStatus(named("Local", updatedAt: now.addingTimeInterval(-30)), for: target)
        let recent = try overview(await WidgetOverviewLoader.load(
            "home", store: store, now: now, connection: { _ in self.connection() },
            environments: { _ in
                XCTFail("Unexpected request")
                throw URLError(.unknown)
            }
        ))
        XCTAssertFalse(recent.isStale)

        let now = now.addingTimeInterval(3600)
        let replaced = try overview(await WidgetOverviewLoader.load(
            "home", store: store, now: now, connection: { _ in self.connection() },
            environments: { _ in [.init(id: 9, name: "New")] },
            fetch: { _, _ in self.named("New", updatedAt: now) }
        ))
        XCTAssertEqual(replaced.items.map(\.name), ["New"])
        XCTAssertNil(store.status(for: target))
    }

    func testOverviewReportsMissingServersAndNeverSendsCredentialsElsewhere() async {
        let fail: @Sendable (WidgetConnection) async throws -> [WidgetEnvironment] = { _ in
            XCTFail("Unexpected request")
            throw URLError(.unknown)
        }
        let empty = await WidgetOverviewLoader.load(nil, store: store, connection: { _ in nil }, environments: fail)
        XCTAssertEqual(empty, .needsServer)
        store.servers = [home]
        let removed = await WidgetOverviewLoader.load("gone", store: store, connection: { _ in nil }, environments: fail)
        XCTAssertEqual(removed, .serverRemoved)
        let moved = await WidgetOverviewLoader.load(
            nil, store: store, connection: { _ in self.connection("https://old.test") }, environments: fail
        )
        XCTAssertEqual(moved, .unavailable)
    }

    func testOverviewLimitsSimultaneousRequests() async throws {
        store.servers = [home]
        let now = now
        let counter = RequestCounter()
        let result = try overview(await WidgetOverviewLoader.load(
            nil, store: store, now: now, connection: { _ in self.connection() },
            environments: { _ in (1...20).map { .init(id: $0, name: "Environment \($0)") } },
            fetch: { _, id in
                await counter.begin()
                try await Task.sleep(for: .milliseconds(20))
                await counter.end()
                if id == 3 { throw URLError(.timedOut) }
                return self.named("Environment \(id)", updatedAt: now)
            }
        ))
        let (total, maximum) = await (counter.total, counter.maximum)
        XCTAssertEqual(total, 20)
        XCTAssertEqual(maximum, 6)
        XCTAssertEqual(result.online, 19)
        XCTAssertEqual(result.unknown, 1)
    }

    func testOverviewKeepsWhatArrivedBeforeTheLimit() async throws {
        store.servers = [home]
        let now = now
        let started = ContinuousClock.now
        let content = await WidgetOverviewLoader.load(
            nil, store: store, now: now, statusLimit: .milliseconds(500), connection: { _ in self.connection() },
            environments: { _ in (1...12).map { .init(id: $0, name: "Environment \($0)") } },
            fetch: { _, id in
                if id > 2 { try await Task.sleep(for: .seconds(30)) }
                return self.named("Environment \(id)", updatedAt: now)
            }
        )
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        let result = try overview(content)
        XCTAssertEqual(result.items.filter { $0.status != nil }.map(\.target.environmentID), [1, 2])
        XCTAssertEqual(result.unknown, 10)
    }

    // MARK: Client

    func testClientDecodesTheSameValuesAsTheApp() throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(WidgetProtocol.stats.utf8)) as? [String: Any])
        let widget = try XCTUnwrap(WidgetStatusClient.decodeStatus(object, updatedAt: now))
        XCTAssertEqual(widget, WidgetStatus(try DockhandService.decodeDashboardStats(object), updatedAt: now))
        XCTAssertEqual(widget.unhealthy, 2)
        XCTAssertEqual(widget.cpuPercent, 12.5)
        XCTAssertTrue(widget.online)
        XCTAssertNil(WidgetStatusClient.decodeStatus(["name": "x"], updatedAt: now))
    }

    func testClientSendsCredentialsAndReportsErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WidgetProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var connection = connection()
        connection.headers = [DockhandCustomHeader(name: "X-Proxy", value: "key")]
        // The stub only answers 200 when the query, token and header are all right.
        let status = try await WidgetStatusClient.fetchStatus(connection, environmentID: 7, session: session)
        XCTAssertEqual(status.environmentName, "Production")

        connection.token = "wrong"
        do {
            _ = try await WidgetStatusClient.fetchStatus(connection, environmentID: 7, session: session)
            XCTFail("Expected an error")
        } catch WidgetStatusClient.ClientError.unexpectedStatus(let code) {
            XCTAssertEqual(code, 401)
        }
    }

    func testClientOnlyReportsRemovalWhenTheServerListConfirmsIt() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WidgetProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        // The stub answers 404 for both, but still lists environment 8.
        for (id, isRemoved) in [(8, false), (9, true)] {
            do {
                _ = try await WidgetStatusClient.fetchStatus(connection("https://list.test"), environmentID: id, session: session)
                XCTFail("Expected an error")
            } catch WidgetStatusClient.ClientError.environmentRemoved {
                XCTAssertTrue(isRemoved)
            } catch WidgetStatusClient.ClientError.unexpectedStatus(404) {
                XCTAssertFalse(isRemoved)
            }
        }

        // A list that cannot be read in full is a failure, not a shorter list.
        do {
            _ = try await WidgetStatusClient.fetchEnvironments(connection("https://broken.test"), session: session)
            XCTFail("Expected an error")
        } catch WidgetStatusClient.ClientError.invalidResponse {}
    }

    // MARK: Publisher

    @MainActor
    func testPublisherMirrorsAndRemovesServers() throws {
        let profile = DockhandServerProfile(name: "Home", baseURL: "https://home.test/")
        let target = WidgetTarget(profileID: profile.id, environmentID: 1)
        defer {
            KeychainStore.deleteCredentials(profileID: profile.id)
            WidgetCredentialStore.delete(profileID: profile.id)
        }
        let headers = [DockhandCustomHeader(name: "X-Proxy", value: "key")]
        try KeychainStore.installSyncedCredentials(.init(token: "secret", headers: headers), profileID: profile.id)

        func sync(_ profiles: [DockhandServerProfile], pending: Set<String> = []) {
            WidgetPublisher.syncServers(profiles, pendingProfileIDs: pending, selection: target, store: store)
        }

        sync([profile])
        let url = try XCTUnwrap(URL(string: "https://home.test"))
        XCTAssertEqual(WidgetCredentialStore.read(profileID: profile.id), .init(baseURL: url, token: "secret", headers: headers))
        XCTAssertEqual(store.selection, target)
        // The app's own item must be unaffected by the shared copy.
        XCTAssertEqual(KeychainStore.readToken(profileID: profile.id), "secret")

        WidgetPublisher.updateEnvironments([.init(id: 1, name: "Local")], profileID: profile.id, store: store)
        store.saveStatus(status(updatedAt: now), for: target)
        sync([profile])
        XCTAssertEqual(store.server(profile.id)?.environments.count, 1)
        XCTAssertNotNil(store.status(for: target))

        var moved = profile
        moved.baseURL = "https://moved.test"
        sync([moved], pending: [profile.id])
        XCTAssertNil(WidgetCredentialStore.read(profileID: profile.id))
        XCTAssertNil(store.status(for: target))
        XCTAssertEqual(store.server(profile.id)?.environments, [])

        sync([moved])
        XCTAssertNotNil(WidgetCredentialStore.read(profileID: profile.id))
        sync([])
        XCTAssertTrue(store.servers.isEmpty)
        XCTAssertNil(WidgetCredentialStore.read(profileID: profile.id))
        XCTAssertEqual(KeychainStore.readToken(profileID: profile.id), "secret")
    }

    @MainActor
    func testUnknownServerLinkDoesNotChangeSelection() async {
        let model = AppModel()
        model.serverProfiles = [.init(id: "home", name: "Home", baseURL: "https://home.test")]
        model.selectedProfileID = "home"
        model.selectedEnvironmentID = 3
        let opened = await model.openEnvironment(.init(profileID: "other", environmentID: 1))
        XCTAssertFalse(opened)
        XCTAssertEqual(model.selectedProfileID, "home")
        XCTAssertEqual(model.selectedEnvironmentID, 3)
    }
}

private actor RequestCounter {
    private var active = 0
    private(set) var maximum = 0
    private(set) var total = 0

    func begin() {
        active += 1
        total += 1
        maximum = max(maximum, active)
    }

    func end() { active -= 1 }
}

private final class WidgetProtocol: URLProtocol, @unchecked Sendable {
    static let stats = """
    {"id":7,"name":"Production","online":true,
     "containers":{"total":9,"running":7,"stopped":2,"unhealthy":2,"pendingUpdates":3},
     "stacks":{"total":4,"running":3,"partial":1},
     "metrics":{"cpuPercent":12.5,"memoryPercent":40}}
    """

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        switch (request.url?.host(), request.url?.path()) {
        case ("list.test", "/api/environments"): return respond(200, #"[{"id":8,"name":"Edge"}]"#)
        case ("broken.test", _): return respond(200, #"[{"id":8,"name":"Edge"},{"id":"x"}]"#)
        case ("list.test", _): return respond(404, "{}")
        default: break
        }
        let authorized = request.url?.absoluteString == "https://home.test/api/dashboard/stats?env=7"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer secret"
            && request.value(forHTTPHeaderField: "X-Proxy") == "key"
        respond(authorized ? 200 : 401, authorized ? Self.stats : "{}")
    }

    private func respond(_ statusCode: Int, _ body: String) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: statusCode, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
