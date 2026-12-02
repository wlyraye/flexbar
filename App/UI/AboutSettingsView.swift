import AppKit
import FlexBarKit
import SwiftUI

/// About tab: app icon, version badge, author credit, and permissions styled to match Layout's gray backdrop + white glass cards.
struct AboutSettingsView: View {
    let coordinator: BarCoordinator

    var body: some View {
        let permissions = coordinator.permissions
        let allPermissionsGranted = permissions.accessibilityGranted && permissions.screenRecordingGranted
        VStack(spacing: 20) {
            header
                .padding(.top, 10)

            if !coordinator.isSupportedOS {
                SettingsCard {
                    UnsupportedOSNotice()
                }
            } else {
                SettingsCard(
                    title: "Permissions",
                    symbol: "lock.shield",
                    symbolTint: .blue,
                    footer: allPermissionsGranted ? nil : "Hiding and showing icons doesn’t require any permissions."
                ) {
                    PermissionRow(
                        symbol: "accessibility",
                        tint: .blue,
                        title: "Accessibility",
                        subtitle: "Used to arrange icons in Layout and restore their saved sections.",
                        status: permissions.accessibilityGranted ? .granted : .notGranted,
                        grant: { permissions.requestAccessibility() }
                    )

                    Divider()
                        .opacity(0.45)

                    PermissionRow(
                        symbol: "rectangle.dashed.badge.record",
                        tint: .indigo,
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
        VStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text("FlexBar")
                        .font(.title2.weight(.bold))
                    Text(Self.versionString)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(Color.primary.opacity(0.065), in: .capsule)
                        .textSelection(.enabled)
                }

                Text(Self.creditText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .tint(.accentColor)
            }
        }
    }

    private static let creditText: AttributedString = (try? AttributedString(
        markdown: "Created by [Qixiang Liu](https://github.com/wlyraye)"
    )) ?? AttributedString("Created by Qixiang Liu")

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

    let symbol: String
    let tint: Color
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let status: Status
    let grant: () -> Void
    var openSettings: () -> Void = {}
    var relaunch: () -> Void = {}

    var body: some View {
        SettingRow(
            symbol: symbol,
            tint: tint,
            title: title,
            subtitle: status == .needsRelaunch ? "Turn on FlexBar in System Settings, then relaunch." : subtitle
        ) {
            switch status {
            case .granted:
                Label {
                    Text("Granted")
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.green.opacity(0.13), in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(Color.green.opacity(0.22), lineWidth: 0.5)
                }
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
