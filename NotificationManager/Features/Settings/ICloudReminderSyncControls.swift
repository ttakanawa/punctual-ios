import SwiftUI

struct ICloudReminderSyncControls: View {
    let sync: ReminderSyncCoordinator

    var body: some View {
        Toggle(isOn: enabled) {
            AppRowLabel(
                title: LocalizedStringResource("settings.icloud.sync-toggle", table: "Settings"),
                systemImage: "arrow.triangle.2.circlepath.icloud", color: .blue
            )
        }
        .disabled(sync.state == .identifying || sync.state == .restoring)
        .accessibilityIdentifier("settings.icloud.sync-toggle")
        .alert(
            LocalizedStringResource("settings.icloud.resume.title", table: "Settings"),
            isPresented: confirming
        ) {
            Button(role: .cancel) {
                sync.decline()
            } label: {
                Text(LocalizedStringResource("settings.icloud.resume.cancel", table: "Settings"))
            }
            Button(role: .destructive) {
                Task { await sync.resume() }
            } label: {
                Text(LocalizedStringResource("settings.icloud.resume.confirm", table: "Settings"))
            }
        } message: {
            Text(LocalizedStringResource("settings.icloud.resume.message", table: "Settings"))
        }

        if sync.state == .restoring || sync.state == .identifying {
            ProgressView {
                Text(LocalizedStringResource("settings.icloud.resume.progress", table: "Settings"))
            }
        }

        if sync.disablePersistenceFailed {
            Text(LocalizedStringResource("settings.icloud.disable.failed", table: "Settings"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.icloud.disable.failed")
        } else if sync.hasError {
            Text(LocalizedStringResource("settings.icloud.resume.failed", table: "Settings"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.icloud.resume.failed")
        }
    }

    private var enabled: Binding<Bool> {
        Binding(
            get: { sync.state == .enabled },
            set: { enabled in
                if enabled {
                    Task { await sync.requestEnable() }
                } else {
                    sync.disable()
                }
            }
        )
    }

    private var confirming: Binding<Bool> {
        Binding(
            get: { sync.state == .confirm },
            // The alert buttons own the transition. SwiftUI also sets this binding
            // when the affirmative button dismisses the alert.
            set: { _ in }
        )
    }
}
