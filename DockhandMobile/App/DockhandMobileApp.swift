import SwiftUI

@main
struct DockhandMobileApp: App {
    @UIApplicationDelegateAdaptor(DockhandAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            DockhandRootView()
        }
        .commands { DockhandCommands() }
    }
}
