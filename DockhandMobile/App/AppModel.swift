import DockhandAPI
import Foundation
import Observation

struct DockhandConnectionScope: Hashable, Sendable {
    var profileID: String?
    var environmentID: Int?
    var revision: Int = 0
}

enum DockhandServerAddress {
    static func normalizedURL(from value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        components.scheme = scheme
        if components.path == "/" {
            components.path = ""
        } else if components.path.count > 1 {
            components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = components.path.isEmpty ? "" : "/\(components.path)"
        }
        return components.url
    }
}

@MainActor
@Observable
final class AppModel {
    let serverSync = ServerSyncStore()
    private var connectionRevision = 0
    private var activeSyncPending = false
    var serverProfiles: [DockhandServerProfile]
    var selectedProfileID: String?
    var token: String
    var customHeaders: [DockhandCustomHeader]
    var environments: [Components.Schemas.Environment] = []
    var selectedEnvironmentID: Int?
    var isLoadingEnvironments = false
    private var environmentsLoadToken = UUID()
    @ObservationIgnored private(set) var profileRefreshTask: Task<Void, Never>?
    var environmentError: String?
    var lastHealthStatus: String?
    private(set) var dashboardRefreshRevision = 0

    private let session: URLSession?

    init(session: URLSession? = nil) {
        self.session = session
        let storedProfiles = PreferencesStore.serverProfiles
        let storedProfileID = PreferencesStore.selectedProfileID
        let resolvedProfileID = storedProfileID.flatMap { selectedID in
            storedProfiles.contains(where: { $0.id == selectedID }) ? selectedID : nil
        } ?? storedProfiles.first?.id
        if storedProfileID != resolvedProfileID {
            PreferencesStore.selectedProfileID = resolvedProfileID
        }
        if let resolvedProfileID {
            KeychainStore.migrateLegacyTokenIfNeeded(to: resolvedProfileID)
        }
        let resolvedToken = resolvedProfileID.flatMap { KeychainStore.readToken(profileID: $0) } ?? ""
        let resolvedHeaders = resolvedProfileID.map { KeychainStore.readCustomHeaders(profileID: $0) } ?? []
        let resolvedEnvironmentID = resolvedProfileID.flatMap { PreferencesStore.selectedEnvironmentID(for: $0) }

        self.serverProfiles = storedProfiles
        self.selectedProfileID = resolvedProfileID
        self.token = resolvedToken
        self.customHeaders = resolvedHeaders
        self.environments = []
        self.selectedEnvironmentID = resolvedEnvironmentID
        self.isLoadingEnvironments = false
        self.environmentError = nil
        self.lastHealthStatus = nil
        if let resolvedProfileID, serverSync.isPending(resolvedProfileID) {
            activeSyncPending = true
            token = ""
            customHeaders = []
        }
    }

    var selectedProfile: DockhandServerProfile? {
        serverProfiles.first(where: { $0.id == selectedProfileID }) ?? serverProfiles.first
    }

    var selectedProfileName: String {
        selectedProfile?.name ?? String(localized: "No server")
    }

    var baseURLText: String {
        selectedProfile?.baseURL ?? ""
    }

    var hasConnection: Bool {
        normalizedBaseURL != nil
    }

    private var waitingForCredentials: Bool {
        activeSyncPending || (selectedProfileID.map { serverSync.isPending($0) } ?? false)
    }

    var normalizedBaseURL: URL? {
        guard !waitingForCredentials else { return nil }
        return selectedProfile.flatMap { DockhandServerAddress.normalizedURL(from: $0.baseURL) }
    }

    var selectedEnvironment: Components.Schemas.Environment? {
        environments.first(where: { $0.id == selectedEnvironmentID }) ?? environments.first
    }

    var selectedEnvironmentName: String {
        selectedEnvironment?.name ?? String(localized: "No environment")
    }

    var connectionScopeID: String {
        "\(selectedProfileID ?? "none"):\(selectedEnvironmentID ?? -1):\(connectionRevision)"
    }

    /// A remembered environment ID alone is not enough: list tasks must restart
    /// when the new server's environment actually becomes available.
    var connectionLoadID: String {
        "\(connectionScopeID):\(selectedEnvironment?.id ?? -1)"
    }

    var connectionScope: DockhandConnectionScope {
        DockhandConnectionScope(profileID: selectedProfileID, environmentID: selectedEnvironmentID, revision: connectionRevision)
    }

    /// Builds a service carrying the active profile's token and custom headers.
    func service(baseURL: URL) -> DockhandService {
        DockhandService(baseURL: baseURL, token: token, customHeaders: customHeaders, session: session)
    }

    func isCurrentScope(_ scope: DockhandConnectionScope) -> Bool {
        connectionScope == scope
    }

    func environment(for scope: DockhandConnectionScope) -> Components.Schemas.Environment? {
        guard scope.profileID == selectedProfileID, scope.revision == connectionRevision else { return nil }
        return environments.first(where: { $0.id == scope.environmentID })
    }

    func bootstrap() async {
        serverSync.onChange = { [weak self] in self?.applySyncedServers() }
        serverSync.refresh()
        publishWidgetServers()
        await refreshEnvironments(forceEnvironmentReset: false)
    }

    /// Mirrors servers, credentials and the current selection for the widgets.
    private func publishWidgetServers() {
        let profiles = PreferencesStore.serverProfiles
        let selection = selectedProfileID.flatMap { profileID in
            selectedEnvironmentID.map { WidgetTarget(profileID: profileID, environmentID: $0) }
        }
        WidgetPublisher.syncServers(
            profiles,
            pendingProfileIDs: Set(profiles.map(\.id).filter { serverSync.isPending($0) }),
            selection: selection
        )
    }

    /// Opens the environment a widget points to. Unknown servers are ignored, so
    /// a stale widget or a foreign link cannot change the selection.
    @discardableResult
    func openEnvironment(_ target: WidgetTarget) async -> Bool {
        guard serverProfiles.contains(where: { $0.id == target.profileID }) else { return false }
        if selectedProfileID != target.profileID {
            PreferencesStore.setSelectedEnvironmentID(target.environmentID, for: target.profileID)
            await selectServerProfile(target.profileID)
        } else if environments.isEmpty || environments.contains(where: { $0.id == target.environmentID }) {
            selectEnvironment(target.environmentID)
        }
        return true
    }

    /// Persists the profile immediately. Reconnecting runs in the background so
    /// an unreachable server never blocks the editor.
    @discardableResult
    func saveServerProfile(
        profileID: String?,
        name: String,
        baseURLText: String,
        token: String,
        customHeaders: [DockhandCustomHeader] = [],
        makeActive: Bool = true,
        replacePendingCredentials: Bool = false
    ) -> Bool {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedURL = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = cleanedName.isEmpty ? cleanedURL : cleanedName

        let targetID = profileID ?? UUID().uuidString
        let pending = serverSync.isPending(targetID)
        guard pending == replacePendingCredentials else {
            serverSync.error = String(localized: "Credentials changed. Reopen this server before saving.")
            return false
        }
        let credentials = SyncedServerCredentials(
            token: DockhandToken.normalized(token),
            headers: DockhandCustomHeaderValidator.sanitized(customHeaders)
        )
        let reconnect = selectedProfileID != targetID || pending || selectedProfile?.baseURL != cleanedURL
            || self.token != credentials.token || self.customHeaders != credentials.headers
        let profile = DockhandServerProfile(id: targetID, name: resolvedName, baseURL: cleanedURL)

        do {
            try KeychainStore.installSyncedCredentials(credentials, profileID: targetID)
        } catch {
            serverSync.error = String(localized: "Could not save credentials. Unlock your device and try again.")
            return false
        }

        if let index = serverProfiles.firstIndex(where: { $0.id == targetID }) {
            if serverProfiles[index].baseURL != profile.baseURL {
                PreferencesStore.removeCachedDashboardSnapshots(for: targetID)
                PreferencesStore.removeSelectedEnvironmentID(for: targetID)
            }
            serverProfiles[index] = profile
        } else {
            serverProfiles.append(profile)
        }

        PreferencesStore.serverProfiles = serverProfiles

        serverSync.save(profile, position: serverProfiles.firstIndex(where: { $0.id == targetID }) ?? 0)
        if reconnect && (makeActive || selectedProfileID == nil || selectedProfileID == targetID) {
            activateProfile(targetID)
            scheduleProfileRefresh(reset: true)
        }
        publishWidgetServers()
        return true
    }

    func deleteServerProfile(_ profileID: String) async {
        if let profile = serverProfiles.first(where: { $0.id == profileID }) { serverSync.delete(profile) }
        serverProfiles.removeAll { $0.id == profileID }
        PreferencesStore.serverProfiles = serverProfiles
        PreferencesStore.removeSelectedEnvironmentID(for: profileID)
        PreferencesStore.removeCachedDashboardSnapshots(for: profileID)
        KeychainStore.deleteCredentials(profileID: profileID)
        publishWidgetServers()

        if selectedProfileID == profileID {
            activateProfile(serverProfiles.first?.id)
            await refreshEnvironments(forceEnvironmentReset: true)
        }
    }

    func moveServers(from source: IndexSet, to destination: Int) {
        guard (0...serverProfiles.count).contains(destination),
              source.allSatisfy({ serverProfiles.indices.contains($0) }) else { return }
        var reordered = serverProfiles
        let moving = source.sorted().map { reordered[$0] }
        for index in source.sorted(by: >) { reordered.remove(at: index) }
        reordered.insert(contentsOf: moving, at: destination - source.filter { $0 < destination }.count)
        serverProfiles = reordered
        PreferencesStore.serverProfiles = reordered
        serverSync.reorder(reordered)
        publishWidgetServers()
    }

    private func applySyncedServers() {
        // Also covers changes to servers that are not the active one.
        defer { publishWidgetServers() }
        let profiles = PreferencesStore.serverProfiles
        let active = profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first
        let pending = serverSync.isPending(active?.id ?? "")
        let newToken = pending ? "" : active.flatMap { KeychainStore.readToken(profileID: $0.id) } ?? ""
        let newHeaders = pending ? [] : active.map { KeychainStore.readCustomHeaders(profileID: $0.id) } ?? []
        let changed = pending != activeSyncPending || selectedProfile?.id != active?.id || selectedProfile?.baseURL != active?.baseURL || token != newToken || customHeaders != newHeaders || (pending && !environments.isEmpty)
        activeSyncPending = pending
        serverProfiles = profiles
        guard changed else { return }
        connectionRevision += 1
        environmentsLoadToken = UUID()
        selectedProfileID = active?.id
        PreferencesStore.selectedProfileID = active?.id
        token = newToken
        customHeaders = newHeaders
        environments = []
        selectedEnvironmentID = active.flatMap { PreferencesStore.selectedEnvironmentID(for: $0.id) }
        lastHealthStatus = nil
        environmentError = nil
        scheduleProfileRefresh(reset: false)
    }

    private func scheduleProfileRefresh(reset: Bool) {
        profileRefreshTask?.cancel()
        profileRefreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refreshEnvironments(forceEnvironmentReset: reset)
        }
    }

    func selectServerProfile(_ profileID: String, forceEnvironmentReset: Bool = false) async {
        guard selectedProfileID != profileID || forceEnvironmentReset else { return }

        guard serverProfiles.contains(where: { $0.id == profileID }) else { return }
        activateProfile(profileID)
        await refreshEnvironments(forceEnvironmentReset: true)
    }

    private func activateProfile(_ profileID: String?) {
        profileRefreshTask?.cancel()
        profileRefreshTask = nil
        connectionRevision += 1
        environmentsLoadToken = UUID()
        selectedProfileID = profileID
        PreferencesStore.selectedProfileID = profileID
        activeSyncPending = profileID.map { serverSync.isPending($0) } ?? false
        token = activeSyncPending ? "" : profileID.flatMap { KeychainStore.readToken(profileID: $0) } ?? ""
        customHeaders = activeSyncPending ? [] : profileID.map { KeychainStore.readCustomHeaders(profileID: $0) } ?? []
        selectedEnvironmentID = profileID.flatMap { PreferencesStore.selectedEnvironmentID(for: $0) }
        environments = []
        environmentError = nil
        lastHealthStatus = nil
        publishWidgetServers()
    }

    func refreshEnvironments(forceEnvironmentReset: Bool = false) async {
        let loadToken = UUID()
        environmentsLoadToken = loadToken
        guard selectedProfile != nil, !waitingForCredentials else {
            isLoadingEnvironments = false
            environmentError = nil
            environments = []
            lastHealthStatus = nil
            return
        }

        guard let baseURL = normalizedBaseURL,
              let profileID = selectedProfile?.id else {
            isLoadingEnvironments = false
            environmentError = String(localized: "Invalid Dockhand URL")
            environments = []
            lastHealthStatus = nil
            return
        }

        isLoadingEnvironments = true
        environmentError = nil

        defer {
            if loadToken == environmentsLoadToken { isLoadingEnvironments = false }
        }

        do {
            let service = self.service(baseURL: baseURL)
            // The first requests after launch or returning to the app often fail while
            // Wi-Fi or the local network permission wakes up; retry before giving up.
            let loaded = try await Self.retryingConnection {
                guard !Task.isCancelled, loadToken == self.environmentsLoadToken else { throw CancellationError() }
                let health: String
                do {
                    health = try await service.fetchHealthStatus()
                } catch {
                    throw DockhandConnectionStageError(stage: .health, underlying: error)
                }
                do {
                    guard loadToken == self.environmentsLoadToken else { throw CancellationError() }
                    return (health, try await service.fetchEnvironments())
                } catch {
                    throw DockhandConnectionStageError(stage: .environments, underlying: error)
                }
            }
            guard loadToken == environmentsLoadToken, selectedProfile?.id == profileID, !Task.isCancelled else { return }
            lastHealthStatus = loaded.0
            let loadedEnvironments = loaded.1
            environments = loadedEnvironments.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            let preferredEnvironmentID = if forceEnvironmentReset {
                PreferencesStore.selectedEnvironmentID(for: profileID) ?? selectedEnvironmentID
            } else {
                selectedEnvironmentID
            }

            if let preferredEnvironmentID,
               environments.contains(where: { $0.id == preferredEnvironmentID }) {
                selectedEnvironmentID = preferredEnvironmentID
            } else {
                selectedEnvironmentID = environments.first?.id
            }

            PreferencesStore.setSelectedEnvironmentID(selectedEnvironmentID, for: profileID)
            publishWidgetServers()
            WidgetPublisher.updateEnvironments(
                environments.map { WidgetEnvironment(id: $0.id, name: $0.name) },
                profileID: profileID
            )
        } catch {
            guard loadToken == environmentsLoadToken, selectedProfile?.id == profileID, !error.isDockhandCancellation else { return }
            // Keep the last known environments so screens recover on their own
            // once the server is reachable again.
            environmentError = error.dockhandUserFacingMessage
        }
    }

    /// Reconnects after a failed refresh, e.g. on pull to refresh or when the app
    /// returns to the foreground, instead of requiring Settings → Refresh.
    func recoverConnectionIfNeeded() async {
        guard selectedProfile != nil,
              !isLoadingEnvironments,
              environmentError != nil || environments.isEmpty else { return }
        await refreshEnvironments(forceEnvironmentReset: false)
    }

    private static func retryingConnection<T>(
        attempts: Int = 3,
        _ operation: () async throws -> T
    ) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch {
                guard attempt < attempts, !error.isDockhandCancellation else { throw error }
                try await Task.sleep(for: .seconds(attempt))
                attempt += 1
            }
        }
    }

    /// Checks a draft configuration without saving it, so users can verify
    /// proxy headers before committing them.
    func testConnection(
        baseURLText: String,
        token: String,
        customHeaders: [DockhandCustomHeader]
    ) async -> Result<Int, Error> {
        guard let baseURL = DockhandServerAddress.normalizedURL(from: baseURLText) else {
            return .failure(DockhandServiceError.message(String(localized: "Invalid Dockhand URL")))
        }

        let service = DockhandService(baseURL: baseURL, token: token, customHeaders: customHeaders)
        // Sessions wait for connectivity (needed for the local network prompt),
        // so an unknown host would otherwise hang until the resource timeout.
        return await withTaskGroup(of: Result<Int, Error>?.self) { group in
            group.addTask { await Self.runConnectionTest(service) }
            group.addTask {
                try? await Task.sleep(for: Self.connectionTestTimeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failure(DockhandConnectionStageError(stage: .health, underlying: URLError(.timedOut)))
        }
    }

    static let connectionTestTimeout: Duration = .seconds(20)

    private nonisolated static func runConnectionTest(_ service: DockhandService) async -> Result<Int, Error> {
        do {
            do {
                _ = try await service.fetchHealthStatus()
            } catch {
                throw DockhandConnectionStageError(stage: .health, underlying: error)
            }
            do {
                return .success(try await service.fetchEnvironments().count)
            } catch {
                throw DockhandConnectionStageError(stage: .environments, underlying: error)
            }
        } catch {
            return .failure(error)
        }
    }

    func selectEnvironment(_ environmentID: Int) {
        guard selectedEnvironmentID != environmentID else { return }
        selectedEnvironmentID = environmentID
        if let profileID = selectedProfile?.id {
            PreferencesStore.setSelectedEnvironmentID(environmentID, for: profileID)
        }
        publishWidgetServers()
    }

    func requestDashboardRefresh() {
        dashboardRefreshRevision &+= 1
    }
}
