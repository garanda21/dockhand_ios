import DockhandAPI
import Observation
import SwiftUI

@MainActor
@Observable
final class ServerDetailsStore {
    var host: DashboardHostSnapshot?
    var loadedScopeID: String?
    var verifiedChangelog: [DockhandChangelogRelease]?
    var isLoading = false
    var error: String?
    private var loadToken = UUID()

    static func loadID(appModel: AppModel) -> String {
        appModel.connectionLoadID
    }

    func load(appModel: AppModel) async {
        let scope = appModel.connectionScopeID
        let token = UUID()
        loadToken = token
        isLoading = false
        host = nil
        loadedScopeID = nil
        verifiedChangelog = nil
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id else {
            host = nil
            error = nil
            return
        }

        isLoading = true
        error = nil
        defer {
            if token == loadToken { isLoading = false }
        }

        do {
            let service = appModel.service(baseURL: baseURL)
            let result = try await service.fetchDashboardHost(environmentID: environmentID)
            guard token == loadToken, scope == appModel.connectionScopeID, !Task.isCancelled else { return }
            host = result
            loadedScopeID = scope
            if result.dockhand?.version == nil {
                let changelog = try? await service.fetchDockhandChangelog(environmentID: environmentID, serverVersion: nil)
                guard token == loadToken, scope == appModel.connectionScopeID, !Task.isCancelled else { return }
                verifiedChangelog = changelog
                host?.dockhand?.version = changelog?.first?.version
            }
        } catch {
            guard token == loadToken, scope == appModel.connectionScopeID, !error.isDockhandCancellation else { return }
            self.error = error.dockhandUserFacingMessage
        }
    }
}

enum SettingsPane: Hashable {
    case activeServer
    case server(String)
}

/// Settings sections, shown as the content column of the root split view.
struct SettingsList: View {
    let appModel: AppModel
    @Binding var selection: SettingsPane?
    @State private var isAddingServer = false

    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    var body: some View {
        List(selection: $selection) {
            Section {
                NavigationLink(value: SettingsPane.activeServer) {
                    Label(String(localized: "Active server"), systemImage: "server.rack")
                }
            }

            Section(String(localized: "Servers")) {
                ForEach(appModel.serverProfiles) { profile in
                    NavigationLink(value: SettingsPane.server(profile.id)) {
                        SettingsSidebarServerRow(
                            profile: profile,
                            isActive: appModel.selectedProfileID == profile.id
                        )
                    }
                }
                .onMove { appModel.moveServers(from: $0, to: $1) }
            }

            Section {
                ServerSyncSettingsView(appModel: appModel)
            }

            Section {
                AppLockSettingsView()
            }

            Section(String(localized: "About")) {
                LabeledContent {
                    Text(verbatim: appVersionText)
                        .monospacedDigit()
                } label: {
                    Label(String(localized: "Version"), systemImage: "info.circle")
                }
                aboutLink(String(localized: "Send feedback"), systemImage: "bubble.left.and.exclamationmark.bubble.right", url: URL(string: "https://github.com/garanda21/dockhand_ios/issues")!)
                aboutLink(String(localized: "Source code"), systemImage: "chevron.left.forwardslash.chevron.right", url: URL(string: "https://github.com/garanda21/dockhand_ios")!)
                aboutLink(String(localized: "Privacy policy"), systemImage: "hand.raised", url: URL(string: "https://github.com/garanda21/dockhand_ios/blob/main/PRIVACY.md")!)
            }
        }
        .navigationTitle(String(localized: "Settings"))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isAddingServer = true
                } label: {
                    Label(String(localized: "Add server"), systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $isAddingServer) {
            NavigationStack {
                ServerProfileDetailView(appModel: appModel, profileID: nil)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .cancel) { isAddingServer = false }
                        }
                    }
            }
            .presentationSizing(.form)
        }
        .onChange(of: appModel.serverProfiles.map(\.id)) { _, newIDs in
            // The server editor dismisses itself after save or delete, which is a
            // no-op in a split detail column, so move the selection instead.
            switch selection {
            case .server(let id) where !newIDs.contains(id):
                selection = .activeServer
            default:
                break
            }
        }
    }

    private func aboutLink(_ title: String, systemImage: String, url: URL) -> some View {
        Link(destination: url) {
            LabeledContent {
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            } label: {
                Label(title, systemImage: systemImage)
            }
        }
        .foregroundStyle(.primary)
    }
}

/// Shows every settings section as cards, or a single section when `pane` is set
/// by the root split view.
struct SettingsView: View {
    let appModel: AppModel
    var pane: SettingsPane?

    @State private var statusMessage: String?
    @State private var detailsStore = ServerDetailsStore()
    @State private var isServerDetailsExpanded = false
    @AppStorage(EnvironmentHeaderBar.serverPickerKey) private var showsServerPickerInHeader = false

    private var serverHost: DashboardHostSnapshot? {
        detailsStore.loadedScopeID == appModel.connectionScopeID ? detailsStore.host : nil
    }

    var body: some View {
        content
            .task(id: ServerDetailsStore.loadID(appModel: appModel)) {
                await detailsStore.load(appModel: appModel)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case nil:
            allSections
        case .server(let id):
            ServerProfileDetailView(appModel: appModel, profileID: id)
                .id(id)
        case .activeServer:
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    activeServerCard
                    if let statusMessage {
                        statusCard(statusMessage)
                    }
                }
                .padding()
            }
            .navigationTitle(String(localized: "Active server"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var allSections: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                activeServerCard

                if !appModel.serverProfiles.isEmpty {
                    serverLibraryCard
                }

                if let statusMessage {
                    statusCard(statusMessage)
                }

                ServerSyncSettingsView(appModel: appModel)
                    .padding(16)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                AppLockSettingsView()
                    .padding(16)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                aboutCard
            }
            .padding()
        }
        .navigationTitle(String(localized: "Settings"))
        .navigationBarTitleDisplayMode(.large)
    }

    private var activeServerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Active server"))
                        .font(.headline.weight(.semibold))
                }

                Spacer(minLength: 12)
                if let health = appModel.lastHealthStatus {
                    infoChip(String(localized: "Status"), health.uppercased(), systemImage: "heart.text.square", tint: health == "ok" ? .green : .secondary)
                        .frame(maxWidth: 120)
                }

                if appModel.isLoadingEnvironments {
                    ProgressView()
                }
            }

            if let profile = appModel.selectedProfile {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .glassEffect(.regular.tint(.white.opacity(0.06)), in: .circle)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name)
                                .font(.headline.weight(.semibold))
                                .lineLimit(1)
                            Text(profile.baseURL)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let version = serverHost?.dockhand?.version, !version.isEmpty {
                                if DockhandChangelogRelease.supportsChangelog(version: version),
                                   let baseURL = appModel.normalizedBaseURL,
                                   let environmentID = appModel.selectedEnvironment?.id {
                                    NavigationLink {
                                        DockhandChangelogView(
                                            service: appModel.service(baseURL: baseURL),
                                            environmentID: environmentID,
                                            serverName: profile.name,
                                            serverVersion: version,
                                            initialReleases: detailsStore.verifiedChangelog
                                        )
                                    } label: {
                                        HStack(spacing: 5) {
                                            Text(verbatim: "Dockhand \(version)")
                                            Image(systemName: "chevron.right")
                                                .font(.caption2)
                                        }
                                        .font(.footnote)
                                    }
                                    .accessibilityHint(String(localized: "View Dockhand changelog"))
                                } else {
                                    Text(verbatim: "Dockhand \(version)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            } else if serverHost != nil {
                                if let changelog = detailsStore.verifiedChangelog,
                                   let baseURL = appModel.normalizedBaseURL,
                                   let environmentID = appModel.selectedEnvironment?.id {
                                    NavigationLink {
                                        DockhandChangelogView(
                                            service: appModel.service(baseURL: baseURL),
                                            environmentID: environmentID,
                                            serverName: profile.name,
                                            serverVersion: nil,
                                            initialReleases: changelog
                                        )
                                    } label: {
                                        Label(String(localized: "Dockhand · Version unavailable"), systemImage: "text.document")
                                            .font(.footnote)
                                    }
                                    .accessibilityHint(String(localized: "View Dockhand changelog"))
                                } else {
                                    Text(String(localized: "Dockhand · Version unavailable"))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 10) {
                        serverSwitcherMenu
                        Button {
                            Task {
                                await appModel.refreshEnvironments(forceEnvironmentReset: false)
                                await detailsStore.load(appModel: appModel)
                                statusMessage = appModel.environmentError ?? String(localized: "Active server refreshed")
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.title3)
                                .frame(maxWidth: 60, maxHeight: 50)
                        }
                        .buttonStyle(.glass)
                    }

                    Toggle(String(localized: "Show server picker in header"), isOn: $showsServerPickerInHeader)
                        .font(.subheadline)

                    serverDetailsDisclosure
                }
            } else {
                ContentUnavailableView(
                    String(localized: "No server configured"),
                    systemImage: "server.rack",
                    description: Text(String(localized: "Add a Dockhand server to start switching environments."))
                )

                NavigationLink {
                    ServerProfileDetailView(appModel: appModel, profileID: nil)
                } label: {
                    Label(String(localized: "Add server"), systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
        }
        .padding(16)
        .glassEffect(.regular.tint(.white.opacity(0.03)), in: .rect(cornerRadius: 22))
    }

    private var serverSwitcherMenu: some View {
        Menu {
            ForEach(appModel.serverProfiles) { profile in
                Button {
                    Task {
                        await appModel.selectServerProfile(profile.id, forceEnvironmentReset: true)
                        statusMessage = appModel.environmentError ?? String(localized: "Server changed")
                    }
                } label: {
                    SelectableMenuLabel(title: profile.name, isSelected: appModel.selectedProfileID == profile.id, systemImage: "server.rack")
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.left.arrow.right.circle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Switch server"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(appModel.selectedProfileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .disabled(appModel.serverProfiles.isEmpty)
    }

    private var serverDetailsDisclosure: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.snappy) { isServerDetailsExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Server details"))
                            .font(.subheadline.weight(.semibold))
                        Text(String(localized: "Dockhand, Docker and host information for the active environment."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 8)
                    if detailsStore.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isServerDetailsExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isServerDetailsExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

            if isServerDetailsExpanded {
                if let host = serverHost {
                    VStack(alignment: .leading, spacing: 14) {
                        let dockhandRows = host.dockhand.map(dockhandDetailRows) ?? []
                        if !dockhandRows.isEmpty {
                            detailGroup(
                                String(localized: "Dockhand"),
                                systemImage: "server.rack",
                                rows: dockhandRows
                            )
                            divider
                        }

                        detailGroup(
                            String(localized: "Docker"),
                            systemImage: "shippingbox",
                            rows: [
                                (String(localized: "Server"), host.docker.serverVersion),
                                (String(localized: "Client"), host.docker.version),
                                (String(localized: "API"), host.docker.apiVersion),
                                (String(localized: "OS"), "\(host.docker.os) / \(host.docker.arch)"),
                                (String(localized: "Kernel"), host.docker.kernelVersion),
                                (String(localized: "Connection"), host.docker.connectionType.localizedConnectionTypeLabel)
                            ]
                        )

                        divider

                        detailGroup(
                            String(localized: "Host"),
                            systemImage: "desktopcomputer",
                            rows: [
                                (String(localized: "Name"), host.host.name),
                                (String(localized: "CPU"), host.host.cpus.localizedCoresCountText),
                                (String(localized: "Memory"), host.host.memory.dockhandByteCount),
                                (String(localized: "Storage"), host.host.storageDriver)
                            ]
                        )
                    }
                } else if let error = detailsStore.error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(String(localized: "Select an environment to load server details."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(14)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 18))
    }

    private var serverLibraryCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Server library"))
                        .font(.headline.weight(.semibold))
                    Text(String(localized: "Each server keeps its own details, token and selected environment."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                NavigationLink {
                    ServerProfileDetailView(appModel: appModel, profileID: nil)
                } label: {
                    Label(String(localized: "New"), systemImage: "plus")
                        .labelStyle(.iconOnly)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.glass)
            }

            VStack(spacing: 10) {
                ForEach(appModel.serverProfiles) { profile in
                    NavigationLink {
                        ServerProfileDetailView(appModel: appModel, profileID: profile.id)
                    } label: {
                        ServerProfileRow(
                            profile: profile,
                            isActive: appModel.selectedProfileID == profile.id,
                            environmentName: appModel.selectedProfileID == profile.id ? appModel.selectedEnvironmentName : nil
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .contextMenu {
                        if let index = appModel.serverProfiles.firstIndex(where: { $0.id == profile.id }) {
                            Button(String(localized: "Move up"), systemImage: "arrow.up") {
                                appModel.moveServers(from: IndexSet(integer: index), to: index - 1)
                            }.disabled(index == 0)
                            Button(String(localized: "Move down"), systemImage: "arrow.down") {
                                appModel.moveServers(from: IndexSet(integer: index), to: index + 2)
                            }.disabled(index == appModel.serverProfiles.count - 1)
                        }
                    }
                }
            }
        }
        .padding(16)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 22))
    }

    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var aboutCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "About"))
                .font(.headline.weight(.semibold))

            VStack(spacing: 10) {
                aboutRow(String(localized: "Version"), systemImage: "info.circle") {
                    Text(verbatim: appVersionText)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                aboutLink(String(localized: "Send feedback"), systemImage: "bubble.left.and.exclamationmark.bubble.right", url: URL(string: "https://github.com/garanda21/dockhand_ios/issues")!)
                aboutLink(String(localized: "Source code"), systemImage: "chevron.left.forwardslash.chevron.right", url: URL(string: "https://github.com/garanda21/dockhand_ios")!)
                aboutLink(String(localized: "Privacy policy"), systemImage: "hand.raised", url: URL(string: "https://github.com/garanda21/dockhand_ios/blob/main/PRIVACY.md")!)
            }

            HStack(spacing: 4) {
                Text(String(localized: "Made with"))
                Image(systemName: "heart.fill")
                    .foregroundStyle(.pink)
                    .accessibilityLabel(String(localized: "love"))
                Text(String(localized: "for the open-source community"))
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
        }
        .padding(16)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 22))
    }

    private func aboutRow<Trailing: View>(_ title: String, systemImage: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            Text(title)
                .font(.subheadline)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 18))
    }

    private func aboutLink(_ title: String, systemImage: String, url: URL) -> some View {
        Link(destination: url) {
            aboutRow(title, systemImage: systemImage) {
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func infoChip(_ title: String, _ value: String, systemImage: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 2) {
                Text(title.uppercased())
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 18))
    }

    private func statusCard(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 18))
    }

    private func dockhandDetailRows(_ dockhand: DashboardHostSnapshot.Dockhand) -> [(String, String)] {
        [
            (String(localized: "Version"), dockhand.version),
            (String(localized: "Build"), dockhand.build),
            (String(localized: "Commit"), dockhand.commit),
            (String(localized: "Runtime"), dockhand.runtime),
            (String(localized: "Database"), dockhand.database)
        ].compactMap { title, value in
            guard let value, !value.isEmpty else { return nil }
            return (title, value)
        }
    }

    private func detailGroup(_ title: String, systemImage: String, rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            ForEach(rows, id: \.0) { row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.0)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Text(row.1)
                        .font(.footnote.weight(.medium))
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.08))
            .frame(height: 1)
    }
}

private struct SettingsSidebarServerRow: View {
    let profile: DockhandServerProfile
    let isActive: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                    .lineLimit(1)
                Text(profile.baseURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isActive {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityLabel(String(localized: "Active server"))
            }
        }
    }
}

private struct ServerProfileRow: View {
    let profile: DockhandServerProfile
    let isActive: Bool
    let environmentName: String?

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: isActive ? "server.rack" : "circle.grid.3x3.fill")
                .font(.headline)
                .foregroundStyle(isActive ? .blue : .secondary)
                .frame(width: 38, height: 38)
                .glassEffect(.regular.tint(.white.opacity(0.05)), in: .circle)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(profile.name)
                        .font(.headline)
                        .foregroundStyle(.primary)

                    if isActive {
                        Text(String(localized: "ACTIVE"))
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(.blue)
                            .glassEffect(.regular.tint(.blue.opacity(0.12)), in: .capsule)
                    }
                }

                Text(profile.baseURL)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let environmentName, isActive {
                    Text(String(format: String(localized: "Environment: %@"), locale: Locale.current, environmentName))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 20))
    }
}

struct ServerProfileDraft {
    var name: String
    var baseURL: String
    var token = ""
    var headers: [CustomHeaderDraft] = []
    private var originalURL: String
    private(set) var addressConflict = false

    init(profile: DockhandServerProfile?) {
        name = profile?.name ?? ""
        baseURL = profile?.baseURL ?? "http://"
        originalURL = baseURL
    }

    mutating func refreshCredentials(for profile: DockhandServerProfile, credentials: SyncedServerCredentials?) {
        if baseURL == originalURL { baseURL = profile.baseURL }
        originalURL = profile.baseURL
        // Never attach incoming secrets to a different address typed during sync.
        addressConflict = baseURL != profile.baseURL
        token = addressConflict ? "" : credentials?.token ?? ""
        headers = addressConflict ? [] : credentials?.headers.map(CustomHeaderDraft.init(header:)) ?? []
    }
}

private struct ServerProfileDetailView: View {
    let appModel: AppModel
    let profileID: String?

    @Environment(\.dismiss) private var dismiss

    @State private var draft = ServerProfileDraft(profile: nil)
    @State private var isTestingConnection = false
    @State private var connectionTestResult: ConnectionTestOutcome?
    @State private var statusMessage: String?
    @State private var showDeleteConfirmation = false

    private var editingProfile: DockhandServerProfile? {
        guard let profileID else { return nil }
        return appModel.serverProfiles.first(where: { $0.id == profileID })
    }

    private var isActive: Bool {
        appModel.selectedProfileID == profileID
    }

    @State private var replacingCredentials = false
    @State private var pendingAtLoad: Bool?

    private var credentialsPending: Bool {
        profileID.map { appModel.serverSync.isPending($0) } ?? false
    }

    private var canSave: Bool {
        pendingAtLoad == credentialsPending
            && (replacingCredentials || (!credentialsPending && !draft.addressConflict))
            && !draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.headers.issues.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let editingProfile {
                    detailsCard(editingProfile)
                }

                if credentialsPending || draft.addressConflict {
                    if draft.addressConflict {
                        Text("Your edited address differs from the synced server. Enter credentials for this address or restore the synced address.")
                        Button("Restore synced address") {
                            if let editingProfile {
                                draft.baseURL = editingProfile.baseURL
                                refreshDraftCredentials()
                            }
                        }
                    } else {
                        Text(appModel.serverSync.enabled
                            ? String(localized: "Waiting for iCloud credentials. You can also replace them manually.")
                            : String(localized: "Sync is off. Enter credentials again to reconnect this server."))
                    }
                    Toggle(String(localized: "Replace credentials on save"), isOn: $replacingCredentials)
                    if replacingCredentials {
                        Text("Saving empty fields removes the token and custom headers.")
                            .font(.footnote)
                    }
                }

                connectionCard

                CustomHeadersCard(
                    drafts: $draft.headers,
                    baseURLText: draft.baseURL,
                    isTesting: isTestingConnection,
                    testResult: connectionTestResult,
                    onTest: { Task { await testConnection() } }
                )
                .onChange(of: draft.baseURL) { connectionTestResult = nil }
                .onChange(of: draft.token) { connectionTestResult = nil }
                .onChange(of: draft.headers) { connectionTestResult = nil }

                if let statusMessage {
                    statusCard(statusMessage)
                }

                actionPanel
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(editingProfile == nil ? String(localized: "New Server") : String(localized: "Server Details"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    saveProfile()
                } label: {
                    Text(editingProfile == nil ? String(localized: "Create") : String(localized: "Save"))
                }
                .disabled(!canSave)
            }
        }
        .onChange(of: credentialsPending) { refreshDraftCredentials() }
        .task(id: profileID) { loadDraft() }
        .confirmationDialog(String(localized: "Delete server?"), isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button(String(localized: "Delete"), role: .destructive) {
                Task { await deleteProfile() }
            }
        } message: {
            Text(String(localized: "This removes the saved URL, token, custom headers and per-server environment selection."))
        }
    }

    private func detailsCard(_ profile: DockhandServerProfile) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            detailRow(String(localized: "Server ID"), value: profile.id, monospaced: true)
            divider
            detailRow(String(localized: "Active"), value: isActive ? String(localized: "Yes") : String(localized: "No"))
            if isActive {
                divider
                detailRow(String(localized: "Environment"), value: appModel.selectedEnvironmentName)
            }
        }
        .padding(18)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 22))
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            cardSectionTitle(String(localized: "Connection"))

            editorField(String(localized: "Name"), text: $draft.name)
                .textInputAutocapitalization(.words)

            editorField(String(localized: "Base URL"), text: $draft.baseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            secureEditorField(String(localized: "Bearer token (optional)"), text: $draft.token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(18)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 22))
    }

    private func statusCard(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 18))
    }

    private var actionPanel: some View {
        VStack(spacing: 12) {
            if let profileID, !isActive {
                Button {
                    Task {
                        await appModel.selectServerProfile(profileID, forceEnvironmentReset: true)
                        statusMessage = appModel.environmentError ?? String(localized: "Server changed")
                    }
                } label: {
                    HStack {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        Text(String(localized: "Use this server"))
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.glass)
            }

            if profileID != nil {
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    HStack {
                        Image(systemName: "trash")
                        Text(String(localized: "Delete server"))
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .foregroundStyle(.red)
                .disabled(appModel.serverProfiles.count <= 1 && isActive)
            }
        }
    }

    private func cardSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private func detailRow(_ title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(value)
                .font(monospaced ? .footnote.monospaced() : .body)
                .foregroundStyle(.primary)
                .lineLimit(monospaced ? 2 : 1)
                .textSelection(.enabled)
        }
    }

    private func editorField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            TextField(title, text: text)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func secureEditorField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            SecureField(title, text: text)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.08))
            .frame(height: 1)
    }

    private func loadDraft() {
        draft = ServerProfileDraft(profile: editingProfile)
        refreshDraftCredentials()
    }

    private func refreshDraftCredentials() {
        replacingCredentials = false
        statusMessage = nil
        connectionTestResult = nil
        let pending = credentialsPending
        pendingAtLoad = pending
        guard let editingProfile else { return }
        do {
            let credentials = pending ? nil : try KeychainStore.storedCredentials(profileID: editingProfile.id)
            draft.refreshCredentials(for: editingProfile, credentials: credentials)
        } catch {
            draft.refreshCredentials(for: editingProfile, credentials: nil)
            pendingAtLoad = nil
            statusMessage = String(localized: "Could not read credentials. Unlock your device and reopen this server.")
        }
    }

    private func saveProfile() {
        guard canSave else { return }
        let saved = appModel.saveServerProfile(
            profileID: profileID,
            name: draft.name,
            baseURLText: draft.baseURL,
            token: draft.token,
            customHeaders: draft.headers.headers,
            makeActive: true,
            replacePendingCredentials: pendingAtLoad == true && replacingCredentials
        )
        if saved { dismiss() }
        else { statusMessage = appModel.serverSync.error }
    }

    @MainActor
    private func testConnection() async {
        isTestingConnection = true
        connectionTestResult = nil
        defer { isTestingConnection = false }

        let result = await appModel.testConnection(
            baseURLText: draft.baseURL,
            token: draft.token,
            customHeaders: draft.headers.headers
        )
        switch result {
        case .success(let environmentCount):
            connectionTestResult = .success(String(
                format: String(localized: "Connected. Dockhand returned %lld environments."),
                locale: Locale.current,
                Int64(environmentCount)
            ))
        case .failure(let error):
            guard !error.isDockhandCancellation else { return }
            connectionTestResult = .failure(error.dockhandUserFacingMessage)
        }
    }

    @MainActor
    private func deleteProfile() async {
        guard let profileID, await AppLock.shared.authorizeSensitiveAction() else { return }

        await appModel.deleteServerProfile(profileID)
        dismiss()
    }
}

private struct DockhandChangelogView: View {
    let service: DockhandService
    let environmentID: Int
    let serverName: String
    let serverVersion: String?
    var initialReleases: [DockhandChangelogRelease]? = nil

    @State private var releases: [DockhandChangelogRelease] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                LabeledContent(String(localized: "Server"), value: serverName)
                LabeledContent(String(localized: "Installed version"), value: serverVersion ?? String(localized: "Unavailable"))
            } footer: {
                Text(String(localized: "Release history provided by this Dockhand server."))
            }

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Retry")) {
                        Task { await load() }
                    }
                }
            } else if releases.isEmpty {
                ContentUnavailableView(
                    String(localized: "No release notes"),
                    systemImage: "text.document",
                    description: Text(String(localized: "This server returned no release notes."))
                )
            } else {
                ForEach(releases) { release in
                    Section {
                        ForEach(Array(release.changes.enumerated()), id: \.offset) { _, change in
                            Label {
                                Text(verbatim: change.text)
                                    .textSelection(.enabled)
                            } icon: {
                                Image(systemName: change.type == "feature" ? "sparkles" : change.type == "fix" ? "wrench.adjustable" : "circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        HStack {
                            Text(verbatim: release.version)
                            if let serverVersion, release.version.trimmingCharacters(in: CharacterSet(charactersIn: "v")) == serverVersion.trimmingCharacters(in: CharacterSet(charactersIn: "v")) {
                                Text(String(localized: "Installed"))
                                    .foregroundStyle(.tint)
                            }
                            Spacer()
                            if let date = release.date {
                                Text(verbatim: date)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Dockhand changelog"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let initialReleases {
                releases = initialReleases
                isLoading = false
            } else {
                await load()
            }
        }
        .refreshable { await load() }
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let result = try await service.fetchDockhandChangelog(environmentID: environmentID, serverVersion: serverVersion)
            guard !Task.isCancelled else { return }
            releases = result
        } catch {
            guard !error.isDockhandCancellation else { return }
            if case DockhandServiceError.unexpectedStatus(404) = error {
                errorMessage = String(localized: "This server does not provide a changelog.")
            } else {
                errorMessage = error.dockhandUserFacingMessage
            }
        }
    }
}
