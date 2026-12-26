import CoreGraphics
import Testing
@testable import FlexBarKit

@Suite struct DragSynthesizerTests {
    private let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    @Test func dropPointAndAnchorSelectionRespectPreferItem() {
        let target = CGRect(x: 1400, y: 0, width: 28, height: 30)
        #expect(DragSynthesizer.dropPoint(for: .leftOf(1), targetFrame: target) == CGPoint(x: 1401, y: 15))
        #expect(DragSynthesizer.dropPoint(for: .rightOf(1), targetFrame: target) == CGPoint(x: 1427, y: 15))

        let icon = RawBarWindow(windowID: 100, frame: CGRect(x: 1500, y: 0, width: 30, height: 30), isOnScreen: true)
        let wedged = RawBarWindow(windowID: 5, frame: CGRect(x: 1470, y: 0, width: 28, height: 30), isOnScreen: true)
        let offscreen = RawBarWindow(windowID: 6, frame: CGRect(x: -300, y: 0, width: 28, height: 30), isOnScreen: false)

        let onScreenPick = DragSynthesizer.mouseDownTarget(item: wedged, icon: icon, anchor: .preferItem, displayBounds: display)
        #expect(onScreenPick.down == CGPoint(x: wedged.frame.midX, y: wedged.frame.midY))
        #expect(onScreenPick.nudge != nil)

        let fallbackPick = DragSynthesizer.mouseDownTarget(item: offscreen, icon: icon, anchor: .preferItem, displayBounds: display)
        #expect(fallbackPick.down == CGPoint(x: icon.frame.midX, y: icon.frame.midY))
        #expect(fallbackPick.nudge == nil)
    }

    @Test func menuBarBoundsGuardRejectsBelowBarDropsWhileAllowingNegativeXRailTargets() {
        // Mouse-down must be visibly on screen inside the menu bar.
        #expect(DragSynthesizer.isWithinMenuBar(CGPoint(x: 950, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBar(CGPoint(x: -590, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBar(CGPoint(x: 0, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBar(CGPoint(x: 1728, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBar(CGPoint(x: 950, y: 120), displayBounds: display, menuBarHeight: 33))

        // Mouse-up along the menu bar rail allows negative-X pushed-out Hidden / Always Hidden targets,
        // while strictly rejecting below-menu-bar vertical points that trigger macOS 26 ControlCenter removal.
        #expect(DragSynthesizer.isWithinMenuBarRail(CGPoint(x: -590, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(DragSynthesizer.isWithinMenuBarRail(CGPoint(x: 950, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBarRail(CGPoint(x: 1728, y: 16), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBarRail(CGPoint(x: 950, y: 120), displayBounds: display, menuBarHeight: 33))
        #expect(!DragSynthesizer.isWithinMenuBarRail(CGPoint(x: -590, y: 120), displayBounds: display, menuBarHeight: 33))

        // Secondary display with negative Y/X origin is valid inside its own menu bar strip.
        let leftDisplay = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        #expect(DragSynthesizer.isWithinMenuBar(CGPoint(x: -400, y: -104), displayBounds: leftDisplay, menuBarHeight: 32))
        #expect(DragSynthesizer.isWithinMenuBarRail(CGPoint(x: -2500, y: -104), displayBounds: leftDisplay, menuBarHeight: 32))
        #expect(!DragSynthesizer.isWithinMenuBarRail(CGPoint(x: -400, y: -40), displayBounds: leftDisplay, menuBarHeight: 32))
    }

    @Test func verifiesOrderSatisfactionWithoutInterveningItems() {
        let frames: [CGWindowID: CGRect] = [
            1: CGRect(x: 100, y: 0, width: 20, height: 30),
            2: CGRect(x: 120, y: 0, width: 20, height: 30),
            3: CGRect(x: 140, y: 0, width: 20, height: 30),
        ]
        #expect(DragSynthesizer.isSatisfied(itemID: 1, destination: .leftOf(2), frames: frames))
        #expect(DragSynthesizer.isSatisfied(itemID: 1, destination: .leftOf(3), frames: frames) == false)
        #expect(DragSynthesizer.isSatisfied(itemID: 3, destination: .rightOf(2), frames: frames))
    }

    @Test func fullBarAdjacencyRejectsNonFlexBarNeighborAndIgnoresZeroWidthGhost() {
        // Non-FlexBar ordinary icon (99) sitting between item (10) and target (20) must fail adjacency.
        let blockedFrames: [CGWindowID: CGRect] = [
            10: CGRect(x: 100, y: 0, width: 24, height: 30),
            99: CGRect(x: 124, y: 0, width: 24, height: 30),
            20: CGRect(x: 148, y: 0, width: 24, height: 30),
        ]
        #expect(DragSynthesizer.isSatisfied(itemID: 10, destination: .leftOf(20), frames: blockedFrames) == false)
        #expect(DragSynthesizer.isSatisfied(itemID: 20, destination: .rightOf(10), frames: blockedFrames) == false)

        // A stale 0-width quit window between item and target must NOT falsely block satisfaction.
        let ghostFrames: [CGWindowID: CGRect] = [
            10: CGRect(x: 100, y: 0, width: 24, height: 30),
            99: CGRect(x: 124, y: 0, width: 0, height: 30),
            20: CGRect(x: 148, y: 0, width: 24, height: 30),
        ]
        #expect(DragSynthesizer.isSatisfied(itemID: 10, destination: .leftOf(20), frames: ghostFrames) == true)
    }

    @Test func dragReleaseWaitsForLiftAndStillness() {
        let initial = CGRect(x: 1000, y: 0, width: 28, height: 30)
        var tracker = DragReleaseTracker(itemID: 1, destination: .leftOf(2), initialItemFrame: initial, waitForStillness: true)

        #expect(tracker.observe([1: initial, 2: CGRect(x: 1100, y: 0, width: 28, height: 30)]) == false)
        #expect(tracker.isLifted == false)

        let lifted = CGRect(x: 1500, y: 0, width: 28, height: 30)
        let sliding = CGRect(x: 1085, y: 0, width: 28, height: 30)
        #expect(tracker.observe([1: lifted, 2: sliding]) == false)
        #expect(tracker.isLifted == true)

        let settled = CGRect(x: 1072, y: 0, width: 28, height: 30)
        #expect(tracker.observe([1: lifted, 2: settled]) == false)
        #expect(tracker.observe([1: lifted, 2: settled]) == false)
        #expect(tracker.observe([1: lifted, 2: settled]) == true)
    }

    @Test func commandDragDetectorIgnoresSyntheticAndNonMenuBarClicks() {
        let displays = [DisplayGeometry(id: 1, frame: display, menuBarHeight: 30)]
        var detector = CommandDragDetector()

        detector.handleMouseDown(point: CGPoint(x: 1200, y: 15), commandHeld: true, isSynthetic: true, displays: displays)
        #expect(detector.handleMouseUp(isSynthetic: true) == false)

        detector.handleMouseDown(point: CGPoint(x: 1200, y: 500), commandHeld: true, isSynthetic: false, displays: displays)
        #expect(detector.handleMouseUp(isSynthetic: false) == false)

        detector.handleMouseDown(point: CGPoint(x: 1200, y: 15), commandHeld: true, isSynthetic: false, displays: displays)
        #expect(detector.handleMouseUp(isSynthetic: false) == true)
    }

    @Test func dragEventGateTracksInFlightPosting() {
        #expect(DragEventGate.isPosting == false)
        let inside = DragEventGate.whilePosting { DragEventGate.isPosting }
        #expect(inside == true)
        #expect(DragEventGate.isPosting == false)
    }

    @Test func physicalClicksOverrideCursorRestoreWhilePassiveGlideDoesNotStrandInMenuBar() {
        let start = PointerActivity(presses: 5, moves: 120, buttonDown: false)
        let saved = CGPoint(x: -320, y: 500)
        let menu = CGPoint(x: 1100, y: 12)
        #expect(start.restorePoint(since: start, saved: saved, current: menu) == saved)
        #expect(start.restorePoint(since: start, saved: saved, current: saved) == nil)
        #expect(start.restorePoint(since: start, saved: saved, current: nil) == nil)

        // Passive glide yields background drags, does not abort foreground editor drags, and still restores from menu bar.
        let passiveMove = PointerActivity(presses: 5, moves: 121, buttonDown: false)
        #expect(passiveMove.interrupted(since: start))
        #expect(!passiveMove.buttonInterrupted(since: start))
        #expect(passiveMove.aborted(since: start, abortOnMove: true))
        #expect(!passiveMove.aborted(since: start, abortOnMove: false))
        #expect(passiveMove.restorePoint(since: start, saved: saved, current: menu) == saved)

        // Physical clicks/holds abort both background and foreground drags and suppress warping over the user's click.
        for click in [
            PointerActivity(presses: 6, moves: 120, buttonDown: false),
            PointerActivity(presses: 5, moves: 120, buttonDown: true)
        ] {
            #expect(click.interrupted(since: start))
            #expect(click.buttonInterrupted(since: start))
            #expect(click.aborted(since: start, abortOnMove: true))
            #expect(click.aborted(since: start, abortOnMove: false))
            #expect(click.restorePoint(since: start, saved: saved, current: menu) == nil)
        }
    }

    @MainActor
    @Test func expiredMoveCannotPostOrMarkAWindowAsMoved() async throws {
        let drag = DragSynthesizer()
        await #expect(throws: CancellationError.self) {
            try await drag.runTransaction {
                try await drag.move(1, to: .leftOf(2), displayBounds: display,
                                    yieldingToMenus: true, isValid: { false })
            }
        }
        #expect(!drag.isBusy)
        #expect(drag.takeMovedWindowIDs().isEmpty)
    }
}
