import Foundation
import Observation

@MainActor
@Observable
final class ServerSyncStore {
    private(set) var enabled = UserDefaults.standard.bool(forKey: "dockhand.sync.enabled")
    private(set) var pendingCredentials = Set(UserDefaults.standard.stringArray(forKey: "dockhand.sync.pending") ?? [])
    var error: String?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let cloud = NSUbiquitousKeyValueStore.default
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?
    @ObservationIgnored private var records: [String: ServerSyncRecord] = [:]
    @ObservationIgnored private var dirty = Set(UserDefaults.standard.stringArray(forKey: "dockhand.sync.dirty") ?? [])
    @ObservationIgnored private var dirtyDates: [String: Date] = {
        guard let data = UserDefaults.standard.data(forKey: "dockhand.sync.dirtyDates") else { return [:] }
        return (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
    }()
    @ObservationIgnored private var pendingDeletions: [String: ServerSyncRecord] = {
        guard let data = UserDefaults.standard.data(forKey: "dockhand.sync.pendingDeletions") else { return [:] }
        return (try? JSONDecoder().decode([String: ServerSyncRecord].self, from: data)) ?? [:]
    }()
    @ObservationIgnored private var supersededCredentials: [String: Date] = {
        guard let data = UserDefaults.standard.data(forKey: "dockhand.sync.supersededCredentials") else { return [:] }
        return (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
    }()
    @ObservationIgnored private var credentialRetryTask: Task<Void, Never>?
    @ObservationIgnored private var credentialRetryAttempt = 0
    @ObservationIgnored private var owner: Data?
    private static let prefix = "server.v1."
    /// Keychain and key-value changes reach other devices independently, so a replaced
    /// credential item stays readable long enough for every device to merge the newer record.
    private static let supersededCredentialGracePeriod: TimeInterval = 24 * 60 * 60
    private static let maxCredentialRetryAttempts = 8

    init() {
        owner = UserDefaults.standard.data(forKey: "dockhand.sync.owner")
        if let data = UserDefaults.standard.data(forKey: "dockhand.sync.records") {
            records = (try? JSONDecoder().decode([String: ServerSyncRecord].self, from: data)) ?? [:]
        }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud, queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            Task { @MainActor [weak self] in
                guard let self, self.enabled else { return }
                if reason == NSUbiquitousKeyValueStoreQuotaViolationChange {
                    self.error = String(localized: "iCloud storage limit reached. Your servers remain saved locally.")
                } else {
                    self.credentialRetryAttempt = 0
                    self.refresh()
                }
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func isPending(_ id: String) -> Bool {
        // Another window may have received a new endpoint since our last refresh.
        pendingCredentials.contains(id) || (UserDefaults.standard.stringArray(forKey: "dockhand.sync.pending") ?? []).contains(id)
    }

    func profilesToPublishOnEnable() -> [(offset: Int, element: DockhandServerProfile)] {
        PreferencesStore.serverProfiles.enumerated().filter { _, profile in
            !isPending(profile.id) && (records[profile.id] == nil || dirty.contains(profile.id))
        }
    }

    func enable() throws {
        reloadParticipationIfNeeded()
        guard let identity = FileManager.default.ubiquityIdentityToken else {
            throw CocoaError(.ubiquitousFileUnavailable)
        }
        let newOwner = try NSKeyedArchiver.archivedData(withRootObject: identity, requiringSecureCoding: false)
        // A different account starts a new journal; never upload the previous account's journal.
        if !sameAccount(identity) {
            records = [:]
            pendingDeletions = [:]
            supersededCredentials = [:]
        }
        owner = newOwner
        UserDefaults.standard.set(newOwner, forKey: "dockhand.sync.owner")
        cloud.synchronize()
        mergeRemote()
        flushPendingDeletions()
        for (position, profile) in profilesToPublishOnEnable() {
            try publish(profile, position: position)
        }
        enabled = true
        UserDefaults.standard.set(true, forKey: "dockhand.sync.enabled")
        error = nil
        refresh()
    }

    func disable(removeLocal: Bool) {
        reloadParticipationIfNeeded()
        credentialRetryTask?.cancel()
        credentialRetryTask = nil
        credentialRetryAttempt = 0
        enabled = false
        UserDefaults.standard.set(false, forKey: "dockhand.sync.enabled")
        if removeLocal {
            for profile in PreferencesStore.serverProfiles {
                KeychainStore.deleteCredentials(profileID: profile.id)
                PreferencesStore.removeSelectedEnvironmentID(for: profile.id)
                PreferencesStore.removeCachedDashboardSnapshots(for: profile.id)
            }
            records = [:]
            dirty = []
            dirtyDates = [:]
            pendingDeletions = [:]
            supersededCredentials = [:]
            PreferencesStore.serverProfiles = []
            PreferencesStore.selectedProfileID = nil
        }
        if removeLocal { pendingCredentials = [] }
        persist()
        error = nil
        onChange?()
    }

    func save(_ profile: DockhandServerProfile, position: Int) {
        reloadParticipationIfNeeded()
        pendingCredentials.remove(profile.id)
        dirty.insert(profile.id)
        dirtyDates[profile.id] = max(Date(), (records[profile.id]?.modified ?? .distantPast).addingTimeInterval(0.001))
        persist()
        guard enabled else { return }
        guard let identity = FileManager.default.ubiquityIdentityToken, sameAccount(identity) else { refresh(); return }
        do { try publish(profile, position: position) }
        catch { self.error = String(localized: "Could not sync credentials. Your changes remain saved locally.") }
    }

    func reorder(_ profiles: [DockhandServerProfile]) {
        reloadParticipationIfNeeded()
        if enabled {
            guard let identity = FileManager.default.ubiquityIdentityToken, sameAccount(identity) else { refresh(); return }
        }
        for (position, profile) in profiles.enumerated() {
            guard var record = records[profile.id], !record.deleted else { continue }
            record.position = position
            record.orderModified = max(Date(), record.orderModified.addingTimeInterval(0.001))
            record.orderMutation = UUID().uuidString
            records[profile.id] = record
            if enabled { write(record) }
        }
        persist()
    }

    func delete(_ profile: DockhandServerProfile) {
        reloadParticipationIfNeeded()
        pendingCredentials.remove(profile.id)
        dirty.remove(profile.id)
        dirtyDates.removeValue(forKey: profile.id)
        var record = records[profile.id] ?? ServerSyncRecord(profile: profile, modified: .distantPast, mutation: "", credentialID: "", position: 0, deleted: false)
        record.deleted = true
        stamp(&record)
        records[profile.id] = record
        pendingDeletions[profile.id] = record
        persist()
        guard enabled else { return }
        guard let identity = FileManager.default.ubiquityIdentityToken, sameAccount(identity) else { refresh(); return }
        cloud.synchronize()
        mergeRemote()
        flushPendingDeletions()
    }

    func foregroundRefresh() {
        credentialRetryAttempt = 0
        if enabled { cloud.synchronize() }
        refresh()
    }

    static func canReuseCredentials(for profile: DockhandServerProfile, local: DockhandServerProfile?, pending: Set<String>) -> Bool {
        // After the first refresh the new URL is already persisted. Keep waiting across retries.
        local?.id == profile.id && local?.baseURL == profile.baseURL && !pending.contains(profile.id)
    }

    static func resolveCredentials(
        for profile: DockhandServerProfile, local: DockhandServerProfile?,
        pending: Set<String>, incoming: SyncedServerCredentials?
    ) throws -> Bool {
        guard let incoming else {
            guard canReuseCredentials(for: profile, local: local, pending: pending) else { return false }
            return try KeychainStore.storedCredentials(profileID: profile.id) != nil
        }
        let stored = try KeychainStore.storedCredentials(profileID: profile.id)
        if stored?.token != incoming.token || stored?.headers != incoming.headers {
            try KeychainStore.installSyncedCredentials(incoming, profileID: profile.id)
        }
        return true
    }

    func refresh() {
        let participationChanged = reloadParticipationIfNeeded()
        guard enabled else {
            if participationChanged { onChange?() }
            return
        }
        guard let identity = FileManager.default.ubiquityIdentityToken, sameAccount(identity) else {
            disable(removeLocal: false)
            error = String(localized: "Your iCloud account changed. Sync has been turned off; your local servers were kept.")
            return
        }
        mergeRemote()
        flushPendingDeletions()
        purgeSupersededCredentials()
        for (position, profile) in PreferencesStore.serverProfiles.enumerated() where dirty.contains(profile.id) {
            do { try publish(profile, position: position) }
            catch { self.error = String(localized: "Could not sync credentials. Your changes remain saved locally.") }
        }
        let localProfiles = PreferencesStore.serverProfiles
        var profiles: [DockhandServerProfile] = []
        // An account change can leave local profiles without any remote record.
        // Keep those endpoints quarantined until credentials are explicitly replaced.
        var pending = pendingCredentials.intersection(localProfiles.map(\.id))
        for record in records.values.sorted(by: {
            $0.position == $1.position ? $0.profile.id < $1.profile.id : $0.position < $1.position
        }) {
            let id = record.profile.id
            if dirty.contains(id) { continue }
            if record.deleted {
                pending.remove(id)
                // A newer edit from another device may still revive this profile, so its synced
                // credential items are only removed once the tombstone has stood for the grace period.
                if record.modified < Date().addingTimeInterval(-Self.supersededCredentialGracePeriod) {
                    SyncedServerCredentials.deleteAll(profileID: id)
                }
                KeychainStore.deleteCredentials(profileID: id)
                PreferencesStore.removeSelectedEnvironmentID(for: id)
                PreferencesStore.removeCachedDashboardSnapshots(for: id)
                continue
            }
            let localProfile = localProfiles.first { $0.id == id }
            if let localProfile, localProfile.baseURL != record.profile.baseURL {
                PreferencesStore.removeCachedDashboardSnapshots(for: id)
                PreferencesStore.removeSelectedEnvironmentID(for: id)
            }
            profiles.append(record.profile)
            do {
                let incoming = try SyncedServerCredentials.read(record.credentialID)
                if try Self.resolveCredentials(for: record.profile, local: localProfile,
                                               pending: pendingCredentials, incoming: incoming) {
                    pending.remove(id)
                } else {
                    pending.insert(id)
                }
            } catch { pending.insert(id) }
        }
        // Never discard a local edit whose secret could not be published.
        let known = Set(profiles.map(\.id))
        profiles += PreferencesStore.serverProfiles.filter { (records[$0.id] == nil || dirty.contains($0.id)) && !known.contains($0.id) }
        pendingCredentials = pending
        persist()
        PreferencesStore.serverProfiles = profiles
        onChange?()
        scheduleCredentialRetryIfNeeded()
    }

    /// Multiple windows can own an AppModel; a device-level opt-out applies to all of them.
    @discardableResult
    private func reloadParticipationIfNeeded() -> Bool {
        let defaults = UserDefaults.standard
        let storedEnabled = defaults.bool(forKey: "dockhand.sync.enabled")
        let storedPending = Set(defaults.stringArray(forKey: "dockhand.sync.pending") ?? [])
        guard storedEnabled != enabled || storedPending != pendingCredentials else { return false }
        enabled = storedEnabled
        if !storedEnabled {
            credentialRetryTask?.cancel()
            credentialRetryTask = nil
            credentialRetryAttempt = 0
        }
        owner = defaults.data(forKey: "dockhand.sync.owner")
        if let data = defaults.data(forKey: "dockhand.sync.records"),
           let stored = try? JSONDecoder().decode([String: ServerSyncRecord].self, from: data) { records = stored }
        dirty = Set(defaults.stringArray(forKey: "dockhand.sync.dirty") ?? [])
        if let data = defaults.data(forKey: "dockhand.sync.dirtyDates"),
           let dates = try? JSONDecoder().decode([String: Date].self, from: data) { dirtyDates = dates }
        pendingCredentials = storedPending
        if let data = defaults.data(forKey: "dockhand.sync.pendingDeletions"),
           let deletions = try? JSONDecoder().decode([String: ServerSyncRecord].self, from: data) {
            pendingDeletions = deletions
        }
        if let data = defaults.data(forKey: "dockhand.sync.supersededCredentials"),
           let superseded = try? JSONDecoder().decode([String: Date].self, from: data) {
            supersededCredentials = superseded
        }
        return true
    }

    private func publish(_ profile: DockhandServerProfile, position: Int) throws {
        guard !isPending(profile.id) else { return }
        let credentials = try KeychainStore.credentialsForSync(profileID: profile.id)
        if let edited = dirtyDates[profile.id], let remote = records[profile.id], remote.modified > edited {
            dirty.remove(profile.id)
            dirtyDates.removeValue(forKey: profile.id)
            persist()
            return
        }
        let previousCredentialID = records[profile.id]?.credentialID
        let credentialID = "\(profile.id).\(UUID().uuidString)"
        try credentials.write(credentialID)
        var record = ServerSyncRecord(profile: profile, modified: .distantPast, mutation: "", credentialID: credentialID, position: position, deleted: false)
        if let previous = records[profile.id] {
            record.position = previous.position
            record.orderModified = previous.orderModified
            record.orderMutation = previous.orderMutation
        } else {
            record.orderModified = Date()
            record.orderMutation = UUID().uuidString
        }
        stamp(&record)
        if let edited = dirtyDates[profile.id] { record.modified = edited }
        dirtyDates.removeValue(forKey: profile.id)
        dirty.remove(profile.id)
        write(record)
        if let previousCredentialID, !previousCredentialID.isEmpty, previousCredentialID != credentialID {
            supersededCredentials[previousCredentialID] = Date()
            persist()
        }
    }

    private func purgeSupersededCredentials() {
        let referenced = Set(records.values.filter { !$0.deleted }.map(\.credentialID))
        let cutoff = Date().addingTimeInterval(-Self.supersededCredentialGracePeriod)
        for (id, replaced) in supersededCredentials where replaced < cutoff {
            if !referenced.contains(id) { SyncedServerCredentials.delete(id) }
            supersededCredentials.removeValue(forKey: id)
        }
        persist()
    }

    private func flushPendingDeletions() {
        for (id, pending) in Array(pendingDeletions) {
            // Keep the tombstone's original stamp so a newer edit from another device still wins.
            let record = records[id].map { ServerSyncRecord.merged(pending, $0) } ?? pending
            records[id] = record
            if record.deleted { write(record) }
            pendingDeletions.removeValue(forKey: id)
        }
        persist()
    }

    private func scheduleCredentialRetryIfNeeded() {
        guard enabled, pendingCredentials.contains(where: { records[$0] != nil }) else {
            credentialRetryTask?.cancel()
            credentialRetryTask = nil
            credentialRetryAttempt = 0
            return
        }
        guard credentialRetryTask == nil, credentialRetryAttempt < Self.maxCredentialRetryAttempts else { return }
        let delay = min(30, 1 << min(credentialRetryAttempt, 5))
        credentialRetryAttempt += 1
        credentialRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.credentialRetryTask = nil
            self.refresh()
        }
    }

    private func sameAccount(_ identity: any NSCoding & NSCopying & NSObjectProtocol) -> Bool {
        guard let owner, let decoder = try? NSKeyedUnarchiver(forReadingFrom: owner) else { return false }
        decoder.requiresSecureCoding = false
        decoder.decodingFailurePolicy = .setErrorAndReturn
        defer { decoder.finishDecoding() }
        guard let previous = decoder.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject else { return false }
        return previous.isEqual(identity)
    }

    private func stamp(_ record: inout ServerSyncRecord) {
        record.modified = max(Date(), (records[record.profile.id]?.modified ?? .distantPast).addingTimeInterval(0.001))
        record.mutation = UUID().uuidString
    }

    private func write(_ record: ServerSyncRecord) {
        records[record.profile.id] = record
        if let data = try? JSONEncoder().encode(record) { cloud.set(data, forKey: Self.prefix + record.profile.id) }
        persist()
    }

    private func mergeRemote() {
        for (key, value) in cloud.dictionaryRepresentation where key.hasPrefix(Self.prefix) {
            guard let data = value as? Data,
                  let remote = try? JSONDecoder().decode(ServerSyncRecord.self, from: data),
                  key == Self.prefix + remote.profile.id else { continue }
            let merged = records[remote.profile.id].map { ServerSyncRecord.merged($0, remote) } ?? remote
            records[remote.profile.id] = merged
            if merged != remote, let data = try? JSONEncoder().encode(merged) {
                cloud.set(data, forKey: key)
            }
        }
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(Array(pendingCredentials), forKey: "dockhand.sync.pending")
        if let data = try? JSONEncoder().encode(dirtyDates) { UserDefaults.standard.set(data, forKey: "dockhand.sync.dirtyDates") }
        UserDefaults.standard.set(Array(dirty), forKey: "dockhand.sync.dirty")
        if let data = try? JSONEncoder().encode(pendingDeletions) {
            UserDefaults.standard.set(data, forKey: "dockhand.sync.pendingDeletions")
        }
        if let data = try? JSONEncoder().encode(supersededCredentials) {
            UserDefaults.standard.set(data, forKey: "dockhand.sync.supersededCredentials")
        }
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: "dockhand.sync.records") }
    }
}
