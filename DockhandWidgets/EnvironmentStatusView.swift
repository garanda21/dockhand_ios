import SwiftUI
import WidgetKit

struct EnvironmentStatusView: View {
    @Environment(\.widgetFamily) private var family
    let content: WidgetContent

    var body: some View {
        switch content {
        case .status(let status, _, let isStale):
            statusView(status, isStale: isStale)
                .privacySensitive()
        case .needsServer:
            MessageView(text: "Add a server in Dockhand", systemImage: "server.rack")
        case .needsEnvironment:
            MessageView(text: "Choose an environment", systemImage: "square.stack.3d.up.slash")
        case .environmentRemoved:
            MessageView(text: "This environment no longer exists", systemImage: "square.stack.3d.up.slash")
        case .unavailable:
            MessageView(text: "The server is not responding", systemImage: "wifi.exclamationmark")
        }
    }

    @ViewBuilder
    private func statusView(_ status: WidgetStatus, isStale: Bool) -> some View {
        switch family {
        case .accessoryCircular: CircularStatusView(status: status, isStale: isStale)
        case .accessoryRectangular: RectangularStatusView(status: status, isStale: isStale)
        case .accessoryInline: InlineStatusView(status: status)
        case .systemMedium: MediumStatusView(status: status, isStale: isStale)
        default: SmallStatusView(status: status, isStale: isStale)
        }
    }
}

// MARK: - Home Screen

private struct SmallStatusView: View {
    let status: WidgetStatus
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetHeader { Text(verbatim: status.environmentName) }

            Spacer(minLength: 4)

            ContainerCountText(status: status)
                .dimmed(isStale)
            Text("running")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Spacer(minLength: 4)

            Group {
                if isStale { DisconnectedLabel() } else { HealthLabel(status: status) }
            }
            .font(.caption.weight(.semibold))
            UpdatedLabel(date: status.updatedAt, isStale: false)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct WidgetHeader: View {
    let title: Text

    init(title: () -> Text) { self.title = title() }

    var body: some View {
        HStack(spacing: 6) {
            Image(.dockhandMark)
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
            title
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
    }
}

private struct MediumStatusView: View {
    let status: WidgetStatus
    let isStale: Bool

    var body: some View {
        HStack(spacing: 16) {
            SmallStatusView(status: status, isStale: isStale)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                MetricRow(title: "Stacks", systemImage: "square.3.layers.3d", value: stacks)
                Spacer(minLength: 2)
                MetricRow(title: "CPU", systemImage: "cpu", value: percent(status.cpuPercent))
                Spacer(minLength: 2)
                MetricRow(title: "Memory", systemImage: "memorychip", value: percent(status.memoryPercent))
                Spacer(minLength: 2)
                MetricRow(
                    title: "Updates",
                    systemImage: "arrow.down.circle",
                    value: status.pendingUpdates.formatted(),
                    tint: status.pendingUpdates > 0 ? .blue : nil
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dimmed(isStale)
        }
    }

    private var stacks: String {
        status.hasCounts ? "\(status.stacksRunning)/\(status.stacksTotal)" : "–"
    }

    /// Both values are zero when the environment does not report metrics.
    private func percent(_ value: Double) -> String {
        guard status.online, status.cpuPercent > 0 || status.memoryPercent > 0 else { return "–" }
        return (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }
}

private struct MetricRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    let value: String
    var tint: Color?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 2)
            Text(verbatim: value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint ?? .primary)
                .fixedSize()
                .widgetAccentable()
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ContainerCountText: View {
    let status: WidgetStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(verbatim: status.hasCounts ? "\(status.running)" : "–")
                .font(.system(size: 36, weight: .bold, design: .rounded).monospacedDigit())
                .widgetAccentable()
            if status.hasCounts {
                Text(verbatim: "/\(status.total)")
                    .font(.system(.title3, design: .rounded, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(status.running) of \(status.total) containers running"))
    }
}

private struct HealthLabel: View {
    let status: WidgetStatus

    var body: some View {
        Group {
            if !status.online {
                Label("Offline", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            } else if status.unhealthy > 0 {
                Label("\(status.unhealthy) unhealthy", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Label("Online", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .labelStyle(CompactLabelStyle())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

/// Replaces the health of old data, which would read as the current one.
struct DisconnectedLabel: View {
    var body: some View {
        Label("No response", systemImage: "wifi.slash")
            .foregroundStyle(.orange)
            .labelStyle(CompactLabelStyle())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

extension View {
    func dimmed(_ isDimmed: Bool) -> some View {
        opacity(isDimmed ? 0.5 : 1)
    }
}

struct UpdatedLabel: View {
    let date: Date
    let isStale: Bool

    var body: some View {
        HStack(spacing: 3) {
            if isStale {
                Image(systemName: "wifi.slash")
                    .accessibilityLabel(Text("Could not update"))
            }
            // Advances on its own between timeline reloads.
            Text(.currentDate, format: .reference(to: date, maxFieldCount: 1))
        }
        .font(.caption2)
        .foregroundStyle(isStale ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

// MARK: - Lock Screen

private struct CircularStatusView: View {
    let status: WidgetStatus
    let isStale: Bool

    var body: some View {
        Gauge(value: Double(status.running), in: 0...Double(max(status.total, status.running, 1))) {
            Image(systemName: symbol)
        } currentValueLabel: {
            Text(verbatim: status.hasCounts ? "\(status.running)" : "–")
        }
        .gaugeStyle(.accessoryCircular)
        .widgetAccentable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: status.environmentName))
        .accessibilityValue(Text("\(status.running) of \(status.total) containers running"))
    }

    private var symbol: String {
        if !status.online { "xmark.circle" }
        else if status.unhealthy > 0 { "exclamationmark.triangle.fill" }
        else if isStale { "wifi.slash" }
        else { "shippingbox.fill" }
    }
}

private struct RectangularStatusView: View {
    let status: WidgetStatus
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: status.environmentName)
                .font(.headline)
                .lineLimit(1)
                .widgetAccentable()
            if status.online {
                Text("\(status.running)/\(status.total) running")
                    .lineLimit(1)
                if status.unhealthy > 0 {
                    Label("\(status.unhealthy) unhealthy", systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(CompactLabelStyle())
                        .lineLimit(1)
                } else {
                    updated
                }
            } else {
                Text("Offline")
                updated
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var updated: some View {
        HStack(spacing: 3) {
            if isStale {
                Image(systemName: "wifi.slash")
                    .accessibilityLabel(Text("Could not update"))
            }
            Text(.currentDate, format: .reference(to: status.updatedAt, maxFieldCount: 1))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// The system shows a single symbol and line of text here.
private struct InlineStatusView: View {
    let status: WidgetStatus

    var body: some View {
        if !status.online {
            Label("Offline", systemImage: "xmark.circle")
        } else if status.unhealthy > 0 {
            Label("\(status.unhealthy) unhealthy", systemImage: "exclamationmark.triangle.fill")
        } else {
            Label("\(status.running)/\(status.total) running", systemImage: "shippingbox.fill")
        }
    }
}

// MARK: - Empty states

struct MessageView: View {
    @Environment(\.widgetFamily) private var family
    let text: LocalizedStringKey
    let systemImage: String

    var body: some View {
        switch family {
        case .accessoryCircular:
            Image(systemName: systemImage)
                .font(.title2)
                .accessibilityLabel(Text(text))
        case .accessoryInline, .accessoryRectangular:
            Label(text, systemImage: systemImage)
        default:
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.footnote.weight(.medium))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private extension WidgetStatus {
    /// An offline environment reports zeros, which are not real counts.
    var hasCounts: Bool { online || total > 0 }
}
