import CoreGraphics
import Testing
@testable import FlexBarKit

@Suite struct LayoutPlannerTests {
    private let controls = BarControlIDs(icon: 100, hiddenSeparator: 101, alwaysHiddenSeparator: 102)
    private let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func item(_ id: CGWindowID, x: CGFloat, onScreen: Bool = true, movable: Bool = true) -> BarItem {
        BarItem(windowID: id, frame: CGRect(x: x, y: 0, width: 28, height: 30), isOnScreen: onScreen, isMovable: movable)
    }

    @Test func reliableSnapshotAllowsCollapsedPushOutSeparatorsAndRejectsObscuredNarrowSeparators() {
        let collapsed = [
            BarItem(windowID: 102, frame: CGRect(x: -8000, y: 0, width: 5000, height: 30), isOnScreen: false),
            BarItem(windowID: 101, frame: CGRect(x: -3000, y: 0, width: 5000, height: 30), isOnScreen: false),
            BarItem(windowID: 100, frame: CGRect(x: 1500, y: 0, width: 30, height: 30), isOnScreen: true),
        ]
        #expect(LayoutPlanner.isReliableSnapshot(items: collapsed, controls: controls, displayBounds: display))

        let obscuredNarrow = [
            BarItem(windowID: 102, frame: CGRect(x: 800, y: 0, width: 16, height: 30), isOnScreen: false),
            BarItem(windowID: 101, frame: CGRect(x: 1400, y: 0, width: 16, height: 30), isOnScreen: true),
            BarItem(windowID: 100, frame: CGRect(x: 1500, y: 0, width: 30, height: 30), isOnScreen: true),
        ]
        #expect(LayoutPlanner.isReliableSnapshot(items: obscuredNarrow, controls: controls, displayBounds: display) == false)
    }

    @Test func reconcileKeepsNotchObscuredItemInPreviousSection() {
        let a = item(1, x: 750, onScreen: false) // obscured behind notch in live editing
        let b = item(2, x: 1450, onScreen: true)
        let ah = BarItem(windowID: 102, frame: CGRect(x: 800, y: 0, width: 16, height: 30), isOnScreen: false)
        let h = BarItem(windowID: 101, frame: CGRect(x: 1480, y: 0, width: 16, height: 30), isOnScreen: true)
        let icon = BarItem(windowID: 100, frame: CGRect(x: 1500, y: 0, width: 30, height: 30), isOnScreen: true)

        let previous: BarLayout = [.alwaysHidden: [], .hidden: [a, b], .visible: []]
        let live: BarLayout = [.alwaysHidden: [a], .hidden: [b], .visible: []]
        let reconciled = LayoutPlanner.reconcile(
            live: live, previous: previous, items: [a, ah, b, h, icon],
            controls: controls, displayBounds: display
        )
        #expect(reconciled[.hidden]?.map(\.windowID) == [1, 2])
        #expect(reconciled[.alwaysHidden]?.isEmpty == true)
    }

    @Test func insertionIndexAndDropResolutionClampBeforeImmovables() {
        #expect(LayoutPlanner.insertionIndex(dropX: 50, tileMidXs: [20, 60, 100]) == 1)
        #expect(LayoutPlanner.insertionIndex(dropX: 90, tileMidXs: [20, 60, 100], draggedIndex: 0) == 1)

        let moving = item(1, x: 1200)
        let vis = item(2, x: 1530)
        let clock = item(3, x: 1680, movable: false)
        let layout: BarLayout = [.alwaysHidden: [], .hidden: [moving], .visible: [vis, clock]]

        // Dropping at end of Visible (index 2, after clock) clamps before clock -> leftOf(clock).
        let target = LayoutPlanner.resolveDrop(item: moving, to: .visible, at: 2, in: layout, controls: controls)
        #expect(target == .leftOf(3))

        // Dropping in-place returns nil.
        let noop = LayoutPlanner.resolveDrop(item: moving, to: .hidden, at: 0, in: layout, controls: controls)
        #expect(noop == nil)
    }

    @Test func fallbackAppearanceAssignsSystemSymbolsLabelsAndTileWidths() {
        func makeItem(_ id: CGWindowID, bundle: String?, width: CGFloat = 30,
                      description: String? = nil, title: String? = nil, identifier: String? = nil) -> BarItem {
            BarItem(
                windowID: id,
                frame: CGRect(x: 0, y: 0, width: width, height: 24),
                windowTitle: "",
                isOnScreen: true,
                bundleID: bundle,
                pid: 1,
                axDescription: description ?? title,
                axTitle: title,
                axIdentifier: identifier,
                identityKey: "k\(id)"
            )
        }

        let wifi = makeItem(1, bundle: "com.apple.controlcenter", description: "Wi-Fi", identifier: "com.apple.menuextra.wifi")
        let spotlight = makeItem(2, bundle: "com.apple.Spotlight")
        let thirdParty = makeItem(3, bundle: "com.example.app", description: "Sync")
        #expect(ItemFallbackAppearance.symbol(for: wifi) == "wifi")
        #expect(ItemFallbackAppearance.symbol(for: spotlight) == "magnifyingglass")
        #expect(ItemFallbackAppearance.symbol(for: thirdParty) == nil)

        // Wide text item shows title or description; narrow item only shows description when sharing an app icon.
        let wideText = makeItem(4, bundle: "com.example.app", width: 66, description: "Status", title: "42%")
        #expect(ItemFallbackAppearance.label(for: wideText, sharesIcon: false) == "42%")
        #expect(ItemFallbackAppearance.label(for: thirdParty, sharesIcon: false) == nil)
        #expect(ItemFallbackAppearance.label(for: thirdParty, sharesIcon: true) == "Sync")

        let sharedA1 = makeItem(10, bundle: "com.a", description: "Sync")
        let sharedA2 = makeItem(11, bundle: "com.a", description: "Status")
        let soloB = makeItem(12, bundle: "com.b", description: "Alone")
        #expect(ItemFallbackAppearance.labels(for: [sharedA1, sharedA2, soloB, wifi]) == [10: "Sync", 11: "Status"])

        // Tile width and label font sizing.
        #expect(ItemFallbackAppearance.tileWidth(itemWidth: 45, labelTextWidth: 33) == 33 + ItemFallbackAppearance.besideOverhead)
        #expect(ItemFallbackAppearance.tileWidth(itemWidth: 120, labelTextWidth: 60) == 120)
        #expect(ItemFallbackAppearance.tileWidth(itemWidth: 30, labelTextWidth: 41) == 41 + ItemFallbackAppearance.belowOverhead)
        #expect(ItemFallbackAppearance.labelFontSize(itemWidth: ItemFallbackAppearance.minLabelWidth) == 11)
        #expect(ItemFallbackAppearance.labelFontSize(itemWidth: ItemFallbackAppearance.minLabelWidth - 1) == 8)
    }

    @Test func tileFrameMemoryRetainsOnlyLiveItems() {
        var memory = TileFrameMemory(ids: [1, 2])
        memory.record(CGRect(x: 10, y: 0, width: 30, height: 32), for: 1)
        memory.record(CGRect(x: 46, y: 0, width: 30, height: 32), for: 2)
        memory.record(CGRect(x: 90, y: 0, width: 30, height: 32), for: 99) // non-live ignored
        #expect(memory.frames.keys.sorted() == [1, 2])

        memory.retain([2, 3])
        #expect(memory.frames.keys.sorted() == [2])
    }
}
