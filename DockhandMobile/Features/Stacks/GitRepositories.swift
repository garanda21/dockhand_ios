import DockhandAPI
import SwiftUI

struct GitRepository: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let url: String
    let branch: String
    let credentialId: Int?

    // Never render credentials or query strings from an existing remote.
    var host: String {
        if let host = URLComponents(string: url)?.host { return host }
        if url.hasPrefix("git@"), let colon = url.firstIndex(of: ":") {
            return String(url[url.index(url.startIndex, offsetBy: 4)..<colon])
        }
        return "Git"
    }

    static func validRemote(_ value: String) -> Bool {
        guard !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              !value.contains("\\"), !value.contains("?"), !value.contains("#") else { return false }
        if value.wholeMatch(of: /git@[a-zA-Z0-9._-]+:[a-zA-Z0-9_.\/-]+/) != nil { return true }
        guard let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
              ["https", "ssh"].contains(scheme), url.host?.isEmpty == false,
              url.password == nil, url.user == nil || scheme == "ssh",
              url.path.count > 1, url.url != nil else { return false }
        return true
    }

    static func validBranch(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && !value.hasSuffix(".") && value != "@"
            && !value.contains("..") && !value.contains("@{")
            && value.rangeOfCharacter(from: CharacterSet(charactersIn: "~^:?*[\\").union(.whitespacesAndNewlines).union(.controlCharacters)) == nil
            && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
            }
    }
}

struct GitCredentialChoice: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
}

struct GitSource: Decodable, Identifiable, Equatable, Sendable {
    let id: Int
    let repositoryId: Int?
    let environmentId: Int?
    let stackName: String
    let branch: String?
    let composePath: String?
    let envFilePath: String?
    let buildOnDeploy: Bool?
    let repullImages: Bool?
    let forceRedeploy: Bool?

    static func validPath(_ value: String) -> Bool {
        !value.isEmpty && value.trimmed == value && !value.contains("\\") && !value.contains(":")
            && value.rangeOfCharacter(from: .controlCharacters) == nil
            && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != ".." && $0 != "."
            }
    }
}

struct GitSourceSettings: Sendable {
    var branch = ""
    var composePath = "compose.yaml"
    var envFilePath = ""
    var buildOnDeploy = false
    var repullImages = false
    var forceRedeploy = false

    init(_ source: GitSource? = nil) {
        guard let source else { return }
        branch = source.branch ?? ""
        composePath = source.composePath ?? "compose.yaml"
        envFilePath = source.envFilePath ?? ""
        buildOnDeploy = source.buildOnDeploy ?? false
        repullImages = source.repullImages ?? false
        forceRedeploy = source.forceRedeploy ?? false
    }

    func valid(comparedTo source: GitSource?) -> Bool {
        let old = source.map { GitSourceSettings($0) }
        return (branch == old?.branch || branch.isEmpty || GitRepository.validBranch(branch))
            && (composePath == old?.composePath || GitSource.validPath(composePath))
            && (envFilePath == old?.envFilePath || envFilePath.isEmpty || GitSource.validPath(envFilePath))
    }

    func body(name: String, repositoryID: Int, environmentID: Int, existing: GitSource?) throws -> Data {
        guard existing?.stackName == name || name.wholeMatch(of: /[a-z0-9][a-z0-9_-]*/) != nil,
              valid(comparedTo: existing), repositoryID > 0 else {
            throw DockhandServiceError.invalidResponse
        }
        let old = existing.map { GitSourceSettings($0) }
        var values: [String: Any] = ["deployNow": false]
        if composePath != old?.composePath { values["composePath"] = composePath }
        if buildOnDeploy != old?.buildOnDeploy { values["buildOnDeploy"] = buildOnDeploy }
        if repullImages != old?.repullImages { values["repullImages"] = repullImages }
        if forceRedeploy != old?.forceRedeploy { values["forceRedeploy"] = forceRedeploy }
        if branch != old?.branch { values["branch"] = branch.isEmpty ? NSNull() : branch as Any }
        if envFilePath != old?.envFilePath { values["envFilePath"] = envFilePath.isEmpty ? NSNull() : envFilePath as Any }
        if existing == nil {
            values["stackName"] = name
            values["repositoryId"] = repositoryID
            values["environmentId"] = environmentID
        }
        return try JSONSerialization.data(withJSONObject: values)
    }
}

extension DockhandService {
    func gitRepositories() async throws -> [GitRepository] {
        try await stackResource([GitRepository].self, path: "api/git/repositories")
            .filter { $0.id > 0 }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func connectRepository(name: String, url: String, branch: String, credential: Int?) async throws -> GitRepository {
        struct Remote: Encodable { let name, url, branch: String; let credentialId: Int? }
        guard !name.trimmed.isEmpty, GitRepository.validRemote(url), GitRepository.validBranch(branch) else {
            throw DockhandServiceError.invalidResponse
        }
        let remote = Remote(name: name.trimmed, url: url, branch: branch, credentialId: credential)
        return try await stackResource(GitRepository.self, path: "api/git/repositories",
                                       method: "POST", body: JSONEncoder().encode(remote))
    }

    func gitBranches(repositoryID: Int) async throws -> [String] {
        struct Branch: Decodable { let name: String }
        struct Response: Decodable { let branches: [Branch] }
        let data = try JSONEncoder().encode(["repositoryId": repositoryID])
        let result = try await stackResource(Response.self, path: "api/git/branches", method: "POST", body: data)
        return Set(result.branches.map(\.name)).sorted()
    }

    func gitSources(environmentID: Int) async throws -> [GitSource] {
        try await stackResource([GitSource].self, path: "api/git/stacks", environmentID: environmentID)
            .filter { $0.environmentId == environmentID && $0.id > 0 }
    }

    func verifySource(_ source: GitSource, environmentID: Int) async throws {
        let matches = try await gitSources(environmentID: environmentID).filter { $0.stackName == source.stackName }
        guard matches == [source] else {
            throw DockhandServiceError.message(String(localized: "Git settings changed. Refresh and try again."))
        }
    }

    func saveGitSource(_ settings: GitSourceSettings, name: String, repositoryID: Int, environmentID: Int,
                       existing: GitSource?, current: @MainActor @Sendable () -> Bool) async throws -> GitSource {
        let body = try settings.body(name: name, repositoryID: repositoryID, environmentID: environmentID,
                                     existing: existing)
        if let existing {
            guard existing.environmentId == environmentID, existing.repositoryId == repositoryID,
                  existing.stackName == name else { throw DockhandServiceError.invalidResponse }
            try await verifySource(existing, environmentID: environmentID)
        } else {
            let stacks = try await fetchStacks(environmentID: environmentID)
            guard !stacks.contains(where: { $0.name == name }) else {
                throw DockhandServiceError.message(String(localized: "A stack with this name already exists."))
            }
        }
        try Task.checkCancellation()
        guard await current() else { throw CancellationError() }
        let path = existing.map { "api/git/stacks/\($0.id)" } ?? "api/git/stacks"
        let saved = try await stackResource(GitSource.self, path: path, method: existing == nil ? "POST" : "PUT", body: body)
        guard saved.environmentId == environmentID, saved.repositoryId == repositoryID,
              saved.stackName == name, saved.id > 0, existing == nil || existing?.id == saved.id else {
            throw DockhandServiceError.invalidResponse
        }
        return saved
    }
}

struct GitBrowser: View {
    let appModel: AppModel
    let store: StacksStore
    let scope: DockhandConnectionScope
    let service: DockhandService
    let environmentID: Int
    @Environment(\.dismiss) private var dismiss
    @State private var repositories: [GitRepository] = []
    @State private var search = ""
    @State private var connecting = false
    @State private var loading = true
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                if let message { Text(message).foregroundStyle(.red) }
                if loading { ProgressView() }
                Button("Connect repository", systemImage: "plus") { connecting = true }
                    .disabled(loading)
                Section {
                    ForEach(repositories.filter { search.isSearchMatch(in: [$0.name, $0.host]) }) { repo in
                        NavigationLink(value: repo) {
                            VStack(alignment: .leading, spacing: 5) {
                                Label(repo.name, systemImage: "folder")
                                Text("\(repo.host) · \(repo.branch)").font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !loading && repositories.isEmpty && message == nil {
                        Text("No repositories connected").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Repositories are shared across this server. Stacks are shown for the selected environment.")
                }
            }
            .navigationTitle("Git repositories")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search)
            .toolbar { Button("Done") { dismiss() } }
            .navigationDestination(for: GitRepository.self) { repo in
                GitRepositoryDetail(appModel: appModel, store: store, scope: scope, service: service,
                                    environmentID: environmentID, repo: repo)
            }
            .sheet(isPresented: $connecting) {
                ConnectRepository(service: service, appModel: appModel, scope: scope) { repo in
                    search = ""
                    repositories.removeAll { $0.id == repo.id }
                    repositories.insert(repo, at: 0)
                    message = nil
                }
            }
            .refreshable { await load() }
            .task { await load() }
        }
        .onChange(of: appModel.connectionScope) { dismiss() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await service.gitRepositories()
            guard appModel.isCurrentScope(scope), !Task.isCancelled else { return }
            repositories = result
            message = nil
        } catch { if !error.isDockhandCancellation { message = error.dockhandUserFacingMessage } }
    }
}

private struct ConnectRepository: View {
    let service: DockhandService
    let appModel: AppModel
    let scope: DockhandConnectionScope
    let connected: (GitRepository) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var branch = "main"
    @State private var credentials: [GitCredentialChoice] = []
    @State private var credential: Int?
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("Repository URL", text: $url).keyboardType(.URL)
                    TextField("Default branch", text: $branch)
                    Picker("Git credentials", selection: $credential) {
                        Text("None").tag(nil as Int?)
                        ForEach(credentials) { Text($0.name).tag(Optional($0.id)) }
                    }
                } footer: {
                    Text("Use HTTPS or SSH. Choose credentials saved in Dockhand instead of pasting tokens into the URL.")
                }
                if let message { Text(message).foregroundStyle(.red) }
                if saving { ProgressView() }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .disabled(saving)
            .navigationTitle(String(localized: "connectRepository.title", defaultValue: "Connect repository"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || name.trimmed.isEmpty || !GitRepository.validRemote(url.trimmed)
                                  || !GitRepository.validBranch(branch.trimmed) || !appModel.isCurrentScope(scope))
                }
            }
            .task {
                do { credentials = try await service.stackResource([GitCredentialChoice].self, path: "api/git/credentials") }
                catch { if !error.isDockhandCancellation { message = error.dockhandUserFacingMessage } }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        message = nil
        Task {
            defer { saving = false }
            guard appModel.isCurrentScope(scope) else { return }
            do {
                let repo = try await service.connectRepository(name: name, url: url.trimmed,
                                                               branch: branch.trimmed, credential: credential)
                guard appModel.isCurrentScope(scope) else { return }
                connected(repo)
                dismiss()
            } catch { message = error.dockhandUserFacingMessage }
        }
    }
}

private struct GitRepositoryDetail: View {
    struct Editor: Identifiable {
        let id = UUID()
        let source: GitSource?
    }

    let appModel: AppModel
    let store: StacksStore
    let scope: DockhandConnectionScope
    let service: DockhandService
    let environmentID: Int
    let repo: GitRepository
    @State private var sources: [GitSource] = []
    @State private var editor: Editor?
    @State private var deployment: GitSource?
    @State private var message: String?
    @State private var loading = true

    var body: some View {
        List {
            Section {
                LabeledContent("Repository", value: repo.host)
                LabeledContent("Default branch", value: repo.branch)
                LabeledContent("Environment", value: appModel.selectedEnvironmentName)
            }
            if let message { Text(message).foregroundStyle(.red) }
            if loading { ProgressView() }
            Button("New Git stack", systemImage: "plus") { editor = Editor(source: nil) }
                .disabled(loading || message != nil)
            ForEach(sources) { source in
                Section {
                    Label(source.branch ?? repo.branch, systemImage: "arrow.triangle.branch")
                    Text(source.composePath ?? "compose.yaml").font(.caption.monospaced())
                    Button("Git settings", systemImage: "slider.horizontal.3") { editor = Editor(source: source) }
                    Button("Deploy", systemImage: "paperplane") { deployment = source }
                } header: {
                    Text(source.stackName).textCase(nil)
                }
            }
        }
        .disabled(!appModel.isCurrentScope(scope) || store.hasPendingAction)
        .navigationTitle(repo.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $editor) { target in
            GitSettingsView(appModel: appModel, scope: scope, service: service, environmentID: environmentID,
                            repo: repo, source: target.source) { saved in
                if let index = sources.firstIndex(where: { $0.id == saved.id }) {
                    sources[index] = saved
                } else {
                    sources.insert(saved, at: 0)
                }
                appModel.requestDashboardRefresh()
                Task { await store.load(appModel: appModel) }
            }
        }
        .sheet(item: $deployment) { source in
            StackRedeploySheet(options: .constant(.init()), store: store, stackName: source.stackName,
                               isGitStack: true, canDeploy: appModel.isCurrentScope(scope) && !store.hasPendingAction,
                               isRunning: store.hasPendingAction) {
                guard appModel.isCurrentScope(scope) else { return }
                let stack = Components.Schemas.StackSummary(name: source.stackName, containers: [],
                                                             containerDetails: [], status: "created", sourceType: "git")
                await store.redeploy(stack: stack, appModel: appModel, options: .init(), expectedSource: source)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await service.gitSources(environmentID: environmentID)
            guard appModel.isCurrentScope(scope), !Task.isCancelled else { return }
            sources = result.filter { $0.repositoryId == repo.id }
            message = nil
        } catch {
            if !error.isDockhandCancellation {
                sources = []
                message = error.dockhandUserFacingMessage
            }
        }
    }
}

private struct GitSettingsView: View {
    let appModel: AppModel
    let scope: DockhandConnectionScope
    let service: DockhandService
    let environmentID: Int
    let repo: GitRepository
    let source: GitSource?
    let saved: (GitSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var settings = GitSourceSettings()
    @State private var name = ""
    @State private var saving = false
    @State private var branches: [String] = []
    @State private var message: String?
    @State private var fetching = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Repository", value: repo.name)
                    LabeledContent("Environment", value: appModel.selectedEnvironmentName)
                    if let source {
                        LabeledContent("Stack name", value: source.stackName)
                    } else {
                        TextField("Stack name", text: $name)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Branch").font(.caption).foregroundStyle(.secondary)
                        TextField("Branch", text: $settings.branch, prompt: Text(repo.branch))
                    }
                    if branches.isEmpty {
                        Button("Load branches", systemImage: "arrow.triangle.branch") {
                            fetching = true
                            Task {
                                defer { fetching = false }
                                do {
                                    branches = try await service.gitBranches(repositoryID: repo.id)
                                    message = branches.isEmpty ? String(localized: "No branches found") : nil
                                } catch { message = error.dockhandUserFacingMessage }
                            }
                        }.disabled(fetching)
                    } else {
                        Menu("Choose branch") {
                            Button("Default branch") { settings.branch = "" }
                            ForEach(branches, id: \.self) { branch in
                                Button(branch) { settings.branch = branch }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Compose path").font(.caption).foregroundStyle(.secondary)
                        TextField("Compose path", text: $settings.composePath)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Optional env file path").font(.caption).foregroundStyle(.secondary)
                        TextField("Optional env file path", text: $settings.envFilePath, prompt: Text(verbatim: ".env"))
                    }
                } footer: {
                    Text("Use lowercase stack names and paths relative to the repository. Leave the branch blank to inherit the repository default.")
                }
                Section {
                    Toggle("Pull images", isOn: $settings.repullImages)
                    Toggle("Build images", isOn: $settings.buildOnDeploy)
                    Toggle("Force recreate", isOn: $settings.forceRedeploy)
                } footer: {
                    Text("Saving changes the Git settings. Choose Deploy separately to start the stack.")
                }
                if let message { Text(message).foregroundStyle(.red) }
                if saving || fetching { ProgressView() }
            }
            .disabled(saving)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle(source == nil
                ? String(localized: "newGitStack.title", defaultValue: "New Git stack")
                : String(localized: "gitSettings.title", defaultValue: "Git settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || fetching || !settings.valid(comparedTo: source) || !appModel.isCurrentScope(scope)
                                  || (source == nil && name.wholeMatch(of: /[a-z0-9][a-z0-9_-]*/) == nil))
                }
            }
            .onAppear {
                name = source?.stackName ?? ""
                settings = GitSourceSettings(source)
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        message = nil
        Task {
            defer { saving = false }
            guard appModel.isCurrentScope(scope) else { return }
            do {
                let value = try await service.saveGitSource(settings, name: name, repositoryID: repo.id,
                                                           environmentID: environmentID, existing: source) {
                    appModel.isCurrentScope(scope)
                }
                guard appModel.isCurrentScope(scope) else { return }
                saved(value)
                dismiss()
            } catch { message = error.dockhandUserFacingMessage }
        }
    }
}
