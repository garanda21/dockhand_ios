import SwiftUI
import UIKit

final class DockhandAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = AppLockSceneDelegate.self
        }
        return configuration
    }
}

/// Covers the app from a separate window, because a SwiftUI overlay on the root
/// view would leave presented sheets and dialogs visible.
final class AppLockSceneDelegate: NSObject, UIWindowSceneDelegate {
    private let lock = AppLock.shared
    private weak var windowScene: UIWindowScene?
    private var coverWindow: UIWindow?
    private weak var previousKeyWindow: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        windowScene = scene as? UIWindowScene
        lock.onCoverChange = { [weak self] in self?.updateCover() }
        updateCover()
    }

    func sceneWillResignActive(_ scene: UIScene) { lock.sceneWillResignActive() }
    func sceneDidEnterBackground(_ scene: UIScene) { lock.sceneDidEnterBackground() }
    func sceneWillEnterForeground(_ scene: UIScene) { lock.sceneWillEnterForeground() }

    func sceneDidBecomeActive(_ scene: UIScene) {
        lock.sceneDidBecomeActive()
        // On a cold launch the app window is created after this delegate connects.
        updateCover()
    }

    private func updateCover() {
        guard let windowScene else { return }
        let appWindows = windowScene.windows.filter { $0 !== coverWindow }
        // Keep VoiceOver from reading the content behind the cover.
        appWindows.forEach { $0.accessibilityElementsHidden = lock.isCovered }

        guard lock.isCovered else {
            guard let coverWindow else { return }
            let wasKey = coverWindow.isKeyWindow
            coverWindow.isHidden = true
            self.coverWindow = nil
            if wasKey { (previousKeyWindow ?? appWindows.first)?.makeKey() }
            // Move VoiceOver focus from the removed cover back to the app.
            UIAccessibility.post(notification: .screenChanged, argument: nil)
            return
        }

        let window = coverWindow ?? makeCoverWindow(in: windowScene)
        coverWindow = window
        window.isHidden = false
        if lock.isLocked, !window.isKeyWindow {
            // Taking key status also dismisses the keyboard and stops hardware key input.
            previousKeyWindow = appWindows.first(where: \.isKeyWindow)
            previousKeyWindow?.endEditing(true)
            window.makeKey()
        }
    }

    private func makeCoverWindow(in scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: AppLockCoverView(lock: lock))
        return window
    }
}

private struct AppLockCoverView: View {
    let lock: AppLock

    var body: some View {
        VStack(spacing: 24) {
            iconTile
            Text(verbatim: "Dockhand")
                .font(.title.bold())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lock.isLocked ? Text("Dockhand is locked") : Text(verbatim: "Dockhand"))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Kept out of the centered stack so the icon does not move when the lock engages.
        .overlay(alignment: .bottom) {
            if lock.isLocked { unlockButton }
        }
        .background { background }
    }

    private var iconTile: some View {
        Image(.dockhandMark)
            .resizable()
            .scaledToFit()
            .padding(10)
            .frame(width: 128, height: 128)
            .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 30))
            .overlay {
                RoundedRectangle(cornerRadius: 30)
                    .strokeBorder(.primary.opacity(0.08))
            }
            .shadow(color: .black.opacity(0.15), radius: 20, y: 10)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(.orange.gradient, in: .circle)
                    .overlay { Circle().strokeBorder(Color(.systemBackground), lineWidth: 3) }
                    .offset(x: 12, y: 12)
            }
    }

    private var unlockButton: some View {
        Button {
            Task { await lock.unlock() }
        } label: {
            Text("Unlock")
                .font(.headline)
                .foregroundStyle(Color(.systemBackground))
                .frame(maxWidth: 280)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .tint(.primary)
        .padding(.horizontal, 32)
        .padding(.bottom, 24)
    }

    private var background: some View {
        Color(.systemBackground)
            .overlay {
                LinearGradient(
                    colors: [.orange.opacity(0.28), .orange.opacity(0.06), .blue.opacity(0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .ignoresSafeArea()
    }
}
