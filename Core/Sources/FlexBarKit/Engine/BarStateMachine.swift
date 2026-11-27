import CoreGraphics
import Foundation

/// Reasons the user is currently away from the Mac (pauses background scans and moves).
public enum AwayReason: Hashable, Sendable {
    case displayAsleep
    case screenLocked
    case sessionInactive
    case systemAsleep
}

/// Tracks whether the user is actively present at the Mac.
public struct UserPresenceState: Equatable, Sendable {
    public private(set) var activeReasons: Set<AwayReason> = []

    public init() {}

    public var isAway: Bool { !activeReasons.isEmpty }

    @discardableResult
    public mutating func begin(_ reason: AwayReason) -> Bool {
        let wasAway = isAway
        activeReasons.insert(reason)
        return isAway != wasAway
    }

    @discardableResult
    public mutating func end(_ reason: AwayReason) -> Bool {
        let wasAway = isAway
        activeReasons.remove(reason)
        return isAway != wasAway
    }

    /// Physical click on FlexBar's own icon proves the user is at the Mac; clears any missed wake/unlock reasons.
    @discardableResult
    public mutating func confirmPresent() -> Bool {
        let wasAway = isAway
        activeReasons.removeAll()
        return wasAway
    }
}

/// Detects clicks on secondary-display FlexBar icon replicas that macOS drops instead of delivering to the button.
public struct ReplicaClickTracker: Sendable {
    public struct PendingClick: Equatable, Sendable {
        public var displayID: CGDirectDisplayID
        public var rect: CGRect
        public var timestamp: TimeInterval
        public var isRightClick: Bool
        public var optionHeld: Bool
    }

    public private(set) var pending: PendingClick?
    private var handledTimestamp: TimeInterval?
    public static let hitSlop: CGFloat = 4

    public init() {}

    public mutating func handleGlobalMouseDown(at point: CGPoint, timestamp: TimeInterval,
                                               isRightClick: Bool, optionHeld: Bool,
                                               replicaIcons: [CGDirectDisplayID: CGRect]) -> PendingClick? {
        for (displayID, rect) in replicaIcons where rect.insetBy(dx: -Self.hitSlop, dy: -Self.hitSlop).contains(point) {
            let click = PendingClick(displayID: displayID, rect: rect, timestamp: timestamp,
                                     isRightClick: isRightClick, optionHeld: optionHeld)
            pending = click
            return click
        }
        pending = nil
        return nil
    }

    public mutating func handleDeliveredLocalMouseDown(timestamp: TimeInterval) {
        if let pending, abs(pending.timestamp - timestamp) < 0.05 {
            self.pending = nil
        }
    }

    public mutating func handleGlobalMouseUp(at point: CGPoint, timestamp: TimeInterval,
                                             isRightClick: Bool) -> PendingClick? {
        guard let click = pending, click.isRightClick == isRightClick else { return nil }
        pending = nil
        guard click.rect.insetBy(dx: -Self.hitSlop, dy: -Self.hitSlop).contains(point) else { return nil }
        handledTimestamp = click.timestamp
        return click
    }

    public mutating func shouldIgnoreLateAction(eventTimestamp: TimeInterval) -> Bool {
        guard let handled = handledTimestamp else { return false }
        if abs(eventTimestamp - handled) < 0.5 {
            handledTimestamp = nil
            return true
        }
        return false
    }

    public mutating func reset() {
        pending = nil
        handledTimestamp = nil
    }
}

/// Detects when polled control frames have stabilized after changing separator lengths.
public struct SettleChecker: Sendable {
    private let baseline: [CGWindowID: CGRect]
    private var previous: [CGWindowID: CGRect]?
    private var sawChange = false
    private var stableCount = 0

    public init(baseline: [CGWindowID: CGRect]) {
        self.baseline = baseline
    }

    public mutating func observe(_ current: [CGWindowID: CGRect], elapsed: Duration,
                                 minElapsed: Duration = .milliseconds(100),
                                 changeDeadline: Duration = .milliseconds(250)) -> Bool {
        if current != baseline { sawChange = true }
        if current == previous {
            stableCount += 1
        } else {
            stableCount = 0
            previous = current
        }
        guard elapsed >= minElapsed, stableCount >= 1 else { return false }
        return sawChange || elapsed >= changeDeadline
    }
}

/// What happens when the user clicks the FlexBar menu bar icon while Settings → Layout is open.
public enum IconClickEditingDecision: Equatable, Sendable {
    case proceedNormally
    case ignoreBecauseSettingsIsFocused
    case yieldBackgroundEditorAndToggle
}

/// Single source of truth for FlexBar's interactive bar state.
public struct BarStateMachine: Equatable, Sendable {
    public private(set) var expansion: ExpansionState = .collapsed
    public private(set) var isEditingLayout = false
    public var presence = UserPresenceState()

    public init() {}

    /// Background auto-placement and hidden-order recovery only run when collapsed, not editing, and user is present.
    public var allowsBackgroundArrangement: Bool {
        expansion == .collapsed && !isEditingLayout && !presence.isAway
    }

    public mutating func setExpansion(_ state: ExpansionState) {
        expansion = state
    }

    public mutating func toggleInline() -> ExpansionState {
        expansion = expansion.toggled
        return expansion
    }

    public mutating func beginEditing() {
        isEditingLayout = true
        expansion = .expandedAll
    }

    public mutating func endEditing(restoring target: ExpansionState = .collapsed) {
        isEditingLayout = false
        expansion = target
    }

    public func decideIconClick(settingsWindowKey: Bool) -> IconClickEditingDecision {
        guard isEditingLayout else { return .proceedNormally }
        return settingsWindowKey ? .ignoreBecauseSettingsIsFocused : .yieldBackgroundEditorAndToggle
    }
}
