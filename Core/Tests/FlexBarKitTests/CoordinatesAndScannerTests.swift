import CoreGraphics
import Foundation
import Testing
@testable import FlexBarKit

@Suite struct CoordinatesAndScannerTests {
    @Test func appKitAndCGRectsRoundTrip() {
        let primaryMaxY: CGFloat = 1117
        let appKit = CGRect(x: 1200, y: 1087, width: 30, height: 30)
        let cg = Coordinates.cgRect(fromAppKit: appKit, primaryScreenMaxY: primaryMaxY)
        #expect(cg == CGRect(x: 1200, y: 0, width: 30, height: 30))
        #expect(Coordinates.appKitRect(fromCG: cg, primaryScreenMaxY: primaryMaxY) == appKit)
    }

    @Test func menuBarHeightFallsBackWhenAutoHidden() {
        #expect(Coordinates.menuBarHeight(screenMaxY: 1117, visibleMaxY: 1080, fallback: 24) == 37)
        #expect(Coordinates.menuBarHeight(screenMaxY: 1117, visibleMaxY: 1117, fallback: 24) == 24)
    }

    @Test func notchRightXExtractsRightAuxiliaryAreaEdgeOnNotchedDisplaysOnly() {
        let left = CGRect(x: 0, y: 944, width: 663, height: 38)
        let right = CGRect(x: 848, y: 944, width: 664, height: 38)
        #expect(Coordinates.notchRightX(auxiliaryTopLeft: left, auxiliaryTopRight: right) == 848)
        #expect(Coordinates.notchRightX(auxiliaryTopLeft: nil, auxiliaryTopRight: right) == nil)
        #expect(Coordinates.notchRightX(auxiliaryTopLeft: left, auxiliaryTopRight: nil) == nil)
        #expect(Coordinates.notchRightX(auxiliaryTopLeft: .zero, auxiliaryTopRight: right) == nil)
        #expect(Coordinates.notchRightX(auxiliaryTopLeft: CGRect(x: 0, y: 0, width: 848, height: 38),
                                        auxiliaryTopRight: right) == nil)
    }

    @Test func pushOutLengthScalesAcrossSmallLargeAndUltrawideScreens() {
        // Empty / invalid fallback still guarantees >= 1200 pt reliable separator width.
        #expect(Coordinates.pushOutLength(screenWidths: []) == 1576)
        #expect(Coordinates.pushOutLength(screenWidths: [0, -100, .nan]) == 1576)
        // Small 11"/13" scaled width clamps to 1200 floor (>= 1000 reliability threshold).
        #expect(Coordinates.pushOutLength(screenWidths: [1024]) == 1200)
        // 14" MacBook Pro (1512 pt) -> 1576 pt instead of 10_000 pt.
        #expect(Coordinates.pushOutLength(screenWidths: [1512]) == 1576)
        // Multi-monitor: 14" MacBook Pro + 27" 5K Studio Display (2560 pt) + 32" 6K XDR (3008 pt) picks widest + 64.
        #expect(Coordinates.pushOutLength(screenWidths: [1512, 2560]) == 2624)
        #expect(Coordinates.pushOutLength(screenWidths: [1512, 3008]) == 3072)
        // 49" 32:9 Ultrawide (5120 pt) -> 5184 pt; extreme virtual widths cap at 10_000 pt.
        #expect(Coordinates.pushOutLength(screenWidths: [5120]) == 5184)
        #expect(Coordinates.pushOutLength(screenWidths: [20_000]) == 10_000)

        // Verify collapsed snapshot with dynamic H (1576 pt) + parked 16 pt off-screen AH remains reliable and droppable.
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let controls = BarControlIDs(icon: 10, hiddenSeparator: 11, alwaysHiddenSeparator: 12)
        let icon = BarItem(windowID: 10, frame: CGRect(x: 1259, y: 0, width: 38, height: 33), isOnScreen: true, isMovable: false)
        let h = BarItem(windowID: 11, frame: CGRect(x: 1259 - 1576, y: 0, width: 1576, height: 33), isOnScreen: false, isMovable: false)
        let ah = BarItem(windowID: 12, frame: CGRect(x: -440, y: 0, width: 16, height: 33), isOnScreen: false, isMovable: false)
        #expect(LayoutPlanner.isReliableSnapshot(items: [ah, h, icon], controls: controls, displayBounds: display))
        let drop = DragSynthesizer.dropPoint(for: .leftOf(12), targetFrame: ah.frame)
        #expect(drop.x < ah.frame.maxX)
    }

    @Test func parsesStatusLayerWindowsAndDropsOtherLayers() {
        let entries: [[CFString: Any]] = [
            [
                kCGWindowLayer: 25,
                kCGWindowNumber: UInt32(10),
                kCGWindowBounds: CGRect(x: 100, y: 0, width: 28, height: 30).dictionaryRepresentation,
                kCGWindowName: "FlexBarIcon",
                kCGWindowIsOnscreen: true,
            ],
            [
                kCGWindowLayer: 0,
                kCGWindowNumber: UInt32(11),
                kCGWindowBounds: CGRect(x: 0, y: 0, width: 800, height: 600).dictionaryRepresentation,
                kCGWindowName: "NormalWindow",
                kCGWindowIsOnscreen: true,
            ],
        ]
        let parsed = WindowListParser.parse(entries)
        #expect(parsed.count == 1)
        #expect(parsed[0].windowID == 10)
        #expect(parsed[0].title == "FlexBarIcon")
    }

    @Test func dropsZeroWidthUnownedOffscreenQuitWindows() {
        let stale = RawBarWindow(windowID: 1, frame: CGRect(x: -500, y: 0, width: 0, height: 30), isOnScreen: false)
        let ownedZero = RawBarWindow(windowID: 2, frame: CGRect(x: -500, y: 0, width: 0, height: 30), isOnScreen: false)
        let hiddenReal = RawBarWindow(windowID: 3, frame: CGRect(x: -500, y: 0, width: 28, height: 30), isOnScreen: false)
        let kept = WindowListParser.dropStaleQuitWindows([stale, ownedZero, hiddenReal], ownedIDs: [2])
        #expect(kept.map(\.windowID) == [2, 3])
    }

    @Test func locatesControlsByFrameWithTitleFallback() {
        let items = [
            BarItem(windowID: 10, frame: CGRect(x: -8000, y: 0, width: 5000, height: 30), windowTitle: "", isOnScreen: false),
            BarItem(windowID: 20, frame: CGRect(x: -3000, y: 0, width: 5000, height: 30), windowTitle: "", isOnScreen: false),
            BarItem(windowID: 30, frame: CGRect(x: 1500, y: 0, width: 30, height: 30), windowTitle: "", isOnScreen: true),
        ]
        let frames = BarControlFrames(
            icon: CGRect(x: 1501, y: 0, width: 30, height: 30),
            hidden: CGRect(x: -3000, y: 0, width: 5000, height: 30),
            alwaysHidden: CGRect(x: -8000, y: 0, width: 5000, height: 30)
        )
        let controls = WindowListParser.locateControls(in: items, frames: frames)
        #expect(controls == BarControlIDs(icon: 30, hiddenSeparator: 20, alwaysHiddenSeparator: 10))
    }

    @Test func locatesAdjacentOnePointSeparatorsDistinctlyAndChecksMinY() {
        // Two adjacent 1 pt `.zero` separators are only 1 pt apart (<= controlTolerance 2 pt) and share width 1.
        // A decoy on a different vertical row (`y = 40`) must be rejected by `minY`.
        let windows = [
            RawBarWindow(windowID: 50, frame: CGRect(x: 1400, y: 40, width: 1, height: 30), title: "", isOnScreen: true),
            RawBarWindow(windowID: 10, frame: CGRect(x: 1400, y: 0, width: 1, height: 30), title: "", isOnScreen: true),
            RawBarWindow(windowID: 20, frame: CGRect(x: 1401, y: 0, width: 1, height: 30), title: "", isOnScreen: true),
            RawBarWindow(windowID: 30, frame: CGRect(x: 1402, y: 0, width: 30, height: 30), title: "", isOnScreen: true),
        ]
        let frames = BarControlFrames(
            icon: CGRect(x: 1402, y: 0, width: 30, height: 30),
            hidden: CGRect(x: 1401, y: 0, width: 1, height: 30),
            alwaysHidden: CGRect(x: 1400, y: 0, width: 1, height: 30)
        )
        let controls = WindowListParser.locateControls(in: windows, frames: frames)
        #expect(controls == BarControlIDs(icon: 30, hiddenSeparator: 20, alwaysHiddenSeparator: 10))
    }

    @Test func locatesOptionalOverflowSeparatorAndExcludesItFromPartitionedSections() {
        let drive = BarItem(windowID: 1, frame: CGRect(x: -743, y: 0, width: 32, height: 33), isOnScreen: false)
        let overflow = BarItem(windowID: 99, frame: CGRect(x: -711, y: 0, width: 1592, height: 33),
                               windowTitle: BarControlNames.overflowSeparator, isOnScreen: false)
        let bob = BarItem(windowID: 2, frame: CGRect(x: 890, y: 0, width: 38, height: 33), isOnScreen: true)
        let ah = BarItem(windowID: 10, frame: CGRect(x: 928, y: 0, width: 1, height: 33),
                         windowTitle: BarControlNames.alwaysHiddenSeparator, isOnScreen: true)
        let hidden = BarItem(windowID: 3, frame: CGRect(x: 929, y: 0, width: 38, height: 33), isOnScreen: true)
        let h = BarItem(windowID: 20, frame: CGRect(x: 967, y: 0, width: 1, height: 33),
                        windowTitle: BarControlNames.hiddenSeparator, isOnScreen: true)
        let icon = BarItem(windowID: 30, frame: CGRect(x: 968, y: 0, width: 38, height: 33),
                           windowTitle: BarControlNames.icon, isOnScreen: true)

        let items = [drive, overflow, bob, ah, hidden, h, icon]
        let frames = BarControlFrames(icon: icon.frame, hidden: h.frame, alwaysHidden: ah.frame, overflow: overflow.frame)
        let controls = WindowListParser.locateControls(in: items, frames: frames)
        #expect(controls == BarControlIDs(icon: 30, hiddenSeparator: 20, alwaysHiddenSeparator: 10, overflowSeparator: 99))

        let layout = SectionPartitioner.partition(items, controls: controls!)
        #expect(layout[.alwaysHidden]?.map(\.windowID) == [1, 2])
        #expect(layout[.hidden]?.map(\.windowID) == [3])
        #expect(layout[.visible]?.isEmpty == true)
    }

    @Test func axMatchingMaximizesCardinalityOverGreedyClosestPair() {
        // Windows midX at [100, 106], AX midX at [104, 111]: greedy would steal (106 -> 104, dist 2) and leave 100 unmatched;
        // 1D order-preserving DP matches BOTH (100 -> 104, dist 4) and (106 -> 111, dist 5).
        let w1 = RawBarWindow(windowID: 1, frame: CGRect(x: 90, y: 0, width: 20, height: 30))  // midX = 100
        let w2 = RawBarWindow(windowID: 2, frame: CGRect(x: 96, y: 0, width: 20, height: 30))  // midX = 106
        let ax1 = AXExtraItem(bundleID: "com.a", pid: 1, frame: CGRect(x: 94, y: 0, width: 20, height: 30), identityKey: "desc:A") // midX = 104
        let ax2 = AXExtraItem(bundleID: "com.b", pid: 2, frame: CGRect(x: 101, y: 0, width: 20, height: 30), identityKey: "desc:B") // midX = 111

        let matched = AccessibilityReader.match(before: [w1, w2], after: [w1, w2], axItems: [ax1, ax2])
        #expect(matched.count == 2)
        #expect(matched[1]?.bundleID == "com.a")
        #expect(matched[2]?.bundleID == "com.b")
    }

    @Test func resolvesTwoSameHeightDisplaysAndExtractsReplicaIcon() {
        let main = DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), menuBarHeight: 30)
        let ext = DisplayGeometry(id: 2, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080), menuBarHeight: 30)
        let offset = ext.frame.maxX - main.frame.maxX // +1920

        let real = [
            RawBarWindow(windowID: 1, frame: CGRect(x: 1400, y: 0, width: 16, height: 30), title: BarControlNames.alwaysHiddenSeparator),
            RawBarWindow(windowID: 2, frame: CGRect(x: 1430, y: 0, width: 16, height: 30), title: BarControlNames.hiddenSeparator),
            RawBarWindow(windowID: 3, frame: CGRect(x: 1446, y: 0, width: 30, height: 30), title: BarControlNames.icon),
            RawBarWindow(windowID: 4, frame: CGRect(x: 1476, y: 0, width: 28, height: 30), title: "VisibleApp"),
        ]
        let replicas = real.enumerated().map { idx, w in
            RawBarWindow(windowID: CGWindowID(100 + idx),
                         frame: w.frame.offsetBy(dx: offset, dy: 0),
                         title: "", isOnScreen: true)
        }
        let controls = BarControlFrames(icon: real[2].frame, hidden: real[1].frame, alwaysHidden: real[0].frame)
        let result = WindowListParser.resolveActiveDisplay(
            windows: real + replicas, displays: [main, ext], mainDisplayID: 1, controls: controls
        )
        #expect(result?.display.id == 1)
        #expect(result?.windows.map(\.windowID) == [1, 2, 3, 4])
        #expect(result?.replicaIcons[2] == replicas[2].frame)
    }

    @Test func singleDisplayDropsOverlappingInactiveSpaceReplicants() {
        let display = DisplayGeometry(
            id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 33, notchRightX: 848
        )
        // Exact single-display macOS 26 scenario: 8 real active-Space windows (onScreen: true) paired with
        // 8 ControlCenter Replicant twins from an inactive full-screen Space at identical frames (onScreen: false).
        let real: [RawBarWindow] = [
            RawBarWindow(windowID: 21586, frame: CGRect(x: 1094, y: 0, width: 32, height: 33), title: "", isOnScreen: true),
            RawBarWindow(windowID: 22438, frame: CGRect(x: 1126, y: 0, width: 32, height: 33), title: "", isOnScreen: true),
            RawBarWindow(windowID: 9968, frame: CGRect(x: 1158, y: 0, width: 32, height: 33), title: "", isOnScreen: true),
            RawBarWindow(windowID: 25386, frame: CGRect(x: 1190, y: 0, width: 32, height: 33), title: "", isOnScreen: true),
            RawBarWindow(windowID: 40, frame: CGRect(x: 1222, y: 0, width: 36, height: 33), title: "Battery", isOnScreen: true),
            RawBarWindow(windowID: 37, frame: CGRect(x: 1258, y: 0, width: 32, height: 33), title: "ControlCenter", isOnScreen: true),
            RawBarWindow(windowID: 36, frame: CGRect(x: 1290, y: 0, width: 32, height: 33), title: "Spotlight", isOnScreen: true),
            RawBarWindow(windowID: 34, frame: CGRect(x: 1322, y: 0, width: 180, height: 33), title: "Clock", isOnScreen: true),
        ]
        let replicants: [RawBarWindow] = real.enumerated().map { idx, w in
            RawBarWindow(windowID: CGWindowID(25211 + idx), frame: w.frame, title: "", isOnScreen: false)
        }
        let result = WindowListParser.resolveActiveDisplay(
            windows: replicants + real, displays: [display], mainDisplayID: 1, controls: nil
        )
        #expect(result?.windows.map(\.windowID) == real.map(\.windowID))
    }

    @Test func liveBarDropsShiftedOffscreenReplicantsWithoutDroppingRealOffscreenOrHiddenBarItems() {
        let display = DisplayGeometry(
            id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 33, notchRightX: 848
        )
        let ah = RawBarWindow(windowID: 10, frame: CGRect(x: 1000, y: 0, width: 1, height: 33),
                              title: BarControlNames.alwaysHiddenSeparator, isOnScreen: true)
        let h = RawBarWindow(windowID: 11, frame: CGRect(x: 1100, y: 0, width: 1, height: 33),
                             title: BarControlNames.hiddenSeparator, isOnScreen: true)
        let icon = RawBarWindow(windowID: 12, frame: CGRect(x: 1101, y: 0, width: 28, height: 33),
                                title: BarControlNames.icon, isOnScreen: true)
        let pushedLeftReal = RawBarWindow(windowID: 13, frame: CGRect(x: -4000, y: 0, width: 32, height: 33),
                                          title: "Bob", isOnScreen: false)
        let behindNotchReal = RawBarWindow(windowID: 14, frame: CGRect(x: 780, y: 0, width: 32, height: 33),
                                           title: "Antigravity", isOnScreen: false)
        let visibleBattery = RawBarWindow(windowID: 15, frame: CGRect(x: 1297, y: 0, width: 36, height: 33),
                                          title: "Battery", isOnScreen: true)
        let visibleClock = RawBarWindow(windowID: 16, frame: CGRect(x: 1333, y: 0, width: 170, height: 33),
                                        title: "Clock", isOnScreen: true)
        // Shifted offscreen inactive-Space replicant sitting in the live visible zone (right of notch & icon).
        let shiftedGhost = RawBarWindow(windowID: 25220, frame: CGRect(x: 1200, y: 0, width: 36, height: 33),
                                        title: "Battery", isOnScreen: false)

        let controls = BarControlFrames(icon: icon.frame, hidden: h.frame, alwaysHidden: ah.frame)
        let result = WindowListParser.resolveActiveDisplay(
            windows: [pushedLeftReal, behindNotchReal, ah, h, icon, shiftedGhost, visibleBattery, visibleClock],
            displays: [display], mainDisplayID: 1, controls: controls
        )
        #expect(result?.windows.map(\.windowID) == [13, 14, 10, 11, 12, 15, 16])

        // When the entire menu bar is auto-hidden (no window is on screen), real items must NOT be dropped.
        let hiddenBar = [
            RawBarWindow(windowID: 12, frame: icon.frame, title: icon.title, isOnScreen: false),
            RawBarWindow(windowID: 15, frame: visibleBattery.frame, title: "Battery", isOnScreen: false),
        ]
        let hiddenResult = WindowListParser.resolveActiveDisplay(
            windows: hiddenBar, displays: [display], mainDisplayID: 1,
            controls: BarControlFrames(icon: icon.frame, hidden: nil, alwaysHidden: nil)
        )
        #expect(hiddenResult?.windows.map(\.windowID) == [12, 15])
    }

    @Test func crowdedExpandedBarKeepsClampedAndMenuHiddenAlwaysHiddenItems() {
        let display = DisplayGeometry(
            id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 33, notchRightX: 848
        )
        // Crowded `.expandedAll` bar:
        // - `clash` (47047) and `bob` (9968) are clamped together off-screen behind the notch at identical X (760)
        //   and even overlap `ah` (42920) when `ah` is also pushed behind the notch.
        // - `item40` (40) sits right of `notchRightX` (`x = 852`) yet macOS marks `isOnScreen = false` because the
        //   notch keep-out margin or wrapped app menus hide it, while still left of `FlexBarIcon` (`x = 997`).
        let clash = RawBarWindow(windowID: 47047, frame: CGRect(x: 760, y: 0, width: 32, height: 33),
                                 isOnScreen: false, isVerifiedOnActiveSpace: true)
        let bob = RawBarWindow(windowID: 9968, frame: CGRect(x: 760, y: 0, width: 38, height: 33),
                               isOnScreen: false, isVerifiedOnActiveSpace: true)
        let ah = RawBarWindow(windowID: 42920, frame: CGRect(x: 760, y: 0, width: 24, height: 33),
                              title: BarControlNames.alwaysHiddenSeparator, isOnScreen: false,
                              isVerifiedOnActiveSpace: true)
        let item40 = RawBarWindow(windowID: 40, frame: CGRect(x: 852, y: 0, width: 34, height: 33),
                                  isOnScreen: false) // even without CGS verification, left of icon must stay
        let hiddenApp = RawBarWindow(windowID: 45860, frame: CGRect(x: 935, y: 0, width: 38, height: 33),
                                     isOnScreen: true, isVerifiedOnActiveSpace: true)
        let h = RawBarWindow(windowID: 42919, frame: CGRect(x: 973, y: 0, width: 24, height: 33),
                             title: BarControlNames.hiddenSeparator, isOnScreen: true,
                             isVerifiedOnActiveSpace: true)
        let icon = RawBarWindow(windowID: 42917, frame: CGRect(x: 997, y: 0, width: 38, height: 33),
                                title: BarControlNames.icon, isOnScreen: true,
                                isVerifiedOnActiveSpace: true)
        let lyrics = RawBarWindow(windowID: 43071, frame: CGRect(x: 1035, y: 0, width: 340, height: 33),
                                  isOnScreen: true, isVerifiedOnActiveSpace: true)
        let clock = RawBarWindow(windowID: 36, frame: CGRect(x: 1375, y: 0, width: 137, height: 33),
                                 isOnScreen: true, isVerifiedOnActiveSpace: true)

        let controls = BarControlFrames(icon: icon.frame, hidden: h.frame, alwaysHidden: ah.frame)
        let result = WindowListParser.resolveActiveDisplay(
            windows: [clash, bob, ah, item40, hiddenApp, h, icon, lyrics, clock],
            displays: [display], mainDisplayID: 1, controls: controls
        )
        let resolvedIDs = Set(result?.windows.map(\.windowID) ?? [])
        #expect(resolvedIDs.isSuperset(of: [47047, 9968, 42920, 40, 45860, 42919, 42917, 43071, 36]))
    }

    @Test func leftHandPeerDisplayDoesNotSwallowPushedOutOffscreenWindows() {
        let leftPeer = DisplayGeometry(id: 2, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), menuBarHeight: 30)
        let active = DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), menuBarHeight: 30)
        // Pushed-out Always Hidden window on `active` has negative X (`-620`, inside `leftPeer.frame`) and `isOnScreen == false`.
        let pushedAlwaysHidden = RawBarWindow(windowID: 77, frame: CGRect(x: -620, y: 0, width: 34, height: 30), isOnScreen: false)
        let ah = RawBarWindow(windowID: 10, frame: CGRect(x: -580, y: 0, width: 16, height: 30),
                              title: BarControlNames.alwaysHiddenSeparator, isOnScreen: false)
        let h = RawBarWindow(windowID: 11, frame: CGRect(x: -500, y: 0, width: 1800, height: 30),
                             title: BarControlNames.hiddenSeparator, isOnScreen: false)
        let icon = RawBarWindow(windowID: 12, frame: CGRect(x: 1300, y: 0, width: 30, height: 30),
                                title: BarControlNames.icon, isOnScreen: true)
        let repIcon = RawBarWindow(windowID: 112, frame: CGRect(x: 1300 - 1728, y: 0, width: 30, height: 30),
                                   title: "", isOnScreen: true)
        let controls = BarControlFrames(icon: icon.frame, hidden: h.frame, alwaysHidden: ah.frame)

        let result = WindowListParser.resolveActiveDisplay(
            windows: [pushedAlwaysHidden, ah, h, icon, repIcon],
            displays: [active, leftPeer], mainDisplayID: 1, controls: controls
        )
        #expect(result?.display.id == 1)
        #expect(result?.windows.contains(where: { $0.windowID == 77 }) == true)
    }

    @Test func matchesStationaryWindowsToAXExtrasOneToOne() {
        let winA = RawBarWindow(windowID: 10, frame: CGRect(x: 1000, y: 0, width: 30, height: 30))
        let winB = RawBarWindow(windowID: 11, frame: CGRect(x: 1030, y: 0, width: 30, height: 30))
        let winMoved = RawBarWindow(windowID: 12, frame: CGRect(x: 1060, y: 0, width: 30, height: 30))
        let after = [winA, winB, RawBarWindow(windowID: 12, frame: CGRect(x: 1120, y: 0, width: 30, height: 30))]

        let axA = AXExtraItem(bundleID: "com.test.A", pid: 1, frame: CGRect(x: 1001, y: 0, width: 30, height: 30), identityKey: "desc:A")
        let axB = AXExtraItem(bundleID: "com.test.B", pid: 2, frame: CGRect(x: 1031, y: 0, width: 30, height: 30), identityKey: "desc:B")
        let axC = AXExtraItem(bundleID: "com.test.C", pid: 3, frame: CGRect(x: 1060, y: 0, width: 30, height: 30), identityKey: "desc:C")

        let matched = AccessibilityReader.match(before: [winA, winB, winMoved], after: after, axItems: [axA, axB, axC])
        #expect(matched[10]?.bundleID == "com.test.A")
        #expect(matched[11]?.bundleID == "com.test.B")
        #expect(matched[12] == nil)
    }

    @Test func recognizesFixedSystemClockAndControlCenter() {
        #expect(SystemFixedItems.isFixed(bundleID: SystemFixedItems.controlCenterBundleID,
                                         axIdentifier: SystemFixedItems.clockIdentifier,
                                         windowTitle: "", inTrailingSlots: false))
        #expect(SystemFixedItems.isFixed(bundleID: SystemFixedItems.controlCenterBundleID,
                                         axIdentifier: "com.apple.menuextra.wifi",
                                         windowTitle: "", inTrailingSlots: false) == false)
        #expect(SystemFixedItems.isFixed(bundleID: "com.thirdparty.Clock",
                                         axIdentifier: nil, windowTitle: "Clock", inTrailingSlots: false) == false)
    }

    @Test func windowTopLeftAnchorsClampsAndRoundTrips() {
        let screen = CGRect(x: 0, y: 40, width: 1440, height: 860)
        let size = CGSize(width: 640, height: 420)

        // Exact top-left placement inside visible screen.
        let placed = WindowTopLeft.frame(size: size, topLeft: CGPoint(x: 200, y: 800), visibleFrames: [screen])
        #expect(placed == CGRect(x: 200, y: 380, width: 640, height: 420))

        // Clamps when sticking out right and bottom edges.
        let clamped = WindowTopLeft.frame(size: size, topLeft: CGPoint(x: 1200, y: 200), visibleFrames: [screen])
        #expect(clamped == CGRect(x: 800, y: 40, width: 640, height: 420))

        // Top-left sitting on screen top/left edge still counts as inside.
        let onEdge = WindowTopLeft.frame(size: size, topLeft: CGPoint(x: 0, y: 900), visibleFrames: [screen])
        #expect(onEdge == CGRect(x: 0, y: 480, width: 640, height: 420))

        // Off all visible screens (e.g. disconnected external monitor) returns nil so caller centers.
        #expect(WindowTopLeft.frame(size: size, topLeft: CGPoint(x: 2000, y: 800), visibleFrames: [screen]) == nil)

        // Encode / decode round-trip and malformed input rejection.
        let encoded = WindowTopLeft.encode(CGPoint(x: 312.5, y: 740))
        #expect(WindowTopLeft.decode(encoded) == CGPoint(x: 312.5, y: 740))
        #expect(WindowTopLeft.decode("garbage") == nil)
        #expect(WindowTopLeft.decode("10,nan") == nil)
        #expect(WindowTopLeft.decode(nil) == nil)
    }
}
