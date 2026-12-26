import AppKit
import FlexBarKit
import Foundation

/// Owns FlexBar's three macOS 26 `NSStatusItem` controls (`AlwaysHiddenSeparator`, `HiddenSeparator`, `Icon`).
@MainActor
final class StatusBarHost: NSObject {
    var onIconClick: ((Bool, Bool) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onIconWindowMoved: (() -> Void)?
    var replicaIconsProvider: () -> [CGDirectDisplayID: CGRect] = { [:] }
    var canManageItemsProvider: () -> Bool = { true }
    var isSupportedOSProvider: () -> Bool = { true }

    enum EditorSeparatorMode: Equatable {
        /// `H = .zero`, `AH = .line` (single divider between Always Hidden and Hidden).
        case line
        /// `H = .zero`, `AH = .zero` (no divider line; also used alongside an active overflow cutoff separator).
        case compact
        /// `H = .zero`, `AH = .pushOut` (all Hidden fit, 0 Always Hidden fit; no divider line).
        case pushOutAlwaysHidden
        /// `H = .pushOut`, `AH = .parked` (0 Hidden fit; no divider line).
        case pushOutAll
    }

    private var iconItem: NSStatusItem?
    private var hiddenSeparator: SeparatorItem?
    private var alwaysHiddenSeparator: SeparatorItem?
    private var overflowSeparator: SeparatorItem?
    private var iconImageView: NSImageView?

    private var iconWindowObservation: NSObjectProtocol?
    private var replicaMonitor: EventMonitorPair?
    private var replicaTracker = ReplicaClickTracker()

    private var currentExpansion: ExpansionState = .collapsed
    private var editorSeparatorMode: EditorSeparatorMode = .line
    private var unsafeSeparators: Set<CGWindowID> = []
    private var lastControlIDs: BarControlIDs?
    private var lastIconSymbolName: String?
    private(set) var isRecreatingControls = false

    private static let iconSymbolConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)

    private static func positionKey(_ autosave: String) -> String {
        "NSStatusItem Preferred Position \(autosave)"
    }

    var hasOverflowSeparator: Bool { overflowSeparator != nil }

    private static let hostWindowIDSelector = NSSelectorFromString("hostWindowID")

    private static func hostWindowID(of statusItem: NSStatusItem?) -> CGWindowID? {
        guard let statusItem else { return nil }
        if statusItem.responds(to: hostWindowIDSelector),
           let imp = statusItem.method(for: hostWindowIDSelector) {
            typealias HostIDFn = @convention(c) (AnyObject, Selector) -> UInt32
            let hostID = unsafeBitCast(imp, to: HostIDFn.self)(statusItem, hostWindowIDSelector)
            if hostID > 0 { return hostID }
        }
        if let winNum = statusItem.button?.window?.windowNumber,
           winNum > 0, winNum <= Int(UInt32.max) {
            return CGWindowID(winNum)
        }
        return nil
    }

    /// Reports all `CGWindowID`s owned by FlexBar's active `NSStatusItem`s (including `NSSceneStatusItem.hostWindowID`).
    var ownHostWindowIDs: Set<CGWindowID> {
        var ids: Set<CGWindowID> = []
        for statusItem in [iconItem, hiddenSeparator?.item, alwaysHiddenSeparator?.item, overflowSeparator?.item].compactMap({ $0 }) {
            if let hostID = Self.hostWindowID(of: statusItem) {
                ids.insert(hostID)
            }
            if let winNum = statusItem.button?.window?.windowNumber,
               winNum > 0, winNum <= Int(UInt32.max) {
                ids.insert(CGWindowID(winNum))
            }
        }
        return ids
    }

    var controlFrames: BarControlFrames {
        BarControlFrames(
            icon: iconItem?.button?.window.map { Coordinates.cgRect(fromAppKit: $0.frame) },
            hidden: hiddenSeparator?.cgFrame,
            alwaysHidden: alwaysHiddenSeparator?.cgFrame,
            overflow: overflowSeparator?.cgFrame,
            iconID: Self.hostWindowID(of: iconItem),
            hiddenID: Self.hostWindowID(of: hiddenSeparator?.item),
            alwaysHiddenID: Self.hostWindowID(of: alwaysHiddenSeparator?.item),
            overflowID: Self.hostWindowID(of: overflowSeparator?.item)
        )
    }

    func installManaged() {
        guard iconItem == nil else { return }
        UserDefaults.standard.removeObject(forKey: Self.positionKey(BarControlNames.overflowSeparator))
        seedAndSanitizeLaunchPositions()
        createStatusItems()
        applyExpansion(.collapsed)
        installReplicaClickMonitor()
    }

    func installOverflowSeparator() {
        removeOverflowSeparator()
        UserDefaults.standard.set(100_000.0, forKey: Self.positionKey(BarControlNames.overflowSeparator))
        let pushLen = Coordinates.currentPushOutLength()
        let sep = SeparatorItem(
            autosaveName: BarControlNames.overflowSeparator,
            label: "FlexBar Overflow Separator",
            initialLength: 0,
            pushOutLength: pushLen
        )
        sep.mode = .parked
        overflowSeparator = sep
    }

    func expandOverflowSeparator() {
        overflowSeparator?.pushOutLength = Coordinates.currentPushOutLength()
        overflowSeparator?.mode = .pushOut
    }

    func removeOverflowSeparator() {
        overflowSeparator?.remove()
        overflowSeparator = nil
        UserDefaults.standard.removeObject(forKey: Self.positionKey(BarControlNames.overflowSeparator))
    }

    func installNoticeOnly() {
        guard iconItem == nil else { return }
        let key = Self.positionKey(BarControlNames.icon)
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(0.0, forKey: key)
        }
        iconItem = makeIconItem()
    }

    func applyExpansion(_ state: ExpansionState, unsafeSeparators: Set<CGWindowID> = [],
                        controlIDs: BarControlIDs? = nil, editorSeparatorMode: EditorSeparatorMode = .line) {
        currentExpansion = state
        self.editorSeparatorMode = state == .expandedAll ? editorSeparatorMode : .line
        self.unsafeSeparators = unsafeSeparators
        self.lastControlIDs = controlIDs

        let pushLen = Coordinates.currentPushOutLength()
        hiddenSeparator?.pushOutLength = pushLen
        alwaysHiddenSeparator?.pushOutLength = pushLen
        overflowSeparator?.pushOutLength = pushLen

        let hUnsafe = controlIDs.map { unsafeSeparators.contains($0.hiddenSeparator) } ?? false
        let ahUnsafe = controlIDs.map { unsafeSeparators.contains($0.alwaysHiddenSeparator) } ?? false

        switch state {
        case .collapsed:
            // When `H` pushes out, `AH` is already pushed off-screen left of `H`; parking `AH` at natural 16 pt width
            // avoids allocating a second multi-megabyte separator `IOSurface` while keeping `AH` distinct for drops.
            let ahSafelyLeftOfH: Bool = {
                guard let ahFrame = alwaysHiddenSeparator?.cgFrame,
                      let hFrame = hiddenSeparator?.cgFrame else { return true }
                if ahFrame.minX == 0 && hFrame.minX == 0 { return true }
                return ahFrame.minX < hFrame.minX
            }()
            hiddenSeparator?.mode = hUnsafe ? .zero : .pushOut
            if ahUnsafe {
                alwaysHiddenSeparator?.mode = .zero
            } else if !hUnsafe && ahSafelyLeftOfH {
                alwaysHiddenSeparator?.mode = .parked
            } else {
                alwaysHiddenSeparator?.mode = .pushOut
            }
        case .expanded:
            // Expand `AH` before narrowing `H` so Always Hidden items stay off-screen throughout the layout pass.
            alwaysHiddenSeparator?.mode = ahUnsafe ? .zero : .pushOut
            hiddenSeparator?.mode = .zero
        case .expandedAll:
            switch editorSeparatorMode {
            case .line:
                // FlexBarIcon separates Hidden from Visible; only draw the single divider between Always Hidden and Hidden.
                hiddenSeparator?.mode = .zero
                alwaysHiddenSeparator?.mode = .line
            case .compact:
                // Tight or partially overflowing bar: show no divider lines.
                hiddenSeparator?.mode = .zero
                alwaysHiddenSeparator?.mode = .zero
            case .pushOutAlwaysHidden:
                // All Hidden fit, 0 Always Hidden fit: show no divider line and push Always Hidden cleanly off screen.
                alwaysHiddenSeparator?.mode = ahUnsafe ? .zero : .pushOut
                hiddenSeparator?.mode = .zero
            case .pushOutAll:
                // 0 Hidden fit: show no divider line and keep Hidden + Always Hidden cleanly pushed off screen.
                hiddenSeparator?.mode = hUnsafe ? .zero : .pushOut
                alwaysHiddenSeparator?.mode = ahUnsafe ? .zero : .parked
            }
        }
        updateIconSymbol()
    }

    /// Recomputes and applies dynamic `pushOutLength` when displays are connected, disconnected, or rescaled.
    func refreshPushOutLength() {
        applyExpansion(
            currentExpansion,
            unsafeSeparators: unsafeSeparators,
            controlIDs: lastControlIDs,
            editorSeparatorMode: editorSeparatorMode
        )
    }

    func ensureIconVisibleFlag() {
        if let iconItem, !iconItem.isVisible {
            iconItem.isVisible = true
            Log.bar.notice("restored FlexBarIcon isVisible flag")
        }
    }

    func setHighlightSuppressed(_ suppressed: Bool) {
        guard let button = iconItem?.button else { return }
        button.isEnabled = !suppressed
    }

    func readPreferredPositions() -> (icon: Double, hidden: Double, alwaysHidden: Double) {
        let d = UserDefaults.standard
        let icon = d.object(forKey: Self.positionKey(BarControlNames.icon)) as? Double ?? 0
        let hidden = d.object(forKey: Self.positionKey(BarControlNames.hiddenSeparator)) as? Double ?? 1
        let ah = d.object(forKey: Self.positionKey(BarControlNames.alwaysHiddenSeparator)) as? Double ?? 10_000
        return (icon, hidden, ah)
    }

    /// Recreates `icon` and `hiddenSeparator` at new Preferred Positions (used during notch rescue).
    /// Preserves `alwaysHiddenSeparator` in place whenever it already exists left of `hidden`, so a stale
    /// `AH` Preferred Position can never jump right of Hidden items and sweep them into Always Hidden.
    func recreateControls(icon: Double, hidden: Double, alwaysHidden: Double,
                          preserveAlwaysHidden: Bool = true) {
        isRecreatingControls = true
        defer { isRecreatingControls = false }

        let currentAH = readPreferredPositions().alwaysHidden
        let ahLeftOfH: Bool = {
            guard let ahFrame = alwaysHiddenSeparator?.cgFrame,
                  let hFrame = hiddenSeparator?.cgFrame else { return true }
            return ahFrame.minX < hFrame.minX
        }()
        let keepAH = preserveAlwaysHidden && alwaysHiddenSeparator != nil && currentAH > hidden && ahLeftOfH

        removeOverflowSeparator()
        teardownIconObserver()
        if let i = iconItem { NSStatusBar.system.removeStatusItem(i) }
        hiddenSeparator?.remove()
        iconItem = nil
        hiddenSeparator = nil
        iconImageView = nil
        lastIconSymbolName = nil

        if !keepAH {
            alwaysHiddenSeparator?.remove()
            alwaysHiddenSeparator = nil
        }

        let d = UserDefaults.standard
        d.set(icon, forKey: Self.positionKey(BarControlNames.icon))
        d.set(hidden, forKey: Self.positionKey(BarControlNames.hiddenSeparator))
        if !keepAH {
            d.set(alwaysHidden, forKey: Self.positionKey(BarControlNames.alwaysHiddenSeparator))
        }

        if keepAH {
            let pushLen = Coordinates.currentPushOutLength()
            let hiddenInitial: CGFloat = currentExpansion == .collapsed ? pushLen : 0
            iconItem = makeIconItem()
            hiddenSeparator = SeparatorItem(
                autosaveName: BarControlNames.hiddenSeparator,
                label: String(localized: "FlexBar Hidden Separator"),
                initialLength: hiddenInitial,
                pushOutLength: pushLen
            )
            observeIconWindow()
        } else {
            createStatusItems()
        }
        applyExpansion(currentExpansion, editorSeparatorMode: editorSeparatorMode)
    }

    func showContextMenu() {
        guard let iconItem, let button = iconItem.button else { return }
        let menu = NSMenu()

        if !isSupportedOSProvider() {
            let notice = NSMenuItem(
                title: String(localized: "This version of macOS isn’t supported yet"),
                action: nil, keyEquivalent: ""
            )
            let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            notice.subtitle = String(localized: "FlexBar can’t hide icons on macOS \(major). An update is on the way.")
            notice.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            notice.isEnabled = false
            menu.addItem(notice)
            menu.addItem(.separator())
        } else if !canManageItemsProvider() {
            let grant = NSMenuItem(
                title: String(localized: "Grant Access…"),
                action: #selector(handleGrantAccess), keyEquivalent: ""
            )
            grant.target = self
            grant.image = NSImage(systemSymbolName: "accessibility", accessibilityDescription: nil)
            menu.addItem(grant)
            menu.addItem(.separator())
        }

        let settings = NSMenuItem(title: String(localized: "Settings…"),
                                  action: #selector(handleOpenSettings), keyEquivalent: "")
        settings.target = self
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settings)

        let quit = NSMenuItem(title: String(localized: "Quit FlexBar"),
                              action: #selector(handleQuit), keyEquivalent: "")
        quit.target = self
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quit)

        iconItem.menu = menu
        button.performClick(nil)
        iconItem.menu = nil
    }

    // MARK: - Private setup

    private func seedAndSanitizeLaunchPositions() {
        let d = UserDefaults.standard
        let iconKey = Self.positionKey(BarControlNames.icon)
        let hiddenKey = Self.positionKey(BarControlNames.hiddenSeparator)
        let ahKey = Self.positionKey(BarControlNames.alwaysHiddenSeparator)

        let firstTimeAH = d.object(forKey: ahKey) == nil
        if d.object(forKey: iconKey) == nil { d.set(0.0, forKey: iconKey) }
        if d.object(forKey: hiddenKey) == nil { d.set(1.0, forKey: hiddenKey) }
        if firstTimeAH {
            d.set(10_000.0, forKey: ahKey)
            BarStore.markFirstRun(defaults: d)
        }

        let current = readPreferredPositions()
        if let fixed = ControlGuard.launchPreferredPositions(
            icon: current.icon, hidden: current.hidden, alwaysHidden: current.alwaysHidden
        ) {
            d.set(fixed.icon, forKey: iconKey)
            d.set(fixed.hidden, forKey: hiddenKey)
            d.set(fixed.alwaysHidden, forKey: ahKey)
            Log.bar.notice("""
                adjusted control positions on launch: icon \(current.icon, privacy: .public)→\(fixed.icon, privacy: .public), \
                hidden \(current.hidden, privacy: .public)→\(fixed.hidden, privacy: .public), \
                alwaysHidden \(current.alwaysHidden, privacy: .public)→\(fixed.alwaysHidden, privacy: .public)
                """)
        }
    }

    private func createStatusItems() {
        // Create in macOS 26 order (`icon -> H -> AH`: earlier created = further right on ties).
        let pushLen = Coordinates.currentPushOutLength()
        let hiddenInitial: CGFloat = currentExpansion == .collapsed ? pushLen : 0
        let alwaysHiddenInitial: CGFloat = currentExpansion == .expanded ? pushLen : 0
        iconItem = makeIconItem()
        hiddenSeparator = SeparatorItem(
            autosaveName: BarControlNames.hiddenSeparator,
            label: String(localized: "FlexBar Hidden Separator"),
            initialLength: hiddenInitial,
            pushOutLength: pushLen
        )
        alwaysHiddenSeparator = SeparatorItem(
            autosaveName: BarControlNames.alwaysHiddenSeparator,
            label: String(localized: "FlexBar Always Hidden Separator"),
            initialLength: alwaysHiddenInitial,
            pushOutLength: pushLen
        )
        observeIconWindow()
    }

    private func makeIconItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = BarControlNames.icon
        item.isVisible = true
        if let button = item.button {
            button.setAccessibilityLabel("FlexBar")
            button.target = self
            button.action = #selector(iconButtonAction(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            let iv = NSImageView()
            iv.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "FlexBar")
            iv.symbolConfiguration = Self.iconSymbolConfig
            iv.imageScaling = .scaleNone
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.setAccessibilityElement(false)
            button.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            ])
            iconImageView = iv
            lastIconSymbolName = "chevron.left"
        }
        return item
    }

    private func updateIconSymbol() {
        let name = currentExpansion == .collapsed ? "chevron.left" : "chevron.right"
        guard name != lastIconSymbolName else { return }
        lastIconSymbolName = name
        iconImageView?.image = NSImage(systemSymbolName: name, accessibilityDescription: "FlexBar")
    }

    private func observeIconWindow() {
        removeOverflowSeparator()
        teardownIconObserver()
        guard let win = iconItem?.button?.window else { return }
        iconWindowObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: win, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onIconWindowMoved?() }
        }
    }

    private func teardownIconObserver() {
        if let token = iconWindowObservation {
            NotificationCenter.default.removeObserver(token)
            iconWindowObservation = nil
        }
    }

    private func installReplicaClickMonitor() {
        replicaMonitor?.invalidate()
        replicaMonitor = EventMonitorPair(
            mask: [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp],
            onGlobal: { [weak self] event in
                guard let self, !SyntheticEventFilter.isFromSelf(event) else { return }
                let replicas = self.replicaIconsProvider()
                guard !replicas.isEmpty else { return }
                switch event.type {
                case .leftMouseDown, .rightMouseDown:
                    let appKitPoint = event.window == nil ? event.locationInWindow : NSEvent.mouseLocation
                    let pt = Coordinates.cgPoint(fromAppKit: appKitPoint)
                    _ = self.replicaTracker.handleGlobalMouseDown(
                        at: pt, timestamp: event.timestamp,
                        isRightClick: event.type == .rightMouseDown,
                        optionHeld: event.modifierFlags.contains(.option),
                        replicaIcons: replicas
                    )
                case .leftMouseUp, .rightMouseUp:
                    let appKitPoint = event.window == nil ? event.locationInWindow : NSEvent.mouseLocation
                    let pt = Coordinates.cgPoint(fromAppKit: appKitPoint)
                    if let synth = self.replicaTracker.handleGlobalMouseUp(
                        at: pt, timestamp: event.timestamp,
                        isRightClick: event.type == .rightMouseUp
                    ) {
                        Log.bar.notice("synthesizing missed replica icon click on display \(synth.displayID)")
                        self.onIconClick?(synth.isRightClick, synth.optionHeld)
                    }
                default:
                    break
                }
            },
            onLocal: { [weak self] event in
                guard let self, event.type == .leftMouseDown || event.type == .rightMouseDown else { return }
                if event.window == self.iconItem?.button?.window {
                    self.replicaTracker.handleDeliveredLocalMouseDown(timestamp: event.timestamp)
                }
            }
        )
    }

    @objc private func iconButtonAction(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { return }
        if replicaTracker.shouldIgnoreLateAction(eventTimestamp: event.timestamp) { return }
        let isRight = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        let isOption = event.modifierFlags.contains(.option)
        onIconClick?(isRight, isOption)
    }

    @objc private func handleGrantAccess() { onOpenOnboarding?() }
    @objc private func handleOpenSettings() { onOpenSettings?() }
    @objc private func handleQuit() { NSApp.terminate(nil) }
}

/// Layer-only empty view used for separator replicants on full-screen Spaces and secondary displays.
/// Returning a non-`NSStatusItemReplicantView` view keeps the replicant's `pushOutLength` geometry intact while
/// skipping AppKit's full-width Retina bitmap + shadow rasterization (`_redrawReplicantSnapshot:sourceView:`),
/// which otherwise leaks ~2.2 MB per full-screen transition due to a macOS 26.2 `NSSceneStatusItem` retention bug.
private final class EmptySeparatorReplicantView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
}

/// Manages a macOS 26 H / AH separator status item.
@MainActor
private final class SeparatorItem: NSObject {
    enum Mode: Equatable {
        /// Dynamic screen-spanning width: pushes everything to the left off screen.
        case pushOut
        /// Off-screen idle (`length = 0`, natural 16 pt width): minimal `16 KB` surface while `H` already pushes items out.
        case parked
        /// `length = 0`, narrowed to 1 pt where possible (the system leaves a 16 pt gap by default).
        case zero
        /// Thin vertical line in the layout editor (`length = 8`).
        case line
    }

    static let zeroWidth: CGFloat = 1
    static let lineLength: CGFloat = 8

    let item: NSStatusItem
    var pushOutLength: CGFloat {
        didSet {
            if mode == .pushOut, abs(pushOutLength - oldValue) > 0.5 {
                apply()
            }
        }
    }

    private var targetNarrowWidth: CGFloat? {
        switch mode {
        case .zero: Self.zeroWidth
        case .line: Self.lineLength
        case .pushOut, .parked, nil: nil
        }
    }

    var mode: Mode? {
        didSet {
            if mode != oldValue, targetNarrowWidth != nil {
                gaveUpNarrowing = false
                reapplyTimes.removeAll()
            }
            if mode != oldValue {
                apply()
            } else if let target = targetNarrowWidth,
                      let width = item.button?.window?.frame.width,
                      width > target + 0.5,
                      !gaveUpNarrowing {
                narrow(to: target)
            }
        }
    }

    /// The window's content view has the constraint
    /// `NSStatusBarContentView.width == button.superview.width + 16`,
    /// which leaves a 16 pt gap even at length 0. Deactivate it and set the window content width to 1.
    /// If it can't be found, keep the 16 pt.
    private var gapConstraint: NSLayoutConstraint?
    private var resizeObserver: NSObjectProtocol?
    private var reapplyTimes: [ContinuousClock.Instant] = []
    private var gaveUpNarrowing = false

    private static let setDelegateSelector = NSSelectorFromString("setDelegate:")
    private static let removeAllReplicantsSelector = NSSelectorFromString("_removeAllReplicants")

    init(autosaveName: String, label: String, initialLength: CGFloat, pushOutLength: CGFloat) {
        self.pushOutLength = pushOutLength
        item = NSStatusBar.system.statusItem(withLength: initialLength)
        super.init()
        if item.responds(to: Self.setDelegateSelector) {
            _ = item.perform(Self.setDelegateSelector, with: self)
        }
        item.autosaveName = autosaveName
        item.isVisible = true
        if let button = item.button {
            button.setAccessibilityLabel(label)
            (button.cell as? NSButtonCell)?.highlightsBy = []
        }
        if let window = item.button?.window {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowDidResize() }
            }
        }
    }

    @objc(createReplicantViewOfStatusItem:)
    func createReplicantView(of statusItem: NSStatusItem) -> NSView? {
        EmptySeparatorReplicantView(frame: .zero)
    }

    func remove() {
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }
        if item.responds(to: Self.setDelegateSelector) {
            _ = item.perform(Self.setDelegateSelector, with: nil)
        }
        if item.responds(to: Self.removeAllReplicantsSelector) {
            _ = item.perform(Self.removeAllReplicantsSelector)
        }
        NSStatusBar.system.removeStatusItem(item)
    }

    var cgFrame: CGRect? {
        item.button?.window.map { Coordinates.cgRect(fromAppKit: $0.frame) }
    }

    private func apply() {
        guard let mode, let button = item.button else { return }
        switch mode {
        case .pushOut:
            restoreGap()
            if button.image != nil { button.image = nil }
            if button.isEnabled { button.isEnabled = false }
            if abs(item.length - pushOutLength) > 0.5 { item.length = pushOutLength }
        case .parked:
            restoreGap()
            if button.image != nil { button.image = nil }
            if button.isEnabled { button.isEnabled = false }
            if item.length != 0 { item.length = 0 }
        case .line:
            if button.image !== Self.lineImage { button.image = Self.lineImage }
            // Keep enabled, or the line is drawn in the faded disabled color; with no action, clicks do nothing.
            if !button.isEnabled { button.isEnabled = true }
            if item.length != Self.lineLength { item.length = Self.lineLength }
            narrow(to: Self.lineLength)
        case .zero:
            if button.image != nil { button.image = nil }
            if button.isEnabled { button.isEnabled = false }
            if item.length != 0 { item.length = 0 }
            narrow(to: Self.zeroWidth)
        }
    }

    private func narrow(to targetWidth: CGFloat) {
        guard !gaveUpNarrowing, let button = item.button, let window = button.window else { return }
        if gapConstraint == nil {
            let constraints = window.contentView?.constraintsAffectingLayout(for: .horizontal) ?? []
            gapConstraint = constraints.first {
                $0.secondItem === button.superview
                    && $0.firstAttribute == .width
                    && $0.secondAttribute == .width
                    && $0.constant > 0
            } ?? constraints.first { $0.secondItem === button.superview }
        }
        guard let gapConstraint else { return }
        gapConstraint.isActive = false
        var size = window.frame.size
        size.width = targetWidth
        window.setContentSize(size)
    }

    private func restoreGap() {
        guard let gapConstraint, !gapConstraint.isActive else { return }
        gapConstraint.isActive = true
    }

    /// The system may restore the window's +16 pt gap when it re-lays out the menu bar: narrow it again in `.zero` or `.line`.
    /// If the system reverts it more than 10 times within 1 second, give up narrowing to avoid fighting it.
    private func windowDidResize() {
        guard let target = targetNarrowWidth, !gaveUpNarrowing,
              let width = item.button?.window?.frame.width, width > target + 0.5 else { return }
        let now = ContinuousClock.now
        reapplyTimes = reapplyTimes.filter { now - $0 < .seconds(1) } + [now]
        if reapplyTimes.count > 10 {
            gaveUpNarrowing = true
            restoreGap()
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let currentTarget = self.targetNarrowWidth else { return }
                self.narrow(to: currentTarget)
            }
        }
    }

    /// 1 pt x 14 pt rounded vertical line whose color follows the appearance (`secondaryLabelColor`).
    static let lineImage: NSImage = {
        let image = NSImage(size: NSSize(width: 1, height: 14), flipped: false) { rect in
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 0.5, yRadius: 0.5).fill()
            return true
        }
        image.isTemplate = false
        return image
    }()
}
