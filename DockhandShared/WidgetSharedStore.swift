import DockhandAPI
import Foundation
import Security

/// Compiled into both the app and the widget extension. The app is the only
/// writer of servers and credentials; both sides write environment statuses.
enum WidgetShared {
    static let appGroup = "group.garanda.dockhand.mobile"
    static let statusKind = "DockhandEnvironmentStatus"
    static let overviewKind = "DockhandEnvironmentsOverview"
}

struct WidgetTarget: Hashable, Sendable {
    var profileID: String
    var environmentID: Int

    init(profileID: String, environmentID: Int) {
        self.profileID = profileID
        self.environmentID = environmentID
    }

    init?(rawValue: String) {
        guard let separator = rawValue.lastIndex(of: ":"),
              separator != rawValue.startIndex,
              let environmentID = Int(rawValue[rawValue.index(after: separator)...]) else { return nil }
        self.init(profileID: String(rawValue[..<separator]), environmentID: environmentID)
    }

    var rawValue: String { "\(profileID):\(environmentID)" }

    // MARK: Deep link

    static let urlScheme = "dockhand-mobile"
    private static let urlHost = "environment"

    var url: URL? {
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = Self.urlHost
        components.queryItems = [
            URLQueryItem(name: "server", value: profileID),
            URLQueryItem(name: "environment", value: String(environmentID))
        ]
        return components.url
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.urlScheme,
              url.host()?.lowercased() == Self.urlHost,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let profileID = items.first(where: { $0.name == "server" })?.value, !profileID.isEmpty,
              let environmentID = items.first(where: { $0.name == "environment" })?.value.flatMap(Int.init) else {
            return nil
        }
        self.init(profileID: profileID, environmentID: environmentID)
    }
}

struct WidgetEnvironment: Codable, Hashable, Sendable {
    var id: Int
    var name: String
}

struct WidgetServer: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var baseURL: URL
    var environments: [WidgetEnvironment]
}

struct WidgetStatus: Codable, Hashable, Sendable {
    var environmentName: String
    var online: Bool
    var running: Int
    var total: Int
    var unhealthy: Int
    var pendingUpdates: Int
    var stacksRunning: Int
    var stacksTotal: Int
    var cpuPercent: Double
    var memoryPercent: Double
    var updatedAt: Date

    /// Compares everything except the timestamp and the resource usage, which
    /// changes with every sample.
    func hasSameState(as other: WidgetStatus) -> Bool {
        var copy = other
        copy.cpuPercent = cpuPercent
        copy.memoryPercent = memoryPercent
        copy.updatedAt = updatedAt
        return self == copy
    }
}

/// Non-secret widget data in the App Group container.
struct WidgetSharedStore {
    private static let serversKey = "widget.servers"
    private static let selectionKey = "widget.selection"
    private static let statusPrefix = "widget.status."

    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    init?() {
        guard let defaults = UserDefaults(suiteName: WidgetShared.appGroup) else { return nil }
        self.defaults = defaults
    }

    var servers: [WidgetServer] {
        get { decode([WidgetServer].self, key: Self.serversKey) ?? [] }
        nonmutating set { encode(newValue, key: Self.serversKey) }
    }

    /// The environment selected in the app, used by widgets that were not configured.
    var selection: WidgetTarget? {
        get { defaults.string(forKey: Self.selectionKey).flatMap(WidgetTarget.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Self.selectionKey) }
    }

    func server(_ profileID: String) -> WidgetServer? {
        servers.first { $0.id == profileID }
    }

    func status(for target: WidgetTarget) -> WidgetStatus? {
        decode(WidgetStatus.self, key: Self.statusPrefix + target.rawValue)
    }

    /// One key per environment, so the app and the extension never overwrite
    /// each other's environments. An older response never replaces a newer one.
    func saveStatus(_ status: WidgetStatus, for target: WidgetTarget) {
        if let existing = self.status(for: target), existing.updatedAt > status.updatedAt { return }
        encode(status, key: Self.statusPrefix + target.rawValue)
    }

    func statuses(profileID: String) -> [Int: WidgetStatus] {
        statusTargets.filter { $0.profileID == profileID }.reduce(into: [:]) { $0[$1.environmentID] = status(for: $1) }
    }

    func removeStatuses(where shouldRemove: (WidgetTarget) -> Bool) {
        for target in statusTargets where shouldRemove(target) {
            defaults.removeObject(forKey: Self.statusPrefix + target.rawValue)
        }
    }

    private var statusTargets: [WidgetTarget] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(Self.statusPrefix) }
            .compactMap { WidgetTarget(rawValue: String($0.dropFirst(Self.statusPrefix.count))) }
    }

    private func decode<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func encode(_ value: some Encodable, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Everything needed to call one server. The address is stored next to the
/// secrets so a token can never be sent to a different server than its own.
struct WidgetConnection: Codable, Hashable, Sendable {
    var baseURL: URL
    var token: String
    var headers: [DockhandCustomHeader]
}

/// Device-only Keychain copy of the server credentials, shared with the widget
/// extension through the App Group. The app's own items are left untouched.
enum WidgetCredentialStore {
    private static let service = "pro.dockhand.mobile.widget"

    static func read(profileID: String) -> WidgetConnection? {
        var query = identity(profileID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(WidgetConnection.self, from: data)
    }

    @discardableResult
    static func write(_ connection: WidgetConnection, profileID: String) -> Bool {
        guard let data = try? JSONEncoder().encode(connection) else { return false }
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let query = identity(profileID)
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    static func delete(profileID: String) {
        SecItemDelete(identity(profileID) as CFDictionary)
    }

    static func deleteAll(except keptProfileIDs: Set<String>) {
        var query = base
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for case let account as String in items.map({ $0[kSecAttrAccount as String] })
        where !keptProfileIDs.contains(account) {
            delete(profileID: account)
        }
    }

    private static var base: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccessGroup: WidgetShared.appGroup,
            kSecAttrSynchronizable: false
        ]
    }

    private static func identity(_ profileID: String) -> [CFString: Any] {
        base.merging([kSecAttrAccount: profileID]) { _, new in new }
    }
}
