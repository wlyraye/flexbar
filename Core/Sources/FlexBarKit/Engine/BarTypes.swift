import CoreGraphics
import Foundation

/// Logical sections of the menu bar, ordered left to right.
public enum BarSection: String, CaseIterable, Codable, Hashable, Sendable {
    case alwaysHidden
    case hidden
    case visible
}

/// Expansion state of FlexBar's separators.
public enum ExpansionState: Int, Comparable, Hashable, Sendable {
    /// Both Hidden and Always Hidden are pushed off screen left.
    case collapsed
    /// Hidden is shown inline; Always Hidden remains pushed off screen.
    case expanded
    /// All sections are visible (used exclusively while editing in Settings → Layout).
    case expandedAll

    public static func < (lhs: ExpansionState, rhs: ExpansionState) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Plain click on the FlexBar icon toggles collapsed ↔ expanded (never reveals Always Hidden).
    public var toggled: ExpansionState {
        self == .collapsed ? .expanded : .collapsed
    }
}

/// Stable autosave names and bundle identity for FlexBar's status items.
public enum BarControlNames {
    public static let appBundleID = "com.aououou.FlexBar"
    public static let icon = "FlexBarIcon"
    public static let hiddenSeparator = "FlexBarHiddenSeparator"
    public static let alwaysHiddenSeparator = "FlexBarAlwaysHiddenSeparator"
    /// Ephemeral Layout-editor overflow cutoff separator (exists only while editing a partially overflowing bar).
    public static let overflowSeparator = "FlexBarOverflowSeparator"

    public static let allTitles: Set<String> = [
        icon,
        hiddenSeparator,
        alwaysHiddenSeparator,
        overflowSeparator,
    ]

    public static func isOwnWindowTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return allTitles.contains(trimmed)
            || trimmed == appBundleID
            || trimmed.hasPrefix("\(appBundleID)-")
            || trimmed.hasPrefix("FlexBar")
    }
}

/// Window IDs of FlexBar's status items in the active menu bar.
public struct BarControlIDs: Hashable, Sendable {
    public var icon: CGWindowID
    public var hiddenSeparator: CGWindowID
    public var alwaysHiddenSeparator: CGWindowID
    public var overflowSeparator: CGWindowID?

    public init(icon: CGWindowID, hiddenSeparator: CGWindowID, alwaysHiddenSeparator: CGWindowID,
                overflowSeparator: CGWindowID? = nil) {
        self.icon = icon
        self.hiddenSeparator = hiddenSeparator
        self.alwaysHiddenSeparator = alwaysHiddenSeparator
        self.overflowSeparator = overflowSeparator
    }

    public var all: Set<CGWindowID> {
        var ids: Set<CGWindowID> = [icon, hiddenSeparator, alwaysHiddenSeparator]
        if let overflowSeparator { ids.insert(overflowSeparator) }
        return ids
    }
}

/// Real window frames (CG global coordinates) and optional exact host window IDs of FlexBar's status items.
public struct BarControlFrames: Hashable, Sendable {
    public var icon: CGRect?
    public var hidden: CGRect?
    public var alwaysHidden: CGRect?
    public var overflow: CGRect?
    public var iconID: CGWindowID?
    public var hiddenID: CGWindowID?
    public var alwaysHiddenID: CGWindowID?
    public var overflowID: CGWindowID?

    public init(icon: CGRect? = nil, hidden: CGRect? = nil, alwaysHidden: CGRect? = nil, overflow: CGRect? = nil,
                iconID: CGWindowID? = nil, hiddenID: CGWindowID? = nil, alwaysHiddenID: CGWindowID? = nil,
                overflowID: CGWindowID? = nil) {
        self.icon = icon
        self.hidden = hidden
        self.alwaysHidden = alwaysHidden
        self.overflow = overflow
        self.iconID = iconID
        self.hiddenID = hiddenID
        self.alwaysHiddenID = alwaysHiddenID
        self.overflowID = overflowID
    }
}

/// Persistent cross-launch identity for a menu bar icon, derived from Accessibility attributes.
public struct ItemIdentity: Hashable, Codable, Sendable {
    public var bundleID: String
    public var key: String

    public init(bundleID: String, key: String) {
        self.bundleID = bundleID
        self.key = key
    }
}

/// Relative target slot for moving an item via synthetic ⌘-drag.
public enum MoveTarget: Equatable, Hashable, Sendable {
    case leftOf(CGWindowID)
    case rightOf(CGWindowID)

    public var anchorWindowID: CGWindowID {
        switch self {
        case .leftOf(let id), .rightOf(let id): id
        }
    }
}

/// A scanned menu bar item on the active display.
public struct BarItem: Identifiable, Hashable, Sendable {
    public var windowID: CGWindowID
    public var frame: CGRect
    public var windowTitle: String
    public var isOnScreen: Bool
    public var bundleID: String?
    public var pid: pid_t?
    public var axDescription: String?
    public var axTitle: String?
    public var axIdentifier: String?
    public var identityKey: String?
    public var numberedIdentityKey: String?
    public var isMovable: Bool

    public var id: CGWindowID { windowID }

    /// `true` when this window belongs to FlexBar itself (icon, separator, or replicant) and must never appear as a user tile.
    public var isFlexBarOwnItem: Bool {
        bundleID == BarControlNames.appBundleID || BarControlNames.isOwnWindowTitle(windowTitle)
    }

    /// Stable cross-launch identity when ownership and AX key are resolved.
    public var identity: ItemIdentity? {
        guard let bundleID, let identityKey else { return nil }
        return ItemIdentity(bundleID: bundleID, key: identityKey)
    }

    /// Identity before live-number normalization, used to migrate older remembered entries.
    public var numberedIdentity: ItemIdentity? {
        guard let bundleID, let numberedIdentityKey else { return nil }
        return ItemIdentity(bundleID: bundleID, key: numberedIdentityKey)
    }

    public init(windowID: CGWindowID, frame: CGRect, windowTitle: String = "", isOnScreen: Bool = true,
                bundleID: String? = nil, pid: pid_t? = nil, axDescription: String? = nil, axTitle: String? = nil,
                axIdentifier: String? = nil, identityKey: String? = nil, numberedIdentityKey: String? = nil,
                isMovable: Bool = true) {
        self.windowID = windowID
        self.frame = frame
        self.windowTitle = windowTitle
        self.isOnScreen = isOnScreen
        self.bundleID = bundleID
        self.pid = pid
        self.axDescription = axDescription
        self.axTitle = axTitle
        self.axIdentifier = axIdentifier
        self.identityKey = identityKey
        self.numberedIdentityKey = numberedIdentityKey
        self.isMovable = isMovable
    }

    public func with(frame newFrame: CGRect) -> BarItem {
        var copy = self
        copy.frame = newFrame
        return copy
    }
}

/// Items partitioned into the three logical menu bar sections, each ordered left to right.
public typealias BarLayout = [BarSection: [BarItem]]
