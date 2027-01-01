import SwiftUI
import WidgetKit

struct EnvironmentsOverviewView: View {
    @Environment(\.widgetFamily) private var family
    let content: WidgetOverviewContent

    var body: some View {
        switch content {
        case .overview(let overview):
            overviewView(overview)
                .privacySensitive()
        case .needsServer:
            MessageView(text: "Add a server in Dockhand", systemImage: "server.rack")
        case .serverRemoved:
            MessageView(text: "Choose a server", systemImage: "server.rack")
        case .unavailable:
            MessageView(text: "The server is not responding", systemImage: "wifi.exclamationmark")
        }
    }

    @ViewBuilder
    private func overviewView(_ overview: WidgetOverview) -> some View {
        switch family {
        case .accessoryCircular: CircularOverviewView(overview: overview)
        case .accessoryRectangular: RectangularOverviewView(overview: overview)
        case .accessoryInline: OverviewHealthLabel(overview: overview, showsCountWhenHealthy: true)
        case .systemMedium: MediumOverviewView(overview: overview)
        case .systemLarge: LargeOverviewView(overview: overview)
        default: SmallOverviewView(overview: overview)
        }
    }
}

// MARK: - Home Screen

private struct SmallOverviewView: View {
    let overview: WidgetOverview

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetHeader { overview.title }
            Spacer(minLength: 2)
            FractionText(value: overview.online, total: overview.items.count, size: 32)
                .dimmed(overview.isDisconnected)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(overview.online) of \(overview.items.count) environments online"))
            Text("environments online")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityHidden(true)
            Spacer(minLength: 2)
            Label { Text(verbatim: "\(overview.running)/\(overview.total)") } icon: { Image(systemName: "shippingbox.fill") }
                .labelStyle(CompactLabelStyle())
                .font(.caption.weight(.semibold).monospacedDigit())
                .dimmed(overview.isDisconnected)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(overview.running) of \(overview.total) containers running"))
            OverviewHealthLabel(overview: overview)
                .font(.caption.weight(.semibold))
                .minimumScaleFactor(0.8)
                .padding(.top, 2)
            if let date = overview.updatedAt {
                UpdatedLabel(date: date, isStale: false)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

private struct MediumOverviewView: View {
    let overview: WidgetOverview

    var body: some View {
        HStack(spacing: 14) {
            SmallOverviewView(overview: overview)
                .frame(width: 112)
            Divider()
            EnvironmentList(overview: overview, isNarrow: true, spacing: 6, font: .caption, rowHeight: 14.5, relativeTo: .caption)
                .dynamicTypeSize(...EnvironmentList.maximumTextSize)
        }
    }
}

private struct LargeOverviewView: View {
    let overview: WidgetOverview

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                WidgetHeader { overview.title }
                Spacer(minLength: 8)
                if let date = overview.updatedAt {
                    UpdatedLabel(date: date, isStale: overview.isStale)
                        .multilineTextAlignment(.trailing)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                figure("Online", value: overview.online, total: overview.items.count)
                figure("Containers", value: overview.running, total: overview.total)
                figure("Updates", value: overview.pendingUpdates)
            }
            .dimmed(overview.isDisconnected)
            Divider()
            EnvironmentList(overview: overview, isNarrow: false, spacing: 9, font: .subheadline, rowHeight: 18, relativeTo: .subheadline)
                .dynamicTypeSize(...EnvironmentList.maximumTextSize)
        }
    }

    private func figure(_ title: LocalizedStringKey, value: Int, total: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FractionText(value: value, total: total, size: 26)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Shows as many environments as fit, whatever the device or text size.
///
/// The number is calculated instead of trying variants with `ViewThatFits`,
/// which builds every variant. With a dozen environments on an iPhone, the
/// extension was ended while drawing them and the widget kept loading forever.
private struct EnvironmentList: View {
    let overview: WidgetOverview
    let isNarrow: Bool
    let spacing: CGFloat
    let font: Font
    /// Text in widgets stops growing here, but `ScaledMetric` does not, which
    /// would leave rows far taller than their text.
    static let maximumTextSize = DynamicTypeSize.xxxLarge

    @ScaledMetric private var rowHeight: CGFloat

    init(
        overview: WidgetOverview, isNarrow: Bool, spacing: CGFloat, font: Font, rowHeight: CGFloat,
        relativeTo style: Font.TextStyle
    ) {
        self.overview = overview
        self.isNarrow = isNarrow
        self.spacing = spacing
        self.font = font
        _rowHeight = ScaledMetric(wrappedValue: rowHeight, relativeTo: style)
    }

    var body: some View {
        GeometryReader { proxy in
            let lines = max(1, Int((proxy.size.height + spacing) / (rowHeight + spacing)))
            let count = overview.items.count <= lines ? overview.items.count : max(1, lines - 1)
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(overview.items.prefix(count)) { item in
                    if let url = item.target.url {
                        Link(destination: url) {
                            EnvironmentRow(item: item, showsServerName: showsServerName(item), isNarrow: isNarrow, font: font)
                                .frame(height: rowHeight)
                        }
                    }
                }
                // With room for a single line, the environment matters more.
                if count < overview.items.count, count < lines {
                    Text("+\(overview.items.count - count) more")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(height: rowHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Both names rarely fit in a narrow list, so there the server is only
    /// added to tell environments with the same name apart.
    private func showsServerName(_ item: WidgetOverview.Item) -> Bool {
        guard overview.showsServerNames else { return false }
        return !isNarrow || overview.items.count { $0.name == item.name } > 1
    }
}

private struct EnvironmentRow: View {
    let item: WidgetOverview.Item
    let showsServerName: Bool
    let isNarrow: Bool
    let font: Font

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol.name)
                .font(.caption2)
                .foregroundStyle(symbol.color)
                .frame(width: 14)
                .accessibilityLabel(Text("Could not update"))
                .accessibilityHidden(!item.isStale)
            Text(verbatim: item.name)
                .font(font.weight(.medium))
                .lineLimit(1)
                .layoutPriority(1)
            if showsServerName {
                Text(verbatim: item.serverName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            value
                .dimmed(item.isStale)
                .font(font.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .layoutPriority(2)
                .widgetAccentable()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var value: some View {
        if let status = item.status {
            if status.online {
                Text(verbatim: "\(status.running)/\(status.total)")
                    .accessibilityLabel(status.unhealthy > 0
                        ? Text("\(status.unhealthy) unhealthy")
                        : Text("\(status.running) of \(status.total) containers running"))
            } else if isNarrow {
                // The red symbol already says it, and the name needs the space.
                Text(verbatim: "–")
                    .foregroundStyle(.red)
                    .accessibilityLabel(Text("Offline"))
            } else {
                Text("Offline").foregroundStyle(.red)
            }
        } else {
            Text(verbatim: "–")
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("No data yet"))
        }
    }

    private var symbol: (name: String, color: Color) {
        // A mark for old data would read as the current state.
        if item.isStale { return ("wifi.slash", .orange) }
        return switch item.health {
        case .offline: ("xmark.circle.fill", .red)
        case .unhealthy: ("exclamationmark.triangle.fill", .orange)
        case .unknown: ("questionmark.circle.fill", .secondary)
        case .healthy: ("checkmark.circle.fill", .green)
        }
    }
}

private struct FractionText: View {
    let value: Int
    let total: Int?
    let size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(verbatim: "\(value)")
                .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
                .widgetAccentable()
            if let total {
                Text(verbatim: "/\(total)")
                    .font(.system(size: size * 0.55, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

private struct OverviewHealthLabel: View {
    let overview: WidgetOverview
    /// The inline widget has a single line, so it shows the count when all is well.
    var showsCountWhenHealthy = false

    var body: some View {
        Group {
            if overview.isDisconnected {
                DisconnectedLabel()
            } else if overview.offline > 0 {
                Label("\(overview.offline) offline", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            } else if overview.unhealthy > 0 {
                Label("\(overview.unhealthy) unhealthy", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if showsCountWhenHealthy {
                Label("\(overview.running)/\(overview.total) running", systemImage: "shippingbox.fill")
            } else if overview.stale > 0 {
                Label("\(overview.stale) not updated", systemImage: "wifi.slash").foregroundStyle(.orange)
            } else if overview.unknown > 0 {
                Label("\(overview.unknown) without data", systemImage: "questionmark.circle.fill").foregroundStyle(.secondary)
            } else {
                Label("No problems", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .labelStyle(CompactLabelStyle())
        .lineLimit(1)
    }
}

// MARK: - Lock Screen

private struct CircularOverviewView: View {
    let overview: WidgetOverview

    var body: some View {
        if overview.needingAttention > 0, !overview.isDisconnected {
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                    Text(verbatim: "\(overview.needingAttention)")
                        .font(.system(.title2, design: .rounded, weight: .bold).monospacedDigit())
                }
                .widgetAccentable()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(overview.needingAttention) environments need attention"))
        } else {
            Gauge(value: Double(overview.running), in: 0...Double(max(overview.total, overview.running, 1))) {
                Image(systemName: overview.isStale ? "wifi.slash" : "square.stack.3d.up.fill")
            } currentValueLabel: {
                Text(verbatim: "\(overview.running)")
            }
            .gaugeStyle(.accessoryCircular)
            .widgetAccentable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(overview.title)
            .accessibilityValue(Text("\(overview.running) of \(overview.total) containers running"))
        }
    }
}

private struct RectangularOverviewView: View {
    let overview: WidgetOverview

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            overview.title
                .font(.headline)
                .lineLimit(1)
                .widgetAccentable()
            Text("\(overview.running)/\(overview.total) running")
                .lineLimit(1)
            if overview.needingAttention == 0 || overview.isDisconnected, let date = overview.updatedAt {
                UpdatedLabel(date: date, isStale: overview.isStale)
            } else {
                OverviewHealthLabel(overview: overview)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension WidgetOverview {
    var title: Text {
        serverName.map { Text(verbatim: $0) } ?? Text("Environments")
    }
}
