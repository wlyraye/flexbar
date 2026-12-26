import AppKit
import FlexBarKit
import Foundation
import Observation

/// Presentation phase of the Settings → Layout editor.
enum LayoutEditorPhase: Equatable {
    case needsPermission
    case loading
    case noWindows
    case controlsMissing
    case ready
}

/// Single central coordinator for FlexBar v2.
///
/// Connects `StatusBarHost`, `StatusBarScanner`, `DragSynthesizer`, `IconSnapshotter`, `BarStore`, and
/// `BarStateMachine` through a clean unidirectional flow with zero cross-controller callback loops.
@MainActor
@Observable
final class BarCoordinator {
    let permissions: PermissionCenter
    let preferences: UserPreferences
    let scanner = StatusBarScanner()
    let drag = DragSynthesizer()
    let snapshotter = IconSnapshotter(cacheDirectory: IconSnapshotter.defaultCacheDirectory)
    let store = BarStore()
    let host = StatusBarHost()

    private(set) var state = BarStateMachine()
    private(set) var displayLayout: BarLayout = [:]
    private(set) var editorPhase: LayoutEditorPhase = .loading
    private(set) var isArrangingDrop = false
    private(set) var pendingDropIDs: Set<CGWindowID> = []
    private(set) var obscuredIDs: Set<CGWindowID> = []
    private(set) var obscuredCount = 0
    private(set) var editorErrorMessage: String?
    private(set) var isEditorRetrying = false

    @ObservationIgnored var onOpenSettings: ((String?) -> Void)?
    @ObservationIgnored var onOpenOnboarding: (() -> Void)?
    @ObservationIgnored var isSettingsWindowKey: () -> Bool = { false }
    @ObservationIgnored var onYieldEditorToIcon: (() -> Void)?
    @ObservationIgnored var onPresenceChanged: ((Bool) -> Void)?

    @ObservationIgnored private var stableLayout: BarLayout = [:]
    @ObservationIgnored private var editorSeparatorMode: StatusBarHost.EditorSeparatorMode = .line
    @ObservationIgnored private var pendingEditorPlan: EditorSeparatorPlan = .showAlwaysHiddenDivider
    @ObservationIgnored private var consideredNewIDs: Set<CGWindowID> = []
    @ObservationIgnored private var wedgedAttempts: [CGWindowID: Int] = [:]
    @ObservationIgnored private var commandDragDetector = CommandDragDetector()
    @ObservationIgnored private var recentUserDragUntil: ContinuousClock.Instant?
    @ObservationIgnored private var commandDragMonitor: EventMonitorPair?
    @ObservationIgnored private var presenceObserver: PresenceObserver?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var spaceObserver: NSObjectProtocol?
    @ObservationIgnored private var spaceChangeCooldownUntil: ContinuousClock.Instant?
    @ObservationIgnored private var backgroundDragCooldownUntil: ContinuousClock.Instant?
    @ObservationIgnored private var watchdogTimer: Timer?
    @ObservationIgnored private var sweepTask: Task<Void, Never>?
    @ObservationIgnored private var isSweepRunning = false
    @ObservationIgnored private var pendingSweepDelay: Duration?
    @ObservationIgnored private var editorLifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var editorRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var errorDismissTask: Task<Void, Never>?
    private(set) var editorGeneration = 0
    private(set) var hasCompletedInitialEditorPass = false
    @ObservationIgnored var isLayoutTabSelected = true
    @ObservationIgnored private var enteringGeneration: Int?
    @ObservationIgnored private var isEditorSessionRequested = false
    @ObservationIgnored private var dropQueue: [(item: BarItem, section: BarSection, index: Int, generation: Int)] = []
    @ObservationIgnored private var lastDisplaySignature = DisplaySignature.current()
    @ObservationIgnored private var lastObservedBarSignature: [BarWindowSignature] = []
    @ObservationIgnored private var rescueAttempts = 0
    @ObservationIgnored private var lastRescueTime: ContinuousClock.Instant?
    @ObservationIgnored private var lastBackgroundScreenRecordingCheck: ContinuousClock.Instant?

    /// Tracks window membership, ownership, and left-to-right ordering without reacting to harmless 1-2 pt width ticks.
    private struct BarWindowSignature: Equatable {
        var windowID: CGWindowID
        var bundleID: String?
    }

    var isSupportedOS: Bool { permissions.isSupportedOS }

    init() {
        #if DEBUG
        let simUnsupported = ProcessInfo.processInfo.environment["FLEXBAR_TEST_UNSUPPORTED_OS"] == "1"
        #else
        let simUnsupported = false
        #endif
        let supported = OSSupport.evaluate(simulateUnsupported: simUnsupported) == .supported
        self.permissions = PermissionCenter(isSupportedOS: supported)
        self.preferences = UserPreferences()
        wireDependencies()
    }

    func start() {
        if !permissions.screenRecordingGranted {
            snapshotter.purgeAll()
        }
        guard isSupportedOS else {
            host.installNoticeOnly()
            return
        }
        host.installManaged()
        installRuntimeMonitors()
        if permissions.capabilities.canCapturePreviews {
            Task { @MainActor in
                await snapshotter.loadCacheIfNeeded()
                permissions.refreshScreenRecording()
            }
        }
        Task { @MainActor in
            await settleAndRefresh()
            if preferences.hasCompletedOnboarding,
               permissions.capabilities.canManageItems,
               !scanner.items.isEmpty,
               currentControls() == nil {
                Log.bar.notice("FlexBar controls missing from menu bar on launch; opening Settings for Menu Bar recovery")
                onOpenSettings?(SettingsTab.layout.rawValue)
            }
            scheduleArrangementSweep(delay: .milliseconds(500))
        }
    }

    /// Shuts down drag synthesis first, then flushes pending user-drag memory once no drag is in flight.
    func prepareForTermination() -> Bool {
        snapshotter.cancelInFlight()
        sweepTask?.cancel()
        sweepTask = nil
        pendingSweepDelay = nil
        editorLifecycleTask?.cancel()
        editorLifecycleTask = nil
        editorRefreshTask?.cancel()
        editorRefreshTask = nil
        errorDismissTask?.cancel()
        errorDismissTask = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }

        host.removeOverflowSeparator()
        drag.beginShutdown()
        if !drag.isBusy && !DragEventGate.isPosting {
            flushPendingMemorySynchronously()
            return true
        }
        return false
    }

    func waitForIdleBeforeTermination() async {
        _ = await drag.waitUntilIdle(timeout: .seconds(5))
        // Never split an active CGEvent mouseDown/mouseUp pair even if the drag took slightly longer.
        let gateDeadline = ContinuousClock.now + .seconds(2)
        while DragEventGate.isPosting && ContinuousClock.now < gateDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        flushPendingMemorySynchronously()
    }

    // MARK: - Inline Bar Interaction

    func handleIconClick(isRightClick: Bool, optionHeld: Bool) {
        _ = state.presence.confirmPresent()
        onPresenceChanged?(false)
        if isRightClick || !isSupportedOS {
            host.showContextMenu()
            return
        }
        switch state.decideIconClick(settingsWindowKey: isSettingsWindowKey()) {
        case .ignoreBecauseSettingsIsFocused:
            return
        case .yieldBackgroundEditorAndToggle:
            // Bar is currently expanded (.expandedAll); yielding collapses it cleanly in a single transition.
            onYieldEditorToIcon?()
            endEditingLayout(restoring: .collapsed)
            return
        case .proceedNormally:
            break
        }
        let next = state.toggleInline()
        applyCurrentExpansion()
        Task { @MainActor in
            await settleAndRefresh()
            if next == .collapsed {
                scheduleArrangementSweep(delay: .milliseconds(300))
            }
        }
    }

    // MARK: - Settings Layout Editor

    func beginEditingLayout() {
        guard isSupportedOS, !isEditorSessionRequested else { return }
        isEditorSessionRequested = true
        hasCompletedInitialEditorPass = false
        editorGeneration += 1
        let generation = editorGeneration
        editorLifecycleTask?.cancel()
        editorRefreshTask?.cancel()

        permissions.refresh()
        if !permissions.capabilities.canManageItems {
            editorPhase = .needsPermission
            startEditorRefreshLoop(generation: generation)
            return
        }

        // Show the board right away from the latest scan (plus cached previews) instead of waiting for bar expansion;
        // the active editing pass below refines it once the bar finishes expanding.
        if !scanner.items.isEmpty, scanner.activeDisplay != nil, currentControls() != nil {
            updateDisplayLayout()
        } else if displayLayout.values.allSatisfy(\.isEmpty) {
            editorPhase = .loading
        }

        editorLifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.enterActiveEditing(generation: generation)
        }
    }

    func endEditingLayout(restoring target: ExpansionState = .collapsed) {
        isEditorSessionRequested = false
        hasCompletedInitialEditorPass = false
        editorGeneration += 1
        editorLifecycleTask?.cancel()
        editorLifecycleTask = nil
        editorRefreshTask?.cancel()
        editorRefreshTask = nil
        errorDismissTask?.cancel()
        errorDismissTask = nil
        editorErrorMessage = nil
        isEditorRetrying = false

        // Discard unstarted queued drops so they cannot execute or mutate expansion after leaving Layout.
        dropQueue.removeAll()
        pendingDropIDs.removeAll()

        host.removeOverflowSeparator()
        snapshotter.clear()
        AppIconCache.shared.clear()
        guard state.isEditingLayout else { return }
        editorSeparatorMode = .line
        pendingEditorPlan = .showAlwaysHiddenDivider
        state.endEditing(restoring: target)
        applyCurrentExpansion()
        Task { @MainActor in
            await settleAndRefresh()
            if target == .collapsed {
                scheduleArrangementSweep(delay: .milliseconds(350))
            }
        }
    }

    func refreshEditorNow() {
        guard isSupportedOS, isEditorSessionRequested else { return }
        let generation = editorGeneration
        Task { @MainActor in
            guard generation == editorGeneration, enteringGeneration != generation else { return }
            permissions.refresh()
            if !permissions.capabilities.canManageItems {
                editorPhase = .needsPermission
                return
            }
            if !state.isEditingLayout {
                await enterActiveEditing(generation: generation)
                return
            }
            isEditorRetrying = editorPhase == .noWindows || editorPhase == .controlsMissing
            defer { if generation == editorGeneration { isEditorRetrying = false } }
            await scanner.refresh(forceOwnershipRead: true)
            guard isActiveEditor(generation) else { return }
            updateDisplayLayout()
            await refreshSnapshotsIfPermitted(generation: generation, force: false)
            if isActiveEditor(generation) {
                hasCompletedInitialEditorPass = true
            }
        }
    }

    func enqueueDrop(windowID: CGWindowID, to section: BarSection, at index: Int, generation: Int) {
        guard isActiveEditor(generation) else { return }
        let item = BarSection.allCases
            .flatMap { displayLayout[$0, default: []] }
            .first(where: { $0.windowID == windowID })
        guard let item, item.isMovable, pendingDropIDs.insert(windowID).inserted else { return }
        dropQueue.append((item, section, index, generation))
        guard !isArrangingDrop else { return }
        Task { @MainActor in await drainDropQueue() }
    }

    private func enterActiveEditing(generation: Int) async {
        guard isEditorSessionRequested, editorGeneration == generation, enteringGeneration != generation else { return }
        enteringGeneration = generation
        defer { if enteringGeneration == generation { enteringGeneration = nil } }
        host.removeOverflowSeparator()
        if state.expansion != .collapsed {
            // Capture missing Hidden glyphs while the user still has them expanded. The editor's
            // overflow cutoff can make their windows unavailable for the rest of this session.
            if state.expansion == .expanded, permissions.capabilities.canCapturePreviews,
               isLayoutTabSelected {
                let current = scanner.quickSnapshot()
                if let display = current.display,
                   let controls = WindowListParser.locateControls(in: current.items, frames: host.controlFrames) {
                    let layout = SectionPartitioner.partition(current.items, controls: controls)
                    let visible = layout[.hidden, default: []].filter {
                        $0.isOnScreen && display.frame.contains($0.frame) && snapshotter.snapshot(for: $0) == nil
                    }
                    if !visible.isEmpty {
                        await snapshotter.captureOnDemand(items: visible, displayID: display.id)
                        guard isEditorSessionRequested, editorGeneration == generation, !Task.isCancelled else { return }
                    }
                }
            }
            state.setExpansion(.collapsed)
            applyCurrentExpansion()
            await settleAndRefresh(forceOwnershipRead: true)
        } else {
            await scanner.refresh(forceOwnershipRead: true)
        }
        guard isEditorSessionRequested, editorGeneration == generation else { return }
        captureStableLayoutIfReliable()
        state.beginEditing()
        await applyEditorSeparatorPlan(pendingEditorPlan, generation: generation)
        await settleAndRefresh()
        guard isEditorSessionRequested, editorGeneration == generation else { return }
        updateDisplayLayout()
        await compactEditorSeparatorsIfCrowded(generation: generation)
        await refreshSnapshotsIfPermitted(generation: generation)
        if isEditorSessionRequested, editorGeneration == generation {
            hasCompletedInitialEditorPass = true
        }
        startEditorRefreshLoop(generation: generation)
    }

    private func startEditorRefreshLoop(generation: Int) {
        // A late completion from an old Layout tab must never cancel a newer session's refresh loop.
        guard isEditorSessionRequested, editorGeneration == generation, !drag.isShuttingDown else { return }
        editorRefreshTask?.cancel()
        editorRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled,
                      self.isEditorSessionRequested, self.editorGeneration == generation else { break }
                guard !self.isArrangingDrop, !self.drag.isBusy else { continue }

                self.permissions.refresh()
                if !self.permissions.capabilities.canManageItems {
                    self.editorPhase = .needsPermission
                    continue
                }
                if !self.state.isEditingLayout {
                    await self.enterActiveEditing(generation: generation)
                    break
                }
                let retrying = self.editorPhase == .noWindows || self.editorPhase == .controlsMissing
                if retrying { self.isEditorRetrying = true }
                await self.scanner.refresh()
                if retrying { self.isEditorRetrying = false }
                guard self.isEditorSessionRequested, self.editorGeneration == generation else { break }
                self.updateDisplayLayout()
                await self.compactEditorSeparatorsIfCrowded(generation: generation)
                await self.refreshSnapshotsIfPermitted(generation: generation, force: false)
            }
        }
    }

    private func showEditorError(_ message: String) {
        editorErrorMessage = message
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.editorErrorMessage = nil
        }
    }

    // MARK: - Arrangement & Memory Sweep

    func scheduleArrangementSweep(delay: Duration? = nil) {
        guard isSupportedOS, !drag.isShuttingDown else { return }
        let wait: Duration
        if let delay {
            wait = delay
        } else if let until = recentUserDragUntil, ContinuousClock.now < until {
            wait = .milliseconds(50)
        } else {
            wait = .milliseconds(400)
        }

        // Never cancel an actively running sweep (which would abort in-flight synthetic drags mid-settle and loop).
        if isSweepRunning {
            if let existing = pendingSweepDelay {
                pendingSweepDelay = min(existing, wait)
            } else {
                pendingSweepDelay = wait
            }
            return
        }

        sweepTask?.cancel()
        sweepTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: wait)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.runArrangementSweep()
        }
    }

    private var isInSpaceChangeCooldown: Bool {
        guard let until = spaceChangeCooldownUntil else { return false }
        return ContinuousClock.now < until
    }

    private var isInBackgroundDragCooldown: Bool {
        guard let until = backgroundDragCooldownUntil else { return false }
        return ContinuousClock.now < until
    }

    private func runArrangementSweep() async {
        guard isSupportedOS, !isSweepRunning, !drag.isShuttingDown, !host.isRecreatingControls else { return }
        // An editor transaction has no sweep completion handler to drain pendingSweepDelay.
        if drag.isBusy {
            if !state.isEditingLayout { scheduleArrangementSweep(delay: .milliseconds(300)) }
            return
        }
        if let until = spaceChangeCooldownUntil, ContinuousClock.now < until {
            scheduleArrangementSweep(delay: (until - ContinuousClock.now) + .milliseconds(100))
            return
        }
        isSweepRunning = true
        defer {
            isSweepRunning = false
            if let nextDelay = pendingSweepDelay, !drag.isShuttingDown {
                pendingSweepDelay = nil
                scheduleArrangementSweep(delay: nextDelay)
            }
        }
        permissions.refresh(includeScreenRecording: false)
        await scanner.refresh()

        if let until = spaceChangeCooldownUntil, ContinuousClock.now < until {
            scheduleArrangementSweep(delay: (until - ContinuousClock.now) + .milliseconds(100))
            return
        }

        guard let initialDisplay = scanner.activeDisplay, let initialControls = currentControls() else { return }

        // 1. Check icon visibility / notch crowding first.
        if await handleVisibilityIfNeeded(controls: initialControls, items: scanner.items, display: initialDisplay) {
            return
        }

        guard let display = scanner.activeDisplay, let controls = currentControls() else { return }
        let items = scanner.items

        // 2. Repair AH < H < Icon control order if disturbed.
        if permissions.capabilities.canManageItems, state.allowsBackgroundArrangement, !isInBackgroundDragCooldown {
            let step = ControlGuard.nextRepairStep(controls: controls, items: items, displayBounds: display.frame)
            if case .move = step {
                await repairControlOrder(displayBounds: display.frame)
                lastObservedBarSignature = barSignature(from: scanner.items)
                return
            }
        }

        // 3. Trustworthy layout observation & memory persistence.
        guard permissions.capabilities.canManageItems, !state.isEditingLayout, !HIDMouseState.isAnyButtonDown else {
            return
        }
        guard LayoutPlanner.isReliableSnapshot(items: items, controls: controls, displayBounds: display.frame) else {
            return
        }

        store.migrateIdentities(items)
        let layout = SectionPartitioner.partition(items, controls: controls)
        if state.expansion == .collapsed {
            stableLayout = layout
        }
        let obscured = Set(items.filter { ControlGuard.isObscured($0, displayBounds: display.frame) }.map(\.windowID))
        let allWedgedItems = state.expansion == .collapsed ? SectionPartitioner.wedgedBetweenHiddenAndIcon(items, controls: controls) : []
        let allWedgedIDs = Set(allWedgedItems.map(\.windowID))
        // Prune attempt counts for items that are no longer wedged; try at most once per window until the next user drag.
        wedgedAttempts = wedgedAttempts.filter { allWedgedIDs.contains($0.key) }
        let wedgedItems = allWedgedItems.filter { wedgedAttempts[$0.windowID, default: 0] < 1 }
        let wedgedIDs = allWedgedIDs

        var newItemIDs: Set<CGWindowID> = []
        var newItemsToMove: [BarItem] = []
        if state.expansion == .collapsed {
            let newDecision = store.decideNewItems(layout: layout, considered: consideredNewIDs)
            consideredNewIDs.formUnion(newDecision.considered)
            newItemsToMove = newDecision.toMoveToHidden
            newItemIDs = Set(newItemsToMove.map(\.windowID))
        }

        let canMoveNow = state.allowsBackgroundArrangement && !isInBackgroundDragCooldown
        let outcome = store.observe(
            layout: layout,
            obscured: obscured,
            wedged: wedgedIDs,
            movedByFlexBar: drag.takeMovedWindowIDs(),
            skipping: newItemIDs,
            restoreEnabled: preferences.keepItemSections,
            canMove: canMoveNow
        )

        if !outcome.userMoves.isEmpty {
            Log.memory.notice("recorded \(outcome.userMoves.count) user section move(s)")
        }
        lastObservedBarSignature = barSignature(from: items)
        guard canMoveNow else { return }

        // 4. Execute planned moves: wedged boundary alignments, new items, section restores, and LIS hidden-order restores.
        enum PlanKind {
            case alignWedged
            case newItem
            case restoreSection(BarSection)
            case reorderHidden

            var label: String {
                switch self {
                case .alignWedged: "align-wedged"
                case .newItem: "new-item"
                case .restoreSection(let section): "restore-\(section.rawValue)"
                case .reorderHidden: "reorder-hidden"
                }
            }
        }

        var plans: [(item: BarItem, target: MoveTarget, anchor: DragAnchor, kind: PlanKind)] = []
        let excludeWedged = wedgedIDs

        for item in wedgedItems {
            let target: MoveTarget
            if let id = item.identity {
                target = SectionMemory.hiddenDestination(
                    for: id, in: layout, controls: controls,
                    hiddenOrder: store.memory.hiddenOrder, excluding: excludeWedged
                )
            } else {
                target = SectionMemory.boundaryDestination(for: .hidden, controls: controls)
            }
            plans.append((item, target, .preferItem, .alignWedged))
        }

        for item in newItemsToMove {
            plans.append((item, SectionMemory.boundaryDestination(for: .hidden, controls: controls), .flexBarIcon, .newItem))
        }

        for restore in outcome.toRestore {
            let target: MoveTarget = restore.target == .hidden
                ? SectionMemory.hiddenDestination(for: restore.identity, in: layout, controls: controls,
                                                  hiddenOrder: store.memory.hiddenOrder, excluding: [restore.item.windowID])
                : SectionMemory.boundaryDestination(for: restore.target, controls: controls)
            plans.append((restore.item, target, .flexBarIcon, .restoreSection(restore.target)))
        }

        let orderedMoves = SectionMemory.planHiddenOrderMoves(
            toReorder: outcome.toReorder,
            in: layout,
            controls: controls,
            hiddenOrder: store.memory.hiddenOrder
        )
        for move in orderedMoves {
            plans.append((move.restore.item, move.target, .flexBarIcon, .reorderHidden))
        }

        guard !plans.isEmpty else { return }

        do {
            try await drag.runTransaction {
                for plan in plans {
                    guard self.state.allowsBackgroundArrangement,
                          !self.isInSpaceChangeCooldown,
                          !self.isInBackgroundDragCooldown else { break }
                    do {
                        try await self.drag.move(
                            plan.item.windowID, to: plan.target, displayBounds: display.frame,
                            anchor: plan.anchor, yieldingToMenus: true, maxAttempts: 1
                        )
                        Log.memory.notice("\(plan.kind.label, privacy: .public): moved \(plan.item.bundleID ?? "?", privacy: .public)")
                        switch plan.kind {
                        case .alignWedged:
                            self.wedgedAttempts.removeValue(forKey: plan.item.windowID)
                        case .newItem:
                            self.consideredNewIDs.insert(plan.item.windowID)
                            if let identity = plan.item.identity {
                                self.store.remember([identity], seeding: false)
                            }
                            self.store.recordExplicit(plan.item, in: .hidden, among: self.scanner.items)
                        case .restoreSection:
                            self.store.markRestoreAttempted(plan.item.windowID)
                        case .reorderHidden:
                            self.store.markOrderRestoreAttempted(plan.item.windowID)
                        }
                    } catch is CancellationError {
                        break
                    } catch DragError.mouseButtonHeld, DragError.userInteracting {
                        // No attempt is consumed when the user takes over. Rebuild the plan from a fresh scan.
                        self.scheduleArrangementSweep(delay: .seconds(1))
                        break
                    } catch DragError.iconUnavailable, DragError.shuttingDown {
                        break
                    } catch {
                        // Record the failed attempt, enter a cooldown, and abort remaining background drags so
                        // FlexBar can never fight the user's cursor in a retry cascade.
                        Log.memory.error("\(plan.kind.label, privacy: .public) failed: \(error, privacy: .public)")
                        switch plan.kind {
                        case .alignWedged:
                            self.wedgedAttempts[plan.item.windowID, default: 0] += 1
                        case .newItem:
                            self.consideredNewIDs.insert(plan.item.windowID)
                        case .restoreSection:
                            self.store.markRestoreAttempted(plan.item.windowID)
                        case .reorderHidden:
                            self.store.markOrderRestoreAttempted(plan.item.windowID)
                        }
                        self.backgroundDragCooldownUntil = ContinuousClock.now + .seconds(10)
                        break
                    }
                }
            }
        } catch {
            Log.memory.error("arrangement transaction aborted: \(error, privacy: .public)")
        }

        await scanner.refresh()
        lastObservedBarSignature = barSignature(from: scanner.items)
    }

    /// Synchronous read-only observation used right before app termination.
    private func flushPendingMemorySynchronously() {
        guard isSupportedOS, permissions.capabilities.canManageItems, !state.isEditingLayout,
              !host.isRecreatingControls else { return }
        let snap = scanner.quickSnapshot()
        guard let display = snap.display,
              let controls = WindowListParser.locateControls(in: snap.items, frames: host.controlFrames),
              LayoutPlanner.isReliableSnapshot(items: snap.items, controls: controls, displayBounds: display.frame)
        else { return }

        let layout = SectionPartitioner.partition(snap.items, controls: controls)
        let obscured = Set(snap.items.filter { ControlGuard.isObscured($0, displayBounds: display.frame) }.map(\.windowID))
        let wedged = state.expansion == .collapsed
            ? Set(SectionPartitioner.wedgedBetweenHiddenAndIcon(snap.items, controls: controls).map(\.windowID))
            : []
        _ = store.observe(
            layout: layout, obscured: obscured, wedged: wedged,
            movedByFlexBar: drag.takeMovedWindowIDs(),
            restoreEnabled: preferences.keepItemSections,
            canMove: false
        )
    }

    // MARK: - Private helpers

    private func wireDependencies() {
        permissions.onScreenRecordingRevoked = { [weak self] in self?.snapshotter.purgeAll() }
        scanner.controlFrames = { [weak self] in self?.host.controlFrames }
        scanner.ownWindowIDs = { [weak self] in self?.host.ownHostWindowIDs ?? [] }
        scanner.onScanCompleted = { [weak self] changed in
            guard let self, changed, !self.drag.isBusy, self.state.allowsBackgroundArrangement else { return }
            let sig = self.barSignature(from: self.scanner.items)
            guard sig != self.lastObservedBarSignature else { return }
            self.lastObservedBarSignature = sig
            self.scheduleArrangementSweep(delay: .milliseconds(350))
        }

        drag.controlIDs = { [weak self] in self?.currentControls() }
        drag.controlFrames = { [weak self] in self?.host.controlFrames }
        drag.onPostingChanged = { [weak self] posting in
            self?.host.setHighlightSuppressed(posting)
        }

        host.replicaIconsProvider = { [weak self] in self?.scanner.replicaIconFrames ?? [:] }
        host.canManageItemsProvider = { [weak self] in self?.permissions.capabilities.canManageItems ?? false }
        host.isSupportedOSProvider = { [weak self] in self?.isSupportedOS ?? false }
        host.onIconClick = { [weak self] isRight, opt in
            self?.handleIconClick(isRightClick: isRight, optionHeld: opt)
        }
        host.onOpenSettings = { [weak self] in self?.onOpenSettings?(nil) }
        host.onOpenOnboarding = { [weak self] in self?.onOpenOnboarding?() }
        host.onIconWindowMoved = { [weak self] in
            guard let self, !self.drag.isBusy, !self.isSweepRunning,
                  !self.host.isRecreatingControls, !self.state.isEditingLayout else { return }
            self.scheduleArrangementSweep(delay: .milliseconds(300))
        }
    }

    private func installRuntimeMonitors() {
        presenceObserver = PresenceObserver { [weak self] reason, active in
            guard let self else { return }
            let changed = active ? self.state.presence.begin(reason) : self.state.presence.end(reason)
            if changed {
                self.onPresenceChanged?(self.state.presence.isAway)
                if !self.state.presence.isAway {
                    self.scheduleArrangementSweep(delay: .milliseconds(400))
                }
            }
        }

        commandDragMonitor = EventMonitorPair(
            mask: [.leftMouseDown, .leftMouseUp],
            onGlobal: { [weak self] event in self?.handleUserDragEvent(event) },
            onLocal: { [weak self] event in self?.handleUserDragEvent(event) }
        )

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let sig = DisplaySignature.current()
                guard sig != self.lastDisplaySignature else { return }
                self.lastDisplaySignature = sig
                self.snapshotter.cancelInFlight()
                Log.bar.notice("display configuration changed; rescanning")
                self.host.refreshPushOutLength()
                Task { @MainActor in
                    await self.scanner.refresh()
                    if self.state.isEditingLayout { self.updateDisplayLayout() }
                    self.scheduleArrangementSweep(delay: .milliseconds(300))
                }
            }
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.spaceChangeCooldownUntil = ContinuousClock.now + .milliseconds(1200)
                self.scheduleArrangementSweep(delay: .milliseconds(1300))
            }
        }

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.state.presence.isAway else { return }
                // Only preflight Screen Recording in the background at most once per minute while cached previews exist,
                // avoiding continuous 2-second TCC IPC + CFPrefsD traffic during idle use.
                if self.permissions.screenRecordingGranted,
                   !self.isEditorSessionRequested,
                   !self.snapshotter.cachedByIdentity.isEmpty {
                    let now = ContinuousClock.now
                    if self.lastBackgroundScreenRecordingCheck.map({ now - $0 >= .seconds(60) }) ?? true {
                        self.lastBackgroundScreenRecordingCheck = now
                        self.permissions.refreshScreenRecording()
                    }
                }
                self.host.ensureIconVisibleFlag()
                guard !self.drag.isBusy, !self.isSweepRunning, !self.state.isEditingLayout,
                      !self.isInSpaceChangeCooldown else { return }
                let snap = self.scanner.quickSnapshot()
                if let display = snap.display,
                   let controls = WindowListParser.locateControls(in: snap.items, frames: self.host.controlFrames) {
                    let diag = ControlGuard.diagnoseVisibility(
                        controls: controls, items: snap.items,
                        displayBounds: display.frame, notchRightX: display.notchRightX
                    )
                    if diag != .ok {
                        self.scheduleArrangementSweep(delay: .milliseconds(100))
                        return
                    }
                    // Detect newly launched / relaunched / repositioned menu bar items even when FlexBarIcon didn't move.
                    if self.state.allowsBackgroundArrangement {
                        let sig = self.barSignature(from: snap.items)
                        if sig != self.lastObservedBarSignature {
                            self.lastObservedBarSignature = sig
                            self.scheduleArrangementSweep(delay: .milliseconds(300))
                        }
                    }
                }
            }
        }
    }

    private func barSignature(from items: [BarItem]) -> [BarWindowSignature] {
        items
            .sorted { ($0.frame.minX, $0.windowID) < ($1.frame.minX, $1.windowID) }
            .map { BarWindowSignature(windowID: $0.windowID, bundleID: $0.bundleID) }
    }

    private func handleUserDragEvent(_ event: NSEvent) {
        let synthetic = SyntheticEventFilter.isFromSelf(event)
        switch event.type {
        case .leftMouseDown:
            let pt = Coordinates.cgPoint(fromAppKit: NSEvent.mouseLocation)
            commandDragDetector.handleMouseDown(
                point: pt,
                commandHeld: event.modifierFlags.contains(.command),
                isSynthetic: synthetic,
                displays: Coordinates.currentDisplays()
            )
        case .leftMouseUp:
            if commandDragDetector.handleMouseUp(isSynthetic: synthetic) {
                wedgedAttempts.removeAll()
                backgroundDragCooldownUntil = nil
                recentUserDragUntil = ContinuousClock.now + .seconds(2)
                Task { @MainActor in
                    // Fast post-drag burst so user drags are captured and persisted immediately.
                    try? await Task.sleep(for: .milliseconds(45))
                    await self.scanner.refresh()
                    self.scheduleArrangementSweep(delay: .milliseconds(50))
                    try? await Task.sleep(for: .milliseconds(150))
                    await self.scanner.refresh()
                    if self.state.isEditingLayout { self.updateDisplayLayout() }
                }
            }
        default:
            break
        }
    }

    private func currentControls() -> BarControlIDs? {
        WindowListParser.locateControls(in: scanner.items, frames: host.controlFrames)
    }

    private func applyCurrentExpansion() {
        let controls = currentControls()
        let unsafe: Set<CGWindowID>
        if let controls, let display = scanner.activeDisplay {
            let raw = scanner.items.map { RawBarWindow(windowID: $0.windowID, frame: $0.frame, title: $0.windowTitle, isOnScreen: $0.isOnScreen) }
            unsafe = ControlGuard.unsafeSeparatorsToPushOut(controls: controls, windows: raw, displayBounds: display.frame)
        } else {
            unsafe = []
        }
        host.applyExpansion(
            state.expansion,
            unsafeSeparators: unsafe,
            controlIDs: controls,
            editorSeparatorMode: editorSeparatorMode
        )
    }

    private func settleAndRefresh(forceOwnershipRead: Bool = false) async {
        let baseline = Dictionary(scanner.items.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
        var checker = SettleChecker(baseline: baseline)
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(450)

        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            let snap = scanner.quickSnapshot()
            let current = Dictionary(snap.items.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
            if checker.observe(current, elapsed: ContinuousClock.now - start) { break }
        }
        await scanner.refresh(forceOwnershipRead: forceOwnershipRead)
    }

    private func captureStableLayoutIfReliable() {
        guard let display = scanner.activeDisplay, let controls = currentControls() else { return }
        if LayoutPlanner.isReliableSnapshot(items: scanner.items, controls: controls, displayBounds: display.frame) {
            stableLayout = SectionPartitioner.partition(scanner.items, controls: controls)
            pendingEditorPlan = LayoutPlanner.planEditorSeparators(
                stableLayout: stableLayout, items: scanner.items, controls: controls, display: display
            )
        }
    }

    private func applyEditorSeparatorPlan(_ plan: EditorSeparatorPlan, generation: Int) async {
        guard isEditorSessionRequested, editorGeneration == generation, state.isEditingLayout else { return }
        switch plan {
        case .showAlwaysHiddenDivider:
            host.removeOverflowSeparator()
            editorSeparatorMode = .line
            applyCurrentExpansion()
        case .compactAllFit:
            host.removeOverflowSeparator()
            editorSeparatorMode = .compact
            applyCurrentExpansion()
        case .overflow(.pushOutAlwaysHidden):
            host.removeOverflowSeparator()
            editorSeparatorMode = .pushOutAlwaysHidden
            applyCurrentExpansion()
        case .overflow(.pushOutHiddenAndAlwaysHidden):
            host.removeOverflowSeparator()
            editorSeparatorMode = .pushOutAll
            applyCurrentExpansion()
        case .overflow(.cutoffLeftOf(let anchorWindowID)):
            // Expand H and AH to zero width first so Hidden/Always Hidden items move onto the visible menu bar
            // before locating anchorWindowID; otherwise anchorWindowID is still pushed off-screen at negative X.
            editorSeparatorMode = .compact
            applyCurrentExpansion()
            host.installOverflowSeparator()
            await settleAndRefresh()
            // The outgoing session already removed its separator. Never remove a newer session's cutoff.
            guard editorGeneration == generation, state.isEditingLayout else { return }
            guard let display = scanner.activeDisplay,
                  let overflowID = currentControls()?.overflowSeparator else {
                host.removeOverflowSeparator()
                editorSeparatorMode = fallbackModeForCutoff(anchorWindowID: anchorWindowID)
                applyCurrentExpansion()
                return
            }

            let byID = Dictionary(scanner.items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            let frames = byID.mapValues(\.frame)
            var positioned = DragSynthesizer.isSatisfied(
                itemID: overflowID, destination: .leftOf(anchorWindowID), frames: frames
            )
            if !positioned,
               let anchorWin = byID[anchorWindowID],
               anchorWin.isOnScreen,
               DragSynthesizer.isWithinMenuBar(
                   DragSynthesizer.dropPoint(for: .leftOf(anchorWindowID), targetFrame: anchorWin.frame),
                   displayBounds: display.frame,
                   menuBarHeight: max(anchorWin.frame.height, 22)
               ) {
                do {
                    try await drag.runTransaction {
                        try await self.drag.move(
                            overflowID, to: .leftOf(anchorWindowID),
                            displayBounds: display.frame, maxAttempts: 1,
                            isValid: { self.isActiveEditor(generation) }
                        )
                    }
                    positioned = true
                } catch {
                    Log.bar.notice("overflow cutoff placement skipped: \(error, privacy: .public)")
                }
            }

            guard editorGeneration == generation, state.isEditingLayout else { return }

            if positioned {
                host.expandOverflowSeparator()
                editorSeparatorMode = .compact
                applyCurrentExpansion()
            } else {
                host.removeOverflowSeparator()
                editorSeparatorMode = fallbackModeForCutoff(anchorWindowID: anchorWindowID)
                applyCurrentExpansion()
            }
        }
    }

    private func fallbackModeForCutoff(anchorWindowID: CGWindowID) -> StatusBarHost.EditorSeparatorMode {
        let hasAlwaysHidden = !stableLayout[.alwaysHidden, default: []].isEmpty
        return hasAlwaysHidden ? .pushOutAlwaysHidden : .compact
    }

    /// One-way fallback during an active Layout editing session: if dynamic menu bar content (such as a lyrics item)
    /// widens so the divider line begins crowding icons or separators off screen, switch immediately to zero divider
    /// lines (`.compact`) without oscillating back.
    private func compactEditorSeparatorsIfCrowded(generation: Int) async {
        guard isEditorSessionRequested, editorGeneration == generation,
              state.isEditingLayout, editorSeparatorMode == .line,
              obscuredCount > 0 || !areControlsOnScreenInEditor() else { return }
        editorSeparatorMode = .compact
        applyCurrentExpansion()
        await settleAndRefresh()
        guard isEditorSessionRequested, editorGeneration == generation, state.isEditingLayout else { return }
        updateDisplayLayout()
    }

    private func areControlsOnScreenInEditor() -> Bool {
        guard let controls = currentControls() else { return false }
        let byID = Dictionary(scanner.items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              let icon = byID[controls.icon] else { return false }
        return ah.isOnScreen && h.isOnScreen && icon.isOnScreen
    }

    private func updateDisplayLayout() {
        guard permissions.capabilities.canManageItems else {
            editorPhase = .needsPermission
            return
        }
        guard !scanner.items.isEmpty else {
            displayLayout = [:]
            obscuredIDs = []
            obscuredCount = 0
            editorPhase = .noWindows
            return
        }
        guard let display = scanner.activeDisplay else {
            displayLayout = [:]
            obscuredIDs = []
            obscuredCount = 0
            editorPhase = .controlsMissing
            return
        }

        let runningPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let controls = currentControls()
        let controlSet = controls?.all ?? []
        let liveIDs = Set(scanner.items.map(\.windowID))
        let missingUnownedIDs = Set(
            stableLayout.values.joined()
                .filter { $0.pid == nil && !controlSet.contains($0.windowID) && !liveIDs.contains($0.windowID) }
                .map(\.windowID)
        )
        let aliveUnowned = Set(WindowListParser.windows(withIDs: missingUnownedIDs).map(\.windowID))

        if let controls {
            let live = SectionPartitioner.partition(scanner.items, controls: controls)
            displayLayout = LayoutPlanner.reconcile(
                live: live, previous: stableLayout, items: scanner.items,
                controls: controls, displayBounds: display.frame,
                runningPIDs: runningPIDs, aliveUnownedWindowIDs: aliveUnowned
            )
            let obscured = LayoutPlanner.offscreenEditorItemIDs(
                in: displayLayout, items: scanner.items, controls: controls,
                displayBounds: display.frame, isEditingLayout: state.isEditingLayout
            )
            obscuredIDs = obscured
            obscuredCount = obscured.count
            editorPhase = .ready
        } else if state.isEditingLayout, !stableLayout.isEmpty {
            let liveByID = Dictionary(scanner.items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            var fallback: BarLayout = [.alwaysHidden: [], .hidden: [], .visible: []]
            for section in BarSection.allCases {
                fallback[section] = stableLayout[section, default: []].compactMap { prev in
                    guard !prev.isFlexBarOwnItem else { return nil }
                    if let liveItem = liveByID[prev.windowID] { return liveItem }
                    let isAlive = prev.pid.map { runningPIDs.contains($0) } ?? aliveUnowned.contains(prev.windowID)
                    guard isAlive else { return nil }
                    var retained = prev
                    retained.isOnScreen = false
                    return retained
                }
            }
            displayLayout = fallback
            let obscured = LayoutPlanner.offscreenEditorItemIDs(
                in: displayLayout, items: scanner.items, controls: nil,
                displayBounds: display.frame, isEditingLayout: state.isEditingLayout
            )
            obscuredIDs = obscured
            obscuredCount = obscured.count
            editorPhase = .ready
        } else {
            displayLayout = [:]
            obscuredIDs = []
            obscuredCount = 0
            editorPhase = .controlsMissing
        }
    }

    private func refreshSnapshotsIfPermitted(generation: Int, force: Bool = true) async {
        guard isActiveEditor(generation), !Task.isCancelled, editorPhase == .ready,
              let display = scanner.activeDisplay else { return }
        guard permissions.capabilities.canCapturePreviews else {
            // Never keep (or show) captured previews without Screen Recording access.
            snapshotter.purgeAll()
            return
        }
        // The reconciled tiles already exclude controls and retain usable sizes for squeezed windows.
        // A raw scan here would replace those sizes with zero-width WindowServer frames.
        let targets = BarSection.allCases.flatMap { displayLayout[$0, default: []] }
        await snapshotter.captureOnDemand(items: targets, displayID: display.id, force: force)
    }

    private func isActiveEditor(_ generation: Int) -> Bool {
        isEditorSessionRequested && editorGeneration == generation && state.isEditingLayout
            && isLayoutTabSelected
            && !state.presence.isAway && permissions.capabilities.canManageItems && !drag.isShuttingDown
    }

    private func drainDropQueue() async {
        guard !isArrangingDrop else { return }
        snapshotter.cancelInFlight()
        isArrangingDrop = true
        defer { isArrangingDrop = false }

        while !dropQueue.isEmpty {
            let next = dropQueue.removeFirst()
            defer { if next.generation == editorGeneration { pendingDropIDs.remove(next.item.windowID) } }

            guard isActiveEditor(next.generation) else { continue }
            guard scanner.activeDisplay != nil else { continue }

            if let preControls = currentControls(),
               LayoutPlanner.resolveDrop(
                   item: next.item, to: next.section, at: next.index,
                   in: displayLayout, controls: preControls
               ) == nil {
                continue
            }

            let needCollapse = host.hasOverflowSeparator
                || editorSeparatorMode == .pushOutAlwaysHidden
                || editorSeparatorMode == .pushOutAll
                || obscuredCount > 0
                || obscuredIDs.contains(next.item.windowID)
                || !areControlsOnScreenInEditor()
            if needCollapse {
                host.removeOverflowSeparator()
                host.applyExpansion(.collapsed)
                await settleAndRefresh()
                guard next.generation == editorGeneration, state.isEditingLayout else { continue }
            }

            guard let activeDisplay = scanner.activeDisplay,
                  let activeControls = currentControls(),
                  let target = LayoutPlanner.resolveDrop(
                      item: next.item, to: next.section, at: next.index,
                      in: displayLayout, controls: activeControls
                  ) else {
                if needCollapse, next.generation == editorGeneration, state.isEditingLayout {
                    await applyEditorSeparatorPlan(pendingEditorPlan, generation: next.generation)
                    await settleAndRefresh()
                    guard next.generation == editorGeneration, state.isEditingLayout else { continue }
                    updateDisplayLayout()
                }
                continue
            }

            var dropSucceeded = false
            backgroundDragCooldownUntil = nil
            do {
                try await drag.runTransaction {
                    try await self.drag.move(
                        next.item.windowID, to: target, displayBounds: activeDisplay.frame, maxAttempts: 2,
                        isValid: { self.isActiveEditor(next.generation) }
                    )
                }
                dropSucceeded = true
            } catch {
                if (error as? DragError) == .didNotMove, !needCollapse, isActiveEditor(next.generation) {
                    host.removeOverflowSeparator()
                    host.applyExpansion(.collapsed)
                    await settleAndRefresh()
                    if next.generation == editorGeneration, state.isEditingLayout,
                       let collapsedDisplay = scanner.activeDisplay,
                       let collapsedControls = currentControls(),
                       let collapsedTarget = LayoutPlanner.resolveDrop(
                           item: next.item, to: next.section, at: next.index,
                           in: displayLayout, controls: collapsedControls
                       ) {
                        do {
                            try await drag.runTransaction {
                                try await self.drag.move(
                                    next.item.windowID, to: collapsedTarget,
                                    displayBounds: collapsedDisplay.frame, maxAttempts: 2,
                                    isValid: { self.isActiveEditor(next.generation) }
                                )
                            }
                            dropSucceeded = true
                        } catch {
                            Log.bar.error("collapsed fallback editor drop failed: \(error, privacy: .public)")
                        }
                    }
                }
                if !dropSucceeded {
                    Log.bar.error("layout editor drop failed: \(error, privacy: .public)")
                    if next.generation == editorGeneration, state.isEditingLayout {
                        showEditorError(String(localized: "Couldn’t move that icon. Try dragging it again."))
                    }
                }
            }

            // endEditingLayout owns cleanup. An older drop must not modify a newly opened Layout session.
            guard next.generation == editorGeneration, state.isEditingLayout else { continue }

            // Record ground truth from a collapsed snapshot only when the drag actually succeeded and is confirmed.
            host.removeOverflowSeparator()
            host.applyExpansion(.collapsed)
            await settleAndRefresh()
            guard next.generation == editorGeneration, state.isEditingLayout else { continue }

            if let freshDisplay = scanner.activeDisplay,
               let freshControls = currentControls(),
               LayoutPlanner.isReliableSnapshot(items: scanner.items, controls: freshControls, displayBounds: freshDisplay.frame) {
                let freshLayout = SectionPartitioner.partition(scanner.items, controls: freshControls)
                stableLayout = freshLayout
                pendingEditorPlan = LayoutPlanner.planEditorSeparators(
                    stableLayout: freshLayout, items: scanner.items, controls: freshControls, display: freshDisplay
                )
                if dropSucceeded,
                   let movedItem = freshLayout[next.section, default: []].first(where: { $0.windowID == next.item.windowID }) {
                    store.recordExplicit(movedItem, in: next.section, among: scanner.items, layout: freshLayout)
                }
            }

            await applyEditorSeparatorPlan(pendingEditorPlan, generation: next.generation)
            await settleAndRefresh()
            guard next.generation == editorGeneration, state.isEditingLayout else { continue }
            updateDisplayLayout()
            await compactEditorSeparatorsIfCrowded(generation: next.generation)
            await refreshSnapshotsIfPermitted(generation: next.generation)
        }
    }

    private func handleVisibilityIfNeeded(controls: BarControlIDs, items: [BarItem],
                                          display: DisplayGeometry) async -> Bool {
        let diag = ControlGuard.diagnoseVisibility(
            controls: controls, items: items, displayBounds: display.frame, notchRightX: display.notchRightX
        )
        switch diag {
        case .ok:
            rescueAttempts = 0
            return false
        case .pushedOffScreenLeft(let unsafe):
            Log.bar.notice("FlexBar icon pushed off screen left; narrowing unsafe separator(s)")
            host.applyExpansion(
                state.expansion,
                unsafeSeparators: unsafe,
                controlIDs: controls,
                editorSeparatorMode: editorSeparatorMode
            )
            await settleAndRefresh()
            return true
        case .obscuredBehindNotch:
            if let last = lastRescueTime, ContinuousClock.now - last < .seconds(2) { return true }
            guard !isInSpaceChangeCooldown, !state.presence.isAway, !state.isEditingLayout else { return true }

            // Confirm across a short re-check so transient space-switch / full-screen frames never recreate controls.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !drag.isShuttingDown, !drag.isBusy,
                  !isInSpaceChangeCooldown, !state.presence.isAway, !state.isEditingLayout,
                  !host.isRecreatingControls else { return true }

            await scanner.refresh()
            guard !isInSpaceChangeCooldown, !state.presence.isAway, !state.isEditingLayout,
                  let freshDisplay = scanner.activeDisplay,
                  let freshControls = currentControls() else { return true }

            let confirmed = ControlGuard.diagnoseVisibility(
                controls: freshControls, items: scanner.items,
                displayBounds: freshDisplay.frame, notchRightX: freshDisplay.notchRightX
            )
            switch confirmed {
            case .ok:
                rescueAttempts = 0
                scheduleArrangementSweep(delay: .milliseconds(50))
                return true
            case .pushedOffScreenLeft(let unsafe):
                Log.bar.notice("FlexBar icon pushed off screen left; narrowing unsafe separator(s)")
                host.applyExpansion(state.expansion, unsafeSeparators: unsafe, controlIDs: freshControls)
                await settleAndRefresh()
                return true
            case .obscuredBehindNotch(let passWidth, let nextWidth):
                let current = host.readPreferredPositions()
                guard let nextPos = ControlGuard.rescuePreferredPositions(
                    currentIcon: current.icon, currentHidden: current.hidden, currentAlwaysHidden: current.alwaysHidden,
                    passWidth: passWidth, nextItemWidth: nextWidth, attempt: rescueAttempts
                ) else { return false }

                rescueAttempts += 1
                lastRescueTime = ContinuousClock.now
                store.noteControlsRepositioned()
                host.recreateControls(icon: nextPos.icon, hidden: nextPos.hidden, alwaysHidden: nextPos.alwaysHidden)
                Log.bar.notice("rescued FlexBar icon rightward behind notch (attempt \(self.rescueAttempts))")
                await settleAndRefresh()
                return true
            }
        }
    }

    private func repairControlOrder(displayBounds: CGRect) async {
        store.noteControlsRepositioned()
        do {
            try await drag.runTransaction {
                for _ in 0..<2 {
                    guard self.state.allowsBackgroundArrangement,
                          !self.isInSpaceChangeCooldown,
                          let controls = self.currentControls() else { break }
                    let step = ControlGuard.nextRepairStep(
                        controls: controls, items: self.scanner.items, displayBounds: displayBounds
                    )
                    guard case .move(let id, to: let target) = step else { break }

                    // Narrow only the separator(s) needed for this repair step so Always Hidden stays hidden unless AH is inverted.
                    let needsAHNarrow = (id == controls.alwaysHiddenSeparator)
                        || (target.anchorWindowID == controls.alwaysHiddenSeparator)
                    let repairUnsafe: Set<CGWindowID> = needsAHNarrow
                        ? [controls.hiddenSeparator, controls.alwaysHiddenSeparator]
                        : [controls.hiddenSeparator]
                    self.host.applyExpansion(.collapsed, unsafeSeparators: repairUnsafe, controlIDs: controls)
                    await self.settleAndRefresh()

                    guard self.state.allowsBackgroundArrangement, !self.isInSpaceChangeCooldown,
                          let refreshedControls = self.currentControls() else { break }
                    let refreshedStep = ControlGuard.nextRepairStep(
                        controls: refreshedControls, items: self.scanner.items, displayBounds: displayBounds
                    )
                    guard case .move(let moveID, to: let moveTarget) = refreshedStep else { break }
                    try await self.drag.move(
                        moveID, to: moveTarget, displayBounds: displayBounds,
                        yieldingToMenus: true, checkingControls: false, maxAttempts: 1
                    )
                    await self.settleAndRefresh()
                }
            }
            Log.bar.notice("repaired FlexBar control order (AH < H < Icon)")
        } catch DragError.userInteracting {
            scheduleArrangementSweep(delay: .seconds(1))
        } catch {
            backgroundDragCooldownUntil = ContinuousClock.now + .seconds(15)
            Log.bar.error("failed to repair FlexBar control order: \(error, privacy: .public)")
        }
        applyCurrentExpansion()
        await settleAndRefresh()
    }
}
