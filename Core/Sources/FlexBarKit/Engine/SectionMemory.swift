import CoreGraphics
import Foundation

/// Partitions scanned menu bar items into the three logical sections relative to FlexBar's controls.
public enum SectionPartitioner {
    public static func partition(_ items: [BarItem], controls: BarControlIDs) -> BarLayout {
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              let icon = byID[controls.icon] else { return [:] }

        let sorted = items
            .filter { !controls.all.contains($0.windowID) && !$0.isFlexBarOwnItem }
            .sorted { ($0.frame.minX, $0.windowID) < ($1.frame.minX, $1.windowID) }

        var layout: BarLayout = [.alwaysHidden: [], .hidden: [], .visible: []]
        for item in sorted {
            let x = item.frame.minX
            if x < ah.frame.minX {
                layout[.alwaysHidden, default: []].append(item)
            } else if x < icon.frame.minX {
                // Items between AH and Icon (including wedged items between H and Icon) belong to Hidden.
                layout[.hidden, default: []].append(item)
            } else {
                layout[.visible, default: []].append(item)
            }
        }
        _ = h
        return layout
    }

    /// Movable on-screen owned items that landed between the Hidden separator and `FlexBarIcon` while collapsed
    /// (need tucking left of H).
    public static func wedgedBetweenHiddenAndIcon(_ items: [BarItem], controls: BarControlIDs) -> [BarItem] {
        let byID = Dictionary(items.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              let icon = byID[controls.icon],
              ah.frame.minX < h.frame.minX,
              h.frame.minX < icon.frame.minX else { return [] }

        return items
            .filter {
                !controls.all.contains($0.windowID)
                    && !$0.isFlexBarOwnItem
                    && $0.isMovable
                    && $0.isOnScreen
                    && $0.bundleID != nil
                    && $0.frame.width > 0
                    && $0.frame.minX >= h.frame.minX
                    && $0.frame.minX < icon.frame.minX
            }
            .sorted { ($0.frame.minX, $0.windowID) < ($1.frame.minX, $1.windowID) }
    }

    public static func isSeparatorReliable(_ separator: BarItem, displayBounds: CGRect) -> Bool {
        separator.frame.width >= 1000 || !ControlGuard.isObscured(separator, displayBounds: displayBounds)
    }
}

/// Core memory and arrangement engine: remembers each icon's section and left-to-right Hidden sequence, migrates
/// dynamic identities, moves newly installed apps out of Always Hidden, and computes minimal restores across restarts.
public struct SectionMemory: Equatable, Sendable {
    public struct SectionRestore: Equatable, Sendable {
        public var item: BarItem
        public var target: BarSection
        public var identity: ItemIdentity
    }

    public struct OrderRestore: Equatable, Sendable {
        public var item: BarItem
        public var identity: ItemIdentity
    }

    public struct UserMove: Equatable, Sendable {
        public var item: BarItem
        public var from: BarSection
        public var to: BarSection
    }

    public struct ObservationOutcome: Equatable, Sendable {
        public var toRestore: [SectionRestore] = []
        public var toReorder: [OrderRestore] = []
        public var userMoves: [UserMove] = []
        public var seeded: [ItemIdentity] = []
        public var memoryChanged = false
        public var orderChanged = false
    }

    public struct NewItemsDecision: Equatable, Sendable {
        public var toMoveToHidden: [BarItem] = []
        public var learned: Set<ItemIdentity> = []
        public var considered: Set<CGWindowID> = []
    }

    /// Remembered section for each stable identity.
    public private(set) var sections: [ItemIdentity: BarSection]
    /// Remembered left-to-right order for icons in `.hidden` (retains quit apps' relative slots).
    public private(set) var hiddenOrder: [ItemIdentity]

    private var observedSections: [CGWindowID: BarSection] = [:]
    private var lastObservedHiddenOrder: [ItemIdentity]?
    private var settledHiddenWindows: Set<CGWindowID> = []
    private var attemptedRestores: Set<CGWindowID> = []
    private var attemptedOrderRestores: Set<CGWindowID> = []

    public init(sections: [ItemIdentity: BarSection] = [:], hiddenOrder: [ItemIdentity] = []) {
        self.sections = sections
        self.hiddenOrder = Self.sanitizedHiddenOrder(hiddenOrder, sections: sections)
    }

    // MARK: - Observation & Restoration

    public mutating func observe(layout: BarLayout, obscured: Set<CGWindowID> = [], wedged: Set<CGWindowID> = [],
                                 movedByFlexBar: Set<CGWindowID> = [], controlsMovedByFlexBar: Bool = false,
                                 skipping: Set<CGWindowID> = [], restoreEnabled: Bool, canMove: Bool)
        -> ObservationOutcome {
        var outcome = ObservationOutcome()
        let allEntries: [(section: BarSection, item: BarItem)] = BarSection.allCases.flatMap { section in
            layout[section, default: []].map { (section, $0) }
        }
        let liveIDs = Set(allEntries.map(\.item.windowID))
        observedSections = observedSections.filter { liveIDs.contains($0.key) }
        settledHiddenWindows.formIntersection(liveIDs)
        attemptedRestores.formIntersection(liveIDs)
        attemptedOrderRestores.formIntersection(liveIDs)

        let idCounts = uniqueIdentityCounts(in: allEntries.map(\.item))
        var userMovedIntoHidden: Set<CGWindowID> = []

        for (section, item) in allEntries {
            let wid = item.windowID
            guard item.isMovable, !obscured.contains(wid), !skipping.contains(wid),
                  let identity = item.identity, idCounts[identity] == 1 else { continue }

            if let previous = observedSections[wid] {
                if previous != section {
                    if controlsMovedByFlexBar && section == .alwaysHidden && sections[identity] == .hidden {
                        // A Hidden item swept into Always Hidden by control recreation can be restored off-screen
                        // without affecting notch crowding; clear any earlier restore guard for this fresh displacement.
                        observedSections.removeValue(forKey: wid)
                        attemptedRestores.remove(wid)
                        if !restoreEnabled {
                            observedSections[wid] = section
                        } else if canMove {
                            outcome.toRestore.append(SectionRestore(item: item, target: .hidden, identity: identity))
                        }
                        continue
                    }
                    observedSections[wid] = section
                    if movedByFlexBar.contains(wid) || controlsMovedByFlexBar {
                        continue
                    }
                    // User dragged this live window to another section.
                    outcome.userMoves.append(UserMove(item: item, from: previous, to: section))
                    attemptedRestores.remove(wid)
                    if sections[identity] != section {
                        sections[identity] = section
                        outcome.memoryChanged = true
                    }
                    if section == .hidden {
                        userMovedIntoHidden.insert(wid)
                    } else if previous == .hidden {
                        if removeFromHiddenOrder(identity) { outcome.orderChanged = true }
                    }
                }
                continue
            }

            // First time seeing this window ID in this run.
            if let remembered = sections[identity] {
                if remembered == section {
                    observedSections[wid] = section
                } else if controlsMovedByFlexBar && !(section == .alwaysHidden && remembered == .hidden) {
                    // Controls shifted (e.g. notch rescue): never overwrite remembered section, and avoid
                    // ping-ponging a Visible item back into a crowded notch.
                    observedSections[wid] = section
                } else if !restoreEnabled {
                    observedSections[wid] = section
                } else if !canMove {
                    // Wait until FlexBar is collapsed & able to move; do not mark observed yet.
                } else if !attemptedRestores.contains(wid) {
                    outcome.toRestore.append(SectionRestore(item: item, target: remembered, identity: identity))
                } else {
                    observedSections[wid] = section
                }
            } else {
                observedSections[wid] = section
                if !controlsMovedByFlexBar {
                    sections[identity] = section
                    outcome.seeded.append(identity)
                    outcome.memoryChanged = true
                }
            }
        }

        // Hidden-section sequence tracking and minimal LIS restoration.
        // Never allow items whose remembered section is explicitly `.visible` or `.alwaysHidden`
        // (e.g. temporarily swept into Hidden by a notch rescue) to pollute `hiddenOrder`.
        let hiddenItems = layout[.hidden, default: []]
        let resolvedHidden: [(item: BarItem, identity: ItemIdentity)] = hiddenItems.compactMap { item in
            guard item.isMovable, !obscured.contains(item.windowID), !skipping.contains(item.windowID),
                  let id = item.identity, idCounts[id] == 1 else { return nil }
            if let remembered = sections[id], remembered != .hidden { return nil }
            return (item, id)
        }
        let allHiddenResolved = hiddenItems.allSatisfy { item in
            !item.isMovable || obscured.contains(item.windowID) || skipping.contains(item.windowID)
                || (item.identity.map { idCounts[$0] == 1 } ?? false)
        }
        let hiddenIDs = Set(resolvedHidden.map(\.item.windowID))
        let hiddenSequence = resolvedHidden.map(\.identity)

        if !userMovedIntoHidden.isEmpty && !controlsMovedByFlexBar {
            if mergeHiddenOrder(hiddenSequence) { outcome.orderChanged = true }
            settledHiddenWindows.formUnion(hiddenIDs)
            lastObservedHiddenOrder = hiddenSequence
            return outcome
        }

        if hiddenOrder.isEmpty {
            if !controlsMovedByFlexBar && allHiddenResolved && wedged.isDisjoint(with: hiddenIDs) && !hiddenSequence.isEmpty {
                hiddenOrder = Self.sanitizedHiddenOrder(hiddenSequence, sections: sections)
                outcome.orderChanged = !hiddenOrder.isEmpty
                settledHiddenWindows.formUnion(hiddenIDs)
                lastObservedHiddenOrder = hiddenSequence
            }
            return outcome
        }

        let hiddenMovedByFlexBar = !movedByFlexBar.isDisjoint(with: hiddenIDs)
        let allKnownInOrder = resolvedHidden.allSatisfy { hiddenOrder.contains($0.identity) }

        // Detect live user reorder within Hidden when every currently-present Hidden window was already settled.
        if !controlsMovedByFlexBar && allHiddenResolved && wedged.isDisjoint(with: hiddenIDs) && !hiddenMovedByFlexBar,
           !hiddenSequence.isEmpty,
           hiddenIDs.isSubset(of: settledHiddenWindows),
           let last = lastObservedHiddenOrder,
           Set(last) == Set(hiddenSequence),
           last != hiddenSequence {
            if mergeHiddenOrder(hiddenSequence) { outcome.orderChanged = true }
            lastObservedHiddenOrder = hiddenSequence
            return outcome
        }

        // Append newly seen Hidden items that aren't in hiddenOrder yet (when clean).
        if !allKnownInOrder && !controlsMovedByFlexBar && allHiddenResolved && wedged.isDisjoint(with: hiddenIDs) {
            if mergeHiddenOrder(hiddenSequence) { outcome.orderChanged = true }
        }

        if controlsMovedByFlexBar {
            settledHiddenWindows.formUnion(hiddenIDs)
            lastObservedHiddenOrder = hiddenSequence
            return outcome
        }

        // Plan minimal LIS order restores for newly launched / scrambled Hidden icons.
        let eligibleForOrderRestore = resolvedHidden.filter {
            !wedged.contains($0.item.windowID) && !attemptedOrderRestores.contains($0.item.windowID)
        }
        if restoreEnabled && canMove && eligibleForOrderRestore.count >= 2 {
            let plan = Self.planHiddenOrderRestores(
                items: eligibleForOrderRestore,
                hiddenOrder: hiddenOrder,
                alreadySettled: settledHiddenWindows
            )
            if !plan.isEmpty {
                outcome.toReorder = plan
                let plannedIDs = Set(plan.map(\.item.windowID))
                settledHiddenWindows.formUnion(hiddenIDs.subtracting(plannedIDs))
                return outcome
            }
        }

        if canMove || !restoreEnabled {
            settledHiddenWindows.formUnion(hiddenIDs.subtracting(wedged))
            if wedged.isDisjoint(with: hiddenIDs) {
                lastObservedHiddenOrder = hiddenSequence
            }
        }
        return outcome
    }

    @discardableResult
    public mutating func recordExplicit(_ item: BarItem, in section: BarSection, among items: [BarItem],
                                        layout: BarLayout? = nil) -> Bool {
        guard item.isMovable, let identity = item.identity else { return false }
        let counts = uniqueIdentityCounts(in: items)
        guard counts[identity] == 1 else { return false }

        sections[identity] = section
        observedSections[item.windowID] = section
        attemptedRestores.remove(item.windowID)

        if section != .hidden {
            _ = removeFromHiddenOrder(identity)
        }
        if let layout {
            let all = BarSection.allCases.flatMap { layout[$0, default: []] }
            let allCounts = uniqueIdentityCounts(in: all)
            let hidden = layout[.hidden, default: []].compactMap { h -> (CGWindowID, ItemIdentity)? in
                guard h.isMovable, let id = h.identity, allCounts[id] == 1 else { return nil }
                if let remembered = sections[id], remembered != .hidden { return nil }
                return (h.windowID, id)
            }
            _ = mergeHiddenOrder(hidden.map(\.1))
            settledHiddenWindows.formUnion(hidden.map(\.0))
            lastObservedHiddenOrder = hidden.map(\.1)
        }
        return true
    }

    public mutating func markRestoreAttempted(_ windowID: CGWindowID) {
        attemptedRestores.insert(windowID)
    }

    public mutating func markOrderRestoreAttempted(_ windowID: CGWindowID) {
        attemptedOrderRestores.insert(windowID)
        settledHiddenWindows.insert(windowID)
    }

    @discardableResult
    public mutating func rekey(_ map: [ItemIdentity: ItemIdentity]) -> Bool {
        guard !map.isEmpty else { return false }
        var newSections = sections
        for (old, new) in map {
            guard let sec = newSections.removeValue(forKey: old) else { continue }
            if newSections[new] == nil { newSections[new] = sec }
        }
        let newOrder = Self.sanitizedHiddenOrder(hiddenOrder.map { map[$0] ?? $0 }, sections: newSections)
        let changed = (newSections != sections) || (newOrder != hiddenOrder)
        if changed {
            sections = newSections
            hiddenOrder = newOrder
            if let last = lastObservedHiddenOrder {
                lastObservedHiddenOrder = Self.sanitizedHiddenOrder(last.map { map[$0] ?? $0 }, sections: newSections)
            }
        }
        return changed
    }

    // MARK: - New item placement

    public static func decideNewItems(layout: BarLayout, known: Set<ItemIdentity>?,
                                      considered: Set<CGWindowID>, firstRun: Bool) -> NewItemsDecision {
        var decision = NewItemsDecision()
        let all = BarSection.allCases.flatMap { layout[$0, default: []] }
        let ahIDs = Set(layout[.alwaysHidden, default: []].map(\.windowID))
        let counts = Dictionary(all.compactMap(\.identity).map { ($0, 1) }, uniquingKeysWith: +)
        let seeding = (known == nil && !firstRun)

        for item in all {
            guard !considered.contains(item.windowID),
                  let identity = item.identity, counts[identity] == 1 else { continue }
            if seeding || (known?.contains(identity) == true) {
                decision.learned.insert(identity)
                decision.considered.insert(item.windowID)
            } else if ahIDs.contains(item.windowID) && item.isMovable {
                decision.toMoveToHidden.append(item)
            } else {
                decision.learned.insert(identity)
                decision.considered.insert(item.windowID)
            }
        }
        return decision
    }

    // MARK: - Dynamic identity migration

    /// Maps stored identities to current live items when live numbers or AX descriptions changed.
    ///
    /// Enforces a strict 1-to-1 mapping so multiple conflicting stored keys can never silently overwrite each other.
    public static func planIdentityMigration(stored: Set<ItemIdentity>, titles: [ItemIdentity: String],
                                             items: [BarItem]) -> [ItemIdentity: ItemIdentity] {
        let resolved = items.compactMap { item -> (item: BarItem, id: ItemIdentity)? in
            guard let id = item.identity else { return nil }
            return (item, id)
        }
        let liveCounts = Dictionary(resolved.map { ($0.id, 1) }, uniquingKeysWith: +)
        let liveIDs = Set(liveCounts.keys)
        var plan: [ItemIdentity: ItemIdentity] = [:]
        var claimedOld: Set<ItemIdentity> = []
        var claimedNew: Set<ItemIdentity> = []

        // 1. Live-number normalized keys (e.g. old "desc:4,990 RPM" → new "desc:<n> RPM"), strictly 1-to-1.
        var normalizedSources: [ItemIdentity: [ItemIdentity]] = [:]
        for old in stored where !liveIDs.contains(old) {
            if let normalizedKey = IdentityKeyBuilder.numberNormalizedEncoding(of: old.key) {
                let candidate = ItemIdentity(bundleID: old.bundleID, key: normalizedKey)
                if liveCounts[candidate] == 1 && !stored.contains(candidate) {
                    normalizedSources[candidate, default: []].append(old)
                }
            }
        }
        for (candidate, sources) in normalizedSources where sources.count == 1 {
            let old = sources[0]
            if claimedOld.insert(old).inserted && claimedNew.insert(candidate).inserted {
                plan[old] = candidate
            }
        }

        // 2. Exact unescaped / numbered keys on live items (strictly 1-to-1).
        for (item, liveID) in resolved where liveCounts[liveID] == 1 && !stored.contains(liveID) && !claimedNew.contains(liveID) {
            var candidates: [ItemIdentity] = []
            if let numID = item.numberedIdentity { candidates.append(numID) }
            if let unesc = IdentityKeyBuilder.unescapedEncoding(of: liveID.key) {
                let unescID = ItemIdentity(bundleID: liveID.bundleID, key: unesc)
                if !candidates.contains(unescID) { candidates.append(unescID) }
            }
            let matchingStored = candidates.filter { stored.contains($0) && !liveIDs.contains($0) && !claimedOld.contains($0) }
            if matchingStored.count == 1, let old = matchingStored.first,
               claimedOld.insert(old).inserted, claimedNew.insert(liveID).inserted {
                plan[old] = liveID
            }
        }

        // 3. Changed AX description matched by stable windowTitle or sole-item app fallback (strictly 1-to-1).
        let liveByBundle = Dictionary(grouping: resolved.map(\.id), by: \.bundleID)
        let storedByBundle = Dictionary(grouping: Array(stored.subtracting(liveIDs).subtracting(claimedOld)), by: \.bundleID)
        for (item, liveID) in resolved where liveCounts[liveID] == 1 && !stored.contains(liveID) && !claimedNew.contains(liveID) {
            if !item.windowTitle.isEmpty {
                let titleMatches = (storedByBundle[liveID.bundleID] ?? []).filter {
                    !claimedOld.contains($0) && titles[$0] == item.windowTitle
                }
                if titleMatches.count == 1, let old = titleMatches.first,
                   claimedOld.insert(old).inserted, claimedNew.insert(liveID).inserted {
                    plan[old] = liveID
                    continue
                }
            }
            // Sole live item + sole unmatched stored identity for that bundle.
            if liveByBundle[liveID.bundleID]?.count == 1 {
                let remaining = (storedByBundle[liveID.bundleID] ?? []).filter { !claimedOld.contains($0) }
                if remaining.count == 1, let old = remaining.first,
                   claimedOld.insert(old).inserted, claimedNew.insert(liveID).inserted {
                    plan[old] = liveID
                }
            }
        }
        return plan
    }

    // MARK: - Destinations & LIS order restoration

    public static func boundaryDestination(for section: BarSection, controls: BarControlIDs) -> MoveTarget {
        switch section {
        case .alwaysHidden: .leftOf(controls.alwaysHiddenSeparator)
        case .hidden: .leftOf(controls.hiddenSeparator)
        case .visible: .rightOf(controls.icon)
        }
    }

    /// Computes exact neighbour slot inside `.hidden` from `hiddenOrder`, falling back to `.leftOf(H)`.
    public static func hiddenDestination(for identity: ItemIdentity, in layout: BarLayout, controls: BarControlIDs,
                                         hiddenOrder: [ItemIdentity], excluding: Set<CGWindowID> = []) -> MoveTarget {
        guard let targetIdx = hiddenOrder.firstIndex(of: identity) else {
            return boundaryDestination(for: .hidden, controls: controls)
        }
        let hiddenItems = layout[.hidden, default: []].filter { !excluding.contains($0.windowID) }
        var byIdentity: [ItemIdentity: [CGWindowID]] = [:]
        for item in hiddenItems {
            guard let id = item.identity else { continue }
            byIdentity[id, default: []].append(item.windowID)
        }
        let unique = byIdentity.compactMapValues { $0.count == 1 ? $0[0] : nil }

        if targetIdx + 1 < hiddenOrder.count {
            for idx in (targetIdx + 1)..<hiddenOrder.count {
                if let rightID = unique[hiddenOrder[idx]] { return .leftOf(rightID) }
            }
        }
        if targetIdx > 0 {
            for idx in stride(from: targetIdx - 1, through: 0, by: -1) {
                if let leftID = unique[hiddenOrder[idx]] { return .rightOf(leftID) }
            }
        }
        return boundaryDestination(for: .hidden, controls: controls)
    }

    /// Computes ordered `(restore, target)` moves for a Hidden LIS reorder batch.
    ///
    /// Each item's destination is computed only against kept items plus already-placed items from this batch
    /// (excluding all remaining unmoved `toReorder` window IDs), so multi-item batches converge to `hiddenOrder`.
    public static func planHiddenOrderMoves(
        toReorder: [OrderRestore],
        in layout: BarLayout,
        controls: BarControlIDs,
        hiddenOrder: [ItemIdentity]
    ) -> [(restore: OrderRestore, target: MoveTarget)] {
        var unplaced = Set(toReorder.map(\.item.windowID))
        var result: [(restore: OrderRestore, target: MoveTarget)] = []
        result.reserveCapacity(toReorder.count)
        for reorder in toReorder {
            let target = hiddenDestination(
                for: reorder.identity,
                in: layout,
                controls: controls,
                hiddenOrder: hiddenOrder,
                excluding: unplaced
            )
            result.append((reorder, target))
            unplaced.remove(reorder.item.windowID)
        }
        return result
    }

    /// Minimal items to move so `items` match `hiddenOrder`, keeping the longest already-ordered subsequence fixed.
    public static func planHiddenOrderRestores(items: [(item: BarItem, identity: ItemIdentity)],
                                               hiddenOrder: [ItemIdentity],
                                               alreadySettled: Set<CGWindowID>) -> [OrderRestore] {
        guard items.count >= 2 else { return [] }
        let rankOf = Dictionary(uniqueKeysWithValues: hiddenOrder.enumerated().map { ($0.element, $0.offset) })
        let ranked = items.compactMap { entry -> (item: BarItem, id: ItemIdentity, rank: Int, settled: Bool)? in
            guard let r = rankOf[entry.identity] else { return nil }
            return (entry.item, entry.identity, r, alreadySettled.contains(entry.item.windowID))
        }
        guard ranked.count >= 2 else { return [] }

        let n = ranked.count
        var dpLen = Array(repeating: 1, count: n)
        var dpSettled = ranked.map { $0.settled ? 1 : 0 }
        var prev = Array(repeating: -1, count: n)

        for i in 0..<n {
            for j in 0..<i where ranked[j].rank < ranked[i].rank {
                let candLen = dpLen[j] + 1
                let candSet = dpSettled[j] + (ranked[i].settled ? 1 : 0)
                if candLen > dpLen[i] || (candLen == dpLen[i] && candSet > dpSettled[i]) {
                    dpLen[i] = candLen
                    dpSettled[i] = candSet
                    prev[i] = j
                }
            }
        }

        var best = 0
        for i in 1..<n {
            if dpLen[i] > dpLen[best] || (dpLen[i] == dpLen[best] && dpSettled[i] > dpSettled[best]) {
                best = i
            }
        }
        guard dpLen[best] < n else { return [] }

        var kept: Set<CGWindowID> = []
        var cur = best
        while cur >= 0 {
            kept.insert(ranked[cur].item.windowID)
            cur = prev[cur]
        }
        return ranked
            .filter { !kept.contains($0.item.windowID) && !alreadySettled.contains($0.item.windowID) }
            .map { OrderRestore(item: $0.item, identity: $0.id) }
    }

    /// Merges a live Hidden subsequence into `hiddenOrder`, preserving the relative slots of quit/absent apps.
    @discardableResult
    public mutating func mergeHiddenOrder(_ live: [ItemIdentity]) -> Bool {
        let dedupLive = Self.sanitizedHiddenOrder(live, sections: sections)
        let liveSet = Set(dedupLive)
        var merged: [ItemIdentity] = []
        var liveIdx = 0

        for existing in hiddenOrder {
            if liveSet.contains(existing) {
                if liveIdx < dedupLive.count {
                    merged.append(dedupLive[liveIdx])
                    liveIdx += 1
                }
            } else {
                merged.append(existing)
            }
        }
        while liveIdx < dedupLive.count {
            merged.append(dedupLive[liveIdx])
            liveIdx += 1
        }
        merged = Self.sanitizedHiddenOrder(merged, sections: sections)
        guard merged != hiddenOrder else { return false }
        hiddenOrder = merged
        return true
    }

    @discardableResult
    private mutating func removeFromHiddenOrder(_ identity: ItemIdentity) -> Bool {
        let before = hiddenOrder.count
        hiddenOrder.removeAll { $0 == identity }
        return hiddenOrder.count != before
    }

    private func uniqueIdentityCounts(in items: [BarItem]) -> [ItemIdentity: Int] {
        Dictionary(items.compactMap(\.identity).map { ($0, 1) }, uniquingKeysWith: +)
    }

    public static func sanitizedHiddenOrder(_ order: [ItemIdentity],
                                            sections: [ItemIdentity: BarSection]) -> [ItemIdentity] {
        deduplicated(order).filter { identity in
            guard let section = sections[identity] else { return true }
            return section == .hidden
        }
    }

    public static func deduplicated(_ list: [ItemIdentity]) -> [ItemIdentity] {
        var seen: Set<ItemIdentity> = []
        return list.filter { seen.insert($0).inserted }
    }
}
