import DockhandAPI
import SwiftUI

struct StacksView: View {
    let appModel: AppModel
    let store: StacksStore
    @Binding var selection: String?
    @State private var sort = StackListSort.name
    @State private var stateFilter = DockhandStateFilter.all
    @State private var searchText = ""
    @State private var creationTarget: StackCreationTarget?

    @State private var gitTarget: StackCreationTarget?
    @State private var tagTarget: StackCreationTarget?
    @State private var tagFilter: String?

    private var availableTags: [String] {
        let names = store.stacks.flatMap { store.tags.visible(on: $0).map(\.name) }
        return Set(names).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var filteredStacks: [Components.Schemas.StackSummary] {
        let filtered = store.stacks.filter {
            let names = store.tags.visible(on: $0).map(\.name)
            return stateFilter.matches($0.status) && searchText.isSearchMatch(in: [$0.name] + names)
                && (tagFilter.map { names.contains($0) } ?? true)
        }
        switch sort {
        case .tags:
            return filtered.sorted {
                let lhs = store.tags.visible(on: $0).map(\.name).joined(separator: ", ")
                let rhs = store.tags.visible(on: $1).map(\.name).joined(separator: ", ")
                if lhs.isEmpty != rhs.isEmpty { return !lhs.isEmpty }
                let order = lhs.localizedCaseInsensitiveCompare(rhs)
                return order == .orderedSame ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : order == .orderedAscending
            }
        case .name:
            return filtered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .state:
            return filtered.sorted {
                if $0.statusRank == $1.statusRank {
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                return $0.statusRank < $1.statusRank
            }
        }
    }

    private var availableStates: [String] {
        Array(Set(store.stacks.map(\.status.normalizedDockhandState)))
            .sorted {
                let lhsRank = $0.dockhandStateRank
                let rhsRank = $1.dockhandStateRank
                if lhsRank == rhsRank { return $0 < $1 }
                return lhsRank < rhsRank
            }
    }

    var body: some View {
        List(selection: $selection) {
            Section {
                EnvironmentHeaderBar(appModel: appModel)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            if let error = store.error {
                Section {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }

            if let tagFilter {
                Button { self.tagFilter = nil } label: { Label(tagFilter, systemImage: "xmark.circle.fill") }
            }
            Section("Stacks") {
                if appModel.isLoadingEnvironments && appModel.selectedEnvironment == nil {
                    ProgressView("Loading environments…")
                } else if store.isLoading && store.stacks.isEmpty {
                    ProgressView("Loading…")
                } else if store.error == nil && filteredStacks.isEmpty {
                    Text(
                        !searchText.trimmed.isEmpty
                            ? String(format: String(localized: "No results for “%@”"), locale: Locale.current, searchText.trimmed)
                            : stateFilter == .all
                            ? String(localized: "No stacks")
                            : String(format: String(localized: "No stacks in %@"), locale: Locale.current, stateFilter.title)
                    )
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredStacks, id: \.name) { stack in
                        NavigationLink(value: stack.name) {
                            StackRow(stack: stack, tags: store.tags.visible(on: stack))
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Stacks")
        .searchable(text: $searchText, prompt: Text("Search stacks"))
        .onChange(of: appModel.connectionScope) { tagFilter = nil }
        .onChange(of: availableTags) { _, names in
            if let tagFilter, !names.contains(tagFilter) { self.tagFilter = nil }
        }
        .sheet(item: $gitTarget) { target in
            if let url = appModel.normalizedBaseURL, let env = target.scope.environmentID, appModel.isCurrentScope(target.scope) {
                GitBrowser(appModel: appModel, store: store, scope: target.scope,
                           service: appModel.service(baseURL: url), environmentID: env)
            }
        }
        .sheet(item: $tagTarget) { target in
            StackTagManager(appModel: appModel, store: store, scope: target.scope)
        }
        .sheet(item: $creationTarget) { target in
            StackCreationView(appModel: appModel, stacksStore: store, scope: target.scope) { name in
                searchText = ""
                stateFilter = .all
                tagFilter = nil
                selection = name
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Git repositories", systemImage: "arrow.triangle.branch") {
                    gitTarget = StackCreationTarget(scope: appModel.connectionScope)
                }
                .disabled(appModel.normalizedBaseURL == nil || appModel.connectionScope.environmentID == nil || store.hasPendingAction)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    creationTarget = StackCreationTarget(scope: appModel.connectionScope)
                } label: {
                    Label("Create stack", systemImage: "plus")
                }
                .disabled(appModel.normalizedBaseURL == nil || appModel.connectionScope.environmentID == nil || store.hasPendingAction)
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Manage tags", systemImage: "tag") {
                        tagTarget = StackCreationTarget(scope: appModel.connectionScope)
                    }.disabled(appModel.connectionScope.environmentID == nil)
                    if !availableTags.isEmpty {
                        Menu("Tags", systemImage: "tag") {
                            Button { tagFilter = nil } label: {
                                selectionLabel(String(localized: "All tags"), isSelected: tagFilter == nil)
                            }
                            ForEach(availableTags, id: \.self) { name in
                                Button { tagFilter = name } label: {
                                    selectionLabel(name, isSelected: tagFilter == name)
                                }
                            }
                        }
                    }
                    Section("Sort") {
                        ForEach(StackListSort.allCases) { option in
                            Button {
                                sort = option
                            } label: {
                                selectionLabel(option.title, isSelected: sort == option)
                            }
                        }
                    }

                    Section("Filter") {
                        Button {
                            stateFilter = .all
                        } label: {
                            selectionLabel(String(localized: "All states"), isSelected: stateFilter == .all)
                        }

                        ForEach(availableStates, id: \.self) { state in
                        Button {
                            stateFilter = DockhandStateFilter.state(state)
                        } label: {
                            selectionLabel(state.localizedDockhandStateLabel, isSelected: stateFilter == DockhandStateFilter.state(state))
                        }
                    }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: "\(appModel.connectionLoadID):\(appModel.dashboardRefreshRevision)") {
            await store.load(appModel: appModel)
        }
        .refreshable {
            await appModel.recoverConnectionIfNeeded()
            await store.load(appModel: appModel)
        }
    }

    @ViewBuilder
    private func selectionLabel(_ title: String, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 12)
            if isSelected {
                Image(systemName: "checkmark")
            }
        }
    }
}

/// Detail column for the stack selected in `StacksView`.
struct StackDetailColumn: View {
    let appModel: AppModel
    let store: StacksStore
    let selection: String?

    var body: some View {
        if let stack = store.stacks.first(where: { $0.name == selection }) {
            StackEditorView(
                appModel: appModel,
                stack: stack,
                scope: appModel.connectionScope,
                store: store
            )
            .id(stack.name)
        } else {
            ContentUnavailableView("Select a stack", systemImage: "square.3.layers.3d")
        }
    }
}

private enum StackListSort: String, CaseIterable, Identifiable {
    case name
    case state
    case tags

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return String(localized: "Name")
        case .state: return String(localized: "State")
        case .tags: return String(localized: "Tags")
        }
    }
}

private struct StackRow: View {
    let stack: Components.Schemas.StackSummary
    let tags: [StackTag]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(stack.name)
                    .font(.headline)
                Spacer()
                Text(stack.localizedStatusText.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundStyle(stack.status == "running" ? .green : .secondary)
            }
            let services = Text(stack.servicesCount.localizedServicesCountText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if tags.isEmpty {
                services
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        services
                        StackTagBadges(tags: tags)
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) {
                        services
                        StackTagBadges(tags: tags)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct StackEditorView: View {
    let appModel: AppModel
    let stack: Components.Schemas.StackSummary
    let scope: DockhandConnectionScope
    let store: StacksStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var document = StackEditorDocument(composeContent: "", envContent: "", composePath: nil, envPath: nil, suggestedEnvPath: nil, needsFileLocation: false, noEnvFile: false, composeError: nil)
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var saveMessage: String?
    @State private var saveMessageIsError = false
    @State private var activePane: EditorPane = .compose
    @State private var showsTags = false
    @State private var showsRedeploySheet = false
    @State private var showsDownConfirmation = false
    @State private var showsDeleteConfirmation = false
    @State private var deployOptions = StackDeployOptions()
    @State private var isEditorFocused = false
    @State private var envVariables: [StackEnvVariable] = []

    private var liveStack: Components.Schemas.StackSummary {
        isCurrentScope ? (store.stack(named: stack.name) ?? stack) : stack
    }

    private var isCurrentScope: Bool {
        appModel.isCurrentScope(scope)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(liveStack.name)
                        .font(.title2.weight(.semibold))
                    Text(liveStack.localizedStatusText)
                        .foregroundStyle(.secondary)
                    if let composePath = document.composePath, !composePath.isEmpty {
                        Text(composePath)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(20)
                .glassEffect(.regular.tint(.white.opacity(0.03)), in: .rect(cornerRadius: 24))

                if !isCurrentScope {
                    staleScopeWarning
                }

                Button { showsTags = true } label: {
                    HStack {
                        Label("Tags", systemImage: "tag")
                        Spacer()
                        StackTagBadges(tags: store.tags.visible(on: liveStack))
                        Image(systemName: "chevron.right").font(.caption)
                    }.padding(12)
                }
                .buttonStyle(.glass)
                .disabled(!isCurrentScope || store.hasPendingAction)
                .sheet(isPresented: $showsTags) {
                    StackTagManager(appModel: appModel, store: store, scope: scope, stack: liveStack)
                }
                actionBar
                containersCard
                editorCard
            }
            .padding()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            isEditorFocused = false
        }
        .navigationTitle(liveStack.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(scope.profileID ?? "none"):\(scope.environmentID ?? -1):\(stack.name)") {
            await loadDocument()
        }
        .sheet(isPresented: $showsRedeploySheet) {
            StackRedeploySheet(
                options: $deployOptions,
                store: store,
                stackName: liveStack.name,
                isGitStack: liveStack.isGitStack,
                canDeploy: isCurrentScope,
                isRunning: store.isRunning(.redeploy, stackName: liveStack.name)
            ) {
                await runRedeploy()
            }
            .presentationDragIndicator(.visible)
        }
        .confirmationDialog("Bring stack down", isPresented: $showsDownConfirmation, titleVisibility: .visible) {
            Button("Down stack", role: .destructive) {
                Task { await runStackAction(.down) }
            }
        } message: {
            Text("This stops and removes the containers created by this stack in the selected environment.")
        }
        .confirmationDialog("Delete stack", isPresented: $showsDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete stack", role: .destructive) {
                Task { await deleteStack(deleteVolumes: false) }
            }
            Button("Delete stack and volumes", role: .destructive) {
                Task { await deleteStack(deleteVolumes: true) }
            }
        } message: {
            Text("This removes the stack from the selected Dockhand environment. Deleting volumes also removes attached persistent data.")
        }
    }

    private var staleScopeWarning: some View {
        Text("Server or environment changed. Go back and reopen this stack before saving or running actions.")
            .font(.footnote)
            .foregroundStyle(.orange)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.tint(.orange.opacity(0.08)), in: .rect(cornerRadius: 18))
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Stack actions")
                    .font(.headline)
                Spacer()
                if let actionMessage = store.actionMessage(for: liveStack.name) {
                    Text(actionMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            AdaptiveActionGrid(itemCount: 6) {
                stackActionButton(.start, "play.fill", String(localized: "Start"))
                stackActionButton(.stop, "stop.fill", String(localized: "Stop"))
                stackActionButton(.restart, "arrow.clockwise", String(localized: "Restart"))
                stackActionButton(.down, "arrow.down.to.line.compact", String(localized: "Down"))
                redeployButton
                deleteButton
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
    }

    private var containersCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Containers")
                    .font(.headline)
                Spacer()
                Text(liveStack.servicesCount.localizedServicesCountText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if liveStack.containerDetails.isEmpty {
                Text("No containers in this stack")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(liveStack.containerDetails, id: \.id) { container in
                    StackContainerCard(
                        container: container,
                        stackName: liveStack.name,
                        scope: scope,
                        isCurrentScope: isCurrentScope,
                        appModel: appModel,
                        store: store
                    )
                }
            }
        }
        .padding(20)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
    }

    @ViewBuilder
    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Picker("Pane", selection: $activePane) {
                    ForEach(EditorPane.allCases) { pane in
                        Text(pane.title).tag(pane)
                    }
                }
                .pickerStyle(.segmented)

                Button {
                    Task { await saveActivePane() }
                } label: {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 22, height: 22)
                    } else {
                        VStack(spacing: 2) {                            
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 16, weight: .semibold))
                               
                            Text("Save")
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(!isCurrentScope || isSaving || isLoading || !canSaveActivePane)
            }

            if document.needsFileLocation {
                Text(document.composeError ?? "Dockhand needs the compose file location for this stack.")
                    .foregroundStyle(.red)
            }

            if let saveMessage {
                Text(saveMessage)
                    .font(.footnote)
                    .foregroundStyle(saveMessageIsError ? .red : .secondary)
            }

            if activePane == .compose {
                editorBlock(
                    title: String(localized: "Compose file"),
                    text: $document.composeContent,
                    kind: .yaml
                )
            } else if liveStack.isGitStack {
                gitEnvBlock
            } else {
                editorBlock(
                    title: String(localized: "Environment file"),
                    text: $document.envContent,
                    kind: .env
                )
                secretVariablesBlock
            }
        }
        .padding(20)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
    }

    /// Git stacks store every variable in Dockhand's database, so the raw `.env`
    /// editor would show an empty file and saving it would not affect deployments.
    private var canSaveActivePane: Bool {
        !(activePane == .env && liveStack.isGitStack)
    }

    private var gitEnvBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Environment variables")
                .font(.headline)
            Text("This stack is deployed from Git. Dockhand keeps its variables on the server, so there is no .env file to edit here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if envVariables.isEmpty {
                if !isLoading {
                    Text("No variables")
                        .foregroundStyle(.secondary)
                }
            } else {
                envVariableRows(envVariables)
            }
        }
    }

    @ViewBuilder
    private var secretVariablesBlock: some View {
        let secrets = envVariables.filter(\.isSecret)
        if !secrets.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Secret variables")
                    .font(.headline)
                Text("Secret values are stored by Dockhand and never shown here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                envVariableRows(secrets)
            }
        }
    }

    private func envVariableRows(_ variables: [StackEnvVariable]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(variables, id: \.key) { variable in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(variable.key)
                        .font(.footnote.monospaced().weight(.semibold))
                    Spacer(minLength: 8)
                    if variable.isSecret {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(variable.value)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private func editorBlock(title: String, text: Binding<String>, kind: StackEditorSyntaxKind) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            SyntaxHighlightingTextEditor(text: text, isFocused: $isEditorFocused, kind: kind)
                .frame(minHeight: 380)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private func loadDocument() async {
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id,
              isCurrentScope else {
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let service = appModel.service(baseURL: baseURL)
            document = try await service.fetchStackEditorDocument(name: stack.name, environmentID: environmentID)
            if liveStack.isGitStack {
                envVariables = try await service.fetchStackEnvVariables(name: stack.name, environmentID: environmentID)
            } else {
                envVariables = (try? await service.fetchStackEnvVariables(name: stack.name, environmentID: environmentID)) ?? []
            }
            saveMessage = nil
            saveMessageIsError = false
        } catch {
            guard !error.isDockhandCancellation else { return }
            saveMessage = error.dockhandUserFacingMessage
            saveMessageIsError = true
        }
    }

    private func saveActivePane() async {
        guard canSaveActivePane,
              let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id,
              isCurrentScope else {
            return
        }

        isSaving = true
        saveMessage = nil
        saveMessageIsError = false
        defer { isSaving = false }

        do {
            if activePane == .compose {
                try StackEditorValidator.validateCompose(document.composeContent)
            } else {
                try StackEditorValidator.validateEnv(document.envContent)
            }

            let service = appModel.service(baseURL: baseURL)
            if activePane == .compose {
                try await service.updateStackCompose(
                    name: stack.name,
                    environmentID: environmentID,
                    content: document.composeContent,
                    composePath: document.composePath,
                    envPath: document.envPath ?? document.suggestedEnvPath
                )
                saveMessage = String(localized: "Compose saved")
            } else {
                try await service.updateStackEnvFile(
                    name: stack.name,
                    environmentID: environmentID,
                    content: document.envContent
                )
                saveMessage = document.envContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? String(localized: ".env removed")
                    : String(localized: ".env saved")
            }
            saveMessageIsError = false
            await store.load(appModel: appModel)
        } catch {
            guard !error.isDockhandCancellation else { return }
            saveMessage = error.dockhandUserFacingMessage
            saveMessageIsError = true
        }
    }

    private func runStackAction(_ action: StackAction) async {
        if action == .down {
            guard await AppLock.shared.authorizeSensitiveAction() else { return }
        }
        guard isCurrentScope else { return }
        await store.run(action, stack: liveStack, appModel: appModel)
        saveMessage = store.error
        saveMessageIsError = store.error != nil
    }

    private func runRedeploy() async {
        guard isCurrentScope else { return }
        await store.redeploy(stack: liveStack, appModel: appModel, options: deployOptions)
        saveMessage = store.error
        saveMessageIsError = store.error != nil
    }

    private func deleteStack(deleteVolumes: Bool) async {
        guard await AppLock.shared.authorizeSensitiveAction(), isCurrentScope else { return }
        let didDelete = await store.deleteStack(liveStack, appModel: appModel, deleteVolumes: deleteVolumes)
        saveMessage = store.error
        saveMessageIsError = store.error != nil
        if didDelete {
            dismiss()
        }
    }

    private func stackActionButton(_ action: StackAction, _ icon: String, _ title: String) -> some View {
        let isEnabled = isCurrentScope && liveStack.canPerform(action) && !store.hasPendingAction

        return Button {
            if action == .down {
                showsDownConfirmation = true
            } else {
                Task { await runStackAction(action) }
            }
        } label: {
            VStack(spacing: 6) {
                if store.isRunning(action, stackName: liveStack.name) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(height: 18)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 18)
                }

                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .opacity(isEnabled ? 1 : (colorScheme == .dark ? 0.82 : 0.97))
        }
        .buttonStyle(.glass)
        .disabled(!isEnabled)
    }

    private var redeployButton: some View {
        let isEnabled = isCurrentScope && liveStack.canPerform(.redeploy) && !store.hasPendingAction

        return Button {
            showsRedeploySheet = true
        } label: {
            VStack(spacing: 6) {
                if store.isRunning(.redeploy, stackName: liveStack.name) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(height: 18)
                } else {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 18)
                }

                Text("Redeploy")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .opacity(isEnabled ? 1 : (colorScheme == .dark ? 0.82 : 0.97))
        }
        .buttonStyle(.glassProminent)
        .disabled(!isEnabled)
    }

    private var deleteButton: some View {
        let isEnabled = isCurrentScope && !store.hasPendingAction

        return Button {
            showsDeleteConfirmation = true
        } label: {
            VStack(spacing: 6) {
                if store.isDeletingStack(liveStack.name) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(height: 18)
                } else {
                    Image(systemName: "trash")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 18)
                }

                Text("Delete")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .opacity(isEnabled ? 1 : (colorScheme == .dark ? 0.82 : 0.97))
        }
        .buttonStyle(.glass)
        .tint(.red)
        .disabled(!isEnabled)
    }
}

private struct StackContainerCard: View {
    let container: Components.Schemas.StackContainerDetail
    let stackName: String
    let scope: DockhandConnectionScope
    let isCurrentScope: Bool
    let appModel: AppModel
    let store: StacksStore
    @Environment(\.colorScheme) private var colorScheme

    private var environmentForPorts: Components.Schemas.Environment? {
        appModel.environment(for: scope)
    }

    private var portAccesses: [PublishedPortAccess] {
        container.publishedPortAccesses(in: environmentForPorts)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                Text(container.name)
                    .font(.headline)
                Text(container.service)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Text(container.state.localizedDockhandStateLabel.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundStyle(container.state == "running" ? .green : .secondary)
            }

            Text(container.image)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            ExposedPortsGrid(
                accesses: portAccesses,
                emptyText: String(localized: "No ports"),
                minimumItemWidth: 104
            )

            if !container.networkSummary.isEmpty {
                Text(container.networkSummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Text(container.status.localizedDockerRuntimeText)
                .font(.footnote)
                .foregroundStyle(.secondary)

            AdaptiveActionGrid(itemCount: 5, spacing: 8) {
                stackContainerActionButton(.start, "play.fill", String(localized: "Start"))
                stackContainerActionButton(.stop, "stop.fill", String(localized: "Stop"))
                stackContainerActionButton(.restart, "arrow.clockwise", String(localized: "Restart"))
                stackContainerActionButton(.pause, "pause.fill", String(localized: "Pause"))
                stackContainerActionButton(.unpause, "playpause.fill", String(localized: "Resume"))
            }

            HStack(spacing: 10) {
                NavigationLink {
                    ContainerShellView(
                        target: .init(id: container.id, name: container.name),
                        scope: scope,
                        appModel: appModel
                    )
                } label: {
                    Label("Shell", systemImage: "terminal")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                        .contentShape(.rect)
                }
                .buttonStyle(.glass)
                .frame(maxWidth: .infinity)
                .disabled(!isCurrentScope || !container.canOpenShell)

                NavigationLink {
                    ContainerLogsView(
                        target: .init(id: container.id, name: container.name),
                        scope: scope,
                        appModel: appModel
                    )
                } label: {
                    Label("Logs", systemImage: "text.alignleft")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                        .contentShape(.rect)
                }
                .buttonStyle(.glass)
                .frame(maxWidth: .infinity)
                .disabled(!isCurrentScope)
            }
        }
        .padding(16)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    private func stackContainerActionButton(_ action: ContainerAction, _ icon: String, _ title: String) -> some View {
        let isEnabled = isCurrentScope && container.canPerform(action) && !store.hasPendingAction

        return Button {
            guard isCurrentScope else { return }
            Task {
                await store.run(action, container: container, stackName: stackName, appModel: appModel)
            }
        } label: {
            VStack(spacing: 6) {
                if store.isRunning(action, containerID: container.id) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(height: 18)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .frame(height: 18)
                }

                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .opacity(isEnabled ? 1 : (colorScheme == .dark ? 0.82 : 0.97))
        }
        .buttonStyle(.glass)
        .disabled(!isEnabled)
    }
}

private struct StopMonitoringButton: View {
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        Button("Stop monitoring") { confirming = true }
            .confirmationDialog("Stop monitoring?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Stop monitoring") { dismiss() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Closing this window does not stop the deployment on the server.")
            }
    }
}

struct StackRedeploySheet: View {
    @Binding var options: StackDeployOptions
    let store: StacksStore
    let stackName: String
    let isGitStack: Bool
    let canDeploy: Bool
    let isRunning: Bool
    let onDeploy: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var deployTask: Task<Void, Never>?
    @State private var selectedDetent: PresentationDetent = .height(380)

    private var showsProgress: Bool {
        store.redeployStatus != .idle
    }

    var body: some View {
        NavigationStack {
            Group {
                if showsProgress {
                    redeployProgress
                } else {
                    redeployConfiguration
                }
            }
            .padding()
            .navigationTitle("Redeploy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.redeployStatus == .deploying {
                    ToolbarItem(placement: .topBarTrailing) { StopMonitoringButton() }
                } else if showsProgress {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                    }
                }
            }
        }
        .presentationDetents([.height(380), .large], selection: $selectedDetent)
        .presentationSizing(.form)
        .interactiveDismissDisabled(store.redeployStatus == .deploying)
        .onAppear {
            guard store.redeployStatus != .deploying else { return }
            store.resetRedeployProgress()
            selectedDetent = .height(380)
        }
        .onDisappear { deployTask?.cancel() }
    }

    private var redeployConfiguration: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Redeploy stack")
                    .font(.title3.weight(.semibold))
                Text(isGitStack
                     ? String(localized: "Dockhand will sync the Git repository and deploy this stack using its saved deployment settings.")
                     : String(localized: "Choose how Dockhand should redeploy this compose stack."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isGitStack {
                Text("Pull, build and force-recreate options are set in this stack's Git settings in Dockhand.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 12) {
                    Toggle("Pull images", isOn: $options.pull)
                    Toggle("Build images", isOn: $options.build)
                    Toggle("Force recreate", isOn: $options.forceRecreate)
                }
                .toggleStyle(.switch)
                .padding(18)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
            }

            if !canDeploy {
                Text("Server or environment changed. Go back and reopen this stack before saving or running actions.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Button(action: startDeploy) {
                if isRunning {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Label("Deploy", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.glassProminent)
            .disabled(isRunning || !canDeploy)

            Spacer(minLength: 0)
        }
    }

    private var redeployProgress: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                redeployStatusIcon
                VStack(alignment: .leading, spacing: 2) {
                    Text(redeployStatusTitle)
                        .font(.headline)
                    Text(stackName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let error = store.redeployError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if store.redeployStatus == .deploying || !store.redeployOutput.isEmpty {
                ComposeConsole(lines: store.redeployOutput, deploying: store.redeployStatus == .deploying)
            }

            if store.redeployStatus == .failed {
                Button(action: startDeploy) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(!canDeploy)
            }
        }
    }

    @ViewBuilder
    private var redeployStatusIcon: some View {
        switch store.redeployStatus {
        case .deploying:
            ProgressView()
        case .complete:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .cancelled, .monitoringLost:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(.orange)
        case .idle:
            EmptyView()
        }
    }

    private var redeployStatusTitle: String {
        switch store.redeployStatus {
        case .idle: return String(localized: "Redeploy")
        case .deploying:
            switch store.redeploySteps.last {
            case nil, "Deploying stack...", "Deploying stack…": return String(localized: "Deploying stack…")
            case let status?: return status
            }
        case .complete: return String(localized: "Redeploy completed")
        case .failed: return String(localized: "Redeploy failed")
        case .cancelled: return String(localized: "Monitoring cancelled")
        case .monitoringLost: return String(localized: "Monitoring interrupted")
        }
    }

    private func startDeploy() {
        guard canDeploy else { return }
        selectedDetent = .large
        deployTask = Task { await onDeploy() }
    }
}

private struct DeploymentActivity: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date.now

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "circle.fill")
                .font(.system(size: 9))
                .foregroundStyle(.green)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
            Text(timerInterval: started ... .distantFuture, countsDown: false, showsHours: false)
                .monospacedDigit()
                .fixedSize()
        }
    }
}

private struct ComposeConsole: View {
    let lines: [String]
    let deploying: Bool
    @State private var following = true
    @State private var position = ScrollPosition(edge: .bottom)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Compose output (\(lines.count) lines)", systemImage: "terminal")
                    .foregroundStyle(.secondary)
                Spacer()
                if deploying {
                    DeploymentActivity()
                }
                if !following {
                    Button("Follow", systemImage: "arrow.down") {
                        following = true
                        position.scrollTo(edge: .bottom)
                    }
                }
            }
            .font(.caption)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(lines.indices, id: \.self) { index in
                        Text(lines[index])
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if deploying && lines.isEmpty {
                        Text("Deploying stack…")
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .scrollPosition($position)
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    following = false
                } else if phase == .idle {
                    let geometry = context.geometry
                    following = geometry.visibleRect.maxY >= geometry.contentSize.height - 8
                }
            }
            .onChange(of: lines.count, initial: true) {
                if following { position.scrollTo(edge: .bottom) }
            }
            .font(.caption.monospaced())
            .foregroundStyle(.white.opacity(0.9))
            .padding(12)
            .background(.black, in: .rect(cornerRadius: 12))
        }
    }
}

private enum EditorPane: String, CaseIterable, Identifiable {
    case compose
    case env

    var id: String { rawValue }
    var title: String { self == .compose ? String(localized: "Compose") : ".env" }
}

/// The presentation and its captured destination must change as one state value.
private struct StackCreationTarget: Identifiable {
    let id = UUID()
    let scope: DockhandConnectionScope
}

private struct StackCreationView: View {
    let appModel: AppModel
    let stacksStore: StacksStore
    let scope: DockhandConnectionScope
    let onCreated: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var compose = "services:\n  app:\n    image: nginx:alpine\n"
    @State private var envContent = ""
    @State private var editorFocused = false
    @State private var activePane = EditorPane.compose
    @State private var showsDeploymentOptions = false
    @State private var options = StackDeployOptions()
    @State private var isWorking = false
    @State private var isCreated = false
    @State private var message: String?
    @State private var attempt = 0
    @State private var shouldStart = false
    @State private var creationPhase = String(localized: "Checking stack…")

    private var isCurrentScope: Bool { appModel.isCurrentScope(scope) }

    private var canSubmit: Bool {
        !isWorking && isCurrentScope && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                GlassEffectContainer(spacing: 18) {
                    VStack(alignment: .leading, spacing: 18) {
                        destinationCard
                        if !isCurrentScope {
                            statusCard(String(localized: "The server or environment changed. Close this form and try again."),
                                       symbol: "exclamationmark.triangle", color: .orange)
                        }
                        if let message {
                            statusCard(message, symbol: "exclamationmark.circle", color: .red)
                        }
                        if isCreated && !isWorking && stacksStore.redeployStatus != .monitoringLost {
                            statusCard(String(localized: "The stack has been created. You can close this form or retry starting it."),
                                       symbol: "checkmark.circle", color: .green)
                        }
                        if isWorking {
                            progressCard
                        } else {
                            nameCard
                            editorCard
                            deploymentCard
                            if attempt > 0 && !stacksStore.redeployOutput.isEmpty {
                                progressCard
                            }
                        }
                    }
                }
                .padding(20)
            }
            .id(isWorking)
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Create stack")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if !isWorking && !(isCreated && stacksStore.redeployStatus == .monitoringLost) { creationActions }
            }
            .toolbar {
                if isCreated && isWorking && stacksStore.redeployStatus == .deploying {
                    ToolbarItem(placement: .topBarTrailing) { StopMonitoringButton() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(isCreated ? String(localized: "Done") : String(localized: "Cancel")) { dismiss() }
                        .disabled(isWorking)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.form)
        .interactiveDismissDisabled(isWorking)
        .onChange(of: activePane) { editorFocused = false }
        .task(id: attempt) {
            guard attempt > 0 else { return }
            await submit()
        }
    }

    private var destinationCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "square.3.layers.3d")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(0.1), in: .rect(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 5) {
                Text(appModel.serverProfiles.first(where: { $0.id == scope.profileID })?.name ?? "")
                    .font(.headline)
                Label(appModel.environment(for: scope)?.name ?? "", systemImage: "server.rack")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Stack name", systemImage: "tag")
                .font(.headline)
            TextField("Stack name", text: $name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
            Text("Use lowercase letters, numbers, hyphens or underscores. Start with a letter or number.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
        .disabled(isWorking || isCreated || !isCurrentScope)
    }

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Pane", selection: $activePane) {
                ForEach(EditorPane.allCases) { pane in
                    Text(pane.title).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            Label(activePane == .compose ? String(localized: "Compose file") : String(localized: "Environment file"),
                  systemImage: activePane == .compose ? "doc.text" : "slider.horizontal.3")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            SyntaxHighlightingTextEditor(text: activePane == .compose ? $compose : $envContent,
                                         isFocused: $editorFocused, kind: activePane == .compose ? .yaml : .env)
                .frame(height: 320)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
                .clipShape(.rect(cornerRadius: 16))
                .accessibilityLabel(activePane == .compose ? String(localized: "Compose file") : String(localized: "Environment file"))
            if activePane == .env {
                Text("Optional. Add environment variables used by your Compose file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
        .disabled(isWorking || isCreated || !isCurrentScope)
    }

    private var deploymentCard: some View {
        DisclosureGroup(isExpanded: $showsDeploymentOptions) {
            VStack(spacing: 14) {
                Toggle("Pull images", isOn: $options.pull)
                Divider()
                Toggle("Build images", isOn: $options.build)
                Divider()
                Toggle("Force recreate", isOn: $options.forceRecreate)
            }
            .padding(.top, 16)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Label("Deployment options", systemImage: "slider.horizontal.3")
                    .font(.headline)
                Text("Only used when starting the stack. Creating without starting ignores these options.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.primary)
        }
        .padding(20)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
        .disabled(isWorking || !isCurrentScope)
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                if isWorking {
                    ProgressView().controlSize(.large)
                } else {
                    Image(systemName: "terminal").font(.title2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(name.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.title2.weight(.semibold))
                    Text(creationPhase)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            if isCreated {
                Label("Stack files saved", systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            }
            if isWorking && stacksStore.redeployStatus == .deploying,
               let status = stacksStore.redeploySteps.last {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !stacksStore.redeployOutput.isEmpty {
                Label("Deployment output", systemImage: "terminal")
                    .font(.headline)
                ScrollViewReader { reader in
                    ScrollView {
                        Text(stacksStore.redeployOutput.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("output-end")
                    }
                    .frame(height: 260)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
                    .onChange(of: stacksStore.redeployOutput.count, initial: true) {
                        reader.scrollTo("output-end", anchor: .bottom)
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.white.opacity(0.02)), in: .rect(cornerRadius: 24))
    }

    private func statusCard(_ text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote)
            .foregroundStyle(color)
            .textSelection(.enabled)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.tint(color.opacity(0.08)), in: .rect(cornerRadius: 18))
    }

    private var creationActions: some View {
        GlassEffectContainer(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actionButtons }
                VStack(spacing: 12) { actionButtons }
            }
        }
        .font(.subheadline.weight(.semibold))
        .controlSize(.large)
        .disabled(!canSubmit)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private var actionButtons: some View {
        if !isCreated {
            Button { begin(start: false) } label: {
                Label("Create only", systemImage: "square.and.arrow.down")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(.glass)
        }
        Button { begin(start: true) } label: {
            Label(isCreated ? String(localized: "Retry start") : String(localized: "Create and start"), systemImage: "play.fill")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.glassProminent)
    }

    private func begin(start: Bool) {
        guard !isWorking else { return }
        shouldStart = start
        creationPhase = isCreated ? String(localized: "Deploying stack…") : String(localized: "Checking stack…")
        isWorking = true
        stacksStore.resetRedeployProgress()
        message = nil
        editorFocused = false
        attempt += 1
    }

    @MainActor
    private func submit() async {
        defer { isWorking = false }
        guard isCurrentScope, let environmentID = scope.environmentID,
              let baseURL = appModel.normalizedBaseURL else { return }
        let service = appModel.service(baseURL: baseURL)
        let stackName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !isCreated {
                try StackEditorValidator.validateNewStack(name: stackName, compose: compose, env: envContent,
                                                         existingNames: [])
                // The create endpoint can replace an existing stack: always check a fresh listing.
                let currentStacks = try await service.fetchStacks(environmentID: environmentID)
                try StackEditorValidator.validateNewStack(name: stackName, compose: compose, env: envContent,
                                                         existingNames: currentStacks.map(\.name))
                try Task.checkCancellation()
                guard isCurrentScope else { throw CancellationError() }
                creationPhase = String(localized: "Creating stack…")
                try await service.createStack(name: stackName, compose: compose, envContent: envContent, environmentID: environmentID)
                isCreated = true
            }
            if shouldStart {
                creationPhase = String(localized: "Deploying stack…")
                try await stacksStore.deployCreatedStack(name: stackName, service: service, environmentID: environmentID,
                                                         appModel: appModel, scope: scope, options: options)
            }
            try Task.checkCancellation()
            guard isCurrentScope else { throw CancellationError() }
            creationPhase = String(localized: "Refreshing stack list…")
            appModel.requestDashboardRefresh()
            await stacksStore.load(appModel: appModel)
            guard isCurrentScope else { throw CancellationError() }
            onCreated(stackName)
            dismiss()
        } catch {
            creationPhase = String(localized: "Operation stopped")
            if !error.isDockhandCancellation { message = error.dockhandUserFacingMessage }
            if isCreated && isCurrentScope {
                appModel.requestDashboardRefresh()
                await stacksStore.load(appModel: appModel)
            }
        }
    }
}
