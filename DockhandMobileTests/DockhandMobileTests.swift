import XCTest
import Security
import Synchronization
import SwiftUI
import UIKit
@testable import DockhandMobile
import DockhandAPI

final class DockhandMobileTests: XCTestCase {
    @MainActor
    func testStackEditorDefersDismissalAndHonorsRenewedFocus() async {
        final class Editor: UITextView {
            var dismissals = 0
            var simulatedFocus = false
            override var isFirstResponder: Bool { simulatedFocus }
            override func resignFirstResponder() -> Bool {
                guard simulatedFocus else { return false }
                simulatedFocus = false
                dismissals += 1
                return true
            }
        }
        let view = Editor()
        view.simulatedFocus = true
        let coordinator = SyntaxHighlightingTextEditor(
            text: .constant(""), isFocused: .constant(false), kind: .yaml
        ).makeCoordinator()

        coordinator.dismissKeyboardIfNeeded(view)
        XCTAssertEqual(view.dismissals, 0)
        coordinator.parent = SyntaxHighlightingTextEditor(text: .constant(""), isFocused: .constant(true), kind: .env)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(view.dismissals, 0)

        coordinator.parent = SyntaxHighlightingTextEditor(text: .constant(""), isFocused: .constant(false), kind: .env)
        coordinator.dismissKeyboardIfNeeded(view)
        XCTAssertEqual(view.dismissals, 0)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(view.dismissals, 1)
    }

    @MainActor
    func testPullByteCountsIgnoreNegativeValuesAndSaturate() {
        let store = ImagesStore()
        store.pullLayers = [Int64.max, 1, -4].enumerated().map { index, bytes in
            ImagePullLayer(id: String(index), status: "", current: bytes, total: bytes, order: index, isComplete: false)
        }
        XCTAssertEqual(store.pullTotalBytes, Int64.max)
        XCTAssertEqual(store.pullDownloadedBytes, Int64.max)
        store.pullLayers.removeFirst()
        XCTAssertEqual(store.pullDownloadedBytes, 1)
        store.pullLayers[1].current = Int64.max - 1
        XCTAssertEqual(store.pullDownloadedBytes, Int64.max)
    }

    func testLogHeartbeatsAndExactWireLimit() throws {
        var decoder = ContainerLogSSEDecoder(maxEventBytes: 11)
        let heartbeat = String(repeating: ": ping\n", count: 1000)
        XCTAssertEqual(try decoder.consume(Data(("event: end\n" + heartbeat + "\n").utf8)).count, 1)
        var tooSmall = ContainerLogSSEDecoder(maxEventBytes: 10)
        XCTAssertThrowsError(try tooSmall.consume(Data("event: end\n\n".utf8)))
        XCTAssertThrowsError(try decoder.consume(Data(":01234567890".utf8)))
    }

    func testStalledConsumerKeepsLatestLogsAndTerminalEvents() {
        let backlog = ContainerLogBacklog()
        for i in 0..<10_000 { backlog.push(.log(String(i))) }
        backlog.push(.ended)
        backlog.push(.log("after end"))
        guard case .skippedLogs? = backlog.next() else { return XCTFail("Missing drop notice") }
        for i in (10_000 - 511)..<10_000 {
            guard case .log(let text)? = backlog.next() else { return XCTFail("Missing line") }
            XCTAssertEqual(text, String(i))
        }
        guard case .ended? = backlog.next() else { return XCTFail("Missing end") }
        XCTAssertNil(backlog.next())

        let large = ContainerLogBacklog()
        for i in 0..<24 { large.push(.log(String(repeating: "x", count: 1_048_576) + String(i))) }
        large.push(.serverError("offline"))
        large.push(.ended)
        guard case .skippedLogs? = large.next() else { return XCTFail("Missing byte limit") }
        for i in 21...23 {
            guard case .log(let line)? = large.next() else { return XCTFail("Missing line") }
            XCTAssertTrue(line.hasSuffix(String(i)))
        }
        guard case .serverError("offline")? = large.next() else { return XCTFail("Missing error") }
        XCTAssertNil(large.next())
    }

    func testAlreadyCancelledStreamNeverConnects() async throws {
        let service = DockhandService(baseURL: try XCTUnwrap(URL(string: "https://example.invalid")), token: "")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.streamContainerLogs(containerID: "test", environmentID: 1) { _ in
                XCTFail("Unexpected event")
            }
        }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testLogDecoderBoundsIncompleteLinesAndMultilineEvents() throws {
        var decoder = ContainerLogSSEDecoder(maxEventBytes: 12)
        _ = try decoder.consume(Data("data: abc".utf8))
        XCTAssertThrowsError(try decoder.consume(Data("defg".utf8)))
        var multiline = ContainerLogSSEDecoder(maxEventBytes: 12)
        XCTAssertThrowsError(try multiline.consume(Data("data: a\ndata: b\n".utf8)))
        var valid = ContainerLogSSEDecoder(maxEventBytes: 12)
        XCTAssertEqual(try valid.consume(Data("event: end\n\nevent: end\n\n".utf8)).count, 2)
    }

    @MainActor
    func testSelectingRemovedServerKeepsCurrentConnection() async {
        let model = AppModel()
        let current = DockhandServerProfile(name: "Current", baseURL: "https://current.test")
        model.serverProfiles = [current]
        model.selectedProfileID = current.id
        model.environments = [makeEnvironment(publicIP: nil)]
        model.selectedEnvironmentID = 1
        let scope = model.connectionScope
        await model.selectServerProfile(UUID().uuidString)
        XCTAssertEqual(model.selectedEnvironment?.id, 1)
        XCTAssertEqual(model.connectionScope, scope)
    }

    @MainActor
    func testCredentialFallbackDistinguishesMissingAndExplicitlyEmptySnapshots() throws {
        let local = DockhandServerProfile(name: "Original", baseURL: "https://home.test")
        defer { KeychainStore.deleteCredentials(profileID: local.id) }
        var remote = local
        remote.name = "Renamed"
        XCTAssertNil(try KeychainStore.storedCredentials(profileID: local.id))
        XCTAssertFalse(try ServerSyncStore.resolveCredentials(for: remote, local: local, pending: [], incoming: nil))

        let empty = SyncedServerCredentials(token: "", headers: [])
        let headers = SyncedServerCredentials(token: "", headers: [.init(name: "X-Test", value: "test")])
        let token = SyncedServerCredentials(token: "test", headers: [])
        for credentials in [empty, headers, token] {
            XCTAssertTrue(try ServerSyncStore.resolveCredentials(for: remote, local: local, pending: [local.id], incoming: credentials))
            let stored = try XCTUnwrap(KeychainStore.storedCredentials(profileID: local.id))
            XCTAssertEqual(stored.token, credentials.token)
            XCTAssertEqual(stored.headers, credentials.headers)
            XCTAssertTrue(try ServerSyncStore.resolveCredentials(for: remote, local: local, pending: [], incoming: nil))
            XCTAssertFalse(try ServerSyncStore.resolveCredentials(for: remote, local: local, pending: [local.id], incoming: nil))
        }
        remote.baseURL = "https://changed.test"
        XCTAssertFalse(try ServerSyncStore.resolveCredentials(for: remote, local: local, pending: [], incoming: nil))
    }

    @MainActor
    func testPendingInAnotherWindowDoesNotShowInvalidURL() async throws {
        let defaults = UserDefaults.standard
        let saved = syncKeys.map { ($0, defaults.object(forKey: $0)) }
        let profile = DockhandServerProfile(name: "Home", baseURL: "https://home.test")
        defer {
            KeychainStore.deleteCredentials(profileID: profile.id)
            for (key, value) in saved { defaults.set(value, forKey: key) }
        }
        PreferencesStore.serverProfiles = [profile]
        PreferencesStore.selectedProfileID = profile.id
        defaults.set(false, forKey: "dockhand.sync.enabled")
        defaults.set([], forKey: "dockhand.sync.pending")
        try KeychainStore.writeToken("old", profileID: profile.id)
        let first = AppModel()
        let second = AppModel()
        XCTAssertNotNil(first.normalizedBaseURL)
        defaults.set([profile.id], forKey: "dockhand.sync.pending")
        second.serverSync.refresh()
        XCTAssertTrue(second.serverSync.pendingCredentials.contains(profile.id))
        XCTAssertFalse(first.serverSync.pendingCredentials.contains(profile.id))
        XCTAssertNil(first.normalizedBaseURL)
        await first.refreshEnvironments()
        XCTAssertNil(first.environmentError)
        await first.selectServerProfile(profile.id, forceEnvironmentReset: true)
        XCTAssertTrue(first.token.isEmpty)
        XCTAssertNil(first.environmentError)
    }

    @MainActor
    func testDraftKeepsEditsWithoutCopyingCredentialsToAnotherAddress() {
        var profile = DockhandServerProfile(name: "Original", baseURL: "https://home.test")
        let incoming = SyncedServerCredentials(token: "new", headers: [.init(name: "X-Test", value: "secret")])
        var draft = ServerProfileDraft(profile: profile)
        draft.name = "Unsaved"
        draft.refreshCredentials(for: profile, credentials: incoming)
        XCTAssertEqual(draft.name, "Unsaved")
        XCTAssertEqual(draft.token, "new")
        XCTAssertEqual(draft.headers.first?.effectiveValue, "secret")
        draft.baseURL = "https://edited.test"
        draft.refreshCredentials(for: profile, credentials: nil)
        draft.refreshCredentials(for: profile, credentials: incoming)
        XCTAssertEqual(draft.name, "Unsaved")
        XCTAssertEqual(draft.baseURL, "https://edited.test")
        XCTAssertTrue(draft.addressConflict)
        XCTAssertTrue(draft.token.isEmpty)
        XCTAssertTrue(draft.headers.isEmpty)
        draft.baseURL = profile.baseURL
        profile.baseURL = "https://synced.test"
        draft.refreshCredentials(for: profile, credentials: incoming)
        XCTAssertEqual(draft.baseURL, profile.baseURL)
        XCTAssertFalse(draft.addressConflict)
        XCTAssertEqual(draft.token, "new")
    }

    @MainActor
    func testCredentialFallbackWaitsAcrossURLChangeAndSubsequentRefreshes() {
        let local = DockhandServerProfile(id: "test", name: "Home", baseURL: "https://old.invalid")
        var remote = local
        remote.name = "Renamed"
        XCTAssertTrue(ServerSyncStore.canReuseCredentials(for: remote, local: local, pending: []))
        remote.baseURL = "https://new.invalid"
        XCTAssertFalse(ServerSyncStore.canReuseCredentials(for: remote, local: local, pending: []))
        XCTAssertFalse(ServerSyncStore.canReuseCredentials(for: remote, local: remote, pending: [remote.id]))
        XCTAssertFalse(ServerSyncStore.canReuseCredentials(for: remote, local: nil, pending: []))
    }

    func testSyncTombstoneWinsAgainstOlderOfflineEdit() throws {
        let profile = DockhandServerProfile(id: "sync-test", name: "Test", baseURL: "https://example.invalid")
        let edit = ServerSyncRecord(profile: profile, modified: Date(timeIntervalSince1970: 10), mutation: "a", credentialID: "secret", position: 0, deleted: false)
        var deletion = edit
        deletion.modified = Date(timeIntervalSince1970: 20)
        deletion.deleted = true
        XCTAssertTrue(deletion.supersedes(edit))
        XCTAssertFalse(edit.supersedes(deletion))
        let decoded = try JSONDecoder().decode(ServerSyncRecord.self, from: JSONEncoder().encode(deletion))
        XCTAssertEqual(decoded, deletion)
        XCTAssertTrue(decoded.deleted)
    }

    func testReorderingDoesNotOverwriteNewerServerCredentials() {
        let old = ServerSyncRecord(profile: .init(id: "server", name: "Old", baseURL: "https://old.invalid"), modified: Date(timeIntervalSince1970: 10), mutation: "a", credentialID: "old-secret", position: 0, deleted: false)
        var reordered = old
        reordered.position = 2
        reordered.orderModified = Date(timeIntervalSince1970: 30)
        reordered.orderMutation = "move"
        var edited = old
        edited.profile.baseURL = "https://new.invalid"
        edited.credentialID = "new-secret"
        edited.modified = Date(timeIntervalSince1970: 20)
        let merged = ServerSyncRecord.merged(reordered, edited)
        XCTAssertEqual(merged.profile.baseURL, "https://new.invalid")
        XCTAssertEqual(merged.credentialID, "new-secret")
        XCTAssertEqual(merged.position, 2)
        XCTAssertEqual(merged, ServerSyncRecord.merged(edited, reordered))
        edited.deleted = true
        XCTAssertTrue(ServerSyncRecord.merged(reordered, edited).deleted)
    }

    func testSyncConcurrentChangesHaveDeterministicWinner() {
        let profile = DockhandServerProfile(id: "sync-test", name: "Test", baseURL: "https://example.invalid")
        let first = ServerSyncRecord(profile: profile, modified: Date(timeIntervalSince1970: 10), mutation: "a", credentialID: "secret", position: 0, deleted: false)
        var second = first
        second.mutation = "b"
        XCTAssertTrue(second.supersedes(first))
        XCTAssertFalse(first.supersedes(second))
        XCTAssertFalse(first.supersedes(first))
    }

    @MainActor
    func testEmptyProfileListDoesNotResurrectLegacyServer() throws {
        withRestoredDefaults(keys: ["dockhand.serverProfiles", "dockhand.baseURL"]) { defaults in
            defaults.set("https://legacy.invalid", forKey: "dockhand.baseURL")
            PreferencesStore.serverProfiles = []
            XCTAssertTrue(PreferencesStore.serverProfiles.isEmpty)
        }
    }

    @MainActor
    func testPendingProfileCannotOverwriteCredentialsAndSurvivesOptOut() throws {
        let profile = DockhandServerProfile(name: "New", baseURL: "https://new.test")
        defer { KeychainStore.deleteCredentials(profileID: profile.id) }
        try withRestoredDefaults(keys: syncKeys) { defaults in
            defaults.set(true, forKey: "dockhand.sync.enabled")
            defaults.set([profile.id], forKey: "dockhand.sync.pending")
            PreferencesStore.serverProfiles = [profile]
            PreferencesStore.selectedProfileID = profile.id
            try KeychainStore.writeToken("original", profileID: profile.id)
            let model = AppModel()
            XCTAssertFalse(model.saveServerProfile(profileID: profile.id, name: "Rename", baseURLText: profile.baseURL, token: ""))
            XCTAssertEqual(PreferencesStore.serverProfiles, [profile])
            XCTAssertEqual(KeychainStore.readToken(profileID: profile.id), "original")
            model.serverSync.disable(removeLocal: false)
            let relaunched = AppModel()
            XCTAssertTrue(relaunched.serverSync.isPending(profile.id))
            XCTAssertTrue(relaunched.serverSync.profilesToPublishOnEnable().isEmpty)
            XCTAssertNil(relaunched.normalizedBaseURL)
            XCTAssertTrue(relaunched.token.isEmpty)
            XCTAssertFalse(relaunched.saveServerProfile(profileID: profile.id, name: "Rename", baseURLText: profile.baseURL, token: ""))
            XCTAssertTrue(relaunched.saveServerProfile(profileID: profile.id, name: "New", baseURLText: "invalid", token: "", replacePendingCredentials: true))
            XCTAssertFalse(relaunched.serverSync.isPending(profile.id))
            XCTAssertEqual(relaunched.serverSync.profilesToPublishOnEnable().map { $0.element.id }, [profile.id])
            XCTAssertTrue(try KeychainStore.credentialsForSync(profileID: profile.id).token.isEmpty)
        }
    }

    private var syncKeys: [String] {
        ["dockhand.serverProfiles", "dockhand.selectedProfileID", "dockhand.sync.enabled", "dockhand.sync.pending",
         "dockhand.sync.records", "dockhand.sync.orderDirty", "dockhand.sync.dirty", "dockhand.sync.dirtyDates",
         "dockhand.sync.pendingDeletions", "dockhand.sync.supersededCredentials", "dockhand.selectedEnvironmentIDsByProfile",
         "dockhand.dashboardSnapshotsByScope"]
    }

    @MainActor
    func testDisablingSyncCanKeepOrRemoveLocalRecords() throws {
        withRestoredDefaults(keys: syncKeys) { defaults in
            defaults.set(true, forKey: "dockhand.sync.enabled")
            let profile = DockhandServerProfile(id: UUID().uuidString, name: "Test", baseURL: "https://example.invalid")
            PreferencesStore.serverProfiles = [profile]
            PreferencesStore.selectedProfileID = profile.id
            let store = ServerSyncStore()
            let otherWindow = ServerSyncStore()
            store.disable(removeLocal: false)
            otherWindow.refresh()
            XCTAssertFalse(otherWindow.enabled, "Opting out applies to every window on this device")
            XCTAssertEqual(PreferencesStore.serverProfiles, [profile])
            XCTAssertEqual(PreferencesStore.selectedProfileID, profile.id)
            XCTAssertFalse(store.enabled)
            store.disable(removeLocal: true)
            XCTAssertTrue(PreferencesStore.serverProfiles.isEmpty)
            XCTAssertNil(PreferencesStore.selectedProfileID)
        }
    }

    func testCredentialMigrationPreservesTokenAndCustomHeaders() throws {
        let id = "sync-test-" + UUID().uuidString
        defer {
            try? KeychainStore.deleteToken(profileID: id)
            try? KeychainStore.deleteCustomHeaders(profileID: id)
        }
        let expected = SyncedServerCredentials(token: "sample-token", headers: [.init(name: "X-Access", value: "sample-value")])
        // Seed the pre-sync layout: separate token and header items.
        for (account, data) in [
            ("dockhand-token." + id, Data(expected.token.utf8)),
            ("dockhand-headers." + id, try JSONEncoder().encode(expected.headers))
        ] {
            let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                kSecAttrService: "pro.dockhand.mobile", kSecAttrAccount: account,
                kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        }
        let legacy = try KeychainStore.credentialsForSync(profileID: id)
        XCTAssertEqual(legacy.token, expected.token)
        XCTAssertEqual(legacy.headers, expected.headers)
        try KeychainStore.installSyncedCredentials(legacy, profileID: id)
        let actual = try KeychainStore.credentialsForSync(profileID: id)
        XCTAssertEqual(actual.token, expected.token)
        XCTAssertEqual(actual.headers, expected.headers)
    }

    @MainActor
    func testEnvironmentSwitchClearsPreviousUpdateCheckPresentation() async {
        let model = AppModel()
        model.serverProfiles = [] // No connection: this test must not contact a real server.
        model.selectedProfileID = "update-status-test"
        model.selectedEnvironmentID = 1
        let store = DashboardResourceDetailStore()
        await store.loadUpdates(appModel: model)
        XCTAssertFalse(store.hasCheckedCurrentEnvironment)

        store.isCheckingUpdates = true
        store.updateCheckProgress = 0.5
        store.operationMessage = "Result from the previous environment"
        await store.loadUpdates(appModel: model)
        XCTAssertTrue(store.isCheckingUpdates, "Reloading the same environment must not cancel its active check")

        model.selectedEnvironmentID = 2
        await store.loadUpdates(appModel: model)
        XCTAssertFalse(store.isCheckingUpdates)
        XCTAssertNil(store.updateCheckProgress)
        XCTAssertNil(store.operationMessage)
        XCTAssertFalse(store.hasCheckedCurrentEnvironment, "Loading saved pending updates is not an update check")
    }

    @MainActor
    func testListLoadIdentityChangesWhenRememberedEnvironmentArrives() async {
        let model = AppModel()
        model.serverProfiles = [.init(id: "work", name: "Work", baseURL: "https://work.test")]
        model.selectedProfileID = "work"
        model.selectedEnvironmentID = 1
        model.environments = []
        let identityBefore = model.connectionLoadID
        let scopeBefore = model.connectionScopeID
        let containers = ContainersStore()
        let stacks = StacksStore()
        let images = ImagesStore()
        await containers.load(appModel: model)
        await stacks.load(appModel: model)
        await images.load(appModel: model)
        XCTAssertTrue(containers.containers.isEmpty)
        XCTAssertTrue(stacks.stacks.isEmpty)
        XCTAssertTrue(images.images.isEmpty)

        model.environments = [makeEnvironment(publicIP: nil)]
        XCTAssertEqual(model.connectionScopeID, scopeBefore, "The remembered selection itself did not change")
        XCTAssertNotEqual(model.connectionLoadID, identityBefore, "List tasks must restart once the environment is available")
        XCTAssertEqual(ServerDetailsStore.loadID(appModel: model), model.connectionLoadID)
    }

    @MainActor
    func testLateDashboardResponsesAcrossReconnectsAndOverlappingLoads() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DashboardGateProtocol.self]
        let session = URLSession(configuration: config)
        let defaults = UserDefaults.standard
        let saved = syncKeys.map { ($0, defaults.object(forKey: $0)) }
        let home = DockhandServerProfile(name: "Home", baseURL: "https://home.test")
        let work = DockhandServerProfile(name: "Work", baseURL: "https://work.test")
        defer {
            DashboardGateProtocol.release()
            session.invalidateAndCancel()
            KeychainStore.deleteCredentials(profileID: home.id)
            for (key, value) in saved { defaults.set(value, forKey: key) }
        }
        defaults.set(false, forKey: "dockhand.sync.enabled")
        PreferencesStore.serverProfiles = [home, work]
        PreferencesStore.selectedProfileID = home.id
        let model = AppModel(session: session)
        model.selectedEnvironmentID = 1
        model.environments = [makeEnvironment(publicIP: nil)]
        let dashboard = DashboardStore()
        let old = DockhandService(baseURL: try XCTUnwrap(URL(string: "https://delayed.test")), token: "", session: session)

        let original = model.connectionScope
        XCTAssertTrue(model.saveServerProfile(profileID: home.id, name: "Renamed", baseURLText: home.baseURL, token: ""))
        XCTAssertNil(model.profileRefreshTask)
        XCTAssertEqual(model.connectionScope, original)
        XCTAssertEqual(model.selectedEnvironment?.id, 1)

        enum Scenario: CaseIterable { case roundTrip, overlap, edit }
        for scenario in Scenario.allCases {
            let started = DashboardGateProtocol.prepare()
            let delayed = Task { await dashboard.load(appModel: model, service: old) }
            let result = await XCTWaiter.fulfillment(of: [started], timeout: 5)
            guard result == .completed else { return XCTFail("Dashboard request did not start") }
            let before = model.connectionScope
            switch scenario {
            case .roundTrip:
                await model.selectServerProfile(work.id)
                await model.selectServerProfile(home.id)
                XCTAssertEqual(model.selectedProfileID, home.id)
                XCTAssertEqual(model.selectedEnvironmentID, before.environmentID)
                XCTAssertNotEqual(model.connectionScope.revision, before.revision)
            case .overlap:
                await dashboard.load(appModel: model)
                XCTAssertEqual(dashboard.snapshot?.name, "current")
            case .edit:
                XCTAssertTrue(model.saveServerProfile(profileID: home.id, name: "Home", baseURLText: "https://changed.test", token: ""))
                XCTAssertNotEqual(model.connectionScope.revision, before.revision)
            }
            DashboardGateProtocol.release()
            await delayed.value
            await model.profileRefreshTask?.value
            XCTAssertNotEqual(dashboard.snapshot?.name, "stale")
            XCTAssertFalse(dashboard.isLoading)
            let cached = PreferencesStore.cachedDashboardSnapshot(profileID: home.id, environmentID: 1)
            if scenario == .overlap { XCTAssertEqual(cached?.snapshot.name, "current") }
            else { XCTAssertNil(cached) }
        }
    }

    @MainActor
    func testLateListResponsesCannotOverwriteNewServerData() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ServerSwitchURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = AppModel()
        model.serverProfiles = [.init(id: "home", name: "Home", baseURL: "https://home.test"),
                                .init(id: "work", name: "Work", baseURL: "https://work.test")]
        model.selectedProfileID = "home"
        model.selectedEnvironmentID = 1
        model.environments = [makeEnvironment(publicIP: nil)]
        let oldService = DockhandService(baseURL: URL(string: "https://home.test")!, token: "", session: session)
        let newService = DockhandService(baseURL: URL(string: "https://work.test")!, token: "", session: session)
        let containers = ContainersStore()
        let stacks = StacksStore()
        let images = ImagesStore()
        let oldContainers = Task { await containers.load(appModel: model, service: oldService) }
        let oldStacks = Task { await stacks.load(appModel: model, service: oldService) }
        let oldImages = Task { await images.load(appModel: model, service: oldService) }
        try await Task.sleep(for: .milliseconds(50))
        model.selectedProfileID = "work"
        await containers.load(appModel: model, service: newService)
        await stacks.load(appModel: model, service: newService)
        await images.load(appModel: model, service: newService)
        XCTAssertEqual(stacks.stacks.first?.name, "work")
        await oldContainers.value
        await oldStacks.value
        await oldImages.value
        XCTAssertTrue(containers.containers.isEmpty)
        XCTAssertEqual(stacks.stacks.first?.name, "work")
        XCTAssertTrue(images.images.isEmpty)
        XCTAssertNil(containers.error)
        XCTAssertNil(stacks.error)
        XCTAssertNil(images.error)
    }

    func testCreateStackSendsSavedComposeEnvAndAuthenticationToSelectedEnvironment() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StackCreationURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://dockhand.test/prefix")!, token: "test-token",
                                      customHeaders: [.init(name: "X-Proxy-Token", value: "proxy-token")], session: session)
        try await service.createStack(name: "new-stack", compose: "services:\n  app:\n    image: nginx\n",
                                      envContent: "# comment\nPORT=8080\n", environmentID: 7)
    }

    func testCreateStackRejectsPermissionAndUnconfirmedResponses() async {
        for host in ["forbidden.test", "unconfirmed.test", "failure.test"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StackCreationURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let service = DockhandService(baseURL: URL(string: "https://" + host)!, token: "", session: session)
            do {
                try await service.createStack(name: "new-stack", compose: "services: {}", envContent: "", environmentID: 7)
                XCTFail("Expected creation failure for \(host)")
            } catch {
                if host == "forbidden.test" {
                    guard case DockhandServiceError.message(let message) = error else { return XCTFail("Expected API error") }
                    XCTAssertEqual(message, "Permission denied")
                }
            }
        }
    }

    func testNewStackValidationRejectsDuplicateNamesPathsAndNonComposeYAML() throws {
        let compose = "services:\n  app:\n    image: nginx\n"
        XCTAssertNoThrow(try StackEditorValidator.validateNewStack(name: "new-stack_1", compose: compose, env: "PORT=8080", existingNames: []))
        for name in ["", "../stack", "UPPER", "-stack", "stack/name", "has space"] {
            XCTAssertThrowsError(try StackEditorValidator.validateNewStack(name: name, compose: compose, env: "", existingNames: []))
        }
        XCTAssertThrowsError(try StackEditorValidator.validateNewStack(name: "existing", compose: compose, env: "", existingNames: ["existing"]))
        for yaml in ["", "hello", "[]", "services: {}", "services: []", "services: {app: nginx}", "services: ["] {
            XCTAssertThrowsError(try StackEditorValidator.validateNewStack(name: "new", compose: yaml, env: "", existingNames: []))
        }
        XCTAssertThrowsError(try StackEditorValidator.validateNewStack(name: "new", compose: compose, env: "INVALID LINE", existingNames: []))
    }

    @MainActor
    func testCreatedStackDeploymentTracksCompletionAndRejectsChangedScope() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GitDeploymentURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://dockhand.test")!, token: "test", session: session)
        let model = AppModel()
        model.selectedProfileID = "creation-test"
        model.selectedEnvironmentID = 2
        let scope = model.connectionScope
        let store = StacksStore()
        let options = StackDeployOptions(pull: true, build: true, forceRecreate: true)
        try await store.deployCreatedStack(name: "local-stack", service: service, environmentID: 2,
                                          appModel: model, scope: scope, options: options)
        XCTAssertEqual(store.redeployStatus, .complete)
        XCTAssertEqual(store.redeployOutput, ["Compose redeployed"])
        XCTAssertFalse(store.hasPendingAction)
        for changedScope in [DockhandConnectionScope(profileID: "other", environmentID: 2),
                             DockhandConnectionScope(profileID: "creation-test", environmentID: 3)] {
            do {
                try await store.deployCreatedStack(name: "local-stack", service: service, environmentID: 2,
                                                  appModel: model, scope: changedScope, options: options)
                XCTFail("A different scope must never start deployment")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
        XCTAssertFalse(store.hasPendingAction)
    }

    @MainActor
    func testCreatedStackJobPreservesProgressAndReportsFailure() async throws {
        for fails in [false, true] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [GitDeploymentURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let host = fails ? "creation-failure.test" : "creation-progress.test"
            let service = DockhandService(baseURL: URL(string: "https://" + host)!, token: "test", session: session)
            let model = AppModel()
            model.selectedProfileID = "creation-progress"
            model.selectedEnvironmentID = 2
            let store = StacksStore()
            do {
                try await store.deployCreatedStack(name: "local-stack", service: service, environmentID: 2,
                                                  appModel: model, scope: model.connectionScope,
                                                  options: .init(pull: true, build: true, forceRecreate: true))
                XCTAssertFalse(fails, "A failed deployment must not be reported as successful")
                XCTAssertEqual(store.redeployStatus, .complete)
            } catch {
                XCTAssertTrue(fails)
                XCTAssertEqual(store.redeployStatus, .failed)
                XCTAssertEqual(store.redeployError, "Image pull failed")
            }
            XCTAssertEqual(store.redeploySteps, ["Pulling images"])
            XCTAssertTrue(store.redeployOutput.contains("app Pulling"))
            XCTAssertFalse(store.hasPendingAction)
        }
    }

    @MainActor
    func testRedeployStreamsBeforeCompletionWithAndWithoutPull() async {
        enum Scenario: CaseIterable { case success, failure, scopeChange, cancellation }
        for scenario in Scenario.allCases {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ComposeProgressProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let model = AppModel(session: session)
            let profile = DockhandServerProfile(name: "Compose", baseURL: "https://compose.test")
            model.serverProfiles = [profile]
            model.selectedProfileID = profile.id
            model.selectedEnvironmentID = 1
            model.environments = [makeEnvironment(publicIP: nil)]
            let store = StacksStore()
            let secondPoll = ComposeProgressProtocol.prepare()
            let task = Task {
                await store.redeploy(
                    stack: .init(name: "demo", containers: [], containerDetails: [], status: "running"),
                    appModel: model, options: .init(pull: scenario == .failure)
                )
            }
            await fulfillment(of: [secondPoll], timeout: 5)
            XCTAssertEqual(store.redeployStatus, .deploying)
            XCTAssertEqual(store.redeployOutput, ["app Creating", "app Creating"])
            XCTAssertTrue(store.hasPendingAction)
            if scenario == .scopeChange { model.selectedEnvironmentID = 3 }
            if scenario == .cancellation { task.cancel() }
            ComposeProgressProtocol.finish(failed: scenario == .failure)
            await task.value
            XCTAssertFalse(store.hasPendingAction)
            switch scenario {
            case .success:
                XCTAssertEqual(store.redeployStatus, .complete)
                XCTAssertEqual(store.redeployOutput, ["app Creating", "app Creating", "app Created", "app Started"])
            case .failure:
                XCTAssertEqual(store.redeployStatus, .failed)
                XCTAssertEqual(store.redeployError, "Start failed")
                XCTAssertEqual(store.redeployOutput, ["app Creating", "app Creating", "app Created", "app Failed"])
            case .scopeChange, .cancellation:
                XCTAssertEqual(store.redeployStatus, .cancelled)
                XCTAssertEqual(store.redeployOutput, ["app Creating", "app Creating"])
            }
        }
    }

    @MainActor
    func testDeploymentRecoveryNeverRepeatsThePost() async {
        for host in ["recover", "offline", "denied", "empty", "git", "missing", "ordered", "conflict"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeploymentRecoveryProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let model = AppModel(session: session)
            let profile = DockhandServerProfile(name: "Test", baseURL: "https://\(host).test")
            model.serverProfiles = [profile]
            model.selectedProfileID = profile.id
            model.selectedEnvironmentID = 1
            model.environments = [makeEnvironment(publicIP: nil)]
            let store = StacksStore()
            DeploymentRecoveryProtocol.counts.withLock { $0 = (0, 0) }
            await store.redeploy(
                stack: .init(name: "demo", containers: [], containerDetails: [], status: "running",
                             sourceType: host == "git" ? "Git" : "compose"),
                appModel: model, options: .init(pull: false)
            )
            let counts = DeploymentRecoveryProtocol.counts.withLock { $0 }
            XCTAssertEqual(counts.posts, 1, host)
            XCTAssertFalse(store.hasPendingAction, host)
            switch host {
            case "recover":
                XCTAssertEqual(counts.polls, 3)
                XCTAssertEqual(store.redeployStatus, .complete)
                XCTAssertEqual(store.redeployOutput, ["Started"])
            case "offline", "denied":
                XCTAssertEqual(counts.polls, host == "offline" ? 4 : 1)
                XCTAssertEqual(store.redeployStatus, .monitoringLost)
                XCTAssertNotNil(store.redeployError)
            case "empty":
                XCTAssertEqual(store.redeployStatus, .complete)
                XCTAssertTrue(store.redeployOutput.isEmpty)
            case "git", "conflict":
                XCTAssertEqual(store.redeployStatus, .failed)
                XCTAssertEqual(store.redeployError, "Deploy failed")
                XCTAssertEqual(store.redeployOutput, ["Building", "Build failed"])
            case "missing":
                XCTAssertEqual(store.redeployStatus, .failed)
                XCTAssertEqual(store.redeployError, "Image unavailable")
            case "ordered":
                XCTAssertEqual(store.redeployStatus, .complete)
                XCTAssertEqual(store.redeployOutput, ["Preparing", "A", "B", "A", "C", "Done"])
            default: XCTFail(host)
            }
        }
    }

    func testComposeRedeployKeepsEndpointEnvironmentAndAllOptions() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitDeploymentURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://dockhand.test")!, token: "test", session: session)
        let options = StackDeployOptions(pull: false, build: true, forceRecreate: true)
        _ = try await service.startStackRedeploy(stackName: "local-stack", environmentID: 2, options: options)
        let start = try await service.startStackRedeploy(stackName: "local-stack", environmentID: 2, options: StackDeployOptions(pull: true, build: true, forceRecreate: true))
        guard case .completed(let result) = start else { return XCTFail("Expected compose success") }
        XCTAssertEqual(result.success, true)
    }

    func testGitDeploymentLookupStartAndJobOverHTTP() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitDeploymentURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://dockhand.test")!, token: "test", session: session)
        let stack = try await service.resolveGitStack(name: "beszel", environmentID: 2)
        XCTAssertEqual(stack.id, 20)
        let start = try await service.startGitStackRedeploy(stack: stack, environmentID: 2)
        XCTAssertEqual(start, .job("git-job"))
        let snapshot = try await service.fetchStackRedeployJob(id: "git-job")
        XCTAssertEqual(snapshot.status, "done")
        XCTAssertEqual(snapshot.result?.success, true)
        XCTAssertEqual(snapshot.lines.first?.data.line, "Recreating beszel")
    }

    func testGitDeploymentPermissionErrorsArePropagated() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitDeploymentURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://forbidden.test")!, token: "test", session: session)
        do {
            _ = try await service.resolveGitStack(name: "beszel", environmentID: 2)
            XCTFail("Expected forbidden response to stop the deployment")
        } catch {
            guard case DockhandServiceError.message(let message) = error else {
                return XCTFail("Expected Dockhand's permission error, got \(error)")
            }
            XCTAssertEqual(message, "Permission denied")
        }
    }

    func testGitStacksOfferRedeployRegardlessOfRunningState() {
        for status in ["running", "stopped", "created"] {
            let stack = Components.Schemas.StackSummary(name: "beszel", containers: [], containerDetails: [], status: status, sourceType: "Git")
            XCTAssertTrue(stack.isGitStack)
            XCTAssertTrue(stack.canPerform(.redeploy))
        }
        XCTAssertFalse(Components.Schemas.StackSummary(name: "local", containers: [], containerDetails: [], status: "running").isGitStack)
    }

    func testGitDeploymentResolutionRequiresUniqueNameAndEnvironment() throws {
        let stacks = try JSONDecoder().decode([GitStackDeployment].self, from: Data(#"[{"id":10,"stackName":"beszel","environmentId":1},{"id":20,"stackName":"beszel","environmentId":2},{"id":30,"stackName":"other","environmentId":1}]"#.utf8))
        XCTAssertEqual(try GitStackDeployment.resolve(in: stacks, name: "beszel", environmentID: 2).id, 20)
        XCTAssertThrowsError(try GitStackDeployment.resolve(in: stacks, name: "beszel", environmentID: 3))
        XCTAssertThrowsError(try GitStackDeployment.resolve(in: stacks + [stacks[0]], name: "beszel", environmentID: 1))
        XCTAssertThrowsError(try GitStackDeployment.resolve(in: [.init(id: 5, stackName: "beszel", environmentId: nil)], name: "beszel", environmentID: 1))
        XCTAssertThrowsError(try GitStackDeployment.resolve(in: [.init(id: 0, stackName: "beszel", environmentId: 1)], name: "beszel", environmentID: 1))
    }

    func testGitDeploymentRequestsUseScopedIDAndProfileAuthentication() throws {
        let service = DockhandService(baseURL: URL(string: "https://dockhand.example.com")!, token: "dh_test", customHeaders: [.init(name: "P-Access-Token", value: "proxy-test")])
        let lookup = try service.makeGitStackListRequest(environmentID: 2)
        XCTAssertEqual(lookup.httpMethod, "GET")
        XCTAssertEqual(lookup.url?.path, "/api/git/stacks")
        XCTAssertEqual(URLComponents(url: lookup.url!, resolvingAgainstBaseURL: false)?.queryItems, [.init(name: "env", value: "2")])
        let deploy = try service.makeGitStackDeployRequest(stack: .init(id: 20, stackName: "beszel", environmentId: 2), environmentID: 2)
        XCTAssertEqual(deploy.httpMethod, "POST")
        XCTAssertEqual(deploy.url?.path, "/api/git/stacks/20/deploy")
        XCTAssertEqual(deploy.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertNil(deploy.httpBody, "Git deployments must use saved options, not compose overrides")
        for request in [lookup, deploy] {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer dh_test")
            XCTAssertEqual(request.value(forHTTPHeaderField: "P-Access-Token"), "proxy-test")
        }
        XCTAssertThrowsError(try service.makeGitStackDeployRequest(stack: .init(id: 20, stackName: "beszel", environmentId: 2), environmentID: 1))
    }

    func testDeploymentResponsesRequireResultOrJobID() throws {
        XCTAssertEqual(try DockhandService.decodeStackDeployResponse(Data(#"{"jobId":"git-job"}"#.utf8)), .job("git-job"))
        if case .completed(let result) = try DockhandService.decodeStackDeployResponse(Data(#"{"success":true,"output":"Deployed"}"#.utf8)) {
            XCTAssertEqual(result.output, "Deployed")
        } else { XCTFail("Expected completed result") }
        for payload in [#"{}"#, #"{"jobId":""}"#] {
            XCTAssertThrowsError(try DockhandService.decodeStackDeployResponse(Data(payload.utf8)))
        }
    }

    func testGitDeploymentJobDecodesComposeLinesAndFailure() throws {
        let snapshot = try JSONDecoder().decode(StackRedeployJobSnapshot.self, from: Data(#"{"status":"error","lines":[{"event":"progress","data":{"type":"line","line":"Pulling beszel"}},{"event":"result","data":{"success":false,"error":"Pull failed"}}],"result":{"success":false,"error":"Pull failed"}}"#.utf8))
        XCTAssertEqual(snapshot.lines[0].data.line, "Pulling beszel")
        XCTAssertEqual(snapshot.result?.error, "Pull failed")
    }

    @MainActor
    func testStackEditorsPreserveTypingSelectionAndScroll() {
        for kind in [StackEditorSyntaxKind.yaml, .env] {
            var text = (0..<120).map { "KEY\($0): value" }.joined(separator: "\n")
            let binding = Binding<String>(get: { text }, set: { text = $0 })
            let editor = SyntaxHighlightingTextEditor(text: binding, isFocused: .constant(false), kind: kind)
            let coordinator = editor.makeCoordinator()
            let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 380))
            coordinator.applyHighlight(to: view)
            view.layoutIfNeeded()
            view.setContentOffset(CGPoint(x: 0, y: 150), animated: false)
            for character in ["a", "b", "😀"] {
                let current = NSMutableString(string: view.text)
                current.insert(character, at: 25)
                view.text = current as String
                view.selectedRange = NSRange(location: 25 + character.utf16.count, length: 0)
                view.setContentOffset(CGPoint(x: 0, y: 150), animated: false)
                let selection = view.selectedRange
                let offset = view.contentOffset
                let expected = view.text
                coordinator.textViewDidChange(view)
                XCTAssertEqual(text, expected)
                XCTAssertEqual(view.text, expected)
                XCTAssertEqual(view.selectedRange, selection)
                XCTAssertEqual(view.contentOffset.y, offset.y, accuracy: 1)
                coordinator.applyHighlight(to: view)
                XCTAssertEqual(view.selectedRange, selection)
                XCTAssertEqual(view.contentOffset.y, offset.y, accuracy: 1)
            }
        }
    }

    func testDockhandVersionUsesOwnContainerRatherThanDockerVersion() throws {
        let snapshot = try DockhandService.decodeDashboardHost([
            "docker": ["version": "29.0", "apiVersion": "1.52"],
            "host": ["name": "example"],
            "runtime": ["runtimeName": "Node.js", "ownContainer": ["labels": ["version": "v1.0.50", "revision": "abc123"]]]
        ])
        XCTAssertEqual(snapshot.dockhand?.version, "v1.0.50")
        XCTAssertEqual(snapshot.dockhand?.commit, "abc123")
        XCTAssertEqual(snapshot.dockhand?.runtime, "Node.js")
        XCTAssertEqual(snapshot.docker.version, "29.0")
    }

    func testDockhandVersionIsAbsentWithoutOwnContainerAndSupportsLegacyFields() throws {
        let unknown = try DockhandService.decodeDashboardHost(["docker": ["version": "29.0"], "host": [:], "runtime": ["runtimeVersion": "24.0"]])
        XCTAssertNil(unknown.dockhand?.version)
        let legacy = try DockhandService.decodeDashboardHost(["docker": [:], "host": [:], "dockhand": ["version": "1.0.35"]])
        XCTAssertEqual(legacy.dockhand?.version, "1.0.35")
    }

    func testChangelogCompatibilityRejectsUnknownAndUnverifiedVersions() {
        for version: String? in [nil, "", "v", "latest", "1.0", "1.0.3", "1.0.4-beta.1", "-", "1..4"] {
            XCTAssertFalse(DockhandChangelogRelease.supportsChangelog(version: version), "Unexpected support: \(version ?? "nil")")
        }
        for version in ["1.0.4", "v1.0.50", "1.0.50-baseline", "1.0.50+build", "1.1.0", "2.0.0"] {
            XCTAssertTrue(DockhandChangelogRelease.supportsChangelog(version: version), version)
        }
    }

    func testChangelogDecodesTypedAndLegacyChangesAndExcludesUpcomingReleases() throws {
        let releases = try DockhandChangelogRelease.decode([
            ["version": "1.0.51", "comingSoon": true, "changes": []],
            ["version": "1.0.50", "date": "2026-09-30", "changes": [["type": "fix", "text": "Fixed issue"], "Legacy note"]]
        ])
        XCTAssertEqual(releases.map(\.version), ["1.0.50"])
        XCTAssertEqual(releases[0].changes.map(\.text), ["Fixed issue", "Legacy note"])
        XCTAssertEqual(releases[0].changes[0].type, "fix")
        XCTAssertThrowsError(try DockhandChangelogRelease.decode([["version": "1.0.50", "changes": [42]]]))
    }

    @MainActor
    func testServerDetailsReloadsWhenRememberedEnvironmentBecomesAvailable() {
        let model = AppModel()
        model.selectedEnvironmentID = 1
        model.environments = []
        let waitingID = ServerDetailsStore.loadID(appModel: model)
        let scope = model.connectionScopeID
        model.environments = [makeEnvironment(publicIP: nil)]
        model.selectedEnvironmentID = model.environments[0].id
        XCTAssertEqual(model.connectionScopeID, scope)
        XCTAssertNotEqual(ServerDetailsStore.loadID(appModel: model), waitingID)
    }

    func testBundledChangelogFallbackUsesFirstPublishedVersionPerServer() throws {
        let home = try DockhandChangelogRelease.decode([
            ["version": "1.0.51", "comingSoon": true, "changes": []],
            ["version": "1.0.50", "changes": []],
            ["version": "1.0.49", "changes": []]
        ])
        let aws = try DockhandChangelogRelease.decode([["version": "1.0.49", "changes": []]])
        XCTAssertEqual(home.first?.version, "1.0.50")
        XCTAssertEqual(aws.first?.version, "1.0.49")
        XCTAssertNil(try DockhandChangelogRelease.decode([]).first?.version)
    }

    func testContainerNotesRequireDockhand1043OrNewer() {
        for version: String? in [nil, "latest", "1.0.42", "1.0.43-beta.1"] {
            XCTAssertFalse(DockhandChangelogRelease.supportsContainerNotes(version: version))
        }
        for version in ["1.0.43", "v1.0.49", "1.0.50", "1.1.0"] {
            XCTAssertTrue(DockhandChangelogRelease.supportsContainerNotes(version: version))
        }
    }

    func testContainerReleaseNotesContentAndSafeLinks() throws {
        let empty = try JSONDecoder().decode(ContainerReleaseNotes.self, from: Data(#"{"changelogUrl":null,"notes":[]}"#.utf8))
        XCTAssertFalse(empty.hasContent)
        let linked = try JSONDecoder().decode(ContainerReleaseNotes.self, from: Data(#"{"changelogUrl":"https://example.com/releases","notes":[]}"#.utf8))
        XCTAssertTrue(linked.hasContent)
        XCTAssertNil(ContainerReleaseNotes.webURL("javascript:alert(1)"))
        XCTAssertNil(ContainerReleaseNotes.webURL("file:///tmp/notes"))
        let updates = DockhandService.decodePendingContainerUpdates(["pendingUpdates": [["containerId": "abc", "containerName": "Example", "newerVersion": ["tag": "1.3", "skipped": ["1.2", "1.3"]]]]])
        XCTAssertEqual(updates.first?.newerTags, ["1.2", "1.3"])
    }

    func testPublicReleaseURLsUseOnlyGitHubAndPreserveExplicitTag() {
        XCTAssertEqual(ContainerReleaseNotes.githubReleaseURL(changelog: "https://github.com/cloudflare/cloudflared/releases")?.absoluteString, "https://api.github.com/repos/cloudflare/cloudflared/releases/latest")
        XCTAssertEqual(ContainerReleaseNotes.githubReleaseURL(changelog: "https://github.com/cloudflare/cloudflared/releases/tag/2026.9.1")?.absoluteString, "https://api.github.com/repos/cloudflare/cloudflared/releases/tags/2026.9.1")
        XCTAssertNil(ContainerReleaseNotes.githubReleaseURL(changelog: "https://example.com/releases"))
        XCTAssertNil(ContainerReleaseNotes.githubReleaseURL(changelog: "https://github.com/owner/repo/issues"))
    }

    func testContainerNotesRetryRecreatedContainerByName() async throws {
        let update = PendingContainerUpdate(containerID: "old-id", containerName: "cloudflare_tunnel", currentImage: "cloudflare/cloudflared:latest")
        var requested: [String] = []
        let result = try await DockhandService.resolveContainerReleaseNotes(update: update) { identifier in
            requested.append(identifier)
            if identifier == "old-id" { throw DockhandServiceError.message("Failed to resolve release notes") }
            return ContainerReleaseNotes(changelogUrl: "https://github.com/cloudflare/cloudflared/releases", notes: [])
        }
        XCTAssertEqual(requested, ["old-id", "cloudflare_tunnel"])
        XCTAssertTrue(result.hasContent)
    }

    func testContainerNotesDoNotRetryPermissionsOrEmptyResults() async throws {
        let update = PendingContainerUpdate(containerID: "id", containerName: "postgres", currentImage: "postgres:18")
        var count = 0
        _ = try await DockhandService.resolveContainerReleaseNotes(update: update) { _ in
            count += 1
            return ContainerReleaseNotes(changelogUrl: nil, notes: [])
        }
        XCTAssertEqual(count, 1)
        count = 0
        do {
            _ = try await DockhandService.resolveContainerReleaseNotes(update: update) { _ in
                count += 1
                throw DockhandServiceError.unexpectedStatus(403)
            }
            XCTFail("Permission failure must propagate")
        } catch {}
        XCTAssertEqual(count, 1)
    }

    func testOldServerRejectsContainerNotesBeforeNetworking() async {
        let service = DockhandService(baseURL: URL(string: "https://example.invalid")!, token: "")
        let update = PendingContainerUpdate(containerID: "abc", containerName: "Example", currentImage: "example:latest")
        do {
            _ = try await service.fetchContainerReleaseNotes(update: update, environmentID: 1, serverVersion: "1.0.42")
            XCTFail("Old servers must not fetch notes")
        } catch DockhandServiceError.invalidResponse {
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testUnsupportedServerRejectsChangelogBeforeNetworking() async {
        let service = DockhandService(baseURL: URL(string: "https://example.invalid")!, token: "")
        do {
            _ = try await service.fetchDockhandChangelog(environmentID: 1, serverVersion: "1.0.3")
            XCTFail("Unsupported servers must not fetch the changelog")
        } catch DockhandServiceError.invalidResponse {
            // Rejected locally; networking would return a transport error.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testStartupDiscardsCorruptPersistedProfiles() throws {
        try withRestoredDefaults(keys: ["dockhand.serverProfiles", "dockhand.baseURL"]) { defaults in
            let corruptData = Data("not-json".utf8)
            defaults.set(corruptData, forKey: "dockhand.serverProfiles")
            defaults.removeObject(forKey: "dockhand.baseURL")

            _ = PreferencesStore.serverProfiles
            let repairedData = defaults.data(forKey: "dockhand.serverProfiles")
            XCTAssertNotEqual(repairedData, corruptData)
            if let repairedData {
                XCTAssertNoThrow(try JSONDecoder().decode([DockhandServerProfile].self, from: repairedData))
            }
        }
    }

    @MainActor
    func testStartupRepairsMissingSelectedProfile() throws {
        let keys = ["dockhand.serverProfiles", "dockhand.selectedProfileID"]
        try withRestoredDefaults(keys: keys) { defaults in
            let profile = DockhandServerProfile(
                id: "available-profile",
                name: "Example",
                baseURL: "https://example.com"
            )
            defaults.set(try JSONEncoder().encode([profile]), forKey: "dockhand.serverProfiles")
            defaults.set("removed-profile", forKey: "dockhand.selectedProfileID")

            let model = AppModel()

            XCTAssertEqual(model.selectedProfileID, profile.id)
            XCTAssertEqual(defaults.string(forKey: "dockhand.selectedProfileID"), profile.id)
        }
    }

    func testTokenNormalizationRemovesCopiedWhitespace() {
        XCTAssertEqual(DockhandToken.normalized("  dh_example\n"), "dh_example")
        XCTAssertEqual(DockhandToken.normalized("\tdh_example\r\n"), "dh_example")
        XCTAssertEqual(DockhandToken.normalized(nil), "")
    }

    func testServiceNormalizesTokenBeforeBuildingRequests() {
        let service = DockhandService(
            baseURL: URL(string: "https://example.com")!,
            token: "  dh_example\n"
        )

        XCTAssertEqual(service.token, "dh_example")
    }

    func testContainerLogErrorPreservesUnsupportedDriverDetail() {
        let data = Data(
            #"{"error":"Failed to get container logs","details":"configured logging driver does not support reading"}"#.utf8
        )
        let error = DockhandService.containerLogError(statusCode: 500, data: data)

        let message = error.dockhandUserFacingMessage
        XCTAssertTrue(message.localizedCaseInsensitiveContains("logging driver")
            || message.localizedCaseInsensitiveContains("driver de logs"))
        XCTAssertTrue(message.localizedCaseInsensitiveContains("does not support reading"))
    }

    func testContainerLogErrorKeepsAuthenticationStatus() {
        let error = DockhandService.containerLogError(statusCode: 403, data: Data())

        XCTAssertEqual(
            error.dockhandUserFacingMessage,
            String(localized: "Dockhand rejected the token. It may be expired, revoked, or missing the required permissions.")
        )
    }

    func testUpdateCheckJobDecodesProgressAndResult() throws {
        let data = Data(#"{"status":"done","lines":[{"event":"progress","data":{"checked":3,"total":5}}],"result":{"total":5,"updatesFound":2,"results":[]}}"#.utf8)

        let snapshot = try JSONDecoder().decode(ContainerUpdateCheckJobSnapshot.self, from: data)
        XCTAssertEqual(snapshot.status, "done")
        XCTAssertEqual(snapshot.lines.first?.data.checked, 3)
        XCTAssertEqual(snapshot.lines.first?.data.total, 5)
        XCTAssertEqual(snapshot.result?.updatesFound, 2)
    }

    func testBatchUpdateResponseDecodesFailures() throws {
        let data = Data(#"{"success":false,"results":[{"containerId":"abc","containerName":"web","success":false,"error":"Pull failed"}],"summary":{"total":1,"success":0,"failed":1}}"#.utf8)

        let response = try JSONDecoder().decode(ContainerBatchUpdateResponse.self, from: data)
        XCTAssertFalse(response.success)
        XCTAssertEqual(response.summary.failed, 1)
        XCTAssertEqual(response.results.first?.containerID, "abc")
        XCTAssertEqual(response.results.first?.error, "Pull failed")
    }

    func testLiveUpdateCheckWhenIntegrationServerIsConfigured() async throws {
        guard let rawURL = ProcessInfo.processInfo.environment["DOCKHAND_INTEGRATION_URL"],
              let baseURL = URL(string: rawURL) else {
            throw XCTSkip("Set DOCKHAND_INTEGRATION_URL to run the live Dockhand check")
        }
        let environmentID = Int(ProcessInfo.processInfo.environment["DOCKHAND_INTEGRATION_ENV"] ?? "") ?? 1
        let service = DockhandService(baseURL: baseURL, token: "")
        let operation = try await service.startContainerUpdateCheck(environmentID: environmentID)

        if case .completed(let result) = operation {
            XCTAssertGreaterThan(result.total, 0)
            XCTAssertGreaterThanOrEqual(result.updatesFound, 0)
            return
        }

        guard case .job(let jobID) = operation else {
            return XCTFail("Unexpected update check response")
        }

        for _ in 0..<120 {
            let snapshot = try await service.fetchContainerUpdateCheckJob(id: jobID)
            if snapshot.status != "running" {
                XCTAssertEqual(snapshot.status, "done")
                XCTAssertNotNil(snapshot.result)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        XCTFail("Dockhand update check did not finish in time")
    }

    func testLiveLogStreamWhenIntegrationContainerIsConfigured() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let rawURL = environment["DOCKHAND_INTEGRATION_URL"],
              let baseURL = URL(string: rawURL),
              let containerID = environment["DOCKHAND_INTEGRATION_LOG_CONTAINER"],
              !containerID.isEmpty else {
            throw XCTSkip("Set the Dockhand integration URL and log container to run the live stream test")
        }
        let environmentID = Int(environment["DOCKHAND_INTEGRATION_ENV"] ?? "") ?? 1
        let service = DockhandService(baseURL: baseURL, token: "")
        let receivedLog = expectation(description: "Receive a streamed container log")
        receivedLog.assertForOverFulfill = false

        let streamTask = Task {
            try await service.streamContainerLogs(
                containerID: containerID,
                environmentID: environmentID,
                tail: 1
            ) { event in
                if case .log(let text) = event, !text.isEmpty {
                    receivedLog.fulfill()
                }
            }
        }

        await fulfillment(of: [receivedLog], timeout: 10)
        streamTask.cancel()
        _ = await streamTask.result
    }

    func testServerAddressAcceptsHTTPAndHTTPSWithPorts() {
        XCTAssertEqual(
            DockhandServerAddress.normalizedURL(from: " https://example.com:3000/ ")?.absoluteString,
            "https://example.com:3000"
        )
        XCTAssertEqual(
            DockhandServerAddress.normalizedURL(from: "http://192.0.2.10:3230")?.absoluteString,
            "http://192.0.2.10:3230"
        )
    }

    func testServerAddressRejectsUnsupportedOrAmbiguousURLs() {
        XCTAssertNil(DockhandServerAddress.normalizedURL(from: "example.com:3000"))
        XCTAssertNil(DockhandServerAddress.normalizedURL(from: "ftp://example.com"))
        XCTAssertNil(DockhandServerAddress.normalizedURL(from: "https://user@example.com"))
        XCTAssertNil(DockhandServerAddress.normalizedURL(from: "https://example.com?token=secret"))
    }

    func testConnectionErrorIdentifiesHealthFailure() {
        let error = DockhandConnectionStageError(
            stage: .health,
            underlying: URLError(.cannotConnectToHost)
        )

        let message = error.dockhandUserFacingMessage
        XCTAssertTrue(message.localizedCaseInsensitiveContains("Dockhand"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("NSURLErrorDomain"))
        XCTAssertNotEqual(message, URLError(.cannotConnectToHost).dockhandUserFacingMessage)
    }

    func testConnectionErrorIdentifiesEnvironmentFailure() {
        let error = DockhandConnectionStageError(
            stage: .environments,
            underlying: DockhandServiceError.unexpectedStatus(403)
        )

        let message = error.dockhandUserFacingMessage
        let detail = String(localized: "Dockhand rejected the token. It may be expired, revoked, or missing the required permissions.")
        XCTAssertEqual(
            message,
            String(localized: "Dockhand is online, but its environments could not be loaded. \(detail)")
        )
        XCTAssertNotEqual(message, DockhandServiceError.unexpectedStatus(403).dockhandUserFacingMessage)
    }

    func testConnectionErrorIdentifiesSelectedEnvironmentTransportFailure() {
        struct WrappedTransportError: LocalizedError {
            var errorDescription: String? {
                #"Client encountered an error invoking the operation "listStacks": Transport threw an error. underlying error: Error Domain=NSURLErrorDomain Code=-1001"#
            }
        }

        let error = DockhandConnectionStageError(
            stage: .selectedEnvironment,
            underlying: WrappedTransportError()
        )
        let message = error.dockhandUserFacingMessage

        XCTAssertEqual(
            message,
            String(localized: "Dockhand is online, but the selected Docker environment could not be reached. Check the environment or Hawser connection.")
        )
        XCTAssertFalse(message.localizedCaseInsensitiveContains("listStacks"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("NSURLErrorDomain"))
    }

    func testConnectionErrorPreservesSelectedEnvironmentServerError() {
        let error = DockhandConnectionStageError(
            stage: .selectedEnvironment,
            underlying: DockhandServiceError.unexpectedStatus(500)
        )
        let message = error.dockhandUserFacingMessage

        let detail = String(localized: "Dockhand reported a server error. Try again in a moment.")
        XCTAssertEqual(
            message,
            String(localized: "Dockhand is online, but data could not be loaded from the selected environment. \(detail)")
        )
    }

    func testByteFormattingUsesBinaryUnits() {
        // Compare the number only, since the unit symbol is localized ("MB", "Mo").
        XCTAssertEqual(1_048_576.dockhandByteCount.filter(\.isNumber), "1")
        XCTAssertNotEqual(1_000_000.dockhandByteCount.filter(\.isNumber), "1")
    }

    func testComposeValidationAcceptsValidYAML() throws {
        XCTAssertNoThrow(try StackEditorValidator.validateCompose("""
        services:
          wakebot:
            image: dgongut/wakebot:latest
            restart: always
        """))
    }

    func testComposeValidationRejectsBrokenYAML() {
        XCTAssertThrowsError(try StackEditorValidator.validateCompose("""
        services:
          wakebot:
            image: dgongut/wakebot:latest
           restart: always
        """))
    }

    func testEnvValidationRejectsBrokenKey() {
        XCTAssertThrowsError(try StackEditorValidator.validateEnv("""
        GOOD_KEY=value
        BAD-KEY=value
        """))
    }

    func testUserFacingErrorHidesTechnicalTimeoutDetails() {
        let error = NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue)
        let message = error.dockhandUserFacingMessage

        XCTAssertTrue(message.contains("Dockhand"))
        XCTAssertFalse(message.contains("NSURLErrorDomain"))
        XCTAssertFalse(message.contains("-1001"))
    }

    func testUserFacingErrorHandlesWrappedTransportText() {
        struct WrappedTransportError: LocalizedError {
            var errorDescription: String? {
                #"Client encountered an error invoking the operation "getHealth": Transport threw an error. underlying error: Error Domain=NSURLErrorDomain Code=-1001"#
            }
        }

        let message = WrappedTransportError().dockhandUserFacingMessage
        XCTAssertTrue(message.contains("Dockhand"))
        XCTAssertFalse(message.contains("getHealth"))
        XCTAssertFalse(message.contains("NSURLErrorDomain"))
    }

    func testUserFacingErrorExplainsAppTransportSecurityFailure() {
        let error = NSError(
            domain: NSURLErrorDomain,
            code: URLError.appTransportSecurityRequiresSecureConnection.rawValue
        )
        let message = error.dockhandUserFacingMessage

        XCTAssertTrue(message.localizedCaseInsensitiveContains("HTTPS"))
        XCTAssertFalse(message.contains("-1022"))
    }

    func testDockhandSessionWaitsForConnectivity() {
        let configuration = URLSessionConfiguration.dockhandEphemeral

        XCTAssertTrue(configuration.waitsForConnectivity)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 30)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 120)
    }

    func testAppTransportSecurityAllowsHTTPForLiteralIPAddressesAndTailscale() throws {
        let transportSecurity = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        )
        let exceptions = try XCTUnwrap(
            transportSecurity["NSExceptionDomains"] as? [String: [String: Any]]
        )

        XCTAssertEqual(
            Set(exceptions.keys),
            ["0.0.0.0/0", "::/0", "ts.net"]
        )
        XCTAssertTrue(exceptions.values.allSatisfy {
            $0["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true
        })
        XCTAssertEqual(exceptions["ts.net"]?["NSIncludesSubdomains"] as? Bool, true)
        XCTAssertNil(transportSecurity["NSAllowsArbitraryLoads"])
    }

    func testUserFacingErrorMapsAuthenticationStatus() {
        let message = DockhandServiceError.unexpectedStatus(401).dockhandUserFacingMessage

        XCTAssertEqual(
            message,
            String(localized: "Dockhand rejected the token. It may be expired, revoked, or missing the required permissions.")
        )
        XCTAssertFalse(message.contains("401"))
    }

    func testUserFacingErrorDetectsCancellation() {
        XCTAssertTrue(CancellationError().isDockhandCancellation)
        XCTAssertTrue(URLError(.cancelled).isDockhandCancellation)
    }

    func testUserFacingErrorDetectsWrappedCancellationText() {
        struct WrappedCancellationError: LocalizedError {
            var errorDescription: String? {
                #"Client encountered an error invoking the operation "listContainers": Transport threw an error. underlying error: Error Domain=NSURLErrorDomain Code=-999 "cancelled""#
            }
        }

        XCTAssertTrue(WrappedCancellationError().isDockhandCancellation)
    }

    @MainActor
    private func withRestoredDefaults(
        keys: [String],
        operation: (UserDefaults) throws -> Void
    ) rethrows {
        let defaults = UserDefaults.standard
        let previousValues = keys.reduce(into: [String: Any]()) { values, key in
            values[key] = defaults.object(forKey: key)
        }
        defer {
            for key in keys {
                if let value = previousValues[key] {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        try operation(defaults)
    }

    func testPublishedPortURLUsesEnvironmentPublicIP() {
        let environment = makeEnvironment(publicIP: "10.0.0.24")

        XCTAssertEqual(environment.publishedPortURL(port: 8080)?.absoluteString, "http://10.0.0.24:8080")
    }

    func testPublishedPortURLSupportsIPv6AndTLSPorts() {
        let environment = makeEnvironment(publicIP: "[2001:db8::20]")

        XCTAssertEqual(environment.publishedPortURL(port: 8443)?.absoluteString, "https://[2001:db8::20]:8443")
    }

    func testContainerPortAccessUsesPublishedPortAndPublicIP() {
        let environment = makeEnvironment(publicIP: "192.168.1.50")
        let container = Components.Schemas.Container(
            id: "abc",
            name: "web",
            image: "nginx:latest",
            state: "running",
            status: "Up",
            created: 0,
            ports: [
                .init(ip: "0.0.0.0", privatePort: 80, publicPort: 8080, _type: "tcp")
            ],
            networks: .init(),
            labels: .init()
        )

        let accesses = container.publishedPortAccesses(in: environment)

        XCTAssertEqual(accesses.map(\.label), ["8080:80"])
        XCTAssertEqual(accesses.first?.destinationURL?.absoluteString, "http://192.168.1.50:8080")
    }

    func testBatchUpdateFailureDetailsListOnlyFailedContainers() {
        let response = ContainerBatchUpdateResponse(
            success: false,
            results: [
                ContainerBatchUpdateResult(containerID: "a", containerName: "web", success: true, error: nil),
                ContainerBatchUpdateResult(containerID: "b", containerName: "db", success: false, error: "pull failed")
            ],
            summary: ContainerBatchUpdateSummary(total: 2, success: 1, failed: 1)
        )

        XCTAssertEqual(response.failureDetails, "db: pull failed")

        var allSucceeded = response
        allSucceeded.results = [response.results[0]]
        XCTAssertNil(allSucceeded.failureDetails)
    }

    func testStackEnvVariableDecodingKeepsSecretsMasked() {
        let variables = DockhandService.decodeStackEnvVariables([
            "variables": [
                ["key": "PORT", "value": "8080", "isSecret": false],
                ["key": "API_KEY", "value": "***", "isSecret": true],
                ["value": "orphan"]
            ],
            "injectedSecretKeys": []
        ])

        XCTAssertEqual(variables.map(\.key), ["PORT", "API_KEY"])
        XCTAssertEqual(variables.first?.value, "8080")
        XCTAssertEqual(variables.last?.isSecret, true)
        XCTAssertTrue(DockhandService.decodeStackEnvVariables([:]).isEmpty)
    }

    func testBackupConfigDecodingReadsDockhandRows() {
        let configs = DockhandService.decodeBackupConfigs([
            [
                "id": 3, "type": "stack", "targetName": "immich", "environmentId": 1, "destinationId": 2,
                "enabled": false, "stopBeforeBackup": true, "schedule": "0 3 * * *",
                "lastBackupAt": "2026-10-18T03:00:12.345Z", "lastBackupStatus": "success"
            ],
            ["id": 4, "targetName": "web", "destinationId": 2, "schedule": ""],
            ["id": 5, "targetName": "missing-destination"]
        ])

        XCTAssertEqual(configs.map(\.id), [3, 4])
        XCTAssertEqual(configs.first?.type, "stack")
        XCTAssertEqual(configs.first?.enabled, false)
        XCTAssertEqual(configs.first?.stopBeforeBackup, true)
        XCTAssertEqual(configs.last?.type, "container")
        XCTAssertNil(configs.last?.schedule)
        XCTAssertEqual(DockhandService.decodeBackupDestinations([["id": 2, "name": "NAS", "repository": "/backups"], ["name": "x"]]).map(\.name), ["NAS"])
    }

    func testBackupRunJobDecodingSeparatesProgressFromResult() {
        let job = DockhandService.decodeBackupRunJob([
            "status": "error",
            "lines": [
                ["event": "progress", "data": ["status": "running", "message": "Snapshotting volumes"]],
                ["event": "progress", "data": ["status": "running", "message": " "]],
                ["event": "result", "data": ["status": "error", "error": "repository locked"]]
            ],
            "result": NSNull()
        ])

        XCTAssertEqual(job.messages, ["Snapshotting volumes"])
        XCTAssertEqual(job.resultStatus, "error")
        XCTAssertEqual(job.resultDetail, "repository locked")
        XCTAssertEqual(BackupRunState(rawStatus: "warning"), .warning)
        XCTAssertEqual(BackupRunState(rawStatus: "failed"), .failed)
        XCTAssertEqual(BackupRunState(rawStatus: nil), .never)
    }

    /// Payloads captured from Dockhand with FEAT_BACKUPS_ENABLED=true.
    func testBackupDecodingMatchesCapturedDockhandResponses() throws {
        let configs = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(#"[{"id":1,"type":"container","targetName":"mosquitto","environmentId":1,"destinationId":1,"enabled":true,"allVolumes":true,"selectedVolumes":null,"stopBeforeBackup":false,"schedule":null,"retention":null,"options":null,"tags":"[\"dockhand-ios-test\"]","lastBackupAt":"2026-10-18T16:00:27.892Z","lastBackupStatus":"success","createdAt":"2026-10-18 16:00:15","updatedAt":"2026-10-18T16:00:27.892Z"}]"#.utf8)) as? [[String: Any]])
        let decoded = DockhandService.decodeBackupConfigs(configs)
        XCTAssertEqual(decoded.first?.targetName, "mosquitto")
        XCTAssertNil(decoded.first?.schedule)
        XCTAssertEqual(BackupRunState(rawStatus: decoded.first?.lastBackupStatus), .success)

        let job = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(#"{"id": "752834c1-6ff7-4d93-bc06-7a9e57c91199", "status": "done", "lines": [{"event": "progress", "data": {"status": "metadata", "message": "Collecting metadata..."}}, {"event": "progress", "data": {"status": "backing-up", "message": "Backing up 3 volumes:"}}, {"event": "progress", "data": {"status": "backing-up", "message": "  \u2022 [BIND] /data/docker/zigbee/mosquitto \u2192 /mosquitto"}}, {"event": "result", "data": {"status": "success", "executionId": 13047, "snapshotId": "447cf73b1e65d657a1801af9dfdda4e835b7f47ec0873496fa4bb6e793895718", "summary": {"snapshotId": "447cf73b1e65d657a1801af9dfdda4e835b7f47ec0873496fa4bb6e793895718", "filesNew": 2, "filesChanged": 0, "filesUnmodified": 0, "dataAdded": 20988, "totalBytesProcessed": 16732, "totalFilesProcessed": 2}, "retention": "none"}}], "result": {"status": "success", "executionId": 13047, "snapshotId": "447cf73b"}}"#.utf8)) as? [String: Any])
        let snapshot = DockhandService.decodeBackupRunJob(job)
        XCTAssertEqual(snapshot.status, "done")
        XCTAssertEqual(snapshot.messages.first, "Collecting metadata...")
        XCTAssertEqual(snapshot.resultStatus, "success")
    }

    func testBackupDetailDecodingReadsExecutionsSnapshotsAndRetention() throws {
        let executions = DockhandService.decodeBackupExecutions([
            "executions": [
                ["id": 13049, "triggeredBy": "manual", "startedAt": "2026-10-18T16:06:10.833Z", "duration": 2897,
                 "status": "success", "errorMessage": NSNull(),
                 "details": ["snapshotId": "009d03d080f01a01", "dataAdded": 11637]],
                ["id": 13048, "triggeredBy": "manual", "triggeredAt": "2026-10-18T16:00:41.882Z", "duration": 2881,
                 "status": "failed", "errorMessage": "Backup cancelled", "details": [:]]
            ],
            "total": 2
        ])
        XCTAssertEqual(executions.map(\.id), [13049, 13048])
        XCTAssertEqual(executions.first?.snapshotShortID, "009d03d0")
        XCTAssertEqual(executions.first?.dataAdded, 11637)
        XCTAssertNil(executions.first?.errorMessage)
        XCTAssertEqual(executions.last?.startedAt, "2026-10-18T16:00:41.882Z")
        XCTAssertEqual(executions.last?.errorMessage, "Backup cancelled")

        let snapshots = DockhandService.decodeBackupSnapshots([
            ["id": "447cf73b1e65", "shortId": "447cf73b", "time": "2026-10-18T16:00:25.85Z"],
            ["id": "009d03d080f0", "shortId": "009d03d0", "time": "2026-10-18T16:06:11.68Z"]
        ])
        XCTAssertEqual(snapshots.map(\.shortID), ["009d03d0", "447cf73b"])

        let config = try XCTUnwrap(DockhandService.decodeBackupConfigs([[
            "id": 1, "targetName": "app", "destinationId": 1, "allVolumes": false,
            "selectedVolumes": #"["data","config"]"#,
            "retention": #"{"keepDaily":7,"keepLast":3,"keepWeekly":0}"#,
            "tags": #"["dockhand-ios-test"]"#
        ]]).first)
        XCTAssertEqual(config.selectedVolumes, ["data", "config"])
        XCTAssertEqual(config.retention, [BackupRetentionRule(key: "keepLast", value: 3), BackupRetentionRule(key: "keepDaily", value: 7)])
        XCTAssertEqual(config.tags, ["dockhand-ios-test"])
    }

    func testActionablePendingUpdatesSkipOrphansAndTagSuggestions() {
        let updates = DockhandService.decodePendingContainerUpdates([
            "pendingUpdates": [
                ["containerId": "live", "containerName": "web", "hasImageUpdate": true],
                ["containerId": "recreated-old-id", "containerName": "bot", "hasImageUpdate": true],
                ["containerId": "tag-only", "containerName": "db", "hasImageUpdate": false, "newerVersion": ["tag": "18"]],
                ["containerId": "pinned", "containerName": "cache", "hasImageUpdate": false, "pinnedToDigest": true]
            ]
        ])

        let actionable = PendingContainerUpdate.actionable(
            updates,
            liveContainerIDs: ["live", "tag-only", "pinned", "bot-new-id"]
        )

        XCTAssertEqual(actionable.map(\.containerID), ["live"])
    }

    func testRestartingRuntimeTextKeepsWholePhrase() {
        let elapsed = String(format: String(localized: "%d seconds"), locale: .current, 3)
        let expected = String(
            format: String(localized: "Restarting, exited with code %1$@ %2$@ ago"),
            locale: .current,
            "1",
            elapsed
        )

        let text = "Restarting (1) 3 seconds ago".localizedDockerRuntimeText
        XCTAssertEqual(text, expected)
        XCTAssertTrue(text.contains("1") && text.contains(elapsed))
    }

    func testStartingHealthRuntimeTextIsFullyLocalized() {
        let elapsed = String(format: String(localized: "%d hours"), locale: .current, 2)

        XCTAssertEqual(
            "Up 2 hours (health: starting)".localizedDockerRuntimeText,
            String(localized: "Up ") + elapsed + String(localized: " (health: starting)")
        )
    }

    func testExitedRuntimeTextKeepsWholePhrase() {
        XCTAssertFalse("Exited (0) 7 days ago".localizedDockerRuntimeText.contains("(0)"))
        XCTAssertTrue("Exited (137) 2 hours ago".localizedDockerRuntimeText.contains("137"))
    }

    func testPendingUpdateDecodingKeepsContainerIdentity() {
        let updates = DockhandService.decodePendingContainerUpdates([
            "pendingUpdates": [
                [
                    "containerId": "container-1",
                    "containerName": "web",
                    "currentImage": "nginx:latest",
                    "checkedAt": "2026-07-17T10:00:00Z"
                ]
            ]
        ])

        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.containerID, "container-1")
        XCTAssertEqual(updates.first?.containerName, "web")
        XCTAssertEqual(updates.first?.currentImage, "nginx:latest")
    }

    func testVolumeDecodingKeepsContainerUsage() {
        let volumes = DockhandService.decodeVolumes([
            [
                "name": "app-data",
                "driver": "local",
                "scope": "local",
                "usedBy": [
                    ["containerId": "container-1", "containerName": "web"]
                ]
            ]
        ])

        XCTAssertEqual(volumes.count, 1)
        XCTAssertEqual(volumes.first?.name, "app-data")
        XCTAssertEqual(volumes.first?.usedBy.first?.containerID, "container-1")
        XCTAssertEqual(volumes.first?.usedBy.first?.containerName, "web")
    }

    func testNetworkDecodingKeepsConnectedContainers() {
        let networks = DockhandService.decodeNetworks([
            [
                "id": "network-1",
                "name": "frontend",
                "driver": "bridge",
                "scope": "local",
                "internal": false,
                "ipam": ["config": [["subnet": "172.20.0.0/16"]]],
                "containers": [
                    "container-1": ["name": "web", "ipv4Address": "172.20.0.2"]
                ]
            ]
        ])

        XCTAssertEqual(networks.first?.name, "frontend")
        XCTAssertEqual(networks.first?.subnets, ["172.20.0.0/16"])
        XCTAssertEqual(networks.first?.containers.first?.containerID, "container-1")
        XCTAssertEqual(networks.first?.containers.first?.containerName, "web")
    }

    func testActivityDecodingKeepsContainerAndAction() {
        let activity = DockhandService.decodeContainerActivity([
            "events": [
                [
                    "id": 7,
                    "containerId": "container-1",
                    "containerName": "web",
                    "image": "nginx:latest",
                    "action": "restart",
                    "timestamp": "2026-07-17T10:00:00Z"
                ]
            ],
            "total": 42
        ])

        XCTAssertEqual(activity.total, 42)
        XCTAssertEqual(activity.events.first?.containerID, "container-1")
        XCTAssertEqual(activity.events.first?.action, "restart")
    }

    func testContainerListFilterMatchesHealthAndState() {
        let unhealthy = Components.Schemas.Container(
            id: "abc",
            name: "web",
            image: "nginx:latest",
            state: "running",
            status: "Up",
            created: 0,
            health: "unhealthy",
            ports: [],
            networks: .init(),
            labels: .init()
        )

        XCTAssertTrue(ContainerListFilter.state("running").matches(unhealthy))
        XCTAssertTrue(ContainerListFilter.unhealthy.matches(unhealthy))
        XCTAssertFalse(ContainerListFilter.stopped.matches(unhealthy))
        XCTAssertFalse(ContainerListFilter.state("paused").matches(unhealthy))

        var exited = unhealthy
        exited.state = "exited"
        XCTAssertTrue(ContainerListFilter.stopped.matches(exited))
    }

    func testContainerLogSSEParserDecodesConnectedAndLogEvents() throws {
        var parser = ContainerLogSSEParser()

        XCTAssertNil(try parser.consume(line: "event: connected"))
        XCTAssertNil(try parser.consume(line: "data: {\"containerId\":\"container-1\"}"))
        guard case .connected? = try parser.consume(line: "") else {
            return XCTFail("Expected a connected event")
        }

        XCTAssertNil(try parser.consume(line: "event: log"))
        XCTAssertNil(try parser.consume(line: "data: {\"text\":\"first\\nsecond\\n\"}"))
        guard case .log(let text)? = try parser.consume(line: "") else {
            return XCTFail("Expected a log event")
        }
        XCTAssertEqual(text, "first\nsecond\n")
    }

    func testContainerLogSSEParserHandlesHeartbeatErrorAndEnd() throws {
        var parser = ContainerLogSSEParser()

        XCTAssertNil(try parser.consume(line: ": keepalive"))
        XCTAssertNil(try parser.consume(line: ""))

        XCTAssertNil(try parser.consume(line: "event: error"))
        XCTAssertNil(try parser.consume(line: "data: {\"error\":\"Docker API error: 500\"}"))
        guard case .serverError(let message)? = try parser.consume(line: "") else {
            return XCTFail("Expected a server error event")
        }
        XCTAssertEqual(message, "Docker API error: 500")

        XCTAssertNil(try parser.consume(line: "event: end"))
        XCTAssertNil(try parser.consume(line: "data: {\"reason\":\"stream ended\"}"))
        guard case .ended? = try parser.consume(line: "") else {
            return XCTFail("Expected an end event")
        }
    }

    func testContainerLogSSEDecoderHandlesLinesSplitAcrossNetworkChunks() throws {
        var decoder = ContainerLogSSEDecoder()

        XCTAssertTrue(try decoder.consume(Data("event: log\r\nda".utf8)).isEmpty)
        let events = try decoder.consume(Data("ta: {\"text\":\"live line\\n\"}\r\n\r\n".utf8))

        guard case .log(let text)? = events.first else {
            return XCTFail("Expected a decoded log event")
        }
        XCTAssertEqual(text, "live line\n")
    }

    @MainActor
    func testContainerLogsStoreBatchesAndOrdersLiveFormatting() async throws {
        let store = ContainerLogsStore()

        store.appendLiveLog("2026-08-14T10:00:00Z older")
        store.appendLiveLog("2026-08-14T10:00:01Z latest")

        XCTAssertTrue(store.document.logs.contains("latest"))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(
            String(store.formattedLogs.characters),
            "2026-08-14T10:00:01Z latest\n2026-08-14T10:00:00Z older"
        )
    }

    func testContainerLogFormatterOrdersMixedBatchesByTimestampDescending() {
        let logs = """
        2026-07-17T16:06:24.806084337Z timeout
        continuation for timeout
        2026-07-17T15:56:51.539909159Z cancelled
        2026-07-17T13:52:54.527709448Z older
        2026-07-17T17:43:17.961867978Z newest
        2026-07-17T17:43:17.750902313Z second newest
        """

        XCTAssertEqual(
            ContainerLogFormatter.orderedLatestFirst(from: logs),
            """
            2026-07-17T17:43:17.961867978Z newest
            2026-07-17T17:43:17.750902313Z second newest
            2026-07-17T16:06:24.806084337Z timeout
            continuation for timeout
            2026-07-17T15:56:51.539909159Z cancelled
            2026-07-17T13:52:54.527709448Z older
            """
        )
    }

    @MainActor
    func testContainerLogsStorePausesCleanlyWhenAppLeavesForeground() {
        let store = ContainerLogsStore()
        store.isLoading = true
        store.error = "A stale stream error"
        store.streamStatus = "Connecting"

        store.pauseForBackground()

        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.streamStatus, String(localized: "Paused"))
    }

    private func makeEnvironment(publicIP: String?) -> Components.Schemas.Environment {
        Components.Schemas.Environment(
            id: 1,
            name: "Lab",
            port: 2375,
            _protocol: "tcp",
            icon: "server",
            collectActivity: false,
            collectMetrics: false,
            highlightChanges: false,
            labels: [],
            connectionType: "socket",
            socketPath: "/var/run/docker.sock",
            publicIp: publicIP,
            createdAt: "2026-07-05T00:00:00Z"
        )
    }
}

private final class DeploymentRecoveryProtocol: URLProtocol, @unchecked Sendable {
    static let counts = Mutex((posts: 0, polls: 0))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let payload: String
        var status = 200
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/git/stacks"):
            payload = #"[{"id":7,"stackName":"demo","environmentId":1}]"#
        case ("POST", "/api/git/stacks/7/deploy"), ("POST", "/api/stacks/demo/deploy"):
            Self.counts.withLock { $0.posts += 1 }
            XCTAssertEqual(url.path.contains("/git/"), url.host == "git.test")
            switch url.host {
            case "empty.test": payload = #"{"success":true}"#
            case "git.test": payload = #"{"success":false,"error":"Deploy failed","output":"Building\nBuild failed"}"#
            case "conflict.test": payload = #"{"success":true,"error":"Deploy failed","output":"Building\nBuild failed"}"#
            default: payload = #"{"jobId":"existing"}"#
            }
        case ("GET", "/api/jobs/existing"):
            let poll = Self.counts.withLock { $0.polls += 1; return $0.polls }
            switch url.host {
            case "offline.test",
                 "recover.test" where poll == 1:
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            case "recover.test" where poll == 2:
                status = 503
                payload = #"{"error":"Unavailable"}"#
            case "denied.test":
                status = 403
                payload = #"{"error":"Forbidden"}"#
            case "missing.test":
                payload = #"{"status":"error","lines":[{"event":"progress","data":{"status":"Image unavailable"}}]}"#
            case "ordered.test":
                payload = #"{"status":"done","lines":[{"data":{"line":"Preparing\nA  \r\nA\nC"}}],"result":{"success":true,"output":"A\nB\nA\nC\nDone"}}"#
            default:
                payload = #"{"status":"done","lines":[],"result":{"status":"complete","output":"Started"}}"#
            }
        case ("GET", "/api/stacks"): payload = "[]"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ComposeProgressProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var polls = 0
        var secondPoll = XCTestExpectation(description: "First snapshot consumed")
        var failed: Bool?
    }
    private static let state = Mutex(State())

    static func prepare() -> XCTestExpectation {
        state.withLock {
            $0 = State()
            return $0.secondPoll
        }
    }

    static func finish(failed: Bool) {
        state.withLock { $0.failed = failed }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let payload: String
        switch (request.httpMethod, request.url?.path) {
        case ("POST", "/api/stacks/demo/deploy"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            payload = #"{"jobId":"demo-job"}"#
        case ("GET", "/api/jobs/demo-job"):
            let failed = Self.state.withLock {
                $0.polls += 1
                if $0.polls == 2 { $0.secondPoll.fulfill() }
                return $0.failed
            }
            let first = #"{"event":"progress","data":{"line":"\u001b[32mapp Creating\u001b[0m\r\napp Creating"}}"#
            let next = #"{"event":"progress","data":{"line":"app Created"}}"#
            switch failed {
            case nil:
                payload = #"{"status":"running","lines":[\#(first)]}"#
            case true:
                payload = #"{"status":"error","lines":[\#(first),\#(next)],"result":{"success":false,"error":"Start failed","output":"app Failed"}}"#
            case false:
                payload = #"{"status":"done","lines":[\#(first),\#(next)],"result":{"success":true,"output":"app Creating\napp Creating\napp Created\napp Started"}}"#
            }
        case ("GET", "/api/stacks"): payload = "[]"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class GitDeploymentURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let status: Int
        let payload: String
        if request.url?.host == "forbidden.test" {
            status = 403
            payload = #"{"error":"Permission denied"}"#
        } else {
            status = 200
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/git/stacks"):
                payload = #"[{"id":10,"stackName":"beszel","environmentId":1},{"id":20,"stackName":"beszel","environmentId":2}]"#
            case ("POST", "/api/stacks/local-stack/deploy"):
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        guard count > 0 else { break }
                        body.append(contentsOf: buffer.prefix(count))
                    }
                }
                let options = (try? JSONSerialization.jsonObject(with: body)) as? [String: Bool]
                let env = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "env" })?.value
                guard options?.count == 3, options?["pull"] != nil, options?["build"] == true, options?["forceRecreate"] == true, env == "2" else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                if request.url?.host?.hasPrefix("creation-") == true {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
                    payload = #"{"jobId":"creation-job"}"#
                } else {
                    payload = #"{"success":true,"output":"Compose redeployed"}"#
                }
            case ("GET", "/api/jobs/creation-job"):
                if request.url?.host == "creation-failure.test" {
                    payload = #"{"status":"error","lines":[{"event":"progress","data":{"status":"Pulling images","line":"app Pulling"}}],"result":{"success":false,"error":"Image pull failed"}}"#
                } else {
                    payload = #"{"status":"done","lines":[{"event":"progress","data":{"status":"Pulling images","line":"app Pulling"}}],"result":{"success":true,"output":"app Pulling\napp Created\napp Started"}}"#
                }
            case ("POST", "/api/git/stacks/20/deploy"):
                payload = #"{"jobId":"git-job"}"#
            case ("GET", "/api/jobs/git-job"):
                payload = #"{"status":"done","lines":[{"event":"progress","data":{"type":"line","line":"Recreating beszel"}}],"result":{"success":true,"output":"Recreated beszel"}}"#
            default:
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ListSearchTests: XCTestCase {
    func testEmptyQueryMatchesEverything() {
        XCTAssertTrue("".isSearchMatch(in: ["nginx"]))
        XCTAssertTrue("   ".isSearchMatch(in: []))
    }

    func testMatchesAnyFieldIgnoringCaseAndDiacritics() {
        XCTAssertTrue("NGINX".isSearchMatch(in: ["web", "nginx:latest"]))
        XCTAssertTrue(" proxy ".isSearchMatch(in: ["reverse-proxy"]))
        XCTAssertTrue("cafe".isSearchMatch(in: ["Café"]))
        XCTAssertFalse("redis".isSearchMatch(in: ["postgres", "nginx"]))
    }
}


private final class StackCreationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url!.host!
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        if host == "dockhand.test" {
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/prefix/api/stacks")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "env", value: "7")])
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Token"), "proxy-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(json?["name"] as? String, "new-stack")
            XCTAssertEqual(json?["compose"] as? String, "services:\n  app:\n    image: nginx\n")
            XCTAssertEqual(json?["rawEnvContent"] as? String, "# comment\nPORT=8080\n")
            XCTAssertEqual(json?["start"] as? Bool, false)
        }
        let payload: String
        switch host {
        case "forbidden.test": payload = #"{"error":"Permission denied"}"#
        case "unconfirmed.test": payload = "{}"
        case "failure.test": payload = #"{"success":false,"error":"Cannot create stack"}"#
        default: payload = #"{"success":true,"started":false}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: host == "forbidden.test" ? 403 : 200,
                              httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}


private actor BatchProgressRecorder {
    var events: [ContainerBatchUpdateProgress] = []
    func append(_ event: ContainerBatchUpdateProgress) { events.append(event) }
}

final class ContainerBatchProgressTests: XCTestCase {
    func testJobReportsActualStagesAndPartialFailuresWithProfileHeaders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BatchProgressURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://progress.test/prefix")!, token: "token",
                                      customHeaders: [.init(name: "X-Proxy-Key", value: "proxy")], session: session)
        let recorder = BatchProgressRecorder()
        let result = try await service.updateContainersWithProgress(ids: ["web", "db"], environmentID: 7) {
            await recorder.append($0)
        }
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.summary.success, 1)
        XCTAssertEqual(result.summary.failed, 1)
        XCTAssertEqual(result.failureDetails, "database: pull failed")
        let events = await recorder.events
        XCTAssertEqual(events.compactMap(\.step), ["pulling", "creating", "done", "failed"])
        XCTAssertEqual(events.first(where: { $0.step == "pulling" })?.containerName, "website")
    }

    func testUnsupportedEndpointFallsBackWithoutInventingPerContainerProgress() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BatchProgressURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://legacy.test/prefix")!, token: "token",
                                      customHeaders: [.init(name: "X-Proxy-Key", value: "proxy")], session: session)
        let recorder = BatchProgressRecorder()
        let result = try await service.updateContainersWithProgress(ids: ["web", "db"], environmentID: 7) {
            await recorder.append($0)
        }
        XCTAssertTrue(result.success)
        let events = await recorder.events
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.type, "start")
        XCTAssertNil(events.first?.step)
    }

    func testPermissionPollingAndIncompleteResultErrorsNeverRepeatMutation() async {
        for host in ["forbidden.test", "poll-failure.test", "incomplete.test", "job-error.test"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [BatchProgressURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let service = DockhandService(baseURL: URL(string: "https://" + host + "/prefix")!, token: "token",
                                          customHeaders: [.init(name: "X-Proxy-Key", value: "proxy")], session: session)
            do {
                _ = try await service.updateContainersWithProgress(ids: ["web", "db"], environmentID: 7) { _ in }
                XCTFail("An unconfirmed operation must not be reported as successful")
            } catch {
                if host == "job-error.test" {
                    guard case DockhandServiceError.message(let message) = error else {
                        return XCTFail("Job failures must preserve the server error")
                    }
                    XCTAssertEqual(message, "Scanner unavailable")
                }
            }
        }
    }

    func testScopeCancellationCanStopFallbackBeforeItsMutation() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BatchProgressURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://cancelled.test/prefix")!, token: "token",
                                      customHeaders: [.init(name: "X-Proxy-Key", value: "proxy")], session: session)
        do {
            _ = try await service.updateContainersWithProgress(ids: ["web", "db"], environmentID: 7) { _ in
                throw CancellationError()
            }
            XCTFail("A changed scope must stop the fallback request")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}

private final class BatchProgressURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Proxy-Key"), "proxy")
        let host = request.url!.host!
        let path = request.url!.path
        var status = 200
        let payload: String
        if request.httpMethod == "POST" {
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "env", value: "7")])
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    guard n > 0 else { break }
                    body.append(contentsOf: buffer.prefix(n))
                }
            }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: [String]]
            XCTAssertEqual(json?["containerIds"], ["web", "db"])
        }
        switch path {
        case "/prefix/api/containers/batch-update-stream":
            if ["legacy.test", "cancelled.test"].contains(host) {
                status = 404
                payload = #"{"error":"Not found"}"#
            } else if host == "forbidden.test" {
                status = 403
                payload = #"{"error":"Permission denied"}"#
            } else { payload = #"{"jobId":"batch-job"}"# }
        case "/prefix/api/containers/batch-update":
            XCTAssertEqual(host, "legacy.test", "Never repeat an update after polling fails or scope cancellation")
            payload = #"{"success":true,"results":[{"containerId":"web","containerName":"website","success":true},{"containerId":"db","containerName":"database","success":true}],"summary":{"total":2,"success":2,"failed":0}}"#
        case "/prefix/api/jobs/batch-job":
            if host == "poll-failure.test" {
                status = 500; payload = #"{"error":"Job unavailable"}"#
            } else if host == "job-error.test" {
                payload = #"{"status":"error","lines":[],"result":{"success":false,"error":"Scanner unavailable"}}"#
            } else if host == "incomplete.test" {
                payload = #"{"status":"done","lines":[],"result":{"type":"complete","summary":{"total":2,"success":2,"failed":0}}}"#
            } else {
                payload = #"{"status":"done","lines":[{"data":{"type":"progress","containerId":"web","containerName":"website","step":"pulling"}},{"data":{"type":"progress","containerId":"web","step":"creating"}},{"data":{"type":"progress","containerId":"web","containerName":"website","step":"done"}},{"data":{"type":"progress","containerId":"db","containerName":"database","step":"failed","error":"pull failed"}}],"result":{"type":"complete","summary":{"total":2,"success":1,"failed":1,"blocked":0,"skipped":0}}}"#
            }
        default:
            XCTFail("Unexpected route: \(path)")
            status = 500; payload = "{}"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                             httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}


private final class ServerSwitchURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let old = request.url?.host == "home.test"
        DispatchQueue.global().asyncAfter(deadline: .now() + (old ? 0.2 : 0)) { [self] in
            let status: Int
            let payload: String
            switch request.url!.path {
            case "/api/dashboard/stats":
                status = 200
                payload = #"{"id":1,"name":"\#(request.url?.host ?? "")"}"#
            case "/api/stacks":
                status = 200
                let name = old ? "home" : "work"
                payload = "[{\"name\":\"\(name)\",\"containers\":[],\"containerDetails\":[],\"status\":\"running\"}]"
            case "/api/containers", "/api/images":
                status = old ? 500 : 200
                payload = old ? #"{"error":"Old server response must be ignored"}"# : "[]"
            default:
                status = 200; payload = "[]"
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                                 httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}


private final class DashboardGateProtocol: URLProtocol, @unchecked Sendable {
    private struct Gate {
        var started = XCTestExpectation(description: "Delayed dashboard request")
        var request: DashboardGateProtocol?
    }
    private static let gate = Mutex(Gate())

    static func prepare() -> XCTestExpectation {
        gate.withLock {
            $0 = Gate()
            return $0.started
        }
    }

    static func release() {
        let request = gate.withLock { state in
            defer { state.request = nil }
            return state.request
        }
        request?.respond(#"{"id":1,"name":"stale"}"#)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch request.url?.path {
        case "/api/dashboard/stats" where request.url?.host == "delayed.test":
            let started = Self.gate.withLock {
                $0.request = self
                return $0.started
            }
            started.fulfill()
        case "/api/dashboard/stats": respond(#"{"id":1,"name":"current"}"#)
        case "/api/health": respond(#"{"status":"ok","timestamp":"now"}"#)
        case "/api/environments":
            respond(#"[{"id":1,"name":"Lab","port":2375,"protocol":"tcp","icon":"server","collectActivity":true,"collectMetrics":true,"highlightChanges":false,"connectionType":"socket","socketPath":"","createdAt":"now"}]"#)
        default: respond("{}")
        }
    }

    private func respond(_ payload: String) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
