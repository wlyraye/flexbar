import CoreGraphics
import Foundation
import Testing
@testable import FlexBarKit

@Suite struct IdentityAndMemoryTests {
    private let controls = BarControlIDs(icon: 100, hiddenSeparator: 101, alwaysHiddenSeparator: 102)

    private func makeItem(_ id: CGWindowID, x: CGFloat, bundle: String, key: String,
                          title: String = "", movable: Bool = true) -> BarItem {
        BarItem(windowID: id, frame: CGRect(x: x, y: 0, width: 28, height: 30), windowTitle: title,
                isOnScreen: x >= 0, bundleID: bundle, pid: 50, identityKey: key, isMovable: movable)
    }

    @Test func identityKeyNormalizesLiveNumbersAndEscapesHash() {
        let attrs = [
            AXItemAttributes(description: "4,990 RPM"),
            AXItemAttributes(description: "Status#0"),
            AXItemAttributes(description: "Status"),
            AXItemAttributes(description: "Status"),
        ]
        let keys = IdentityKeyBuilder.keys(for: attrs)
        #expect(keys == ["desc:<n> RPM", "desc:Status\\#<n>", "desc:Status#0", "desc:Status#1"])
        #expect(IdentityKeyBuilder.numberNormalizedEncoding(of: "desc:4,990 RPM") == "desc:<n> RPM")
        #expect(IdentityKeyBuilder.numberNormalizedEncoding(of: "desc:12:30:05") == "desc:<n>")
    }

    @Test func migratesDynamicDescriptionByWindowTitleAndSoleItemFallback() {
        let oldWeather = ItemIdentity(bundleID: "com.weather", key: "desc:Sunny")
        let oldSole = ItemIdentity(bundleID: "com.sole", key: "desc:Idle")
        let items = [
            makeItem(1, x: 100, bundle: "com.weather", key: "desc:Rainy", title: "Item-0"),
            makeItem(2, x: 130, bundle: "com.weather", key: "desc:Extra", title: "Item-1"),
            makeItem(3, x: 160, bundle: "com.sole", key: "desc:Active", title: ""),
        ]
        let plan = SectionMemory.planIdentityMigration(
            stored: [oldWeather, oldSole],
            titles: [oldWeather: "Item-0"],
            items: items
        )
        #expect(plan[oldWeather] == ItemIdentity(bundleID: "com.weather", key: "desc:Rainy"))
        #expect(plan[oldSole] == ItemIdentity(bundleID: "com.sole", key: "desc:Active"))
    }

    @Test func identityMigrationRejectsManyToOneNormalizedConflicts() {
        let old100 = ItemIdentity(bundleID: "com.fan", key: "desc:100 RPM")
        let old200 = ItemIdentity(bundleID: "com.fan", key: "desc:200 RPM")
        let liveItem = makeItem(1, x: 100, bundle: "com.fan", key: "desc:<n> RPM")

        // Two distinct stored keys normalizing to one live target must NOT silently drop either one.
        let conflictingPlan = SectionMemory.planIdentityMigration(
            stored: [old100, old200],
            titles: [:],
            items: [liveItem]
        )
        #expect(conflictingPlan.isEmpty)

        // With a single stored key normalizing to the live target, 1-to-1 migration succeeds.
        let uniquePlan = SectionMemory.planIdentityMigration(
            stored: [old100],
            titles: [:],
            items: [liveItem]
        )
        #expect(uniquePlan == [old100: ItemIdentity(bundleID: "com.fan", key: "desc:<n> RPM")])
    }

    @Test func hiddenOrderBatchPlansAgainstKeptAndPlacedItemsOnly() {
        let a = ItemIdentity(bundleID: "com.a", key: "idx:0")
        let b = ItemIdentity(bundleID: "com.b", key: "idx:0")
        let c = ItemIdentity(bundleID: "com.c", key: "idx:0")
        let d = ItemIdentity(bundleID: "com.d", key: "idx:0")

        var mem = SectionMemory(
            sections: [a: .hidden, b: .hidden, c: .hidden, d: .hidden],
            hiddenOrder: [a, b, c, d]
        )
        // Live [C(3), A(1), D(4), B(2)] -> LIS keeps [C, D], moves A and B.
        let itemC = makeItem(3, x: -300, bundle: "com.c", key: "idx:0")
        let itemA = makeItem(1, x: -270, bundle: "com.a", key: "idx:0")
        let itemD = makeItem(4, x: -240, bundle: "com.d", key: "idx:0")
        let itemB = makeItem(2, x: -210, bundle: "com.b", key: "idx:0")
        let live: BarLayout = [.alwaysHidden: [], .hidden: [itemC, itemA, itemD, itemB], .visible: []]

        let outcome = mem.observe(layout: live, restoreEnabled: true, canMove: true)
        #expect(outcome.toReorder.map(\.identity) == [a, b])

        let moves = SectionMemory.planHiddenOrderMoves(
            toReorder: outcome.toReorder,
            in: live,
            controls: controls,
            hiddenOrder: mem.hiddenOrder
        )
        #expect(moves.count == 2)
        // First move anchors A left of C (NOT left of unplaced B!).
        #expect(moves[0].restore.item.windowID == 1)
        #expect(moves[0].target == .leftOf(3))
        // Second move places B left of C (immediately between newly placed A and C).
        #expect(moves[1].restore.item.windowID == 2)
        #expect(moves[1].target == .leftOf(3))

        // Simulate executing both moves sequentially on the live sequence and verify exact [A, B, C, D] result.
        var sim: [CGWindowID] = [3, 1, 4, 2]
        for move in moves {
            let wid = move.restore.item.windowID
            sim.removeAll { $0 == wid }
            switch move.target {
            case .leftOf(let anchor):
                let idx = sim.firstIndex(of: anchor)!
                sim.insert(wid, at: idx)
            case .rightOf(let anchor):
                let idx = sim.firstIndex(of: anchor)!
                sim.insert(wid, at: idx + 1)
            }
        }
        #expect(sim == [1, 2, 3, 4])
    }

    @Test func flexBarRestartRestoresScrambledHiddenSequenceWithMinimalMoves() {
        let a = ItemIdentity(bundleID: "com.a", key: "idx:0")
        let b = ItemIdentity(bundleID: "com.b", key: "idx:0")
        let c = ItemIdentity(bundleID: "com.c", key: "idx:0")
        let d = ItemIdentity(bundleID: "com.d", key: "idx:0")

        var mem = SectionMemory(
            sections: [a: .hidden, b: .hidden, c: .hidden, d: .hidden],
            hiddenOrder: [a, b, c, d]
        )
        // Relaunched scrambled: [C, A, B, D] -> LIS is [A, B, D], only C needs to move!
        let scrambled: BarLayout = [
            .alwaysHidden: [],
            .hidden: [
                makeItem(3, x: -300, bundle: "com.c", key: "idx:0"),
                makeItem(1, x: -270, bundle: "com.a", key: "idx:0"),
                makeItem(2, x: -240, bundle: "com.b", key: "idx:0"),
                makeItem(4, x: -210, bundle: "com.d", key: "idx:0"),
            ],
            .visible: [],
        ]
        let outcome = mem.observe(layout: scrambled, restoreEnabled: true, canMove: true)
        #expect(outcome.toReorder.map(\.identity) == [c])
        let dest = SectionMemory.hiddenDestination(for: c, in: scrambled, controls: controls,
                                                   hiddenOrder: mem.hiddenOrder)
        #expect(dest == .leftOf(4)) // Right before D!
    }

    @Test func mergeHiddenOrderPreservesQuitAppsRelativePositions() {
        let a = ItemIdentity(bundleID: "com.a", key: "idx:0")
        let b = ItemIdentity(bundleID: "com.b", key: "idx:0") // quit
        let c = ItemIdentity(bundleID: "com.c", key: "idx:0")
        var mem = SectionMemory(hiddenOrder: [a, b, c])
        // User swaps C before A while B is not running -> [C, B, A]
        let merged = mem.mergeHiddenOrder([c, a])
        #expect(merged)
        #expect(mem.hiddenOrder == [c, b, a])
    }

    @Test func controlsMovedByFlexBarNeverOverwritesVisibleIconsToHidden() {
        let vis = ItemIdentity(bundleID: "com.vis", key: "idx:0")
        let hid = ItemIdentity(bundleID: "com.hid", key: "idx:0")
        var mem = SectionMemory(sections: [vis: .visible, hid: .hidden], hiddenOrder: [hid])

        let before: BarLayout = [
            .alwaysHidden: [],
            .hidden: [makeItem(1, x: -200, bundle: "com.hid", key: "idx:0")],
            .visible: [makeItem(2, x: 1400, bundle: "com.vis", key: "idx:0")],
        ]
        _ = mem.observe(layout: before, restoreEnabled: true, canMove: true)

        // Notch rescue shifts controls rightwards, sweeping `vis` temporarily into Hidden.
        let afterRescue: BarLayout = [
            .alwaysHidden: [],
            .hidden: [
                makeItem(1, x: -200, bundle: "com.hid", key: "idx:0"),
                makeItem(2, x: -170, bundle: "com.vis", key: "idx:0"),
            ],
            .visible: [],
        ]
        let outcome = mem.observe(layout: afterRescue, controlsMovedByFlexBar: true,
                                  restoreEnabled: true, canMove: true)
        #expect(outcome.memoryChanged == false)
        #expect(mem.sections[vis] == .visible)
        #expect(mem.hiddenOrder == [hid])
    }

    @Test func readOnlyQuitFlushPersistsDraggingIconOutOfHidden() {
        let a = ItemIdentity(bundleID: "com.a", key: "idx:0")
        let b = ItemIdentity(bundleID: "com.b", key: "idx:0")
        var mem = SectionMemory(sections: [a: .hidden, b: .hidden], hiddenOrder: [a, b])

        let initial: BarLayout = [
            .alwaysHidden: [],
            .hidden: [
                makeItem(1, x: -200, bundle: "com.a", key: "idx:0"),
                makeItem(2, x: -170, bundle: "com.b", key: "idx:0"),
            ],
            .visible: [],
        ]
        _ = mem.observe(layout: initial, restoreEnabled: true, canMove: true)

        // User ⌘-drags A out to Visible and immediately hits Quit (canMove: false).
        let draggedOut: BarLayout = [
            .alwaysHidden: [],
            .hidden: [makeItem(2, x: -170, bundle: "com.b", key: "idx:0")],
            .visible: [makeItem(1, x: 1400, bundle: "com.a", key: "idx:0")],
        ]
        let flushOutcome = mem.observe(layout: draggedOut, restoreEnabled: true, canMove: false)
        #expect(flushOutcome.memoryChanged)
        #expect(flushOutcome.orderChanged)
        #expect(mem.sections[a] == .visible)
        #expect(mem.hiddenOrder == [b])
    }

    @Test func newAppInAlwaysHiddenMovesToHidden() {
        let known = ItemIdentity(bundleID: "com.old", key: "idx:0")
        let layout: BarLayout = [
            .alwaysHidden: [
                makeItem(1, x: -800, bundle: "com.old", key: "idx:0"),
                makeItem(2, x: -770, bundle: "com.new", key: "idx:0"),
            ],
            .hidden: [],
            .visible: [],
        ]
        let decision = SectionMemory.decideNewItems(layout: layout, known: [known], considered: [], firstRun: false)
        #expect(decision.toMoveToHidden.map(\.windowID) == [2])
    }

    @MainActor
    @Test func barStoreRoundTripsExactWireKeysAcrossLaunches() {
        let suite = "FlexBarKitTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let a = ItemIdentity(bundleID: "com.a", key: "desc:Alpha")
        let b = ItemIdentity(bundleID: "com.b", key: "idx:0")
        let layout: BarLayout = [
            .alwaysHidden: [],
            .hidden: [
                makeItem(1, x: -200, bundle: "com.a", key: "desc:Alpha"),
                makeItem(2, x: -170, bundle: "com.b", key: "idx:0"),
            ],
            .visible: [],
        ]

        let store1 = BarStore(defaults: defaults)
        _ = store1.observe(layout: layout, obscured: [], movedByFlexBar: [], restoreEnabled: true, canMove: true)
        #expect(defaults.data(forKey: BarStore.sectionsKey) != nil)
        #expect(defaults.data(forKey: BarStore.hiddenOrderKey) != nil)

        // Fresh store reloads persisted state seamlessly.
        let store2 = BarStore(defaults: defaults)
        #expect(store2.memory.sections[a] == .hidden)
        #expect(store2.memory.sections[b] == .hidden)
        #expect(store2.memory.hiddenOrder == [a, b])
    }

    @Test func postRescueSweepNeverPollutesHiddenOrderAndRestoresStrandedHiddenItems() {
        let battery = ItemIdentity(bundleID: "com.apple.controlcenter", key: "id:com.apple.menuextra.battery")
        let wechat = ItemIdentity(bundleID: "com.tencent.xinWeChat", key: "idx:0")
        let antigravity = ItemIdentity(bundleID: "com.google.antigravity", key: "idx:0")
        let openUsage = ItemIdentity(bundleID: "com.robinebers.openusage", key: "idx:0")
        let clash = ItemIdentity(bundleID: "io.github.clash-verge-rev.clash-verge-rev", key: "idx:0")
        let bob = ItemIdentity(bundleID: "com.hezongyidev.Bob", key: "idx:0")

        var mem = SectionMemory(
            sections: [
                battery: .visible,
                wechat: .hidden,
                antigravity: .hidden,
                openUsage: .hidden,
                clash: .alwaysHidden,
                bob: .alwaysHidden,
            ],
            hiddenOrder: [wechat, antigravity, openUsage]
        )

        // Normal settled state before any shift.
        let initial: BarLayout = [
            .alwaysHidden: [
                makeItem(5, x: -8900, bundle: clash.bundleID, key: clash.key),
                makeItem(6, x: -8860, bundle: bob.bundleID, key: bob.key),
            ],
            .hidden: [
                makeItem(2, x: -3800, bundle: antigravity.bundleID, key: antigravity.key),
                makeItem(3, x: -3760, bundle: openUsage.bundleID, key: openUsage.key),
            ],
            .visible: [
                makeItem(1, x: 1297, bundle: battery.bundleID, key: battery.key),
            ],
        ]
        let initOutcome = mem.observe(layout: initial, restoreEnabled: true, canMove: true)
        #expect(initOutcome.toRestore.isEmpty)
        #expect(initOutcome.memoryChanged == false)
        // Even if Antigravity was already restored earlier in the same run, a fresh control-shift displacement
        // into Always Hidden must still schedule a restore back to Hidden.
        mem.markRestoreAttempted(2)

        // Control shift sweeps Battery into Hidden and Antigravity + OpenUsage into Always Hidden.
        let shifted: BarLayout = [
            .alwaysHidden: [
                makeItem(5, x: -8940, bundle: clash.bundleID, key: clash.key),
                makeItem(6, x: -8900, bundle: bob.bundleID, key: bob.key),
                makeItem(2, x: -8865, bundle: antigravity.bundleID, key: antigravity.key),
                makeItem(3, x: -8827, bundle: openUsage.bundleID, key: openUsage.key),
            ],
            .hidden: [
                makeItem(1, x: -3757, bundle: battery.bundleID, key: battery.key),
            ],
            .visible: [],
        ]
        let rescueOutcome = mem.observe(layout: shifted, controlsMovedByFlexBar: true,
                                        restoreEnabled: true, canMove: true)
        #expect(rescueOutcome.memoryChanged == false)
        #expect(rescueOutcome.orderChanged == false)
        #expect(mem.sections[battery] == .visible)
        #expect(mem.hiddenOrder == [wechat, antigravity, openUsage])
        // Hidden items swept into Always Hidden MUST be scheduled for off-screen restore back to Hidden.
        #expect(Set(rescueOutcome.toRestore.map(\.identity)) == [antigravity, openUsage])
        #expect(rescueOutcome.toRestore.allSatisfy { $0.target == .hidden })

        // Subsequent sweep after Antigravity & OpenUsage restored to Hidden, Battery still temporarily in Hidden,
        // and WeChat launches in Always Hidden: Battery MUST NOT pollute hiddenOrder, and WeChat anchors on Antigravity.
        let afterWeChatLaunch: BarLayout = [
            .alwaysHidden: [
                makeItem(5, x: -8940, bundle: clash.bundleID, key: clash.key),
                makeItem(6, x: -8900, bundle: bob.bundleID, key: bob.key),
                makeItem(7, x: -8840, bundle: wechat.bundleID, key: wechat.key),
            ],
            .hidden: [
                makeItem(2, x: -3830, bundle: antigravity.bundleID, key: antigravity.key),
                makeItem(3, x: -3795, bundle: openUsage.bundleID, key: openUsage.key),
                makeItem(1, x: -3757, bundle: battery.bundleID, key: battery.key),
            ],
            .visible: [],
        ]
        let postOutcome = mem.observe(layout: afterWeChatLaunch, controlsMovedByFlexBar: false,
                                      restoreEnabled: true, canMove: true)
        #expect(postOutcome.memoryChanged == false)
        #expect(postOutcome.orderChanged == false)
        #expect(mem.sections[battery] == .visible)
        #expect(mem.hiddenOrder == [wechat, antigravity, openUsage])
        #expect(postOutcome.toRestore.map(\.identity) == [wechat])

        let wechatDest = SectionMemory.hiddenDestination(
            for: wechat, in: afterWeChatLaunch, controls: controls,
            hiddenOrder: mem.hiddenOrder, excluding: [7]
        )
        #expect(wechatDest == .leftOf(2)) // Anchors left of Antigravity, never Battery!
    }

    @MainActor
    @Test func initAndBarStoreSanitizeCorruptedHiddenOrder() throws {
        let battery = ItemIdentity(bundleID: "com.apple.controlcenter", key: "id:com.apple.menuextra.battery")
        let wechat = ItemIdentity(bundleID: "com.tencent.xinWeChat", key: "idx:0")
        let clash = ItemIdentity(bundleID: "io.github.clash-verge-rev.clash-verge-rev", key: "idx:0")

        // Pure SectionMemory sanitization strips .visible and .alwaysHidden entries.
        let mem = SectionMemory(
            sections: [battery: .visible, wechat: .hidden, clash: .alwaysHidden],
            hiddenOrder: [wechat, battery, clash]
        )
        #expect(mem.hiddenOrder == [wechat])

        // BarStore sanitizes corrupted persisted itemHiddenOrder.v1 on load and rewrites UserDefaults.
        let suite = "FlexBarKitTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(try BarStore.encodeSections([battery: .visible, wechat: .hidden, clash: .alwaysHidden]),
                     forKey: BarStore.sectionsKey)
        defaults.set(try BarStore.encodeOrder([wechat, battery, clash]),
                     forKey: BarStore.hiddenOrderKey)

        let store = BarStore(defaults: defaults)
        #expect(store.memory.hiddenOrder == [wechat])
        let persistedOrder = try BarStore.decodeOrder(defaults.data(forKey: BarStore.hiddenOrderKey)!)
        #expect(persistedOrder == [wechat])

        // BarStore also purges any self-bundle (com.aououou.FlexBar) entries polluted from multi-instance runs.
        let selfIcon = ItemIdentity(bundleID: BarControlNames.appBundleID, key: "desc:FlexBar")
        defaults.set(try BarStore.encodeSections([wechat: .hidden, selfIcon: .hidden]), forKey: BarStore.sectionsKey)
        defaults.set(try BarStore.encodeOrder([selfIcon, wechat]), forKey: BarStore.hiddenOrderKey)
        defaults.set(try BarStore.encodeIdentities([selfIcon, wechat]), forKey: BarStore.knownKey)

        let cleanedStore = BarStore(defaults: defaults)
        #expect(cleanedStore.memory.sections.keys.contains(selfIcon) == false)
        #expect(cleanedStore.memory.hiddenOrder == [wechat])
        #expect(cleanedStore.known == [wechat])
    }

    @Test func wedgedBetweenHiddenAndIconIgnoresOffscreenAndUnownedGhosts() {
        let ah = BarItem(windowID: controls.alwaysHiddenSeparator,
                         frame: CGRect(x: -8800, y: 0, width: 5000, height: 33), isOnScreen: false, isMovable: false)
        let h = BarItem(windowID: controls.hiddenSeparator,
                        frame: CGRect(x: -3800, y: 0, width: 5000, height: 33), isOnScreen: false, isMovable: false)
        let icon = BarItem(windowID: controls.icon,
                           frame: CGRect(x: 1265, y: 0, width: 32, height: 33), isOnScreen: true, isMovable: false)

        let offscreenGhost = BarItem(windowID: 25221, frame: CGRect(x: 1180, y: 0, width: 32, height: 33),
                                     isOnScreen: false, bundleID: "com.ghost", isMovable: true)
        let unownedGhost = BarItem(windowID: 25222, frame: CGRect(x: 1200, y: 0, width: 32, height: 33),
                                   isOnScreen: true, bundleID: nil, isMovable: true)
        let zeroWidthGhost = BarItem(windowID: 25223, frame: CGRect(x: 1210, y: 0, width: 0, height: 33),
                                     isOnScreen: true, bundleID: "com.zero", isMovable: true)
        let realWedged = BarItem(windowID: 300, frame: CGRect(x: 1230, y: 0, width: 32, height: 33),
                                 isOnScreen: true, bundleID: "com.real.app", isMovable: true)

        let wedged = SectionPartitioner.wedgedBetweenHiddenAndIcon(
            [ah, h, offscreenGhost, unownedGhost, zeroWidthGhost, realWedged, icon],
            controls: controls
        )
        #expect(wedged.map(\.windowID) == [300])
    }
}
