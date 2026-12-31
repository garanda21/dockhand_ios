import AppIntents
import WidgetKit

/// The parameter is a plain string instead of an `AppEntity`: built with Xcode
/// 27.3, a custom entity reaches the provider as its default value on iOS 26.5,
/// so every widget ignored its configuration.
struct SelectEnvironmentIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Environment"
    static let description = IntentDescription("Choose the server and environment to show.")

    /// `WidgetTarget.rawValue`. Anything else, such as `followsApp`, shows the
    /// environment selected in the app.
    @Parameter(title: "Environment", optionsProvider: EnvironmentOptionsProvider())
    var environment: String?
}

struct EnvironmentOptionsProvider: DynamicOptionsProvider {
    private static let followsApp = "selected"

    func defaultResult() async -> String? { Self.followsApp }

    func results() async throws -> ItemCollection<String> {
        let servers = WidgetSharedStore()?.servers ?? []
        // The app only knows the environments of servers it has opened, so ask
        // each one and fall back to what the app saved.
        let environments = await withTaskGroup(of: (String, [WidgetEnvironment]).self) { group in
            for server in servers {
                group.addTask {
                    guard let connection = WidgetCredentialStore.read(profileID: server.id),
                          connection.baseURL == server.baseURL,
                          let current = try? await WidgetReachability.withDeadline(WidgetReachability.limit, {
                              try await WidgetStatusClient.fetchEnvironments(connection)
                          }) else {
                        return (server.id, server.environments)
                    }
                    return (server.id, current)
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }

        let followsApp = IntentItemSection<String>(items: [
            IntentItem(Self.followsApp, title: "Selected in the app")
        ])
        return ItemCollection(sections: [followsApp] + servers.map { server in
            IntentItemSection("\(server.name)", items: (environments[server.id] ?? [])
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map {
                    IntentItem(
                        WidgetTarget(profileID: server.id, environmentID: $0.id).rawValue,
                        title: "\($0.name)"
                    )
                })
        })
    }
}
