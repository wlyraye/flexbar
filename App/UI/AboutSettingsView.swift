import AppKit
import FlexBarKit
import SwiftUI

/// About tab: app icon, version, and permissions styled to match Layout's gray backdrop + white glass cards.
struct AboutSettingsView: View {
    let coordinator: BarCoordinator

    var body: some View {
        let permissions = coordinator.permissions
        VStack(spacing: 20) {
            header
                .padding(.top, 8)

            if !coordinator.isSupportedOS {
                SettingsCard {
                    UnsupportedOSNotice()
                }
            } else {
                SettingsCard(
                    title: "Permissions",
                    symbol: "lock.shield",
                    footer: "Hiding and showing icons doesn’t require any permissions."
                ) {
                    PermissionRow(
                        title: "Accessibility",
                        subtitle: "Used to arrange icons in Layout and restore their saved sections.",
                        status: permissions.accessibilityGranted ? .granted : .notGranted,
                        grant: { permissions.requestAccessibility() }
                    )

                    Divider()
                        .opacity(0.5)

                    PermissionRow(
                        title: "Screen Recording (optional)",
                        subtitle: "Shows the actual menu bar icons in Layout. Without access, Layout uses app icons.",
                        status: permissions.screenRecordingGranted
                            ? .granted
                            : (permissions.needsRelaunchForScreenRecording ? .needsRelaunch : .notGranted),
                        grant: { permissions.requestScreenRecording() },
                        openSettings: { permissions.openSettings(.screenRecording) },
                        relaunch: {
                            RelaunchTarget.save(.settings(tab: SettingsTab.about.rawValue))
                            AppRelauncher.relaunch()
                        }
                    )
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .animation(.snappy, value: permissions.accessibilityGranted)
        .animation(.snappy, value: permissions.screenRecordingGranted)
        .animation(.snappy, value: permissions.needsRelaunchForScreenRecording)
    }

    private var header: some View {
        VStack(spacing: 4) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("FlexBar")
                .font(.title.weight(.semibold))
            Text(Self.versionString)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "–"
        return String(localized: "Version \(version)", comment: "About tab: version")
    }
}

private struct PermissionRow: View {
    enum Status {
        case notGranted
        case needsRelaunch
        case granted
    }

    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let status: Status
    let grant: () -> Void
    var openSettings: () -> Void = {}
    var relaunch: () -> Void = {}

    var body: some View {
        SettingRow(
            title: title,
            subtitle: status == .needsRelaunch ? "Turn on FlexBar in System Settings, then relaunch." : subtitle
        ) {
            switch status {
            case .granted:
                Label {
                    Text("Granted")
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.green)
                }
                .font(.callout)
                .transition(.blurReplace)
            case .needsRelaunch:
                HStack(spacing: 8) {
                    Button("Open System Settings", action: openSettings)
                    Button("Relaunch", action: relaunch)
                        .buttonStyle(.borderedProminent)
                }
                .fixedSize()
                .transition(.blurReplace)
            case .notGranted:
                Button("Grant Access", action: grant)
                    .buttonStyle(.borderedProminent)
                    .transition(.blurReplace)
            }
        }
    }
}
