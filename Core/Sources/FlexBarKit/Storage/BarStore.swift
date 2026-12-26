import CoreGraphics
import Foundation

/// Persists FlexBar's icon section memory, Hidden sequence, known items, and window titles in `UserDefaults`.
///
/// Uses the exact v1/v2 storage keys (`itemSections.v2`, `itemHiddenOrder.v1`, `knownItemIdentities.v2`,
/// `itemTitles.v1`, `firstRunPlacementPending`) so existing user layouts carry over with zero data loss.
@MainActor
public final class BarStore {
    private let defaults: UserDefaults

    public static let knownKey = "knownItemIdentities.v2"
    public static let firstRunKey = "firstRunPlacementPending"
    public static let sectionsKey = "itemSections.v2"
    public static let hiddenOrderKey = "itemHiddenOrder.v1"
    public static let titlesKey = "itemTitles.v1"

    public private(set) var known: Set<ItemIdentity>?
    public private(set) var memory: SectionMemory
    public private(set) var titles: [ItemIdentity: String] = [:]
    private var pendingControlsRepositioned = false

    private struct SectionEntry: Codable {
        var bundleID: String
        var key: String
        var section: BarSection
    }

    private struct TitleEntry: Codable {
        var bundleID: String
        var key: String
        var title: String
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decodedKnown = defaults.data(forKey: Self.knownKey).flatMap { try? Self.decodeIdentities($0) }
        let cleanKnown = decodedKnown?.filter { $0.bundleID != BarControlNames.appBundleID }
        self.known = cleanKnown

        var rawSections: [ItemIdentity: BarSection] = [:]
        if let data = defaults.data(forKey: Self.sectionsKey) {
            do {
                rawSections = try Self.decodeSections(data)
            } catch {
                Log.memory.error("failed to decode remembered sections: \(error, privacy: .public)")
            }
        }
        let sections = rawSections.filter { $0.key.bundleID != BarControlNames.appBundleID }

        var rawOrder: [ItemIdentity] = []
        if let data = defaults.data(forKey: Self.hiddenOrderKey) {
            do {
                rawOrder = try Self.decodeOrder(data)
            } catch {
                Log.memory.error("failed to decode remembered hidden order: \(error, privacy: .public)")
            }
        }
        let order = rawOrder.filter { $0.bundleID != BarControlNames.appBundleID }

        self.memory = SectionMemory(sections: sections, hiddenOrder: order)
        let rawTitles = defaults.data(forKey: Self.titlesKey).flatMap { try? Self.decodeTitles($0) } ?? [:]
        self.titles = rawTitles.filter { $0.key.bundleID != BarControlNames.appBundleID }

        if let decodedKnown, let cleanKnown, cleanKnown.count != decodedKnown.count {
            saveKnown(cleanKnown)
        }
        if sections.count != rawSections.count {
            saveSections()
        }
        if self.memory.hiddenOrder != SectionMemory.deduplicated(rawOrder) {
            Log.memory.notice("sanitized stale non-hidden entries from remembered hidden order")
            saveHiddenOrder()
        }
        if self.titles.count != rawTitles.count {
            if let encoded = try? Self.encodeTitles(self.titles) {
                defaults.set(encoded, forKey: Self.titlesKey)
            }
        }
    }

    public static func markFirstRun(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: firstRunKey)
    }

    public var isFirstRunPending: Bool {
        known == nil && defaults.bool(forKey: Self.firstRunKey)
    }

    public func noteControlsRepositioned() {
        pendingControlsRepositioned = true
    }

    public func migrateIdentities(_ items: [BarItem]) {
        let stored = Set(memory.sections.keys).union(memory.hiddenOrder)
        let plan = SectionMemory.planIdentityMigration(stored: stored, titles: titles, items: items)
        let prevOrder = memory.hiddenOrder
        if memory.rekey(plan) {
            Log.memory.notice("migrated \(plan.count) remembered identity key(s)")
            saveSections()
            if memory.hiddenOrder != prevOrder { saveHiddenOrder() }
        }
        if let known {
            let knownPlan = SectionMemory.planIdentityMigration(stored: known, titles: titles, items: items)
            let updatedKnown = Set(known.map { knownPlan[$0] ?? $0 })
            if updatedKnown != known {
                self.known = updatedKnown
                saveKnown(updatedKnown)
            }
        }
        updateTitles(from: items, rekeyMap: plan)
    }

    public func decideNewItems(layout: BarLayout, considered: Set<CGWindowID>) -> SectionMemory.NewItemsDecision {
        let firstRun = known == nil && defaults.bool(forKey: Self.firstRunKey)
        let decision = SectionMemory.decideNewItems(layout: layout, known: known,
                                                    considered: considered, firstRun: firstRun)
        remember(decision.learned, seeding: known == nil)
        defaults.removeObject(forKey: Self.firstRunKey)
        return decision
    }

    public func observe(layout: BarLayout, obscured: Set<CGWindowID>, wedged: Set<CGWindowID> = [],
                        movedByFlexBar: Set<CGWindowID>, skipping: Set<CGWindowID> = [],
                        restoreEnabled: Bool, canMove: Bool) -> SectionMemory.ObservationOutcome {
        let controlsMoved = pendingControlsRepositioned
        pendingControlsRepositioned = false
        let outcome = memory.observe(
            layout: layout, obscured: obscured, wedged: wedged,
            movedByFlexBar: movedByFlexBar, controlsMovedByFlexBar: controlsMoved,
            skipping: skipping, restoreEnabled: restoreEnabled, canMove: canMove
        )
        if outcome.memoryChanged { saveSections() }
        if outcome.orderChanged { saveHiddenOrder() }
        return outcome
    }

    public func remember(_ identities: Set<ItemIdentity>, seeding: Bool) {
        guard seeding || !identities.isEmpty else { return }
        let updated = (known ?? []).union(identities)
        guard updated != known else { return }
        known = updated
        saveKnown(updated)
    }

    @discardableResult
    public func recordExplicit(_ item: BarItem, in section: BarSection, among items: [BarItem],
                               layout: BarLayout? = nil) -> Bool {
        let prevOrder = memory.hiddenOrder
        guard memory.recordExplicit(item, in: section, among: items, layout: layout) else { return false }
        saveSections()
        if memory.hiddenOrder != prevOrder { saveHiddenOrder() }
        return true
    }

    public func markRestoreAttempted(_ windowID: CGWindowID) {
        memory.markRestoreAttempted(windowID)
    }

    public func markOrderRestoreAttempted(_ windowID: CGWindowID) {
        memory.markOrderRestoreAttempted(windowID)
    }

    public func markRestoresAttempted(_ items: [BarItem]) {
        for item in items { memory.markRestoreAttempted(item.windowID) }
    }

    public func markOrderRestoresAttempted(_ items: [BarItem]) {
        for item in items { memory.markOrderRestoreAttempted(item.windowID) }
    }

    // MARK: - Wire serialization (v1/v2 compatible)

    public static func encodeIdentities(_ identities: Set<ItemIdentity>) throws -> Data {
        try JSONEncoder().encode(identities.sorted { ($0.bundleID, $0.key) < ($1.bundleID, $1.key) })
    }

    public static func decodeIdentities(_ data: Data) throws -> Set<ItemIdentity> {
        Set(try JSONDecoder().decode([ItemIdentity].self, from: data))
    }

    public static func encodeSections(_ sections: [ItemIdentity: BarSection]) throws -> Data {
        let entries = sections
            .map { SectionEntry(bundleID: $0.key.bundleID, key: $0.key.key, section: $0.value) }
            .sorted { ($0.bundleID, $0.key) < ($1.bundleID, $1.key) }
        return try JSONEncoder().encode(entries)
    }

    public static func decodeSections(_ data: Data) throws -> [ItemIdentity: BarSection] {
        let entries = try JSONDecoder().decode([SectionEntry].self, from: data)
        return Dictionary(entries.map { (ItemIdentity(bundleID: $0.bundleID, key: $0.key), $0.section) },
                          uniquingKeysWith: { _, last in last })
    }

    public static func encodeOrder(_ order: [ItemIdentity]) throws -> Data {
        try JSONEncoder().encode(SectionMemory.deduplicated(order))
    }

    public static func decodeOrder(_ data: Data) throws -> [ItemIdentity] {
        SectionMemory.deduplicated(try JSONDecoder().decode([ItemIdentity].self, from: data))
    }

    public static func encodeTitles(_ titles: [ItemIdentity: String]) throws -> Data {
        let entries = titles
            .map { TitleEntry(bundleID: $0.key.bundleID, key: $0.key.key, title: $0.value) }
            .sorted { ($0.bundleID, $0.key) < ($1.bundleID, $1.key) }
        return try JSONEncoder().encode(entries)
    }

    public static func decodeTitles(_ data: Data) throws -> [ItemIdentity: String] {
        let entries = try JSONDecoder().decode([TitleEntry].self, from: data)
        return Dictionary(entries.map { (ItemIdentity(bundleID: $0.bundleID, key: $0.key), $0.title) },
                          uniquingKeysWith: { _, last in last })
    }

    // MARK: - Private save helpers

    private func updateTitles(from items: [BarItem], rekeyMap: [ItemIdentity: ItemIdentity]) {
        var updated = titles
        for (old, new) in rekeyMap {
            if let t = updated.removeValue(forKey: old), updated[new] == nil {
                updated[new] = t
            }
        }
        let resolved = items.compactMap { item in item.identity.map { ($0, item.windowTitle) } }
        let counts = Dictionary(resolved.map { ($0.0, 1) }, uniquingKeysWith: +)
        for (id, title) in resolved where !title.isEmpty && counts[id] == 1 {
            updated[id] = title
        }
        guard updated != titles else { return }
        titles = updated
        do {
            defaults.set(try Self.encodeTitles(updated), forKey: Self.titlesKey)
        } catch {
            Log.memory.error("failed to save titles: \(error, privacy: .public)")
        }
    }

    private func saveKnown(_ set: Set<ItemIdentity>) {
        do {
            defaults.set(try Self.encodeIdentities(set), forKey: Self.knownKey)
        } catch {
            Log.memory.error("failed to save known identities: \(error, privacy: .public)")
        }
    }

    private func saveSections() {
        do {
            defaults.set(try Self.encodeSections(memory.sections), forKey: Self.sectionsKey)
        } catch {
            Log.memory.error("failed to save sections: \(error, privacy: .public)")
        }
    }

    private func saveHiddenOrder() {
        do {
            defaults.set(try Self.encodeOrder(memory.hiddenOrder), forKey: Self.hiddenOrderKey)
        } catch {
            Log.memory.error("failed to save hidden order: \(error, privacy: .public)")
        }
    }
}
