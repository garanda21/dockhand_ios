import Foundation
import WidgetKit

/// Keeps the data shared with the widget extension in step with the app, and
/// reloads the widgets only when it is worth it.
@MainActor
enum WidgetPublisher {
    /// The dashboard refreshes every few seconds. Without a state change, new
    /// resource usage and timestamps reach the widgets at this pace.
    private static let routineReloadInterval: TimeInterval = 5 * 60

    /// What the widgets were last asked to show, per environment.
    private static var announced: [WidgetTarget: WidgetStatus] = [:]

    static func syncServers(
        _ profiles: [DockhandServerProfile],
        pendingProfileIDs: Set<String>,
        selection: WidgetTarget?,
        store: WidgetSharedStore? = WidgetSharedStore()
    ) {
        guard let store else { return }
        let previous = store.servers
        var servers: [WidgetServer] = []
        var credentialsChanged = false

        for profile in profiles {
            guard let baseURL = DockhandServerAddress.normalizedURL(from: profile.baseURL) else { continue }
            let known = previous.first { $0.id == profile.id }
            let sameServer = known?.baseURL == baseURL
            if known != nil, !sameServer {
                store.removeStatuses { $0.profileID == profile.id }
            }
            servers.append(WidgetServer(
                id: profile.id,
                name: profile.name,
                baseURL: baseURL,
                environments: sameServer ? known?.environments ?? [] : []
            ))

            if pendingProfileIDs.contains(profile.id) {
                WidgetCredentialStore.delete(profileID: profile.id)
            } else if let credentials = try? KeychainStore.credentialsForSync(profileID: profile.id) {
                // A failed read, such as before first unlock, keeps the existing copy.
                let connection = WidgetConnection(baseURL: baseURL, token: credentials.token, headers: credentials.headers)
                if WidgetCredentialStore.read(profileID: profile.id) != connection {
                    WidgetCredentialStore.write(connection, profileID: profile.id)
                    credentialsChanged = true
                }
            }
        }

        let ids = Set(servers.map(\.id))
        WidgetCredentialStore.deleteAll(except: ids)
        store.removeStatuses { !ids.contains($0.profileID) }

        guard credentialsChanged || servers != previous || selection != store.selection else { return }
        store.servers = servers
        store.selection = selection
        reload()
    }

    static func updateEnvironments(
        _ environments: [WidgetEnvironment],
        profileID: String,
        store: WidgetSharedStore? = WidgetSharedStore()
    ) {
        guard let store else { return }
        var servers = store.servers
        guard let index = servers.firstIndex(where: { $0.id == profileID }),
              servers[index].environments != environments else { return }
        servers[index].environments = environments
        store.servers = servers
        let ids = Set(environments.map(\.id))
        store.removeStatuses { $0.profileID == profileID && !ids.contains($0.environmentID) }
        reload()
    }

    static func publish(
        _ snapshot: DashboardEnvironmentSnapshot,
        updatedAt: Date,
        target: WidgetTarget,
        store: WidgetSharedStore? = WidgetSharedStore()
    ) {
        guard let store, store.server(target.profileID) != nil else { return }
        let status = WidgetStatus(snapshot, updatedAt: updatedAt)
        store.saveStatus(status, for: target)
        guard needsReload(from: announced[target], to: status) else { return }
        announced[target] = status
        reload()
    }

    static func needsReload(from announced: WidgetStatus?, to status: WidgetStatus) -> Bool {
        guard let announced, announced.hasSameState(as: status) else { return true }
        return status.updatedAt.timeIntervalSince(announced.updatedAt) >= routineReloadInterval
    }

    private static func reload() {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.statusKind)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.overviewKind)
    }
}

extension WidgetStatus {
    init(_ snapshot: DashboardEnvironmentSnapshot, updatedAt: Date) {
        self.init(
            environmentName: snapshot.name,
            online: snapshot.online,
            running: snapshot.containers.running,
            total: snapshot.containers.total,
            unhealthy: snapshot.containers.unhealthy,
            pendingUpdates: snapshot.containers.pendingUpdates,
            stacksRunning: snapshot.stacks.running,
            stacksTotal: snapshot.stacks.total,
            cpuPercent: snapshot.metrics.cpuPercent,
            memoryPercent: snapshot.metrics.memoryPercent,
            updatedAt: updatedAt
        )
    }
}
