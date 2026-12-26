import CoreGraphics
import Foundation

/// Planned separator configuration for Settings → Layout (`.expandedAll`) based on available menu bar space.
public enum EditorSeparatorPlan: Equatable, Sendable {
    /// Plenty of room for all Hidden + Always Hidden items plus the 8 pt divider line between Always Hidden and Hidden.
    case showAlwaysHiddenDivider
    /// All Hidden + Always Hidden items fit when both separators collapse to 1 pt `.zero` (no divider line).
    case compactAllFit
    /// Space is insufficient for all items: show no divider line, display Hidden right-to-left first, then
    /// Always Hidden right-to-left while space remains, and push all remaining leftmost items cleanly off screen.
    case overflow(OverflowCutoff)

    public enum OverflowCutoff: Equatable, Sendable {
        /// All Hidden items fit, 0 Always Hidden items fit: `H = .zero`, `AH = .pushOut` (no extra separator needed).
        case pushOutAlwaysHidden
        /// 0 Hidden items fit: `H = .pushOut`, `AH = .parked` (no extra separator needed).
        case pushOutHiddenAndAlwaysHidden
        /// Partial fit: `H = .zero`, `AH = .zero`, and place an ephemeral `pushOut` cutoff separator immediately to the
        /// left of `windowID` (the leftmost item that fits) so everything to its left is pushed off screen deterministically.
        case cutoffLeftOf(CGWindowID)
    }
}

/// Pure layout logic for Settings → Layout: notch-safe reconciliation, drop target computation, and fallback icons.
public enum LayoutPlanner {
    /// Whether `items` represent a trustworthy snapshot (collapsed push-out separators or both separators on screen).
    public static func isReliableSnapshot(items: [BarItem], controls: BarControlIDs, displayBounds: CGRect) -> Bool {
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              byID[controls.icon] != nil else { return false }
        let hReliable = SectionPartitioner.isSeparatorReliable(h, displayBounds: displayBounds)
        let ahReliable = (h.frame.width >= 1000 && ah.frame.minX < h.frame.minX)
            || SectionPartitioner.isSeparatorReliable(ah, displayBounds: displayBounds)
        return ahReliable && hReliable
    }

    /// Whether either FlexBar separator is currently in screen-spanning push-out mode (`width >= 1000`).
    public static func hasPushOutSeparator(items: [BarItem], controls: BarControlIDs?) -> Bool {
        guard let controls else { return false }
        return items.contains { item in
            (item.windowID == controls.hiddenSeparator || item.windowID == controls.alwaysHiddenSeparator)
                && item.frame.width >= 1000
        }
    }

    /// Whether `item` is squeezed off screen in the Layout editor.
    ///
    /// While collapsed/expanded (`hasPushOutSeparator == true`), negative-X items are intentionally pushed out by
    /// FlexBar's wide separator rather than crowded out of the bar. In `.expandedAll` (`hasPushOutSeparator == false`),
    /// every `!item.isOnScreen` item—whether behind the notch, covered by app menus, or pushed past `displayBounds.minX`—is
    /// off-screen due to insufficient menu bar space.
    public static func isOffscreenInEditor(_ item: BarItem, hasPushOutSeparator: Bool, displayBounds: CGRect) -> Bool {
        if hasPushOutSeparator {
            return ControlGuard.isObscured(item, displayBounds: displayBounds)
        }
        return !item.isOnScreen || item.frame.isEmpty || !displayBounds.intersects(item.frame)
    }

    /// Returns the window IDs of all displayed non-control items that currently do not fit on screen in the editor.
    ///
    /// Pass `isEditingLayout: true` once `.expandedAll` (including overflow push-out modes) is active so items pushed
    /// off screen by `AH = .pushOut` or an overflow cutoff separator are still accurately flagged as off-screen.
    public static func offscreenEditorItemIDs(in layout: BarLayout, items: [BarItem],
                                              controls: BarControlIDs?, displayBounds: CGRect,
                                              isEditingLayout: Bool = false) -> Set<CGWindowID> {
        let pushOut = !isEditingLayout && hasPushOutSeparator(items: items, controls: controls)
        let controlSet = controls?.all ?? []
        var ids: Set<CGWindowID> = []
        for section in BarSection.allCases {
            for item in layout[section, default: []] where !controlSet.contains(item.windowID) {
                if isOffscreenInEditor(item, hasPushOutSeparator: pushOut, displayBounds: displayBounds) {
                    ids.insert(item.windowID)
                }
            }
        }
        return ids
    }

    /// Plans how Settings → Layout should configure FlexBar's separators for the available horizontal menu bar width.
    ///
    /// - When all Hidden + Always Hidden items plus the 8 pt divider fit, shows the single AlwaysHidden | Hidden divider.
    /// - When space is tighter, hides all divider lines (`1 pt` `.zero`).
    /// - When space cannot fit every item, deterministically prioritizes `Hidden` from right to left first, then
    ///   `Always Hidden` from right to left while space remains, pushing everything else off screen left so macOS never
    ///   invokes its arbitrary overflow-hiding order.
    public static func planEditorSeparators(
        stableLayout: BarLayout,
        items: [BarItem],
        controls: BarControlIDs,
        display: DisplayGeometry,
        lineWidth: CGFloat = 8,
        zeroWidth: CGFloat = 1,
        notchKeepOutMargin: CGFloat = 20,
        nonNotchedMenuMargin: CGFloat = 320
    ) -> EditorSeparatorPlan {
        guard let icon = items.first(where: { $0.windowID == controls.icon }) else {
            return .showAlwaysHiddenDivider
        }
        let hidden = stableLayout[.hidden, default: []]
        let alwaysHidden = stableLayout[.alwaysHidden, default: []]
        let hiddenWidth = hidden.reduce(CGFloat(0)) { $0 + max($1.frame.width, 0) }
        let alwaysHiddenWidth = alwaysHidden.reduce(CGFloat(0)) { $0 + max($1.frame.width, 0) }
        let totalItemsWidth = hiddenWidth + alwaysHiddenWidth
        guard totalItemsWidth > 0 else { return .showAlwaysHiddenDivider }

        let leftUsableEdge: CGFloat
        if let notchRightX = display.notchRightX {
            leftUsableEdge = notchRightX + notchKeepOutMargin
        } else {
            leftUsableEdge = display.frame.minX + nonNotchedMenuMargin
        }
        let availableWidth = max(0, icon.frame.minX - leftUsableEdge)

        if totalItemsWidth + lineWidth + zeroWidth <= availableWidth {
            return .showAlwaysHiddenDivider
        }
        if totalItemsWidth + zeroWidth * 2 <= availableWidth {
            return .compactAllFit
        }

        // Overflow: prioritize Hidden right-to-left first, then Always Hidden right-to-left while space remains.
        var remaining = availableWidth - zeroWidth
        var visibleHidden: [BarItem] = []
        for item in hidden.reversed() {
            let width = max(item.frame.width, 0)
            guard width <= remaining else { break }
            remaining -= width
            visibleHidden.append(item)
        }

        if visibleHidden.count < hidden.count {
            guard let leftmostVisible = visibleHidden.last else {
                return .overflow(.pushOutHiddenAndAlwaysHidden)
            }
            return .overflow(.cutoffLeftOf(leftmostVisible.windowID))
        }

        // All Hidden items fit; spend remaining width on Always Hidden right-to-left.
        remaining -= zeroWidth
        var visibleAlwaysHidden: [BarItem] = []
        for item in alwaysHidden.reversed() {
            let width = max(item.frame.width, 0)
            guard width <= remaining else { break }
            remaining -= width
            visibleAlwaysHidden.append(item)
        }

        guard let leftmostVisibleAH = visibleAlwaysHidden.last else {
            return .overflow(.pushOutAlwaysHidden)
        }
        return .overflow(.cutoffLeftOf(leftmostVisibleAH.windowID))
    }

    /// Returns `true` when displaying the `.line` divider between Always Hidden and Hidden in `.expandedAll` would
    /// crowd Hidden or Always Hidden icons past the usable left edge.
    public static func shouldUseCompactSeparatorsInEditor(
        stableLayout: BarLayout,
        items: [BarItem],
        controls: BarControlIDs,
        display: DisplayGeometry,
        lineWidth: CGFloat = 8,
        zeroWidth: CGFloat = 1,
        notchKeepOutMargin: CGFloat = 20,
        nonNotchedMenuMargin: CGFloat = 320
    ) -> Bool {
        planEditorSeparators(
            stableLayout: stableLayout,
            items: items,
            controls: controls,
            display: display,
            lineWidth: lineWidth,
            zeroWidth: zeroWidth,
            notchKeepOutMargin: notchKeepOutMargin,
            nonNotchedMenuMargin: nonNotchedMenuMargin
        ) != .showAlwaysHiddenDivider
    }

    /// Reconciles live editing layout with the last reliable collapsed snapshot so items squeezed behind the notch,
    /// pushed past the screen's left edge, clamped onto a separator, or omitted from live layout during `.expandedAll`
    /// stay in their true sections (e.g. Always Hidden) while still reflecting live on-screen reorders and app quits.
    public static func reconcile(live: BarLayout, previous: BarLayout, items: [BarItem],
                                 controls: BarControlIDs, displayBounds: CGRect,
                                 runningPIDs: Set<pid_t>? = nil,
                                 aliveUnownedWindowIDs: Set<CGWindowID> = []) -> BarLayout {
        guard !previous.isEmpty else { return live }
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        let pushOut = hasPushOutSeparator(items: items, controls: controls)

        let hReliable: Bool
        let ahReliable: Bool
        if pushOut {
            hReliable = byID[controls.hiddenSeparator].map {
                SectionPartitioner.isSeparatorReliable($0, displayBounds: displayBounds)
            } ?? false
            ahReliable = {
                guard let ah = byID[controls.alwaysHiddenSeparator] else { return false }
                if let h = byID[controls.hiddenSeparator], h.frame.width >= 1000, ah.frame.minX < h.frame.minX {
                    return true
                }
                return SectionPartitioner.isSeparatorReliable(ah, displayBounds: displayBounds)
            }()
        } else {
            hReliable = byID[controls.hiddenSeparator]?.isOnScreen ?? false
            ahReliable = byID[controls.alwaysHiddenSeparator]?.isOnScreen ?? false
        }

        var previousSection: [CGWindowID: BarSection] = [:]
        var previousRank: [CGWindowID: Int] = [:]
        var previousItemByID: [CGWindowID: BarItem] = [:]
        var identityCounts: [ItemIdentity: Int] = [:]
        for section in BarSection.allCases {
            for item in previous[section, default: []] {
                if let id = item.identity { identityCounts[id, default: 0] += 1 }
            }
        }
        var previousIdentitySection: [ItemIdentity: BarSection] = [:]
        var previousIdentityRank: [ItemIdentity: Int] = [:]
        for section in BarSection.allCases {
            for (idx, item) in previous[section, default: []].enumerated() {
                previousSection[item.windowID] = section
                previousRank[item.windowID] = idx
                previousItemByID[item.windowID] = item
                if let id = item.identity, identityCounts[id] == 1 {
                    previousIdentitySection[id] = section
                    previousIdentityRank[id] = idx
                }
            }
        }

        var result: BarLayout = [.alwaysHidden: [], .hidden: [], .visible: []]
        var seenWindowIDs: Set<CGWindowID> = []
        var seenIdentities: Set<ItemIdentity> = []

        for section in BarSection.allCases {
            for item in live[section, default: []] where !item.isFlexBarOwnItem && !controls.all.contains(item.windowID) {
                let wid = item.windowID
                seenWindowIDs.insert(wid)
                if let id = item.identity { seenIdentities.insert(id) }
                let offscreen = isOffscreenInEditor(item, hasPushOutSeparator: pushOut, displayBounds: displayBounds)
                let prev = previousSection[wid] ?? (offscreen ? item.identity.flatMap { previousIdentitySection[$0] } : nil)
                let targetSection: BarSection
                if let prev {
                    if offscreen {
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
                var reconciledItem = item
                if item.frame.isEmpty {
                    // A zero-sized window cannot be cropped from the visible menu bar, even if its
                    // on-screen flag lags or a wide overflow separator puts it at negative X.
                    reconciledItem.isOnScreen = false
                    if let previous = previousItemByID[wid], !previous.frame.isEmpty {
                        reconciledItem.frame.size = previous.frame.size
                    }
                }
                result[targetSection, default: []].append(reconciledItem)
            }
        }

        // Retain squeezed-out items from `previous` that macOS omitted from `live` while their owning apps still run.
        if let runningPIDs {
            for section in BarSection.allCases {
                for prevItem in previous[section, default: []] {
                    guard !controls.all.contains(prevItem.windowID),
                          !prevItem.isFlexBarOwnItem,
                          !seenWindowIDs.contains(prevItem.windowID) else { continue }
                    if let id = prevItem.identity, seenIdentities.contains(id) { continue }
                    let isAlive: Bool
                    if let pid = prevItem.pid {
                        isAlive = runningPIDs.contains(pid)
                    } else {
                        isAlive = aliveUnownedWindowIDs.contains(prevItem.windowID)
                    }
                    guard isAlive else { continue }
                    var retained = prevItem
                    retained.isOnScreen = false
                    seenWindowIDs.insert(retained.windowID)
                    if let id = retained.identity { seenIdentities.insert(id) }
                    result[section, default: []].append(retained)
                }
            }
        }

        func rank(of item: BarItem) -> Int? {
            previousRank[item.windowID] ?? item.identity.flatMap { previousIdentityRank[$0] }
        }

        // Merge off-screen items back into their `previousRank`-relative slots among on-screen items so an off-screen
        // item sitting to the right of an on-screen item (e.g. Clash Verge to the right of Bob) never jumps to its left,
        // while still preserving any live on-screen reorders.
        for section in BarSection.allCases {
            let sectionItems = result[section, default: []]
            guard sectionItems.contains(where: {
                isOffscreenInEditor($0, hasPushOutSeparator: pushOut, displayBounds: displayBounds)
            }) else { continue }
            let onScreen = sectionItems.filter {
                !isOffscreenInEditor($0, hasPushOutSeparator: pushOut, displayBounds: displayBounds)
            }
            let offScreen = sectionItems
                .filter { isOffscreenInEditor($0, hasPushOutSeparator: pushOut, displayBounds: displayBounds) }
                .sorted { a, b in
                    let ra = rank(of: a) ?? -1
                    let rb = rank(of: b) ?? -1
                    if ra != rb { return ra < rb }
                    return (a.frame.minX, a.windowID) < (b.frame.minX, b.windowID)
                }

            var merged: [BarItem] = []
            merged.reserveCapacity(sectionItems.count)
            var offIdx = 0
            for liveItem in onScreen {
                let liveRank = rank(of: liveItem) ?? Int.max
                while offIdx < offScreen.count, (rank(of: offScreen[offIdx]) ?? -1) < liveRank {
                    merged.append(offScreen[offIdx])
                    offIdx += 1
                }
                merged.append(liveItem)
            }
            while offIdx < offScreen.count {
                merged.append(offScreen[offIdx])
                offIdx += 1
            }
            result[section] = merged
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

    /// Unidentified windows are still scanned and captured, but have no draggable tile yet.
    /// Translate the visible insertion slot back to the full list used by resolveDrop.
    public static func layoutIndex(for slot: Int, moving id: CGWindowID,
                                   displayed: [BarItem], all: [BarItem]) -> Int {
        guard displayed.count != all.count else { return slot }
        // Dropping back in the same visible slot must not cross an unseen neighbor.
        if displayed.firstIndex(where: { $0.windowID == id }) == slot,
           let original = all.firstIndex(where: { $0.windowID == id }) {
            return original
        }
        let tiles = displayed.filter { $0.windowID != id }
        let windows = all.filter { $0.windowID != id }
        guard tiles.indices.contains(slot) else { return windows.count }
        return windows.firstIndex { $0.windowID == tiles[slot].windowID } ?? windows.count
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
    /// Use the actual owner or status item name. Never render internal window IDs (`Item-0`) or raw reverse-DNS bundle IDs.
    public static func name(for item: BarItem, applicationName: String?) -> String? {
        let safeWindowTitle = trimmed(item.windowTitle).flatMap { isInternalWindowTitle($0) ? nil : $0 }
        let safeAXDesc = trimmed(item.axDescription).flatMap { looksLikeBundleIdentifier($0) ? nil : $0 }
        let safeAXTitle = trimmed(item.axTitle).flatMap { looksLikeBundleIdentifier($0) ? nil : $0 }
        let detail = safeAXDesc ?? safeAXTitle ?? safeWindowTitle
        let appName = trimmed(applicationName).flatMap { looksLikeBundleIdentifier($0) ? nil : $0 }
        if item.bundleID == "com.apple.controlcenter" || item.bundleID == "com.apple.systemuiserver" {
            return detail ?? appName
        }
        return appName ?? detail
    }

    /// Returns `true` when `text` looks like a reverse-DNS bundle identifier (e.g. `com.aououou.FlexBar`).
    public static func looksLikeBundleIdentifier(_ text: String) -> Bool {
        guard let s = trimmed(text), !s.contains(where: \.isWhitespace) else { return false }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        let tld = parts[0].lowercased()
        let knownTLDs: Set<String> = ["com", "io", "org", "net", "app", "dev", "me", "co", "cc", "cn", "de", "uk", "jp", "edu", "gov"]
        guard knownTLDs.contains(tld) else { return false }
        return s.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_")
        }
    }

    /// Returns `true` for non-user-facing AppKit/ControlCenter `kCGWindowName` tokens (`Item-0`, `BentoBox-0`, bundle IDs).
    public static func isInternalWindowTitle(_ text: String) -> Bool {
        guard let s = trimmed(text) else { return true }
        if BarControlNames.isOwnWindowTitle(s) || looksLikeBundleIdentifier(s) { return true }
        if s == "BentoBox" || s.hasPrefix("BentoBox-") { return true }
        if s.hasPrefix("Item-"), s.dropFirst("Item-".count).allSatisfy(\.isNumber) { return true }
        return false
    }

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
