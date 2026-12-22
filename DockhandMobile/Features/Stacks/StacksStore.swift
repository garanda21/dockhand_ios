import DockhandAPI
import Observation
import SwiftUI

enum StackRedeployStatus: Equatable {
    case idle
    case deploying
    case complete
    case failed
    case cancelled
    case monitoringLost
}

private struct DeploymentMonitoringLost: LocalizedError {
    var errorDescription: String? {
        String(localized: "Progress unavailable. The deployment may still be running. Check the stack before deploying again.")
    }
}

@MainActor
@Observable
final class StacksStore {
    var tags = StackTags()
    var stacks: [Components.Schemas.StackSummary] = []
    private var listLoadToken = UUID()
    private var loadedListScopeID: String?
    var isLoading = false
    var error: String?
    var actionMessage: String?
    var actionMessageOwner: String?
    var activeStackActionID: String?
    var activeContainerActionID: String?
    var redeployStatus = StackRedeployStatus.idle
    var redeploySteps: [String] = []
    var redeployOutput: [String] = []
    var redeployError: String?

    func load(appModel: AppModel, service: DockhandService? = nil) async {
        let scope = appModel.connectionLoadID
        let token = UUID()
        listLoadToken = token
        isLoading = false
        if loadedListScopeID != scope {
            stacks = []
            tags = StackTags()
            loadedListScopeID = scope
        }
        error = nil
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id else {
            stacks = []
            return
        }

        isLoading = true
        defer { if listLoadToken == token { isLoading = false } }
        do {
            let service = service ?? appModel.service(baseURL: baseURL)
            let loaded = try await service.fetchStacks(environmentID: environmentID)
            guard listLoadToken == token, scope == appModel.connectionLoadID, !Task.isCancelled else { return }
            stacks = loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            isLoading = false
            let metadata = try? await service.stackTags(environmentID: environmentID)
            guard listLoadToken == token, scope == appModel.connectionLoadID, !Task.isCancelled else { return }
            tags = metadata ?? StackTags()
        } catch {
            guard listLoadToken == token, scope == appModel.connectionLoadID, !error.isDockhandCancellation else { return }
            self.error = DockhandConnectionStageError(stage: .selectedEnvironment, underlying: error).dockhandUserFacingMessage
        }
    }

    func run(_ action: StackAction, stack: Components.Schemas.StackSummary, appModel: AppModel) async {
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id else { return }

        activeStackActionID = stackActionID(for: action, stackName: stack.name)
        error = nil
        defer { activeStackActionID = nil }

        do {
            let service = appModel.service(baseURL: baseURL)
            try await service.stackAction(action, stackName: stack.name, environmentID: environmentID)
            actionMessage = actionMessage(for: action, stackName: stack.name)
            actionMessageOwner = stack.name
            appModel.requestDashboardRefresh()
            await load(appModel: appModel)
        } catch {
            guard !error.isDockhandCancellation else { return }
            self.error = error.dockhandUserFacingMessage
        }
    }

    func redeploy(stack: Components.Schemas.StackSummary, appModel: AppModel, options: StackDeployOptions,
                  expectedSource: GitSource? = nil) async {
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id,
              !hasPendingAction else { return }
        let scope = appModel.connectionScope

        activeStackActionID = stackActionID(for: .redeploy, stackName: stack.name)
        error = nil
        resetRedeployProgress()
        redeployStatus = .deploying
        redeploySteps.append(String(localized: "Starting redeploy…"))
        defer { activeStackActionID = nil }

        do {
            let service = appModel.service(baseURL: baseURL)
            let start: StackRedeployStartResult
            guard expectedSource == nil || stack.isGitStack else { throw DockhandServiceError.invalidResponse }
            if stack.isGitStack {
                let gitStack: GitStackDeployment
                if let expectedSource {
                    guard expectedSource.stackName == stack.name else { throw DockhandServiceError.invalidResponse }
                    try await service.verifySource(expectedSource, environmentID: environmentID)
                    gitStack = GitStackDeployment(id: expectedSource.id, stackName: stack.name, environmentId: environmentID)
                } else {
                    gitStack = try await service.resolveGitStack(name: stack.name, environmentID: environmentID)
                }
                try Task.checkCancellation()
                // A server/environment switch during resolution must never deploy another stack.
                guard appModel.isCurrentScope(scope) else { throw CancellationError() }
                start = try await service.startGitStackRedeploy(stack: gitStack, environmentID: environmentID)
            } else {
                start = try await service.startStackRedeploy(
                    stackName: stack.name,
                    environmentID: environmentID,
                    options: options
                )
            }
            try await finishDeployment(start, service: service, appModel: appModel, scope: scope)
            redeploySteps.append(String(localized: "Redeploy completed"))
            actionMessage = String(
                format: String(localized: "%@ redeployed"),
                locale: Locale.current,
                stack.name
            )
            actionMessageOwner = stack.name
            if !stack.isGitStack && options.pull {
                for containerID in stack.containerDetails.map(\.id) {
                    try? await service.clearPendingContainerUpdate(
                        containerID: containerID,
                        environmentID: environmentID
                    )
                }
            }
            appModel.requestDashboardRefresh()
            await load(appModel: appModel)
        } catch {
            if error.isDockhandCancellation || !appModel.isCurrentScope(scope) {
                redeployStatus = .cancelled
                redeploySteps.append(String(localized: "Progress monitoring cancelled"))
                return
            }
            redeployStatus = error is DeploymentMonitoringLost ? .monitoringLost : .failed
            redeployError = error.dockhandUserFacingMessage
            self.error = error.dockhandUserFacingMessage
        }
    }

    func deployCreatedStack(name: String, service: DockhandService, environmentID: Int,
                            appModel: AppModel, scope: DockhandConnectionScope,
                            options: StackDeployOptions) async throws {
        try Task.checkCancellation()
        guard appModel.isCurrentScope(scope), scope.environmentID == environmentID, !hasPendingAction else { throw CancellationError() }
        activeStackActionID = "create:" + name
        resetRedeployProgress()
        redeployStatus = .deploying
        defer { activeStackActionID = nil }
        do {
            let start = try await service.startStackRedeploy(stackName: name, environmentID: environmentID, options: options)
            try await finishDeployment(start, service: service, appModel: appModel, scope: scope)
        } catch {
            if error.isDockhandCancellation || !appModel.isCurrentScope(scope) {
                redeployStatus = .cancelled
                throw CancellationError()
            }
            redeployStatus = error is DeploymentMonitoringLost ? .monitoringLost : .failed
            redeployError = error.dockhandUserFacingMessage
            throw error
        }
    }

    func resetRedeployProgress() {
        redeployStatus = .idle
        redeploySteps = []
        redeployOutput = []
        redeployError = nil
    }

    private func finishDeployment(_ start: StackRedeployStartResult, service: DockhandService,
                                  appModel: AppModel, scope: DockhandConnectionScope) async throws {
        let result: StackRedeployResult
        switch start {
        case .completed(let completed): result = completed
        case .job(let id):
            result = try await watchStackRedeployJob(id, service: service, appModel: appModel, scope: scope)
        }
        try Task.checkCancellation()
        guard appModel.isCurrentScope(scope) else { throw CancellationError() }
        applyRedeployResult(result)
        guard result.success == true || (result.success == nil && result.status == "complete"),
              result.error == nil else {
            throw DockhandServiceError.message(result.error ?? String(localized: "Stack redeploy failed"))
        }
        redeployStatus = .complete
    }

    private func watchStackRedeployJob(
        _ jobID: String,
        service: DockhandService,
        appModel: AppModel,
        scope: DockhandConnectionScope
    ) async throws -> StackRedeployResult {
        var cursor = 0
        var retries = 0

        while true {
            try Task.checkCancellation()
            guard appModel.isCurrentScope(scope) else { throw CancellationError() }
            let snapshot: StackRedeployJobSnapshot
            do {
                snapshot = try await service.fetchStackRedeployJob(id: jobID)
                retries = 0
            } catch {
                try Task.checkCancellation()
                guard appModel.isCurrentScope(scope), !error.isDockhandCancellation else { throw CancellationError() }
                guard retries < 3, isTransientPollError(error) else { throw DeploymentMonitoringLost() }
                // Retry only the existing job's GET, never the deployment POST.
                try await Task.sleep(for: .milliseconds(500 << retries))
                retries += 1
                continue
            }
            try Task.checkCancellation()
            guard appModel.isCurrentScope(scope) else { throw CancellationError() }

            if cursor < snapshot.lines.count {
                for line in snapshot.lines[cursor...] where line.event != "result" {
                    if let output = line.data.line, !output.isEmpty {
                        redeployOutput.append(contentsOf: cleanRedeployOutput(output))
                    }
                    if let status = line.data.status, !status.isEmpty,
                       redeploySteps.last != status {
                        redeploySteps.append(status)
                    }
                }
                cursor = snapshot.lines.count
            }

            if snapshot.status != "running" {
                if snapshot.status == "error" {
                    if let result = snapshot.result { applyRedeployResult(result) }
                    let detail = snapshot.lines.reversed().lazy.compactMap { entry in
                        [entry.data.error, entry.data.line, entry.data.status]
                            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .first { !$0.isEmpty }
                    }.first
                    let message = snapshot.result?.error?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw DockhandServiceError.message(
                        [message, detail, redeployOutput.last].compactMap { $0 }.first { !$0.isEmpty }
                            ?? String(localized: "Stack redeploy failed")
                    )
                }
                guard let result = snapshot.result else { throw DeploymentMonitoringLost() }
                return result
            }

            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func isTransientPollError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed].contains(urlError.code)
        }
        if case DockhandServiceError.unexpectedStatus(let code) = error {
            return (500...599).contains(code)
        }
        return false
    }

    private func applyRedeployResult(_ result: StackRedeployResult) {
        guard let output = result.output else { return }
        let final = cleanRedeployOutput(output)
        guard !final.isEmpty, final != redeployOutput else { return }
        // Anchor live-only lines to the next matching occurrence in the final transcript.
        // Consume each index once, including repeated Compose messages.
        var positions: [String: [Int]] = [:]
        for index in final.indices.reversed() {
            positions[final[index], default: []].append(index)
        }
        var merged: [String] = []
        var cursor = 0
        for line in redeployOutput {
            guard let index = positions[line]?.popLast() else {
                merged.append(line)
                continue
            }
            guard index >= cursor else { continue }
            merged.append(contentsOf: final[cursor...index])
            cursor = index + 1
        }
        merged.append(contentsOf: final[cursor...])
        redeployOutput = merged
    }

    private func cleanRedeployOutput(_ output: String) -> [String] {
        let cleanupPattern = "\u{001B}\\[[0-?]*[ -/]*[@-~]|[ \t]+$"
        return output
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: cleanupPattern, with: "", options: .regularExpression) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    func deleteStack(
        _ stack: Components.Schemas.StackSummary,
        appModel: AppModel,
        deleteVolumes: Bool
    ) async -> Bool {
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id else { return false }

        activeStackActionID = stackActionID(for: .down, stackName: stack.name) + ":delete"
        error = nil
        defer { activeStackActionID = nil }

        do {
            let service = appModel.service(baseURL: baseURL)
            try await service.deleteStack(
                stackName: stack.name,
                environmentID: environmentID,
                deleteVolumes: deleteVolumes
            )

            if await confirmStackDeletion(
                named: stack.name,
                appModel: appModel,
                deleteVolumes: deleteVolumes
            ) {
                appModel.requestDashboardRefresh()
                return true
            }

            self.error = String(localized: "Dockhand reported success, but the stack is still present.")
            return false
        } catch {
            guard !error.isDockhandCancellation else { return false }
            self.error = error.dockhandUserFacingMessage
            return false
        }
    }

    func run(_ action: ContainerAction, container: Components.Schemas.StackContainerDetail, stackName: String, appModel: AppModel) async {
        guard let baseURL = appModel.normalizedBaseURL,
              let environmentID = appModel.selectedEnvironment?.id else { return }

        activeContainerActionID = containerActionID(for: action, containerID: container.id)
        error = nil
        defer { activeContainerActionID = nil }

        do {
            let service = appModel.service(baseURL: baseURL)
            try await service.containerAction(action, containerID: container.id, environmentID: environmentID)
            actionMessage = String(
                format: String(localized: "%@ %@"),
                locale: Locale.current,
                container.name,
                action.completedLabel
            )
            actionMessageOwner = stackName
            appModel.requestDashboardRefresh()
            await load(appModel: appModel)
        } catch {
            guard !error.isDockhandCancellation else { return }
            self.error = error.dockhandUserFacingMessage
        }
    }

    func actionMessage(for stackName: String) -> String? {
        guard actionMessageOwner == stackName else { return nil }
        return actionMessage
    }

    func stack(named name: String) -> Components.Schemas.StackSummary? {
        stacks.first(where: { $0.name == name })
    }

    func isRunning(_ action: StackAction, stackName: String) -> Bool {
        activeStackActionID == stackActionID(for: action, stackName: stackName)
    }

    func isRunning(_ action: ContainerAction, containerID: String) -> Bool {
        activeContainerActionID == containerActionID(for: action, containerID: containerID)
    }

    var hasPendingAction: Bool {
        activeStackActionID != nil || activeContainerActionID != nil
    }

    func isDeletingStack(_ stackName: String) -> Bool {
        activeStackActionID == stackActionID(for: .down, stackName: stackName) + ":delete"
    }

    private func stackActionID(for action: StackAction, stackName: String) -> String {
        "\(stackName):\(action.rawValue)"
    }

    private func containerActionID(for action: ContainerAction, containerID: String) -> String {
        "\(containerID):\(action.rawValue)"
    }

    private func actionMessage(for action: StackAction, stackName: String) -> String {
        switch action {
        case .start:
            return String(format: String(localized: "%@ started"), locale: Locale.current, stackName)
        case .stop:
            return String(format: String(localized: "%@ stopped"), locale: Locale.current, stackName)
        case .restart:
            return String(format: String(localized: "%@ restarted"), locale: Locale.current, stackName)
        case .down:
            return String(format: String(localized: "%@ brought down"), locale: Locale.current, stackName)
        case .redeploy:
            return String(format: String(localized: "%@ redeployed"), locale: Locale.current, stackName)
        }
    }

    private func confirmStackDeletion(
        named stackName: String,
        appModel: AppModel,
        deleteVolumes: Bool
    ) async -> Bool {
        for attempt in 0..<6 {
            await load(appModel: appModel)
            if self.stack(named: stackName) == nil {
                actionMessage = deleteVolumes
                    ? String(format: String(localized: "%@ removed with volumes"), locale: Locale.current, stackName)
                    : String(format: String(localized: "%@ removed"), locale: Locale.current, stackName)
                actionMessageOwner = stackName
                return true
            }

            if attempt < 5 {
                try? await Task.sleep(for: .milliseconds(450))
            }
        }

        return false
    }
}
