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

    @Test func reconcileRetainsSqueezedClampedAndOmittedAlwaysHiddenItemsWhileDroppingQuitApps() {
        // Collapsed ground-truth snapshot had 3 Always Hidden items (`clash`, `bob`, `quitApp`), 1 Hidden, 1 Visible.
        let clash = BarItem(windowID: 1, frame: CGRect(x: -699, y: 0, width: 32, height: 33),
                            isOnScreen: false, bundleID: "io.clash", pid: 501, identityKey: "idx:0")
        let bob = BarItem(windowID: 2, frame: CGRect(x: -667, y: 0, width: 38, height: 33),
                          isOnScreen: false, bundleID: "com.bob", pid: 502, identityKey: "idx:0")
        let quitApp = BarItem(windowID: 3, frame: CGRect(x: -629, y: 0, width: 34, height: 33),
                              isOnScreen: false, bundleID: "com.quit", pid: 503, identityKey: "idx:0")
        let hiddenItem = BarItem(windowID: 4, frame: CGRect(x: -579, y: 0, width: 38, height: 33),
                                 isOnScreen: false, bundleID: "com.hidden", pid: 504, identityKey: "idx:0")
        let visibleItem = BarItem(windowID: 5, frame: CGRect(x: 1100, y: 0, width: 220, height: 33),
                                  isOnScreen: true, bundleID: "com.lyrics", pid: 505, identityKey: "id:lyrics")

        let previous: BarLayout = [
            .alwaysHidden: [clash, bob, quitApp],
            .hidden: [hiddenItem],
            .visible: [visibleItem],
        ]

        // In crowded `.expandedAll` (both separators narrow 24 pt):
        // - `clash` was omitted completely from `live` by overflow;
        // - `bob` was pushed past `display.minX` (`x = -20`, `isOnScreen = false`) AND clamped onto `ah` (`x = -20`)
        //   so `SectionPartitioner.partition` placed `bob` into `live[.hidden]`;
        // - `quitApp` exited (`pid = 503` not in `runningPIDs`);
        // - `hiddenItem` and `visibleItem` fit on screen.
        let ahExpanded = BarItem(windowID: 102, frame: CGRect(x: -20, y: 0, width: 24, height: 33), isOnScreen: false)
        let bobSqueezed = BarItem(windowID: 2, frame: CGRect(x: -20, y: 0, width: 38, height: 33),
                                  isOnScreen: false, bundleID: "com.bob", pid: 502, identityKey: "idx:0")
        let hiddenLive = hiddenItem.with(frame: CGRect(x: 900, y: 0, width: 38, height: 33))
        var hiddenOnScreen = hiddenLive
        hiddenOnScreen.isOnScreen = true
        let hExpanded = BarItem(windowID: 101, frame: CGRect(x: 938, y: 0, width: 24, height: 33), isOnScreen: true)
        let iconExpanded = BarItem(windowID: 100, frame: CGRect(x: 962, y: 0, width: 38, height: 33), isOnScreen: true)

        let liveItems = [ahExpanded, bobSqueezed, hiddenOnScreen, hExpanded, iconExpanded, visibleItem]
        let live = SectionPartitioner.partition(liveItems, controls: controls)
        #expect(live[.hidden]?.map(\.windowID) == [2, 4])

        let reconciled = LayoutPlanner.reconcile(
            live: live,
            previous: previous,
            items: liveItems,
            controls: controls,
            displayBounds: display,
            runningPIDs: [501, 502, 504, 505]
        )

        // Both running Always Hidden apps (`clash` and `bob`) stay in Always Hidden in original order; `quitApp` is dropped.
        #expect(reconciled[.alwaysHidden]?.map(\.windowID) == [1, 2])
        #expect(reconciled[.hidden]?.map(\.windowID) == [4])
        #expect(reconciled[.visible]?.map(\.windowID) == [5])

        // Both squeezed Always Hidden items are flagged off-screen in `.expandedAll` so dropping either triggers collapse.
        let offscreenIDs = LayoutPlanner.offscreenEditorItemIDs(
            in: reconciled, items: liveItems, controls: controls, displayBounds: display
        )
        #expect(offscreenIDs == [1, 2])

        // Dragging a retained/squeezed Always Hidden item out to Visible or Hidden resolves a valid move target.
        let retainedClash = reconciled[.alwaysHidden]![0]
        #expect(LayoutPlanner.resolveDrop(item: retainedClash, to: .visible, at: 0, in: reconciled, controls: controls) == .leftOf(5))
        #expect(LayoutPlanner.resolveDrop(item: retainedClash, to: .hidden, at: 1, in: reconciled, controls: controls) == .leftOf(101))
    }

    @Test func offscreenEditorItemIDsIgnoresIntentionallyPushedOutCollapsedItems() {
        let pushedAlwaysHidden = BarItem(windowID: 1, frame: CGRect(x: -699, y: 0, width: 32, height: 33), isOnScreen: false)
        let ahParked = BarItem(windowID: 102, frame: CGRect(x: -595, y: 0, width: 16, height: 33), isOnScreen: false)
        let pushedHidden = BarItem(windowID: 2, frame: CGRect(x: -579, y: 0, width: 38, height: 33), isOnScreen: false)
        let hPushOut = BarItem(windowID: 101, frame: CGRect(x: -541, y: 0, width: 1592, height: 33), isOnScreen: false)
        let icon = BarItem(windowID: 100, frame: CGRect(x: 1051, y: 0, width: 38, height: 33), isOnScreen: true)
        let collapsedItems = [pushedAlwaysHidden, ahParked, pushedHidden, hPushOut, icon]
        let layout = SectionPartitioner.partition(collapsedItems, controls: controls)

        #expect(LayoutPlanner.isReliableSnapshot(items: collapsedItems, controls: controls, displayBounds: display))
        let offscreen = LayoutPlanner.offscreenEditorItemIDs(
            in: layout, items: collapsedItems, controls: controls, displayBounds: display
        )
        #expect(offscreen.isEmpty)
    }

    @Test func compactEditorSeparatorsTriggerWhenLineDividersWouldCrowdHiddenOrAlwaysHidden() {
        let notched = DisplayGeometry(
            id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 33, notchRightX: 848
        )
        let hiddenIcon = BarItem(windowID: 1, frame: CGRect(x: -579, y: 0, width: 38, height: 33), isOnScreen: false)
        let alwaysHiddenIcon = BarItem(windowID: 2, frame: CGRect(x: -667, y: 0, width: 38, height: 33), isOnScreen: false)

        // Case 1: Only 36 pt usable space left of FlexBarIcon (`904 - (848 + 20) = 36 pt`), with one 38 pt Hidden icon.
        let tightIcon = BarItem(windowID: 100, frame: CGRect(x: 904, y: 0, width: 38, height: 33), isOnScreen: true)
        #expect(LayoutPlanner.shouldUseCompactSeparatorsInEditor(
            stableLayout: [.alwaysHidden: [], .hidden: [hiddenIcon], .visible: []],
            items: [hiddenIcon, tightIcon], controls: controls, display: notched
        ))

        // Case 2: Spacious bar (`1051 - 868 = 183 pt` usable) easily fits both items + 9 pt of editor separators.
        let roomyIcon = BarItem(windowID: 100, frame: CGRect(x: 1051, y: 0, width: 38, height: 33), isOnScreen: true)
        #expect(LayoutPlanner.shouldUseCompactSeparatorsInEditor(
            stableLayout: [.alwaysHidden: [alwaysHiddenIcon], .hidden: [hiddenIcon], .visible: []],
            items: [alwaysHiddenIcon, hiddenIcon, roomyIcon], controls: controls, display: notched
        ) == false)

        // Case 3: No Hidden or Always Hidden icons -> never needs compact mode even when tight.
        #expect(LayoutPlanner.shouldUseCompactSeparatorsInEditor(
            stableLayout: [.alwaysHidden: [], .hidden: [], .visible: []],
            items: [tightIcon], controls: controls, display: notched
        ) == false)

        // Case 4: Non-notched display uses conservative app-menu margin (`320 pt`).
        let external = DisplayGeometry(id: 2, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), menuBarHeight: 30)
        let tightExternalIcon = BarItem(windowID: 100, frame: CGRect(x: 365, y: 0, width: 38, height: 30), isOnScreen: true)
        #expect(LayoutPlanner.shouldUseCompactSeparatorsInEditor(
            stableLayout: [.alwaysHidden: [], .hidden: [hiddenIcon], .visible: []],
            items: [hiddenIcon, tightExternalIcon], controls: controls, display: external
        ))
    }

    @Test func planEditorSeparatorsPrioritizesHiddenRightToLeftThenAlwaysHiddenRightToLeft() {
        let notched = DisplayGeometry(
            id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 33, notchRightX: 848
        )
        // Left-to-right order:
        // Always Hidden: [Drive (32), Bob (38), Clash (34)] = 104 pt
        // Hidden:        [Antigravity (38), Token (38)]      = 76 pt
        let drive = BarItem(windowID: 1, frame: CGRect(x: -743, y: 0, width: 32, height: 33), isOnScreen: false)
        let bob = BarItem(windowID: 2, frame: CGRect(x: -711, y: 0, width: 38, height: 33), isOnScreen: false)
        let clash = BarItem(windowID: 3, frame: CGRect(x: -673, y: 0, width: 34, height: 33), isOnScreen: false)
        let antigravity = BarItem(windowID: 4, frame: CGRect(x: -623, y: 0, width: 38, height: 33), isOnScreen: false)
        let token = BarItem(windowID: 5, frame: CGRect(x: -585, y: 0, width: 38, height: 33), isOnScreen: false)
        let stable: BarLayout = [
            .alwaysHidden: [drive, bob, clash],
            .hidden: [antigravity, token],
            .visible: [],
        ]

        func plan(iconMinX: CGFloat) -> EditorSeparatorPlan {
            let icon = BarItem(windowID: 100, frame: CGRect(x: iconMinX, y: 0, width: 38, height: 33), isOnScreen: true)
            return LayoutPlanner.planEditorSeparators(
                stableLayout: stable,
                items: [drive, bob, clash, antigravity, token, icon],
                controls: controls,
                display: notched
            )
        }

        // Usable edge = 848 + 20 = 868.
        // 1) 1070 - 868 = 202 pt >= 180 + 9 -> show single divider line.
        #expect(plan(iconMinX: 1070) == .showAlwaysHiddenDivider)
        // 2) 1052 - 868 = 184 pt (>= 180 + 2, < 189) -> no divider line, all 5 fit.
        #expect(plan(iconMinX: 1052) == .compactAllFit)
        // 3) 1026 - 868 = 158 pt -> Hidden (76) + Clash (34) + Bob (38) fit; Drive (32) cut off left of Bob.
        #expect(plan(iconMinX: 1026) == .overflow(.cutoffLeftOf(2)))
        // 4) 981 - 868 = 113 pt -> Hidden (76) + Clash (34) fit; Drive + Bob cut off left of Clash.
        #expect(plan(iconMinX: 981) == .overflow(.cutoffLeftOf(3)))
        // 5) 961 - 868 = 93 pt -> All Hidden (76) fit, 0 Always Hidden fit -> AH pushOut (no extra separator).
        #expect(plan(iconMinX: 961) == .overflow(.pushOutAlwaysHidden))
        // 6) 916 - 868 = 48 pt -> Only rightmost Hidden (Token, 38) fits -> cut off left of Token.
        #expect(plan(iconMinX: 916) == .overflow(.cutoffLeftOf(5)))
        // 7) 890 - 868 = 22 pt -> 0 Hidden fit -> push out Hidden + Always Hidden.
        #expect(plan(iconMinX: 890) == .overflow(.pushOutHiddenAndAlwaysHidden))

        // While actively editing with `AH = .pushOut`, pushed-out Always Hidden items count as off-screen in the editor.
        let ahPushOut = BarItem(windowID: 102, frame: CGRect(x: -639, y: 0, width: 1592, height: 33), isOnScreen: false)
        let hZero = BarItem(windowID: 101, frame: CGRect(x: 960, y: 0, width: 1, height: 33), isOnScreen: true)
        let icon = BarItem(windowID: 100, frame: CGRect(x: 961, y: 0, width: 38, height: 33), isOnScreen: true)
        var tokOn = token.with(frame: CGRect(x: 922, y: 0, width: 38, height: 33)); tokOn.isOnScreen = true
        var agOn = antigravity.with(frame: CGRect(x: 884, y: 0, width: 38, height: 33)); agOn.isOnScreen = true
        let editingItems = [drive, bob, clash, ahPushOut, agOn, tokOn, hZero, icon]
        let editingLayout = SectionPartitioner.partition(editingItems, controls: controls)
        let offscreenInEdit = LayoutPlanner.offscreenEditorItemIDs(
            in: editingLayout, items: editingItems, controls: controls, displayBounds: display, isEditingLayout: true
        )
        #expect(offscreenInEdit == [1, 2, 3])
    }

    @Test func reconcilePreservesOffscreenItemToTheRightOfAnOnScreenNeighbor() {
        // Collapsed order in Always Hidden: [Google Drive (0), Bob (1), Clash Verge (2)].
        let drive = BarItem(windowID: 47047, frame: CGRect(x: -718, y: 0, width: 32, height: 33),
                            isOnScreen: false, bundleID: "com.google.drivefs", pid: 801, identityKey: "desc:Google Drive")
        let bob = BarItem(windowID: 9968, frame: CGRect(x: -686, y: 0, width: 38, height: 33),
                          isOnScreen: false, bundleID: "com.hezongyidev.Bob", pid: 802, identityKey: "idx:0")
        let clash = BarItem(windowID: 40, frame: CGRect(x: -648, y: 0, width: 34, height: 33),
                            isOnScreen: false, bundleID: "io.github.clash-verge-rev.clash-verge-rev", pid: 803, identityKey: "help:Clash")
        let previous: BarLayout = [.alwaysHidden: [drive, bob, clash], .hidden: [], .visible: []]

        // In `.expandedAll`: `drive` is off-screen behind the notch, `bob` is visibly on screen, and `clash` (which
        // belongs to the right of `bob`) is omitted from `live` while its process is still running.
        let driveLive = BarItem(windowID: 47047, frame: CGRect(x: 827, y: 0, width: 32, height: 33),
                                isOnScreen: false, bundleID: "com.google.drivefs", pid: 801, identityKey: "desc:Google Drive")
        let bobLive = BarItem(windowID: 9968, frame: CGRect(x: 893, y: 0, width: 38, height: 33),
                              isOnScreen: true, bundleID: "com.hezongyidev.Bob", pid: 802, identityKey: "idx:0")
        let ah = BarItem(windowID: 102, frame: CGRect(x: 931, y: 0, width: 8, height: 33), isOnScreen: true)
        let h = BarItem(windowID: 101, frame: CGRect(x: 1054, y: 0, width: 1, height: 33), isOnScreen: true)
        let icon = BarItem(windowID: 100, frame: CGRect(x: 1055, y: 0, width: 38, height: 33), isOnScreen: true)

        let liveItems = [driveLive, bobLive, ah, h, icon]
        let live = SectionPartitioner.partition(liveItems, controls: controls)
        let reconciled = LayoutPlanner.reconcile(
            live: live,
            previous: previous,
            items: liveItems,
            controls: controls,
            displayBounds: display,
            runningPIDs: [801, 802, 803]
        )

        // `clash` (40) must remain to the RIGHT of `bob` (9968), not prepended before `bob`.
        #expect(reconciled[.alwaysHidden]?.map(\.windowID) == [47047, 9968, 40])
    }

    @Test func reconcileRetainsSqueezedZeroWidthAndOmittedHiddenItemsWithOriginalSize() {
        let hiddenOwned = BarItem(windowID: 10, frame: CGRect(x: -579, y: 0, width: 38, height: 33),
                                  isOnScreen: false, bundleID: "com.hidden.owned", pid: 701, identityKey: "idx:0")
        let hiddenUnowned = BarItem(windowID: 11, frame: CGRect(x: -541, y: 0, width: 34, height: 33),
                                    isOnScreen: false, bundleID: nil, pid: nil)
        let visibleItem = BarItem(windowID: 12, frame: CGRect(x: 920, y: 0, width: 320, height: 33),
                                  isOnScreen: true, bundleID: "com.lyrics", pid: 702, identityKey: "id:lyrics")

        let previous: BarLayout = [
            .alwaysHidden: [],
            .hidden: [hiddenOwned, hiddenUnowned],
            .visible: [visibleItem],
        ]

        // In `.expandedAll`, separator pushes both Hidden items off screen:
        // - `hiddenOwned` collapses to 0-width behind the notch left of `ah`;
        // - `hiddenUnowned` (pid == nil) is omitted from `live` while still alive in `aliveUnownedWindowIDs`.
        let hiddenOwnedZero = BarItem(windowID: 10, frame: CGRect(x: 820, y: 0, width: 0, height: 33),
                                      isOnScreen: false, bundleID: "com.hidden.owned", pid: 701, identityKey: "idx:0")
        let ahExpanded = BarItem(windowID: 102, frame: CGRect(x: 830, y: 0, width: 8, height: 33), isOnScreen: false)
        let hExpanded = BarItem(windowID: 101, frame: CGRect(x: 874, y: 0, width: 8, height: 33), isOnScreen: true)
        let iconExpanded = BarItem(windowID: 100, frame: CGRect(x: 882, y: 0, width: 38, height: 33), isOnScreen: true)
        let liveItems = [hiddenOwnedZero, ahExpanded, hExpanded, iconExpanded, visibleItem]
        let live = SectionPartitioner.partition(liveItems, controls: controls)

        let reconciled = LayoutPlanner.reconcile(
            live: live,
            previous: previous,
            items: liveItems,
            controls: controls,
            displayBounds: display,
            runningPIDs: [701, 702],
            aliveUnownedWindowIDs: [11]
        )

        #expect(reconciled[.hidden]?.map(\.windowID) == [10, 11])
        #expect(reconciled[.hidden]?.first?.frame.size == CGSize(width: 38, height: 33))
        #expect(reconciled[.alwaysHidden]?.isEmpty == true)
    }

    @Test func overflowSeparatorDoesNotEraseSqueezedPreviewSize() throws {
        let original = BarItem(windowID: 10, frame: CGRect(x: -300, y: 0, width: 32, height: 33), isOnScreen: false)
        let squeezed = BarItem(windowID: 10, frame: CGRect(x: -300, y: 0, width: 0, height: 33), isOnScreen: true)
        let ah = BarItem(windowID: 102, frame: CGRect(x: -240, y: 0, width: 1200, height: 33))
        let h = BarItem(windowID: 101, frame: CGRect(x: 960, y: 0, width: 1, height: 33))
        let icon = BarItem(windowID: 100, frame: CGRect(x: 961, y: 0, width: 38, height: 33))
        let items = [squeezed, ah, h, icon]
        let layout = LayoutPlanner.reconcile(
            live: SectionPartitioner.partition(items, controls: controls), previous: [.alwaysHidden: [original]],
            items: items, controls: controls, displayBounds: display
        )
        let tile = try #require(layout[.alwaysHidden]?.first)
        #expect(tile.frame.size == original.frame.size)
        #expect(!tile.isOnScreen)
    }

    @Test func unavailableGlyphKeepsActualOwnerOrModuleNameAndRejectsRawBundleIDs() {
        let drive = BarItem(windowID: 1, frame: .zero, isOnScreen: false,
                            bundleID: "com.google.drivefs", axDescription: "Syncing")
        #expect(ItemFallbackAppearance.name(for: drive, applicationName: "Google Drive") == "Google Drive")
        let wifi = BarItem(windowID: 2, frame: .zero, bundleID: "com.apple.controlcenter", axDescription: "Wi-Fi")
        #expect(ItemFallbackAppearance.name(for: wifi, applicationName: "Control Center") == "Wi-Fi")
        let title = BarItem(windowID: 3, frame: .zero, axDescription: " ", axTitle: "日历")
        #expect(ItemFallbackAppearance.name(for: title, applicationName: nil) == "日历")
        #expect(ItemFallbackAppearance.name(for: BarItem(windowID: 4, frame: .zero), applicationName: nil) == nil)

        // Internal window tokens ("Item-0", "BentoBox-0") and raw reverse-DNS bundle IDs must never render as tile text.
        let domainTitle = BarItem(windowID: 5, frame: .zero, windowTitle: "io.github.clash-verge-rev.clash-verge-rev")
        #expect(ItemFallbackAppearance.looksLikeBundleIdentifier(domainTitle.windowTitle))
        #expect(ItemFallbackAppearance.name(for: domainTitle, applicationName: nil) == nil)
        let internalSlot = BarItem(windowID: 6, frame: .zero, windowTitle: "Item-0", bundleID: "com.aououou.FlexBar")
        #expect(internalSlot.isFlexBarOwnItem)
        #expect(ItemFallbackAppearance.name(for: internalSlot, applicationName: nil) == nil)
    }

    @Test func dragSlotsAccountForUnidentifiedWindowsUntilTheirPreviewArrives() {
        let a = item(1, x: 100), unresolved = item(2, x: 130), b = item(3, x: 160)
        let all = [a, unresolved, b]
        let tiles = [a, b]
        #expect(LayoutPlanner.layoutIndex(for: 1, moving: 9, displayed: tiles, all: all) == 2)
        #expect(LayoutPlanner.layoutIndex(for: 2, moving: 9, displayed: tiles, all: all) == 3)
        #expect(LayoutPlanner.layoutIndex(for: 0, moving: 3, displayed: tiles, all: all) == 0)
        #expect(LayoutPlanner.layoutIndex(for: 0, moving: 1, displayed: tiles, all: all) == 0)
        #expect(LayoutPlanner.layoutIndex(for: 1, moving: 3, displayed: tiles, all: all) == 2)
        #expect(LayoutPlanner.layoutIndex(for: 1, moving: 1, displayed: tiles, all: all) == 2)
        #expect(LayoutPlanner.layoutIndex(for: 1, moving: 9, displayed: all, all: all) == 1)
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
