import AppKit
import FlexBarKit
import QuartzCore
import SwiftUI

/// Permissions onboarding window styled like the Settings window: transparent titlebar, blurred `NSVisualEffectView`
/// backdrop, 520 pt wide, smoothly fitted to its content height.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let coordinator: BarCoordinator
    private let onDone: () -> Void
    var onWindowClosed: (() -> Void)?
    private var hasBeenShown = false
    private var isPolling = false
    private var hostingController: NSHostingController<AnyView>?
    private var heightConstraint: NSLayoutConstraint?
    private var fittedHeight: CGFloat?
    private var fitTask: Task<Void, Never>?

    private static let resizeDuration = SettingsWindowController.resizeDuration

    init(coordinator: BarCoordinator, onDone: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onDone = onDone

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Welcome to FlexBar", comment: "Onboarding window title")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let root = OnboardingView(
            coordinator: coordinator,
            onDismiss: { [weak self] in self?.onDone() },
            onOpenLayoutEditor: { [weak self] in
                guard let self else { return }
                self.onDone()
                self.coordinator.onOpenSettings?(SettingsTab.layout.rawValue)
            },
            onHeightChange: { [weak self] _ in self?.contentHeightChanged() }
        )

        let hosting = NSHostingController(rootView: AnyView(root))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        self.hostingController = hosting

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active

        let hosted = hosting.view
        hosted.translatesAutoresizingMaskIntoConstraints = false
        hosted.clipsToBounds = true
        background.addSubview(hosted)

        let height = hosted.heightAnchor.constraint(equalToConstant: 520)
        self.heightConstraint = height
        NSLayoutConstraint.activate([
            hosted.topAnchor.constraint(equalTo: background.topAnchor),
            hosted.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            height,
        ])

        window.contentView = background
        window.delegate = self
        fitToContent(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func show() {
        guard let window else { return }
        if !hasBeenShown {
            window.center()
            hasBeenShown = true
        }
        if !isPolling {
            isPolling = true
            coordinator.permissions.refresh()
            coordinator.permissions.beginPolling()
        }
        AppActivator.bringToFront(window)
    }

    func windowWillClose(_ notification: Notification) {
        fitTask?.cancel()
        fitTask = nil
        if isPolling {
            isPolling = false
            coordinator.permissions.endPolling()
        }
        coordinator.preferences.hasCompletedOnboarding = true
        hostingController = nil
        window?.contentView = nil
        onWindowClosed?()
    }

    private func measuredContentHeight() -> CGFloat? {
        guard let hostingController else { return nil }
        let height = hostingController.sizeThatFits(in: CGSize(width: OnboardingView.width, height: 4000)).height
        return height.isFinite && height > 0 ? height.rounded(.up) : nil
    }

    private func contentHeightChanged() {
        guard fitTask == nil else { return }
        fitTask = Task { @MainActor [weak self] in
            self?.fitTask = nil
            self?.fitToContent(animated: true)
        }
    }

    private func fitToContent(animated: Bool) {
        guard let window, let height = measuredContentHeight(), height != fittedHeight else { return }
        fittedHeight = height
        heightConstraint?.constant = height
        var frame = window.frame
        frame.origin.y += frame.height - height
        frame.size = CGSize(width: OnboardingView.width, height: height)
        guard animated, window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.setFrame(frame, display: window.isVisible)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.resizeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        }
    }
}

private struct OnboardingView: View {
    static let width: CGFloat = 520

    let coordinator: BarCoordinator
    let onDismiss: () -> Void
    let onOpenLayoutEditor: () -> Void
    var onHeightChange: @MainActor (CGFloat) -> Void = { _ in }

    private var permissions: PermissionCenter { coordinator.permissions }
    private var isReady: Bool { permissions.capabilities.canManageItems }
    private var needsRelaunch: Bool { permissions.needsRelaunchForScreenRecording }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.top, 34)
                .padding(.bottom, 22)

            Text("Hiding and showing icons doesn’t require any permissions.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.bottom, 10)

            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    OnboardingPermissionCard(
                        symbol: "accessibility",
                        tint: .blue,
                        title: "Accessibility",
                        tag: "Required for layout",
                        detail: "Used to arrange icons in Layout and restore their saved sections.",
                        status: permissions.accessibilityGranted ? .granted : .notGranted,
                        grant: { permissions.requestAccessibility() }
                    )

                    OnboardingPermissionCard(
                        symbol: "rectangle.dashed.badge.record",
                        tint: .pink,
                        title: "Screen Recording",
                        tag: "Optional",
                        detail: "Shows the actual menu bar icons in Layout. Without access, Layout uses app icons.",
                        status: permissions.screenRecordingGranted
                            ? .granted
                            : (needsRelaunch ? .needsRelaunch : .notGranted),
                        grant: { permissions.requestScreenRecording() }
                    )
                }
            }

            ZStack {
                if needsRelaunch {
                    RelaunchNotice(openSettings: { permissions.openSettings(.screenRecording) })
                        .transition(.blurReplace.combined(with: .move(edge: .top)))
                } else if isReady {
                    NextStepNotice()
                        .transition(.blurReplace.combined(with: .move(edge: .top)))
                }
            }
            .padding(.top, 14)

            footer
                .padding(.top, 22)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 24)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.spring(duration: 0.45, bounce: 0.2), value: permissions.accessibilityGranted)
        .animation(.spring(duration: 0.45, bounce: 0.2), value: permissions.screenRecordingGranted)
        .animation(.spring(duration: 0.45, bounce: 0.2), value: needsRelaunch)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 84, height: 84)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text("Welcome to FlexBar")
                .font(.system(size: 26, weight: .bold, design: .rounded))
            Text("Keep your menu bar tidy")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 8)
            if needsRelaunch {
                Button(isReady ? "Done" : "Not Now", action: onDismiss)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                Button("Relaunch") {
                    RelaunchTarget.save(.onboarding)
                    AppRelauncher.relaunch()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else if isReady {
                Button("Done", action: onDismiss)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                Button(action: onOpenLayoutEditor) {
                    Label("Open Layout Editor", systemImage: "arrow.right")
                        .labelStyle(TrailingIconLabelStyle())
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button("Not Now", action: onDismiss)
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
        }
    }
}

private struct OnboardingPermissionCard: View {
    enum Status {
        case notGranted
        case needsRelaunch
        case granted
    }

    let symbol: String
    let tint: Color
    let title: LocalizedStringKey
    let tag: LocalizedStringKey
    let detail: LocalizedStringKey
    let status: Status
    let grant: () -> Void

    private var isGranted: Bool { status == .granted }

    var body: some View {
        HStack(spacing: 14) {
            SymbolBadge(symbol: symbol, tint: tint, diameter: 42)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    Text(tag)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: .capsule)
                }
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack {
                if isGranted {
                    GrantedCheckmark()
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if status == .needsRelaunch {
                    Label("Needs Relaunch", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .transition(.blurReplace)
                } else {
                    Button("Grant Access", action: grant)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .transition(.blurReplace)
                }
            }
            .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 18)
        .glassEffect(isGranted ? .regular.tint(.green.opacity(0.12)) : .regular, in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: Text {
        switch status {
        case .granted: Text("Granted")
        case .needsRelaunch: Text("Needs Relaunch")
        case .notGranted: Text("Not granted")
        }
    }
}

private struct GrantedCheckmark: View {
    @State private var bounce = false

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .green)
            .font(.system(size: 30, weight: .semibold))
            .symbolEffect(.bounce, value: bounce)
            .onAppear { bounce.toggle() }
            .accessibilityLabel("Granted")
    }
}

private struct RelaunchNotice: View {
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SymbolBadge(symbol: "arrow.clockwise", tint: .orange, diameter: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Relaunch FlexBar after granting access")
                    .font(.callout.weight(.semibold))
                Text("Turn on FlexBar in System Settings, then relaunch.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings", action: openSettings)
                    .buttonStyle(.link)
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
        .glassEffect(.regular.tint(.orange.opacity(0.14)), in: .rect(cornerRadius: 18))
    }
}

private struct NextStepNotice: View {
    var body: some View {
        HStack(spacing: 12) {
            SymbolBadge(symbol: "sparkles", tint: .cyan, diameter: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("You’re all set")
                    .font(.callout.weight(.semibold))
                Text("Existing icons start out in the Hidden section. Open the layout editor and drag the ones you use often back to Visible.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
        .glassEffect(.regular.tint(.cyan.opacity(0.12)), in: .rect(cornerRadius: 18))
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon
                .font(.body.weight(.semibold))
        }
    }
}
