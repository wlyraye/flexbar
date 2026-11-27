import FlexBarKit
import ServiceManagement
import SwiftUI

/// Behavior tab: matches Layout's gray vibrancy backdrop + bright white glass cards, keeping "How FlexBar Works".
struct GeneralSettingsView: View {
    let coordinator: BarCoordinator

    var body: some View {
        @Bindable var preferences = coordinator.preferences

        VStack(alignment: .leading, spacing: 18) {
            SettingsCard(title: "How FlexBar Works", symbol: "lightbulb") {
                VStack(alignment: .leading, spacing: 9) {
                    Label(
                        String(localized: "Click the FlexBar arrow to expand or collapse Hidden icons inline."),
                        systemImage: "chevron.left.square"
                    )
                    Label(
                        String(localized: "Hold ⌘ and drag an icon in the menu bar to move it into or out of FlexBar."),
                        systemImage: "command.square"
                    )
                    Label(
                        String(localized: "Always Hidden icons are arranged only in Settings → Layout."),
                        systemImage: "eye.slash"
                    )
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            SettingsCard(
                title: "Icon Placement",
                symbol: "square.grid.2x2",
                footer: coordinator.isSupportedOS ? nil : LocalizedStringKey(UnsupportedOSCopy.detail)
            ) {
                SettingRow(
                    title: "Restore icon sections",
                    subtitle: "When an app adds its icon again, move it back to its saved section."
                ) {
                    Toggle("Restore icon sections", isOn: $preferences.keepItemSections)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .disabled(!coordinator.permissions.capabilities.canManageItems)

                if coordinator.isSupportedOS && !coordinator.permissions.capabilities.canManageItems {
                    Divider()
                        .opacity(0.5)
                    HStack(spacing: 12) {
                        InlineNotice(
                            text: String(localized: "Allow Accessibility access to remember and restore icon sections."),
                            symbol: "info.circle.fill",
                            tint: .secondary
                        )
                        Spacer(minLength: 0)
                        Button("Grant Access") { coordinator.permissions.requestAccessibility() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
            .disabled(!coordinator.isSupportedOS)

            SettingsCard(title: "General", symbol: "gearshape") {
                LaunchAtLoginRow()
            }
        }
        .padding(20)
        .animation(.snappy, value: coordinator.permissions.capabilities.canManageItems)
    }
}

/// Launch at login (`SMAppService.mainApp`), reading system state directly and showing inline errors or approval links.
private struct LaunchAtLoginRow: View {
    @State private var status = SMAppService.mainApp.status
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingRow(title: "Launch at login") {
                Toggle("Launch at login", isOn: Binding(get: { status == .enabled }, set: { setEnabled($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            if let errorMessage {
                InlineNotice(text: errorMessage)
            } else if status == .requiresApproval {
                HStack(spacing: 8) {
                    InlineNotice(
                        text: String(localized: "Allow FlexBar to launch at login in System Settings."),
                        symbol: "exclamationmark.circle.fill",
                        tint: .secondary
                    )
                    Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(.link)
                        .font(.subheadline)
                }
            }
        }
        .animation(.snappy, value: errorMessage)
        .onAppear { status = SMAppService.mainApp.status }
    }

    private func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() } else { try service.unregister() }
            errorMessage = nil
        } catch {
            let reason = error.localizedDescription
            errorMessage = enabled
                ? String(localized: "Couldn’t turn on launch at login: \(reason)")
                : String(localized: "Couldn’t turn off launch at login: \(reason)")
        }
        status = service.status
    }
}
