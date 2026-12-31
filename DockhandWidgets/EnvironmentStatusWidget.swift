import SwiftUI
import WidgetKit

enum WidgetRefresh {
    static func interval(needsRetry: Bool) -> TimeInterval {
        needsRetry ? 15 * 60 : 30 * 60
    }
}

struct EnvironmentStatusEntry: TimelineEntry {
    let date: Date
    let content: WidgetContent
}

struct EnvironmentStatusProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> EnvironmentStatusEntry {
        EnvironmentStatusEntry(date: .now, content: .sample)
    }

    func snapshot(for configuration: SelectEnvironmentIntent, in context: Context) async -> EnvironmentStatusEntry {
        let content = WidgetSharedStore().map { WidgetStatusLoader.cached(configuration.target, store: $0) } ?? .needsServer
        // Sample data is only for the widget gallery, never for a placed widget.
        if context.isPreview, !content.hasStatus {
            return EnvironmentStatusEntry(date: .now, content: .sample)
        }
        return EnvironmentStatusEntry(date: .now, content: content)
    }

    func timeline(for configuration: SelectEnvironmentIntent, in context: Context) async -> Timeline<EnvironmentStatusEntry> {
        let content: WidgetContent = if let store = WidgetSharedStore() {
            await WidgetStatusLoader.load(configuration.target, store: store)
        } else {
            .needsServer
        }
        return Timeline(
            entries: [EnvironmentStatusEntry(date: .now, content: content)],
            policy: .after(.now.addingTimeInterval(WidgetRefresh.interval(needsRetry: content.needsRetry)))
        )
    }
}

struct EnvironmentStatusWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: WidgetShared.statusKind,
            intent: SelectEnvironmentIntent.self,
            provider: EnvironmentStatusProvider()
        ) { entry in
            EnvironmentStatusView(content: entry.content)
                .containerBackground(.background, for: .widget)
                .widgetURL(entry.content.target?.url)
        }
        .configurationDisplayName("Environment status")
        .description("Containers, health and resources of a Dockhand environment.")
        .supportedFamilies([
            .systemSmall, .systemMedium,
            .accessoryCircular, .accessoryRectangular, .accessoryInline
        ])
    }
}

private extension SelectEnvironmentIntent {
    var target: WidgetTarget? {
        environment.flatMap(WidgetTarget.init(rawValue:))
    }
}

extension WidgetContent {
    static var sample: WidgetContent {
        .status(
            WidgetStatus(
                environmentName: "Production",
                online: true,
                running: 12,
                total: 14,
                unhealthy: 1,
                pendingUpdates: 3,
                stacksRunning: 5,
                stacksTotal: 6,
                cpuPercent: 18,
                memoryPercent: 42,
                updatedAt: .now
            ),
            WidgetTarget(profileID: "sample", environmentID: 0),
            isStale: false
        )
    }

    var hasStatus: Bool {
        if case .status = self { true } else { false }
    }
}
