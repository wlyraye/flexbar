import AppKit
import CoreGraphics
import Foundation
import Synchronization

@_silgen_name("CGSMainConnectionID") private func flexBarCGSMainConnectionID() -> Int32
@_silgen_name("CGSSetConnectionProperty")
private func flexBarCGSSetConnectionProperty(_ connection: Int32, _ target: Int32, _ key: CFString,
                                             _ value: CFTypeRef) -> Int32

public enum DragError: Error, Equatable, Sendable {
    case busy
    case shuttingDown
    case iconUnavailable
    case controlsDisturbed
    case mouseButtonHeld
    case userInteracting
    case didNotMove
}

public enum DragAnchor: Equatable, Sendable {
    /// Mouse-down on FlexBarIcon's center (safe default, works for off-screen items).
    case flexBarIcon
    /// Mouse-down on the dragged item itself when cleanly on screen (prevents icon bounce when tucking left).
    case preferItem
}

/// Temporarily hides the hardware cursor and disconnects physical mouse deltas from moving the WindowServer cursor
/// during synthetic `⌘`-drag synthesis, so trackpad motion can never drag a lifted menu bar item vertically off the bar.
public final class CursorHider: Sendable {
    private let restored = Mutex(false)
    private let didHide: Bool

    private static let enabledInBackground: Bool = {
        let conn = flexBarCGSMainConnectionID()
        let status = flexBarCGSSetConnectionProperty(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        if status != 0 {
            Log.drag.error("SetsCursorInBackground failed (\(status, privacy: .public)); cursor remains visible")
        }
        return status == 0
    }()

    private init(didHide: Bool) {
        self.didHide = didHide
    }

    public static func begin() -> CursorHider {
        _ = enabledInBackground
        let err = CGDisplayHideCursor(CGMainDisplayID())
        _ = CGAssociateMouseAndMouseCursorPosition(0)
        return CursorHider(didHide: err == .success)
    }

    public func end(warpingTo point: CGPoint? = nil) {
        let shouldRestore = restored.withLock { done in
            defer { done = true }
            return !done
        }
        guard shouldRestore else { return }
        if let point { CGWarpMouseCursorPosition(point) }
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        if didHide { CGDisplayShowCursor(CGMainDisplayID()) }
    }

    deinit { end() }
}

/// Tracks in-flight synthetic drag event postings so application termination never splits a mouseDown/mouseUp pair.
public enum DragEventGate {
    private static let count = Mutex(0)

    public static var isPosting: Bool {
        count.withLock { $0 > 0 }
    }

    public static func whilePosting<T>(_ body: () throws -> T) rethrows -> T {
        count.withLock { $0 += 1 }
        defer { count.withLock { $0 -= 1 } }
        return try body()
    }
}

/// Reads real physical HID mouse button state (ignoring FlexBar's own synthetic session events).
public enum HIDMouseState {
    public static var isAnyButtonDown: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left)
            || CGEventSource.buttonState(.hidSystemState, button: .right)
            || CGEventSource.buttonState(.hidSystemState, button: .center)
    }

    public static var totalPressCount: UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown)
    }

    static var activity: PointerActivity {
        PointerActivity(
            presses: totalPressCount,
            moves: CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
                &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDragged)
                &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDragged)
                &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDragged),
            buttonDown: isAnyButtonDown
        )
    }

    static var recentlyMoved: Bool {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved) < 0.15
    }
}

/// Session events posted by FlexBar must never undo physical clicks, nor leave the cursor stranded in the menu bar.
struct PointerActivity: Equatable, Sendable {
    let presses: UInt32
    let moves: UInt32
    let buttonDown: Bool

    func buttonInterrupted(since start: Self) -> Bool {
        buttonDown || presses != start.presses
    }

    func interrupted(since start: Self) -> Bool {
        buttonDown || self != start
    }

    func aborted(since start: Self, abortOnMove: Bool) -> Bool {
        abortOnMove ? interrupted(since: start) : buttonInterrupted(since: start)
    }

    func restorePoint(since start: Self, saved: CGPoint, current: CGPoint?) -> CGPoint? {
        guard !buttonInterrupted(since: start), let current, current != saved else { return nil }
        return saved
    }
}

/// Detects whether any macOS popup/pull-down menu (layer 101) is currently open on screen.
public enum MenuPopupDetector {
    public static let menuLayer = 101

    public static func isMenuOpen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] else { return false }
        return list.contains { ($0[kCGWindowLayer] as? Int) == menuLayer }
    }
}

/// Decides when a synthetic ⌘-drag has lifted its item and surrounding windows have stopped sliding so mouseUp lands accurately.
public struct DragReleaseTracker: Sendable {
    public let itemID: CGWindowID
    public let destination: MoveTarget
    public let initialItemFrame: CGRect
    public let waitForStillness: Bool

    public private(set) var isLifted = false
    private var previousFrames: [CGWindowID: CGRect] = [:]
    private var stableTicks = 0

    public init(itemID: CGWindowID, destination: MoveTarget, initialItemFrame: CGRect, waitForStillness: Bool) {
        self.itemID = itemID
        self.destination = destination
        self.initialItemFrame = initialItemFrame
        self.waitForStillness = waitForStillness
    }

    public mutating func observe(_ frames: [CGWindowID: CGRect]) -> Bool {
        if !isLifted {
            if let current = frames[itemID] {
                if abs(current.minX - initialItemFrame.minX) > 2 || abs(current.minY - initialItemFrame.minY) > 2 {
                    isLifted = true
                }
            } else {
                isLifted = true
            }
            previousFrames = frames
            stableTicks = 0
            return isLifted && !waitForStillness
        }
        guard waitForStillness else { return true }
        if frames == previousFrames {
            stableTicks += 1
        } else {
            stableTicks = 0
            previousFrames = frames
        }
        return stableTicks >= 2
    }

    public func dropPoint(in frames: [CGWindowID: CGRect]) -> CGPoint? {
        guard let target = frames[destination.anchorWindowID] else { return nil }
        return DragSynthesizer.dropPoint(for: destination, targetFrame: target)
    }

    public static func mayTargetSlide(itemFrame: CGRect, anchorFrame: CGRect, targetFrame: CGRect,
                                      destination: MoveTarget) -> Bool {
        if case .rightOf = destination, targetFrame.minX >= anchorFrame.minX - 1, itemFrame.minX < anchorFrame.minX {
            return false
        }
        let low = min(itemFrame.minX, anchorFrame.minX)
        let high = max(itemFrame.maxX, anchorFrame.maxX)
        return targetFrame.midX >= low && targetFrame.midX <= high
    }
}

/// Pure detector for real user ⌘-drags in the menu bar (ignores synthetic drags and non-menu-bar clicks).
public struct CommandDragDetector: Sendable {
    private var tracking = false

    public init() {}

    public mutating func reset() {
        tracking = false
    }

    public mutating func handleMouseDown(point: CGPoint, commandHeld: Bool, isSynthetic: Bool,
                                         displays: [DisplayGeometry]) {
        guard !isSynthetic else { return }
        guard commandHeld, Self.isInMenuBar(point, displays: displays) else {
            tracking = false
            return
        }
        tracking = true
    }

    public mutating func handleMouseUp(isSynthetic: Bool) -> Bool {
        guard !isSynthetic, tracking else { return false }
        tracking = false
        return true
    }

    public static func isInMenuBar(_ point: CGPoint, displays: [DisplayGeometry]) -> Bool {
        displays.contains { display in
            let height = display.menuBarHeight > 0 ? display.menuBarHeight : 44
            return point.x >= display.frame.minX && point.x <= display.frame.maxX
                && point.y >= display.frame.minY && point.y <= display.frame.minY + height + 4
        }
    }
}

/// Serialized synthetic ⌘-drag engine for macOS 26 menu bar items.
@MainActor
public final class DragSynthesizer {
    public var controlIDs: () -> BarControlIDs? = { nil }
    public var controlFrames: () -> BarControlFrames? = { nil }
    public var onPostingChanged: (Bool) -> Void = { _ in }

    public private(set) var isBusy = false
    public private(set) var isShuttingDown = false
    private var movedIDsSinceLastRead: Set<CGWindowID> = []

    public nonisolated static let windowIDEventField = CGEventField(rawValue: 0x33)!
    private nonisolated static let pollIntervalMicros: useconds_t = 10_000
    private nonisolated static let liftNudgeDelay: Duration = .milliseconds(30)
    private nonisolated static let liftTimeout: Duration = .milliseconds(600)
    private nonisolated static let releaseTimeout: Duration = .milliseconds(1200)

    public init() {}

    public func takeMovedWindowIDs() -> Set<CGWindowID> {
        defer { movedIDsSinceLastRead.removeAll() }
        return movedIDsSinceLastRead
    }

    public func beginShutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        Log.drag.notice("shutting down drag synthesizer: rejecting new transactions")
    }

    public func waitUntilIdle(timeout: Duration = .seconds(3)) async -> Bool {
        guard isBusy || DragEventGate.isPosting else { return true }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while (isBusy || DragEventGate.isPosting) && clock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        return !isBusy && !DragEventGate.isPosting
    }

    public func runTransaction<T>(_ body: () async throws -> T) async throws -> T {
        if isShuttingDown { throw DragError.shuttingDown }
        if isBusy { throw DragError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await body()
    }

    public func move(_ itemID: CGWindowID, to destination: MoveTarget, displayBounds: CGRect,
                     anchor: DragAnchor = .flexBarIcon, yieldingToMenus: Bool = false,
                     checkingControls: Bool = true, maxAttempts: Int = 3,
                     isValid: () -> Bool = { true }) async throws {
        try Task.checkCancellation()
        if isShuttingDown { throw DragError.shuttingDown }
        // Background sweeps yield immediately to menus or pointer motion and retry later. Foreground Layout
        // moves wait briefly for any held mouse button to release, but tolerate passive trackpad glide.
        if !yieldingToMenus { try await waitForButtonRelease(isValid: isValid) }
        for attempt in 0..<max(1, maxAttempts) {
            try Task.checkCancellation()
            if isShuttingDown { throw DragError.shuttingDown }
            guard isValid() else { throw CancellationError() }
            let initialActivity = HIDMouseState.activity
            guard !initialActivity.buttonDown,
                  !yieldingToMenus || !HIDMouseState.recentlyMoved,
                  !MenuPopupDetector.isMenuOpen() else { throw DragError.userInteracting }
            guard let controls = controlIDs() else { throw DragError.iconUnavailable }
            let watched: Set<CGWindowID> = [itemID, destination.anchorWindowID, controls.icon,
                                            controls.hiddenSeparator, controls.alwaysHiddenSeparator]
            let raw = WindowListParser.windows(withIDs: watched)
            let byID = Dictionary(raw.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })

            guard let iconWin = byID[controls.icon], iconWin.isOnScreen else {
                throw DragError.iconUnavailable
            }
            guard let itemWin = byID[itemID], let targetWin = byID[destination.anchorWindowID] else {
                throw DragError.didNotMove
            }

            let effectiveAnchor: DragAnchor = attempt == 0 ? anchor : .flexBarIcon
            let (downPoint, nudgePoint, anchorFrame) = Self.mouseDownTarget(
                item: itemWin, icon: iconWin, anchor: effectiveAnchor, displayBounds: displayBounds
            )
            let plannedUp = Self.dropPoint(for: destination, targetFrame: targetWin.frame)
            let barHeight = max(iconWin.frame.height, targetWin.frame.height)
            // Mouse-down must be visibly on screen; mouse-up may target negative-X pushed-out Hidden / Always Hidden
            // neighbors along the horizontal menu bar rail, but must never leave the menu bar's vertical Y strip
            // (releasing below the menu bar triggers macOS 26 ControlCenter's "remove item & block app" gesture).
            guard Self.isWithinMenuBar(downPoint, displayBounds: displayBounds, menuBarHeight: barHeight),
                  Self.isWithinMenuBarRail(plannedUp, displayBounds: displayBounds, menuBarHeight: barHeight) else {
                throw DragError.didNotMove
            }
            let waitStill = DragReleaseTracker.mayTargetSlide(
                itemFrame: itemWin.frame, anchorFrame: anchorFrame,
                targetFrame: targetWin.frame, destination: destination
            )
            let tracker = DragReleaseTracker(
                itemID: itemID, destination: destination,
                initialItemFrame: itemWin.frame, waitForStillness: waitStill
            )

            onPostingChanged(true)
            let posting = await Task.detached(priority: .userInitiated) {
                Self.postDragOnBackground(
                    initialActivity: initialActivity,
                    abortOnMove: yieldingToMenus,
                    windowID: itemID,
                    mouseDown: downPoint,
                    liftNudge: nudgePoint,
                    plannedMouseUp: plannedUp,
                    displayBounds: displayBounds,
                    menuBarHeight: barHeight,
                    tracker: tracker,
                    watched: watched
                )
            }.value
            onPostingChanged(false)
            try posting.get()
            movedIDsSinceLastRead.insert(itemID)

            let settleResult: Result<Bool, Error>
            do {
                let settled = try await waitForSettle(displayBounds: displayBounds, watched: watched) { frames in
                    Self.isSatisfied(itemID: itemID, destination: destination, frames: frames)
                }
                settleResult = .success(settled)
            } catch {
                settleResult = .failure(error)
            }

            // Never start a recovery move or retry over interrupting user input, even during the settle delay.
            let aborted = HIDMouseState.activity.aborted(since: initialActivity, abortOnMove: yieldingToMenus)
            if checkingControls {
                let latest = WindowListParser.windows(withIDs: controls.all)
                if !Self.areControlsOrdered(controls, in: latest, displayBounds: displayBounds) {
                    Log.drag.error("FlexBar controls disturbed after moving \(itemID); attempting icon recovery")
                    if !isShuttingDown, !HIDMouseState.activity.buttonInterrupted(since: initialActivity),
                       isValid(), !Task.isCancelled {
                        try? await move(controls.icon, to: .rightOf(controls.hiddenSeparator),
                                        displayBounds: displayBounds, anchor: .flexBarIcon,
                                        yieldingToMenus: true, checkingControls: false, maxAttempts: 1,
                                        isValid: isValid)
                    }
                    throw DragError.controlsDisturbed
                }
            }

            let settled = try settleResult.get()
            if settled { return }
            if aborted { throw DragError.userInteracting }
        }
        throw DragError.didNotMove
    }

    // MARK: - Pure geometry & verification helpers

    public nonisolated static func dropPoint(for destination: MoveTarget, targetFrame: CGRect) -> CGPoint {
        switch destination {
        case .leftOf: CGPoint(x: targetFrame.minX + 1, y: targetFrame.midY)
        case .rightOf: CGPoint(x: targetFrame.maxX - 1, y: targetFrame.midY)
        }
    }

    public nonisolated static func isWithinMenuBar(_ point: CGPoint, displayBounds: CGRect,
                                                   menuBarHeight: CGFloat = 44) -> Bool {
        let height = max(22, min(menuBarHeight > 0 ? menuBarHeight : 44, 60))
        return point.x >= displayBounds.minX + 1
            && point.x <= displayBounds.maxX - 1
            && point.y >= displayBounds.minY + 1
            && point.y <= displayBounds.minY + height
    }

    public nonisolated static func isWithinMenuBarRail(_ point: CGPoint, displayBounds: CGRect,
                                                       menuBarHeight: CGFloat = 44) -> Bool {
        let height = max(22, min(menuBarHeight > 0 ? menuBarHeight : 44, 60))
        return point.x.isFinite
            && point.x >= displayBounds.minX - 20_000
            && point.x <= displayBounds.maxX - 1
            && point.y >= displayBounds.minY + 1
            && point.y <= displayBounds.minY + height
    }

    public nonisolated static func mouseDownTarget(item: RawBarWindow, icon: RawBarWindow, anchor: DragAnchor,
                                                   displayBounds: CGRect)
        -> (down: CGPoint, nudge: CGPoint?, anchorFrame: CGRect) {
        if anchor == .preferItem,
           item.isOnScreen,
           item.frame.width >= 6,
           item.frame.minX >= displayBounds.minX + 1,
           item.frame.maxX <= displayBounds.maxX - 1 {
            let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
            let nudge = CGPoint(x: max(item.frame.minX + 1, center.x - 2), y: center.y)
            return (center, nudge, item.frame)
        }
        return (CGPoint(x: icon.frame.midX, y: icon.frame.midY), nil, icon.frame)
    }

    public nonisolated static func isSatisfied(itemID: CGWindowID, destination: MoveTarget,
                                               frames: [CGWindowID: CGRect]) -> Bool {
        guard let item = frames[itemID], let target = frames[destination.anchorWindowID] else { return false }
        let ordered: Bool = switch destination {
        case .leftOf: item.minX < target.minX
        case .rightOf: item.minX > target.minX
        }
        guard ordered else { return false }
        // No other active status bar window sits strictly between item and target.
        let low = min(item.minX, target.minX)
        let high = max(item.minX, target.minX)
        for (id, rect) in frames where id != itemID && id != destination.anchorWindowID && rect.width > 0 {
            if rect.minX > low && rect.minX < high { return false }
        }
        return true
    }

    public nonisolated static func areControlsOrdered(_ controls: BarControlIDs, in windows: [RawBarWindow],
                                                      displayBounds: CGRect) -> Bool {
        let byID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              let icon = byID[controls.icon] else { return true }
        let obscured = [ah, h, icon].contains { !$0.isOnScreen && $0.frame.minX >= displayBounds.minX }
        if obscured { return true }
        return ah.frame.minX < h.frame.minX && h.frame.minX < icon.frame.minX
    }

    // MARK: - Waiting & posting

    private func waitForButtonRelease(isValid: () -> Bool, timeout: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now + timeout
        let presses = HIDMouseState.totalPressCount
        while HIDMouseState.isAnyButtonDown {
            if isShuttingDown { throw DragError.shuttingDown }
            guard isValid() else { throw CancellationError() }
            guard presses == HIDMouseState.totalPressCount else { throw DragError.userInteracting }
            if ContinuousClock.now >= deadline { throw DragError.mouseButtonHeld }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func waitForSettle(displayBounds: CGRect, watched: Set<CGWindowID>,
                               satisfied: ([CGWindowID: CGRect]) -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(700)
        try await Task.sleep(for: .milliseconds(50))
        var prev = activeBarFrames(displayBounds: displayBounds, watched: watched)
        var unchanged = 0
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
            let curr = activeBarFrames(displayBounds: displayBounds, watched: watched)
            unchanged = (curr == prev) ? (unchanged + 1) : 0
            prev = curr
            if unchanged >= 2 && satisfied(curr) { return true }
        }
        return satisfied(prev)
    }

    /// Reads the active display's full menu bar window frames so adjacency verification never ignores non-FlexBar neighbors.
    private func activeBarFrames(displayBounds: CGRect, watched: Set<CGWindowID>) -> [CGWindowID: CGRect] {
        let all = WindowListParser.allStatusWindows()
        let displays = Coordinates.currentDisplays()
        let windows: [RawBarWindow]
        if let resolved = WindowListParser.resolveActiveDisplay(
            windows: all, displays: displays, mainDisplayID: CGMainDisplayID(), controls: controlFrames()
        ) {
            windows = resolved.windows
        } else {
            windows = all.filter { abs($0.frame.minY - displayBounds.minY) < 1 }
        }
        var frames: [CGWindowID: CGRect] = [:]
        for win in windows where win.frame.width > 0 || watched.contains(win.windowID) {
            frames[win.windowID] = win.frame
        }
        return frames
    }

    private nonisolated static func windowFrames(_ ids: Set<CGWindowID>) -> [CGWindowID: CGRect] {
        Dictionary(WindowListParser.windows(withIDs: ids).map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
    }

    /// Succeeds only if a complete down/up pair was posted strictly within the menu bar strip.
    private nonisolated static func postDragOnBackground(initialActivity: PointerActivity,
                                                         abortOnMove: Bool,
                                                         windowID: CGWindowID, mouseDown down: CGPoint,
                                                         liftNudge: CGPoint?, plannedMouseUp: CGPoint,
                                                         displayBounds: CGRect, menuBarHeight: CGFloat,
                                                         tracker: DragReleaseTracker,
                                                         watched: Set<CGWindowID>) -> Result<Void, DragError> {
        DragEventGate.whilePosting {
            let source = CGEventSource(stateID: .combinedSessionState)
            let permit: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
            for s in [source, CGEventSource(stateID: .hidSystemState)].compactMap({ $0 }) {
                s.setLocalEventsFilterDuringSuppressionState(permit, state: .eventSuppressionStateRemoteMouseDrag)
                s.setLocalEventsFilterDuringSuppressionState(permit, state: .eventSuppressionStateSuppressionInterval)
                s.localEventsSuppressionInterval = 0
            }

            func makeEvent(_ type: CGEventType, at point: CGPoint) -> CGEvent? {
                guard let e = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return nil }
                e.flags = .maskCommand
                e.setIntegerValueField(windowIDEventField, value: Int64(windowID))
                return e
            }

            // Pre-build mouseUp before posting mouseDown so a drag is never left without a matching release.
            guard let downEvent = makeEvent(.leftMouseDown, at: down),
                  let prebuiltUpEvent = makeEvent(.leftMouseUp, at: plannedMouseUp),
                  let savedCursor = CGEvent(source: nil)?.location else { return .failure(.didNotMove) }

            guard !HIDMouseState.activity.aborted(since: initialActivity, abortOnMove: abortOnMove) else {
                return .failure(.userInteracting)
            }
            let hider = CursorHider.begin()
            defer {
                let current = CGEvent(source: nil)?.location
                hider.end(warpingTo: HIDMouseState.activity.restorePoint(
                    since: initialActivity, saved: savedCursor, current: current
                ))
            }

            let start = ContinuousClock.now
            var tracker = tracker
            var upPoint = plannedMouseUp
            var nudged = false

            downEvent.post(tap: .cgSessionEventTap)
            while true {
                usleep(pollIntervalMicros)
                let frames = windowFrames(watched)
                let ready = tracker.observe(frames)
                if tracker.isLifted,
                   let dynamicUp = tracker.dropPoint(in: frames),
                   Self.isWithinMenuBarRail(dynamicUp, displayBounds: displayBounds, menuBarHeight: menuBarHeight) {
                    upPoint = dynamicUp
                }
                if ready || HIDMouseState.activity.aborted(since: initialActivity, abortOnMove: abortOnMove) { break }
                let elapsed = ContinuousClock.now - start
                if !tracker.isLifted, !nudged, let nudge = liftNudge, elapsed >= liftNudgeDelay {
                    nudged = true
                    makeEvent(.leftMouseDragged, at: nudge)?.post(tap: .cgSessionEventTap)
                }
                if elapsed >= releaseTimeout || (!tracker.isLifted && elapsed >= liftTimeout) {
                    break
                }
            }

            let upEvent: CGEvent
            if upPoint == plannedMouseUp {
                upEvent = prebuiltUpEvent
            } else if let dynamicEvent = makeEvent(.leftMouseUp, at: upPoint) {
                upEvent = dynamicEvent
            } else {
                prebuiltUpEvent.location = upPoint
                upEvent = prebuiltUpEvent
            }
            upEvent.post(tap: .cgSessionEventTap)
            usleep(20_000)
            return .success(())
        }
    }
}
