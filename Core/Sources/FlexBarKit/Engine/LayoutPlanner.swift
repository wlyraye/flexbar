import CoreGraphics
import Foundation

/// Pure layout logic for Settings → Layout: notch-safe reconciliation, drop target computation, and fallback icons.
public enum LayoutPlanner {
    /// Whether `items` represent a trustworthy snapshot (collapsed push-out separators or both separators on screen).
    public static func isReliableSnapshot(items: [BarItem], controls: BarControlIDs, displayBounds: CGRect) -> Bool {
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              byID[controls.icon] != nil else { return false }
        return SectionPartitioner.isSeparatorReliable(ah, displayBounds: displayBounds)
            && SectionPartitioner.isSeparatorReliable(h, displayBounds: displayBounds)
    }

    /// Reconciles live editing layout with the last reliable snapshot so items obscured under the notch don't falsely
    /// jump into Always Hidden while still reflecting live on-screen reorders.
    public static func reconcile(live: BarLayout, previous: BarLayout, items: [BarItem],
                                 controls: BarControlIDs, displayBounds: CGRect) -> BarLayout {
        guard !previous.isEmpty else { return live }
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        let ahReliable = byID[controls.alwaysHiddenSeparator].map {
            SectionPartitioner.isSeparatorReliable($0, displayBounds: displayBounds)
        } ?? false
        let hReliable = byID[controls.hiddenSeparator].map {
            SectionPartitioner.isSeparatorReliable($0, displayBounds: displayBounds)
        } ?? false

        var previousSection: [CGWindowID: BarSection] = [:]
        var previousRank: [CGWindowID: Int] = [:]
        for section in BarSection.allCases {
            for (idx, item) in previous[section, default: []].enumerated() {
                previousSection[item.windowID] = section
                previousRank[item.windowID] = idx
            }
        }

        var result: BarLayout = [.alwaysHidden: [], .hidden: [], .visible: []]
        for section in BarSection.allCases {
            for item in live[section, default: []] {
                let wid = item.windowID
                let obscured = ControlGuard.isObscured(item, displayBounds: displayBounds)
                let targetSection: BarSection
                if let prev = previousSection[wid] {
                    if obscured {
                        targetSection = prev
                    } else if !hReliable && !ahReliable {
                        targetSection = prev
                    } else if !ahReliable && ((prev == .alwaysHidden && section == .hidden) || (prev == .hidden && section == .alwaysHidden)) {
                        targetSection = prev
                    } else {
                        targetSection = section
                    }
                } else {
                    targetSection = section
                }
                result[targetSection, default: []].append(item)
            }
        }

        // Preserve relative order of obscured items from `previous` while keeping on-screen live order.
        for section in BarSection.allCases {
            let sectionItems = result[section, default: []]
            guard sectionItems.contains(where: { ControlGuard.isObscured($0, displayBounds: displayBounds) }) else { continue }
            let onScreen = sectionItems.filter { !ControlGuard.isObscured($0, displayBounds: displayBounds) }
            let offScreen = sectionItems
                .filter { ControlGuard.isObscured($0, displayBounds: displayBounds) }
                .sorted { (previousRank[$0.windowID] ?? Int.max) < (previousRank[$1.windowID] ?? Int.max) }
            result[section] = offScreen + onScreen
        }
        return result
    }

    /// Computes insertion index in the target list (after removing `draggedIndex` if dragging within the same section).
    public static func insertionIndex(dropX: CGFloat, tileMidXs: [CGFloat], draggedIndex: Int? = nil) -> Int {
        let filtered: [CGFloat]
        if let draggedIndex, tileMidXs.indices.contains(draggedIndex) {
            var copy = tileMidXs
            copy.remove(at: draggedIndex)
            filtered = copy
        } else {
            filtered = tileMidXs
        }
        return filtered.firstIndex(where: { dropX < $0 }) ?? filtered.count
    }

    /// Resolves a UI drop (`item` → `targetSection` at `index` post-removal) into a concrete `MoveTarget`, or `nil` if no-op.
    public static func resolveDrop(item: BarItem, to targetSection: BarSection, at index: Int,
                                   in layout: BarLayout, controls: BarControlIDs) -> MoveTarget? {
        guard item.isMovable else { return nil }

        let currentSection = BarSection.allCases.first { sec in
            layout[sec, default: []].contains(where: { $0.windowID == item.windowID })
        }
        var targetList = layout[targetSection, default: []]
        let oldIndex = targetList.firstIndex(where: { $0.windowID == item.windowID })
        if let oldIndex { targetList.remove(at: oldIndex) }

        // Clamp drop before immovable trailing system items (Clock / Control Center).
        let firstImmovable = targetList.firstIndex(where: { !$0.isMovable }) ?? targetList.count
        let clamped = max(0, min(index, firstImmovable))

        if currentSection == targetSection, let oldIndex, clamped == oldIndex {
            return nil
        }

        if clamped < targetList.count {
            return .leftOf(targetList[clamped].windowID)
        }
        switch targetSection {
        case .alwaysHidden:
            return .leftOf(controls.alwaysHiddenSeparator)
        case .hidden:
            return .leftOf(controls.hiddenSeparator)
        case .visible:
            if let lastMovable = targetList.last(where: \.isMovable) {
                return .rightOf(lastMovable.windowID)
            }
            return .rightOf(controls.icon)
        }
    }

    /// Fallback SF Symbol for macOS Control Center / system modules when Screen Recording previews are unavailable.
    public static func systemSymbolName(for item: BarItem) -> String? {
        ItemFallbackAppearance.symbol(for: item)
    }
}

/// Layout-editor geometry for current tiles only. Removed tiles may still send geometry callbacks during exit
/// transitions; neither their frames nor stale entries should accumulate across refreshes.
public struct TileFrameMemory: Sendable {
    public private(set) var frames: [CGWindowID: CGRect] = [:]
    private var live: Set<CGWindowID> = []

    public init(ids: Set<CGWindowID> = []) {
        live = ids
    }

    public mutating func retain(_ ids: Set<CGWindowID>) {
        guard live != ids else { return }
        live = ids
        if frames.keys.contains(where: { !ids.contains($0) }) {
            frames = frames.filter { ids.contains($0.key) }
        }
    }

    public mutating func record(_ frame: CGRect, for id: CGWindowID) {
        guard live.contains(id), frames[id] != frame else { return }
        frames[id] = frame
    }
}

/// Fallback visual appearance when no live capture is available (no Screen Recording, off-screen behind notch,
/// or not captured yet): SF Symbol for system modules, app icon otherwise, plus a short disambiguating label.
public enum ItemFallbackAppearance {
    /// Returns an SF Symbol for a system item by AX identifier (`com.apple.menuextra.<module>`) or bundle ID.
    /// Returns `nil` when the owning app's icon should be shown instead.
    public static func symbol(for item: BarItem) -> String? {
        if let identifier = item.axIdentifier, identifier.hasPrefix(menuExtraPrefix) {
            let module = identifier.dropFirst(menuExtraPrefix.count).lowercased()
            if let match = moduleSymbols.first(where: { module.hasPrefix($0.module) }) {
                return match.symbol
            }
        }
        return item.bundleID.flatMap { ownerSymbols[$0] }
    }

    /// Short label for a fallback tile, or `nil` when the icon alone is sufficient.
    /// Wide text items (`>= minLabelWidth`) show their AX title or description; narrow items show their description
    /// only when multiple tiles share the same app icon (`sharesIcon`).
    public static func label(for item: BarItem, sharesIcon: Bool) -> String? {
        if item.frame.width >= minLabelWidth {
            return trimmed(item.axTitle) ?? trimmed(item.axDescription)
        }
        guard sharesIcon, symbol(for: item) == nil else { return nil }
        return trimmed(item.axDescription)
    }

    /// Computes fallback labels for a collection of displayed items, identifying items that share an app icon.
    public static func labels(for items: [BarItem]) -> [CGWindowID: String] {
        let iconCounts = Dictionary(
            items.filter { symbol(for: $0) == nil }.map { ($0.bundleID ?? "", 1) },
            uniquingKeysWith: +
        )
        var result: [CGWindowID: String] = [:]
        for item in items {
            let shares = symbol(for: item) == nil && iconCounts[item.bundleID ?? "", default: 0] > 1
            if let label = label(for: item, sharesIcon: shares) {
                result[item.windowID] = label
            }
        }
        return result
    }

    /// Horizontal overhead beside label text on wide tiles (padding + icon + spacing).
    public static let besideOverhead: CGFloat = 26
    /// Horizontal overhead below the icon on narrow tiles (padding).
    public static let belowOverhead: CGFloat = 4
    /// Tiles narrower than this show only the icon unless multiple items share it.
    public static let minLabelWidth: CGFloat = 44

    /// Font size for fallback labels: larger beside the icon on wide tiles, compact below it on narrow tiles.
    public static func labelFontSize(itemWidth: CGFloat) -> CGFloat {
        itemWidth >= minLabelWidth ? 11 : 8
    }

    /// Minimum width a fallback tile needs so its label isn't truncated unnecessarily.
    public static func tileWidth(itemWidth: CGFloat, labelTextWidth: CGFloat?) -> CGFloat {
        guard let labelTextWidth else { return itemWidth }
        let overhead = itemWidth >= minLabelWidth ? besideOverhead : belowOverhead
        return max(itemWidth, labelTextWidth + overhead)
    }

    static let menuExtraPrefix = "com.apple.menuextra."

    static let moduleSymbols: [(module: String, symbol: String)] = [
        ("wifi", "wifi"),
        ("battery", "battery.75percent"),
        ("bluetooth", "dot.radiowaves.left.and.right"),
        ("sound", "speaker.wave.2.fill"),
        ("volume", "speaker.wave.2.fill"),
        ("focus", "moon.fill"),
        ("display", "sun.max.fill"),
        ("screenmirroring", "rectangle.on.rectangle"),
        ("airdrop", "airplayaudio"),
        ("nowplaying", "play.fill"),
        ("keyboardbrightness", "light.max"),
        ("textinput", "keyboard"),
        ("user", "person.crop.circle"),
        ("accessibility", "accessibility"),
        ("timemachine", "clock.arrow.trianglehead.counterclockwise.rotate.90"),
        ("vpn", "network.badge.shield.half.filled"),
        ("siri", "mic.fill"),
        ("clock", "clock"),
        ("controlcenter", "switch.2"),
    ]

    static let ownerSymbols: [String: String] = [
        "com.apple.Spotlight": "magnifyingglass",
        "com.apple.Siri": "mic.fill",
    ]

    static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
