import Foundation
import LocalAuthentication
import Observation

enum AppLockDelay: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .immediately: String(localized: "Immediately")
        case .oneMinute: String(localized: "1 minute")
        case .fiveMinutes: String(localized: "5 minutes")
        }
    }
}

enum AppLockAuthenticationResult {
    case success
    case failed
    /// The device has no passcode, so there is nothing to authenticate against.
    case unavailable
}

/// Optional device-owner authentication for opening the app and for sensitive actions.
@MainActor
@Observable
final class AppLock {
    static let shared = AppLock()

    private static let enabledKey = "dockhand.appLock.enabled"
    private static let delayKey = "dockhand.appLock.delay"
    private static let sensitiveActionsKey = "dockhand.appLock.sensitiveActions"

    private(set) var isEnabled: Bool
    private(set) var delay: AppLockDelay
    private(set) var protectsSensitiveActions: Bool
    private(set) var isLocked: Bool {
        didSet { onCoverChange?() }
    }
    /// Hides content while the scene is inactive, which includes the app switcher.
    private(set) var isObscured = false {
        didSet { onCoverChange?() }
    }
    private(set) var settingsError: String?

    @ObservationIgnored var onCoverChange: (() -> Void)?
    @ObservationIgnored private var isAuthenticating = false
    /// The system prompt deactivates the scene, so prompting on every activation
    /// would reopen it forever after a cancel.
    @ObservationIgnored private var shouldPromptOnActivation: Bool
    /// Monotonic, so changing the device clock cannot extend the delay.
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let evaluate: (String) async -> AppLockAuthenticationResult

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        evaluate: @escaping (String) async -> AppLockAuthenticationResult = AppLock.evaluateDeviceOwner
    ) {
        self.defaults = defaults
        self.now = now
        self.evaluate = evaluate
        let enabled = defaults.bool(forKey: Self.enabledKey)
        isEnabled = enabled
        isLocked = enabled
        shouldPromptOnActivation = enabled
        delay = AppLockDelay(rawValue: defaults.integer(forKey: Self.delayKey)) ?? .immediately
        protectsSensitiveActions = defaults.bool(forKey: Self.sensitiveActionsKey)
    }

    var isCovered: Bool { isLocked || isObscured }

    // MARK: Scene lifecycle

    func sceneWillResignActive() {
        // The authentication prompt itself deactivates the scene.
        if isEnabled, !isAuthenticating { isObscured = true }
    }

    func sceneDidEnterBackground() {
        guard isEnabled else { return }
        isObscured = true
        backgroundedAt = now()
        if delay == .immediately { isLocked = true }
    }

    func sceneWillEnterForeground() {
        if isEnabled, let backgroundedAt, now() - backgroundedAt >= .seconds(delay.rawValue) {
            isLocked = true
        }
        backgroundedAt = nil
        shouldPromptOnActivation = isLocked
    }

    func sceneDidBecomeActive() {
        isObscured = false
        guard isLocked, shouldPromptOnActivation else { return }
        shouldPromptOnActivation = false
        Task { await unlock() }
    }

    // MARK: Authentication

    func unlock() async {
        guard isLocked else { return }
        switch await authenticate(String(localized: "Unlock Dockhand")) {
        // Removing the device passcode requires knowing it, so do not strand the owner.
        case .success, .unavailable: isLocked = false
        case .failed: break
        }
    }

    /// Returns true when the action may proceed.
    func authorizeSensitiveAction() async -> Bool {
        guard protectsSensitiveActions else { return true }
        return await authenticate(String(localized: "Confirm this sensitive action")) != .failed
    }

    private func authenticate(_ reason: String) async -> AppLockAuthenticationResult {
        guard !isAuthenticating else { return .failed }
        isAuthenticating = true
        defer { isAuthenticating = false }
        return await evaluate(reason)
    }

    // MARK: Settings

    func setEnabled(_ enabled: Bool) async {
        guard enabled != isEnabled, await authorizeSettingsChange(requiresPasscode: enabled) else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    func setProtectsSensitiveActions(_ enabled: Bool) async {
        guard enabled != protectsSensitiveActions,
              await authorizeSettingsChange(requiresPasscode: enabled) else { return }
        protectsSensitiveActions = enabled
        defaults.set(enabled, forKey: Self.sensitiveActionsKey)
    }

    func setDelay(_ newDelay: AppLockDelay) async {
        guard newDelay != delay else { return }
        // Only a longer delay weakens the lock.
        if newDelay.rawValue > delay.rawValue {
            guard await authorizeSettingsChange(requiresPasscode: false) else { return }
        }
        delay = newDelay
        defaults.set(newDelay.rawValue, forKey: Self.delayKey)
    }

    private func authorizeSettingsChange(requiresPasscode: Bool) async -> Bool {
        settingsError = nil
        switch await authenticate(String(localized: "Change app lock settings")) {
        case .success:
            return true
        case .unavailable:
            if requiresPasscode {
                settingsError = String(localized: "Set a device passcode in iOS Settings to use this option.")
            }
            return !requiresPasscode
        case .failed:
            return false
        }
    }

    private static func evaluateDeviceOwner(reason: String) async -> AppLockAuthenticationResult {
        do {
            let allowed = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return allowed ? .success : .failed
        } catch let error as LAError where error.code == .passcodeNotSet {
            return .unavailable
        } catch {
            return .failed
        }
    }
}
