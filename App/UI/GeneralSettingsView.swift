import FlexBarKit
import ServiceManagement
import SwiftUI

/// Behavior tab: matches Layout's gray vibrancy backdrop + crisp white glass cards, with "How FlexBar Works" at top.
struct GeneralSettingsView: View {
    let coordinator: BarCoordinator

    var body: some View {
        @Bindable var preferences = coordinator.preferences

        VStack(alignment: .leading, spacing: 18) {
            SettingsCard(title: "How FlexBar Works", symbol: "sparkles", symbolTint: .blue) {
                VStack(alignment: .leading, spacing: 11) {
                    GuideRow(
                        symbol: "chevron.left.circle.fill",
                        tint: .blue,
                        text: "Click the FlexBar arrow to expand or collapse Hidden icons inline."
                    )
                    Divider()
                        .opacity(0.45)
                    GuideRow(
                        symbol: "command",
                        tint: .indigo,
                        text: "Hold ⌘ and drag an icon in the menu bar to move it into or out of FlexBar."
                    )
                    Divider()
                        .opacity(0.45)
                    GuideRow(
                        symbol: "lock.fill",
                        tint: .purple,
                        text: "Always Hidden icons are arranged only in Settings → Layout."
                    )
                }
            }

            SettingsCard(
                title: "Icon Placement",
                symbol: "square.grid.2x2",
                symbolTint: .indigo,
                footer: coordinator.isSupportedOS ? nil : LocalizedStringKey(UnsupportedOSCopy.detail)
            ) {
                SettingRow(
                    symbol: "arrow.uturn.backward.circle",
                    tint: .blue,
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
                        .opacity(0.45)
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

            SettingsCard(title: "General", symbol: "gearshape", symbolTint: .secondary) {
                LanguageRow()
                Divider()
                    .opacity(0.45)
                LaunchAtLoginRow()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 20)
        .animation(.snappy, value: coordinator.permissions.capabilities.canManageItems)
    }
}

private struct LanguageRow: View {
    @State private var selection = AppLanguage.current()

    var body: some View {
        SettingRow(
            symbol: "globe",
            tint: .blue,
            title: "Language",
            subtitle: "Changing the language automatically relaunches FlexBar."
        ) {
            Picker("Language", selection: Binding(
                get: { selection },
                set: { newValue in
                    guard newValue != selection else { return }
                    selection = newValue
                    newValue.apply()
                    RelaunchTarget.save(.settings(tab: SettingsTab.behavior.rawValue))
                    AppRelauncher.relaunch()
                }
            )) {
                Text("Follow System").tag(AppLanguage.system)
                Text(verbatim: "English").tag(AppLanguage.english)
                Text(verbatim: "简体中文").tag(AppLanguage.simplifiedChinese)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
        .onAppear { selection = AppLanguage.current() }
    }
}

private struct GuideRow: View {
    let symbol: String
    let tint: Color
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            TintedIconBadge(symbol: symbol, tint: tint, size: 26)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Launch at login (`SMAppService.mainApp`), reading system state directly and showing inline errors or approval links.
private struct LaunchAtLoginRow: View {
    @State private var status = SMAppService.mainApp.status
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingRow(
                symbol: "power",
                tint: .green,
                title: "Launch at login",
                subtitle: "Automatically start FlexBar when you sign in."
            ) {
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
