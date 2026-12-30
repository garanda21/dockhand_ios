import LocalAuthentication
import SwiftUI

struct AppLockSettingsView: View {
    private let lock = AppLock.shared
    @State private var biometryType = LABiometryType.none

    private var lockDescription: LocalizedStringKey {
        switch biometryType {
        case .faceID: "Require Face ID or your device passcode to open Dockhand. Content is hidden in the app switcher."
        case .touchID: "Require Touch ID or your device passcode to open Dockhand. Content is hidden in the app switcher."
        default: "Require your device passcode to open Dockhand. Content is hidden in the app switcher."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(get: { lock.isEnabled }, set: { enabled in
                Task { await lock.setEnabled(enabled) }
            })) {
                Label("App lock", systemImage: "lock")
            }
            Text(lockDescription)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if lock.isEnabled {
                HStack {
                    Text("Lock after leaving")
                        .accessibilityHidden(true)
                    Spacer()
                    Picker("Lock after leaving", selection: Binding(get: { lock.delay }, set: { delay in
                        Task { await lock.setDelay(delay) }
                    })) {
                        ForEach(AppLockDelay.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            Divider()

            Toggle(isOn: Binding(get: { lock.protectsSensitiveActions }, set: { enabled in
                Task { await lock.setProtectsSensitiveActions(enabled) }
            })) {
                Label("Protect sensitive actions", systemImage: "exclamationmark.shield")
            }
            Text("Ask every time before opening a shell, deleting, bringing a stack down or pruning images.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let error = lock.settingsError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .onAppear {
            // biometryType is only populated after evaluating whether a policy is available.
            let context = LAContext()
            _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
            biometryType = context.biometryType
        }
    }
}
