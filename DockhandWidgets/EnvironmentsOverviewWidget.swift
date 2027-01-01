import AppIntents
import SwiftUI
import WidgetKit

/// A plain string for the same reason as in `SelectEnvironmentIntent`.
struct SelectServerIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Server"
    static let description = IntentDescription("Choose the servers to show.")

    @Parameter(title: "Server", optionsProvider: ServerOptionsProvider())
    var server: String?

    /// `nil` shows every server.
    var serverID: String? {
        server == ServerOptionsProvider.allServers ? nil : server
    }
}

struct ServerOptionsProvider: DynamicOptionsProvider {
    static let allServers = "all"

    func defaultResult() async -> String? { Self.allServers }

    func results() async throws -> ItemCollection<String> {
        let all = IntentItemSection<String>(items: [IntentItem(Self.allServers, title: "All servers")])
        let servers = (WidgetSharedStore()?.servers ?? []).map { IntentItem($0.id, title: "\($0.name)") }
        return ItemCollection(sections: servers.isEmpty ? [all] : [all, IntentItemSection<String>(items: servers)])
    }
}

struct EnvironmentsOverviewEntry: TimelineEntry {
    let date: Date
    let content: WidgetOverviewContent
}

struct EnvironmentsOverviewProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> EnvironmentsOverviewEntry {
        EnvironmentsOverviewEntry(date: .now, content: .sample)
    }

    func snapshot(for configuration: SelectServerIntent, in context: Context) async -> EnvironmentsOverviewEntry {
        let content = WidgetSharedStore().map { WidgetOverviewLoader.cached(configuration.serverID, store: $0) } ?? .needsServer
        // Sample data is only for the widget gallery, never for a placed widget.
        if context.isPreview {
            guard case .overview = content else { return EnvironmentsOverviewEntry(date: .now, content: .sample) }
        }
        return EnvironmentsOverviewEntry(date: .now, content: content)
    }

    func timeline(for configuration: SelectServerIntent, in context: Context) async -> Timeline<EnvironmentsOverviewEntry> {
        let content: WidgetOverviewContent = if let store = WidgetSharedStore() {
            await WidgetOverviewLoader.load(configuration.serverID, store: store)
        } else {
            .needsServer
        }
        return Timeline(
            entries: [EnvironmentsOverviewEntry(date: .now, content: content)],
            policy: .after(.now.addingTimeInterval(WidgetRefresh.interval(needsRetry: content.needsRetry)))
        )
    }
}

struct EnvironmentsOverviewWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: WidgetShared.overviewKind,
            intent: SelectServerIntent.self,
            provider: EnvironmentsOverviewProvider()
        ) { entry in
            // Without a URL, a tap outside the rows just opens the app.
            EnvironmentsOverviewView(content: entry.content)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("All environments")
        .description("Summary of all your Dockhand environments.")
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge,
            .accessoryCircular, .accessoryRectangular, .accessoryInline
        ])
    }
}

private extension WidgetOverviewContent {
    static var sample: WidgetOverviewContent {
        let samples: [(String, Int, Int, Int)] = [("Production", 12, 14, 1), ("Staging", 8, 8, 0), ("NAS", 21, 22, 0), ("Media", 9, 9, 0)]
        return .overview(WidgetOverview(serverName: nil, items: samples.enumerated().map { index, sample in
            WidgetOverview.Item(
                target: WidgetTarget(profileID: "sample", environmentID: index),
                name: sample.0,
                serverName: "",
                status: WidgetStatus(
                    environmentName: sample.0, online: true, running: sample.1, total: sample.2, unhealthy: sample.3,
                    pendingUpdates: 1, stacksRunning: 1, stacksTotal: 1, cpuPercent: 10, memoryPercent: 30, updatedAt: .now
                ),
                isStale: false
            )
        }))
    }
}
