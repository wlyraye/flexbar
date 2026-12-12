import AppKit
import FlexBarKit
import QuartzCore
import SwiftUI

/// Standard macOS toolbar-tab Settings window with an `NSVisualEffectView` blurred backdrop, smooth Core Animation
/// cross-fade between tabs, top-edge-anchored height fitting, and `WindowTopLeft` position persistence.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Content height assumed before a tab has been laid out for the first time.
    static let defaultContentHeight: CGFloat = 440
    /// Duration of the window's height animation on a tab switch.
    static let resizeDuration: TimeInterval = 0.25

    private static let editorStartDelay: Duration = .milliseconds(150)
    private static let editorStartMarginAfterFade: Duration = .milliseconds(60)
    private static let warmUpDelay: Duration = .milliseconds(400)
    private static let topLeftKey = "settingsWindowTopLeft"

    private let coordinator: BarCoordinator
    private let tabs: SettingsTabViewController
    var onWindowClosed: (() -> Void)?
    private var hasBeenShown = false
    private var isAwaitingKey = false
    private var reportedTab: SettingsTab?
    private var editorStartTask: Task<Void, Never>?
    private var editorStopTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var warmUpTask: Task<Void, Never>?
    private var isLayoutTabWarm = false
    private var isPollingPermissions = false
    private var pauseReasons: Set<PauseReason> = []
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    private enum PauseReason {
        case userAway
        case appHidden
        case occluded
        case yieldedToFlexBarIcon
    }

    init(coordinator: BarCoordinator) {
        self.coordinator = coordinator
        let initialTab = SettingsTab.from(coordinator.preferences.selectedSettingsTab)
        let tabController = SettingsTabViewController()
        tabController.tabStyle = .toolbar
        tabController.transitionOptions = []

        for tab in SettingsTab.allCases {
            let item = NSTabViewItem(viewController: Self.makeTabContainer(for: tab, coordinator: coordinator))
            item.identifier = tab.rawValue
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)
            tabController.addTabViewItem(item)
        }
        tabController.selectedTabViewItemIndex = SettingsTab.allCases.firstIndex(of: initialTab) ?? 0
        self.tabs = tabController

        let window = NSWindow(contentViewController: tabController)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .preference
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.title = initialTab.title
        super.init(window: window)
        window.delegate = self

        tabController.onSelect = { [weak self] tab in
            self?.tabDidChange(tab)
        }
        tabController.onWillTransition = { [weak self] controller in
            guard let container = controller as? SettingsTabContainerController else { return }
            self?.resizeWindow(for: container, animated: true)
        }
        for item in tabController.tabViewItems {
            (item.viewController as? SettingsTabContainerController)?.onHeightChange = { [weak self] container in
                guard let self, self.selectedContainer === container else { return }
                self.resizeTask?.cancel()
                self.resizeTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    guard let self, self.selectedContainer === container else { return }
                    self.resizeWindow(for: container, animated: true)
                }
            }
        }

        if coordinator.state.presence.isAway { pauseReasons.insert(.userAway) }
        if NSApp.isHidden { pauseReasons.insert(.appHidden) }

        for (name, hidden) in [
            (NSApplication.didHideNotification, true),
            (NSApplication.didUnhideNotification, false),
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setPaused(.appHidden, hidden) }
            })
        }

        coordinator.onPresenceChanged = { [weak self] isAway in
            self?.setPaused(.userAway, isAway)
        }
        coordinator.onYieldEditorToIcon = { [weak self] in
            self?.handleYieldedToFlexBarIcon()
        }

        tabDidChange(initialTab)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    deinit {
        nonisolated(unsafe) let tokens = observers
        guard !tokens.isEmpty else { return }
        if Thread.isMainThread {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
        } else {
            DispatchQueue.main.async {
                for token in tokens { NotificationCenter.default.removeObserver(token) }
            }
        }
    }

    func show() {
        guard let window else { return }
        if coordinator.isSupportedOS && !isPollingPermissions {
            isPollingPermissions = true
            coordinator.permissions.beginPolling()
        }
        let requestedTab = SettingsTab.from(coordinator.preferences.selectedSettingsTab)
        select(requestedTab)

        if !hasBeenShown {
            fitWindowToContent()
            placeAtSavedTopLeft()
            hasBeenShown = true
        }
        AppActivator.bringToFront(window)

        if window.isKeyWindow, pauseReasons.isEmpty {
            isAwaitingKey = false
            syncEditingState(visible: true)
        } else {
            isAwaitingKey = true
        }
        scheduleLayoutTabWarmUp()
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        saveTopLeft()
    }

    func windowWillClose(_ notification: Notification) {
        saveTopLeft()
        warmUpTask?.cancel()
        warmUpTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        if isPollingPermissions {
            isPollingPermissions = false
            coordinator.permissions.endPolling()
        }
        isAwaitingKey = false
        pauseReasons.remove(.yieldedToFlexBarIcon)
        syncEditingState(visible: false)
        coordinator.onPresenceChanged = nil
        coordinator.onYieldEditorToIcon = nil
        onWindowClosed?()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        syncEditingState(visible: false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let occluded = window.isVisible && !window.isMiniaturized && !window.occlusionState.contains(.visible)
        setPaused(.occluded, occluded)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard pauseReasons.isEmpty else { return }
        syncEditingState(visible: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if pauseReasons.contains(.yieldedToFlexBarIcon) {
            setPaused(.yieldedToFlexBarIcon, false)
            return
        }
        guard pauseReasons.isEmpty else { return }
        if isAwaitingKey {
            isAwaitingKey = false
            syncEditingState(visible: true)
            return
        }
        if reportedTab == .layout {
            coordinator.refreshEditorNow()
        }
    }

    // MARK: - Tab & Editing Lifecycle

    private static func makeTabContainer(for tab: SettingsTab, coordinator: BarCoordinator) -> NSViewController {
        let reporter = SettingsHeightReporter()
        let rootView: AnyView
        switch tab {
        case .layout:
            rootView = AnyView(SettingsPane(reporter: reporter) { LayoutBoardView(coordinator: coordinator) })
        case .behavior:
            rootView = AnyView(SettingsPane(reporter: reporter) { GeneralSettingsView(coordinator: coordinator) })
        case .about:
            rootView = AnyView(SettingsPane(reporter: reporter) { AboutSettingsView(coordinator: coordinator) })
        }

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        let container = SettingsTabContainerController(content: hosting, reporter: reporter) {
            hosting.sizeThatFits(in: CGSize(width: SettingsPane<EmptyView>.width, height: 4000)).height
        }
        container.view.frame.size = NSSize(width: SettingsPane<EmptyView>.width, height: defaultContentHeight)
        container.title = tab.title
        return container
    }

    private func select(_ tab: SettingsTab) {
        guard let index = SettingsTab.allCases.firstIndex(of: tab),
              tabs.selectedTabViewItemIndex != index else { return }
        tabs.selectedTabViewItemIndex = index
    }

    private func tabDidChange(_ tab: SettingsTab) {
        guard tab != reportedTab else { return }
        reportedTab = tab
        coordinator.isLayoutTabSelected = (tab == .layout)
        if tab == .layout { isLayoutTabWarm = true }
        if coordinator.preferences.selectedSettingsTab != tab.rawValue {
            coordinator.preferences.selectedSettingsTab = tab.rawValue
        }
        window?.title = tab.title

        editorStartTask?.cancel()
        editorStartTask = nil
        editorStopTask?.cancel()
        editorStopTask = nil

        guard tab == .layout else {
            // Layout's visual fade may finish later, but capture stops at tab selection.
            coordinator.snapshotter.cancelInFlight()
            guard tabs.lastTransitionDuration > 0 else {
                coordinator.endEditingLayout(restoring: .collapsed)
                return
            }
            let delay = Duration.seconds(tabs.lastTransitionDuration) + Self.editorStartMarginAfterFade
            editorStopTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.reportedTab != .layout else { return }
                self.editorStopTask = nil
                self.coordinator.endEditingLayout(restoring: .collapsed)
            }
            return
        }

        guard isWindowActiveForEditing else { return }
        let delay = tabs.lastTransitionDuration > 0
            ? Duration.seconds(tabs.lastTransitionDuration) + Self.editorStartMarginAfterFade
            : Self.editorStartDelay
        editorStartTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.reportedTab == .layout, self.isWindowActiveForEditing else { return }
            self.editorStartTask = nil
            self.coordinator.beginEditingLayout()
        }
    }

    private var isWindowActiveForEditing: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && !isAwaitingKey && pauseReasons.isEmpty
    }

    private func syncEditingState(visible: Bool) {
        editorStartTask?.cancel()
        editorStartTask = nil
        editorStopTask?.cancel()
        editorStopTask = nil

        if visible && reportedTab == .layout && pauseReasons.isEmpty {
            coordinator.beginEditingLayout()
        } else {
            coordinator.endEditingLayout(restoring: .collapsed)
        }
    }

    /// Marks Settings as yielded when the user clicked the FlexBar menu bar icon directly; the coordinator ends
    /// editing itself, so we only record the pause reason and cancel pending tab tasks without re-entering `endEditingLayout`.
    private func handleYieldedToFlexBarIcon() {
        editorStartTask?.cancel()
        editorStartTask = nil
        editorStopTask?.cancel()
        editorStopTask = nil
        pauseReasons.insert(.yieldedToFlexBarIcon)
    }

    private func setPaused(_ reason: PauseReason, _ paused: Bool) {
        let wasPaused = !pauseReasons.isEmpty
        if paused { pauseReasons.insert(reason) } else { pauseReasons.remove(reason) }
        let isPaused = !pauseReasons.isEmpty
        guard wasPaused != isPaused else { return }

        if isPaused {
            syncEditingState(visible: false)
            return
        }
        guard let window, window.isVisible, !window.isMiniaturized else { return }
        if window.isKeyWindow {
            isAwaitingKey = false
            syncEditingState(visible: true)
        } else {
            isAwaitingKey = true
        }
    }

    // MARK: - Window Sizing & Position

    private var selectedContainer: SettingsTabContainerController? {
        let items = tabs.tabViewItems
        guard items.indices.contains(tabs.selectedTabViewItemIndex) else { return nil }
        return items[tabs.selectedTabViewItemIndex].viewController as? SettingsTabContainerController
    }

    private func fitWindowToContent() {
        window?.layoutIfNeeded()
        guard let container = selectedContainer else { return }
        resizeWindow(for: container, animated: false)
    }

    private func resizeWindow(for container: SettingsTabContainerController, animated: Bool) {
        guard let window else { return }
        resizeTask?.cancel()
        let chrome = window.frame.height - window.contentLayoutRect.height
        let height = (container.contentHeight + chrome).rounded()
        var frame = window.frame
        frame.size.width = SettingsPane<EmptyView>.width
        guard abs(frame.height - height) > 0.5 || abs(window.frame.width - frame.width) > 0.5 else { return }
        frame.origin.y += frame.height - height
        frame.size.height = height
        guard animated, window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.resizeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        }
    }

    private func placeAtSavedTopLeft() {
        guard let window else { return }
        guard let saved = WindowTopLeft.decode(UserDefaults.standard.string(forKey: Self.topLeftKey)),
              let frame = WindowTopLeft.frame(
                size: window.frame.size,
                topLeft: saved,
                visibleFrames: NSScreen.screens.map(\.visibleFrame)
              )
        else {
            window.center()
            return
        }
        window.setFrame(frame, display: false)
    }

    private func saveTopLeft() {
        guard hasBeenShown, let frame = window?.frame else { return }
        UserDefaults.standard.set(WindowTopLeft.encode(CGPoint(x: frame.minX, y: frame.maxY)), forKey: Self.topLeftKey)
    }

    private func scheduleLayoutTabWarmUp() {
        guard !isLayoutTabWarm, warmUpTask == nil, reportedTab != .layout,
              let index = SettingsTab.allCases.firstIndex(of: .layout),
              let container = tabs.tabViewItems[index].viewController as? SettingsTabContainerController
        else { return }
        warmUpTask = Task { @MainActor [weak self] in
            defer { self?.warmUpTask = nil }
            do { try await Task.sleep(for: Self.warmUpDelay) } catch { return }
            guard let self, !self.isLayoutTabWarm, self.window?.isVisible == true, self.reportedTab != .layout else { return }
            self.isLayoutTabWarm = true
            container.warmUp()
        }
    }
}

/// Pins one tab's hosted SwiftUI content below the toolbar at its reported content height so window resizes
/// never cause relayout jitter.
private final class SettingsTabContainerController: NSViewController {
    private let content: NSViewController
    private let reporter: SettingsHeightReporter
    private let measure: () -> CGFloat
    private let heightConstraint: NSLayoutConstraint
    var onHeightChange: ((SettingsTabContainerController) -> Void)?

    init(content: NSViewController, reporter: SettingsHeightReporter, measure: @escaping () -> CGFloat) {
        self.content = content
        self.reporter = reporter
        self.measure = measure
        self.heightConstraint = content.view.heightAnchor.constraint(
            equalToConstant: SettingsWindowController.defaultContentHeight
        )
        super.init(nibName: nil, bundle: nil)
        reporter.onChange = { [weak self] _ in
            guard let self else { return }
            self.heightConstraint.constant = self.contentHeight
            self.onHeightChange?(self)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    var contentHeight: CGFloat {
        if let reported = reporter.height { return reported.rounded(.up) }
        let height = measure()
        return height.isFinite && height > 0 ? height.rounded(.up) : SettingsWindowController.defaultContentHeight
    }

    func warmUp() {
        let view = view
        view.frame.size = NSSize(width: SettingsPane<EmptyView>.width, height: contentHeight)
        view.layoutSubtreeIfNeeded()
    }

    override func loadView() {
        let view = NSView(
            frame: NSRect(
                origin: .zero,
                size: NSSize(width: SettingsPane<EmptyView>.width, height: SettingsWindowController.defaultContentHeight)
            )
        )
        addChild(content)
        let hosted = content.view
        hosted.translatesAutoresizingMaskIntoConstraints = false
        hosted.clipsToBounds = true
        view.addSubview(hosted)
        heightConstraint.constant = contentHeight
        NSLayoutConstraint.activate([
            hosted.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            hosted.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            heightConstraint,
        ])
        self.view = view
    }
}

/// Toolbar-tab controller with a continuous `NSVisualEffectView` blurred backdrop and smooth Core Animation cross-fade.
private final class SettingsTabViewController: NSTabViewController {
    var onSelect: ((SettingsTab) -> Void)?
    var onWillTransition: ((NSViewController) -> Void)?

    static let fadeDuration: TimeInterval = 0.18
    private static let fadeKey = "flexbar.tabFade"

    private(set) var lastTransitionDuration: TimeInterval = 0
    private var finishRunningFade: (() -> Void)?
    private var fadeGeneration = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        tabView.drawsBackground = false

        let backdrop = NSVisualEffectView(frame: view.bounds)
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.autoresizingMask = [.width, .height]
        view.addSubview(backdrop, positioned: .below, relativeTo: tabView)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let id = tabViewItem?.identifier as? String {
            onSelect?(SettingsTab.from(id))
        }
    }

    override func transition(from fromViewController: NSViewController, to toViewController: NSViewController,
                             options: NSViewController.TransitionOptions = [],
                             completionHandler completion: (() -> Void)? = nil) {
        finishRunningFade?()
        let outgoing = fromViewController.view
        let incoming = toViewController.view
        guard let container = outgoing.superview, container.window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            lastTransitionDuration = 0
            nonisolated(unsafe) let completion = completion
            super.transition(from: fromViewController, to: toViewController, options: []) { completion?() }
            onWillTransition?(toViewController)
            return
        }

        lastTransitionDuration = max(Self.fadeDuration, SettingsWindowController.resizeDuration)

        incoming.wantsLayer = true
        outgoing.wantsLayer = true
        incoming.frame = container.bounds
        incoming.autoresizingMask = [.width, .height]
        container.addSubview(incoming, positioned: .above, relativeTo: outgoing)
        incoming.layoutSubtreeIfNeeded()
        incoming.displayIfNeeded()
        onWillTransition?(toViewController)

        fadeGeneration += 1
        let generation = fadeGeneration
        finishRunningFade = { [weak self] in
            guard let self, self.fadeGeneration == generation else { return }
            self.fadeGeneration += 1
            self.finishRunningFade = nil
            outgoing.removeFromSuperview()
            outgoing.layer?.removeAnimation(forKey: Self.fadeKey)
            incoming.layer?.removeAnimation(forKey: Self.fadeKey)
            completion?()
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fadeGeneration == generation else { return }
                self.finishRunningFade?()
            }
        }
        outgoing.layer?.add(Self.fade(from: 1, to: 0), forKey: Self.fadeKey)
        incoming.layer?.add(Self.fade(from: 0, to: 1), forKey: Self.fadeKey)
        CATransaction.commit()
    }

    private static func fade(from: Float, to: Float) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = fadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        return fade
    }
}
