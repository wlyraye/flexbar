import CoreGraphics
import Testing
@testable import FlexBarKit

@Suite struct ControlGuardTests {
    private let controls = BarControlIDs(icon: 100, hiddenSeparator: 101, alwaysHiddenSeparator: 102)
    private let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    @Test func launchPreferredPositionsTightensHiddenGapAndFixesInvalidOrder() {
        let tightened = ControlGuard.launchPreferredPositions(icon: 224, hidden: 262, alwaysHidden: 373)
        #expect(tightened?.icon == 224)
        #expect(tightened?.hidden == 225)
        #expect(tightened?.alwaysHidden == 373)

        let alreadyTight = ControlGuard.launchPreferredPositions(icon: 224, hidden: 225, alwaysHidden: 373)
        #expect(alreadyTight == nil)

        let inverted = ControlGuard.launchPreferredPositions(icon: 300, hidden: 200, alwaysHidden: 100)
        #expect(inverted?.icon == 199)
        #expect(inverted?.hidden == 200)
        #expect(inverted?.alwaysHidden == 10_000)
    }

    @Test func allSixPermutationsConvergeToValidOrderInAtMostTwoSteps() {
        let xs: [CGFloat] = [1000, 1100, 1200]
        let perms = [
            (0, 1, 2), (0, 2, 1), (1, 0, 2),
            (1, 2, 0), (2, 0, 1), (2, 1, 0),
        ]
        for (ahIdx, hIdx, iconIdx) in perms {
            var pos: [CGWindowID: CGFloat] = [
                controls.alwaysHiddenSeparator: xs[ahIdx],
                controls.hiddenSeparator: xs[hIdx],
                controls.icon: xs[iconIdx],
            ]
            var steps = 0
            while steps < 3 {
                let windows = pos.map { RawBarWindow(windowID: $0.key, frame: CGRect(x: $0.value, y: 0, width: 20, height: 30)) }
                let step = ControlGuard.nextRepairStep(controls: controls, windows: windows, displayBounds: display)
                guard case .move(let id, to: .rightOf(let target)) = step else { break }
                // Insert immediately right of `target` (preserving relative order against items further right).
                var ordered = pos.keys.sorted { pos[$0]! < pos[$1]! }
                ordered.removeAll { $0 == id }
                let targetIdx = ordered.firstIndex(of: target)!
                ordered.insert(id, at: targetIdx + 1)
                for (i, cid) in ordered.enumerated() { pos[cid] = CGFloat(1000 + i * 100) }
                steps += 1
            }
            #expect(steps <= 2)
            #expect(pos[controls.alwaysHiddenSeparator]! < pos[controls.hiddenSeparator]!)
            #expect(pos[controls.hiddenSeparator]! < pos[controls.icon]!)
        }
    }

    @Test func detectsNotchCrowdingAndComputesEscalatingRescueSteps() {
        let windows = [
            RawBarWindow(windowID: controls.alwaysHiddenSeparator, frame: CGRect(x: -8000, y: 0, width: 5000, height: 30), isOnScreen: false),
            RawBarWindow(windowID: controls.hiddenSeparator, frame: CGRect(x: -3000, y: 0, width: 5000, height: 30), isOnScreen: false),
            RawBarWindow(windowID: controls.icon, frame: CGRect(x: 900, y: 0, width: 30, height: 30), isOnScreen: false),
            RawBarWindow(windowID: 1, frame: CGRect(x: 930, y: 0, width: 24, height: 30), isOnScreen: true),
            RawBarWindow(windowID: 2, frame: CGRect(x: 954, y: 0, width: 24, height: 30), isOnScreen: true),
            RawBarWindow(windowID: 3, frame: CGRect(x: 978, y: 0, width: 24, height: 30), isOnScreen: true),
            RawBarWindow(windowID: 90, frame: CGRect(x: 1650, y: 0, width: 30, height: 30), isOnScreen: true),
            RawBarWindow(windowID: 91, frame: CGRect(x: 1680, y: 0, width: 48, height: 30), isOnScreen: true),
        ]
        let diag = ControlGuard.diagnoseVisibility(controls: controls, windows: windows, displayBounds: display)
        guard case .obscuredBehindNotch(let passWidth, let nextWidth) = diag else {
            Issue.record("Expected obscuredBehindNotch, got \(diag)")
            return
        }
        #expect(passWidth == 48)
        #expect(nextWidth == 24)

        let step0 = ControlGuard.rescuePreferredPositions(currentIcon: 200, currentHidden: 201,
                                                          currentAlwaysHidden: 10_000, passWidth: passWidth,
                                                          nextItemWidth: nextWidth, attempt: 0)
        #expect(step0 != nil)
        #expect(step0!.icon < 200)
        #expect(step0!.hidden == step0!.icon + 1)

        let finalStep = ControlGuard.rescuePreferredPositions(currentIcon: 200, currentHidden: 201,
                                                              currentAlwaysHidden: 10_000, passWidth: passWidth,
                                                              nextItemWidth: nextWidth,
                                                              attempt: ControlGuard.maxRescueAttempts - 1)
        #expect(finalStep?.icon == 0)
        #expect(finalStep?.hidden == 1)

        let atZero = ControlGuard.rescuePreferredPositions(currentIcon: 0, currentHidden: 1,
                                                           currentAlwaysHidden: 10_000, passWidth: 48,
                                                           nextItemWidth: 24, attempt: 0)
        #expect(atZero == nil)
    }

    @Test func hiddenMenuBarIsNotTreatedAsVisibilityIssue() {
        let windows = [
            RawBarWindow(windowID: controls.icon, frame: CGRect(x: 1200, y: -30, width: 30, height: 30), isOnScreen: false),
        ]
        #expect(ControlGuard.diagnoseVisibility(controls: controls, windows: windows, displayBounds: display) == .ok)
    }

    @Test func fullScreenSpaceTransitionDoesNotTriggerNotchRescue() {
        let notched14 = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // Exact full-screen transition geometry: icon & Battery transiently off-screen while Clock & ControlCenter are still on-screen.
        let windows = [
            RawBarWindow(windowID: controls.alwaysHiddenSeparator, frame: CGRect(x: -8827, y: 0, width: 5016, height: 38), isOnScreen: false),
            RawBarWindow(windowID: controls.hiddenSeparator, frame: CGRect(x: -3757, y: 0, width: 5016, height: 38), isOnScreen: false),
            RawBarWindow(windowID: controls.icon, frame: CGRect(x: 1259, y: 0, width: 38, height: 38), isOnScreen: false),
            RawBarWindow(windowID: 1, frame: CGRect(x: 1297, y: 0, width: 42, height: 38), isOnScreen: false), // Battery
            RawBarWindow(windowID: 90, frame: CGRect(x: 1339, y: 0, width: 42, height: 38), isOnScreen: true),  // Control Center
            RawBarWindow(windowID: 91, frame: CGRect(x: 1381, y: 0, width: 131, height: 38), isOnScreen: true), // Clock
        ]
        #expect(ControlGuard.diagnoseVisibility(controls: controls, windows: windows,
                                                displayBounds: notched14, notchRightX: 848) == .ok)
        // Even without notchRightX metadata, zero on-screen non-trailing rightItems must return .ok.
        #expect(ControlGuard.diagnoseVisibility(controls: controls, windows: windows,
                                                displayBounds: notched14, notchRightX: nil) == .ok)
    }

    @Test func farRightIconOnNotchedDisplayIsNotTreatedAsBehindNotch() {
        let notched14 = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let windows = [
            RawBarWindow(windowID: controls.alwaysHiddenSeparator, frame: CGRect(x: -8827, y: 0, width: 5016, height: 38), isOnScreen: false),
            RawBarWindow(windowID: controls.hiddenSeparator, frame: CGRect(x: -3757, y: 0, width: 5016, height: 38), isOnScreen: false),
            RawBarWindow(windowID: controls.icon, frame: CGRect(x: 1259, y: 0, width: 38, height: 38), isOnScreen: false),
            RawBarWindow(windowID: 1, frame: CGRect(x: 1297, y: 0, width: 42, height: 38), isOnScreen: true),  // Battery
            RawBarWindow(windowID: 90, frame: CGRect(x: 1339, y: 0, width: 42, height: 38), isOnScreen: true), // Control Center
            RawBarWindow(windowID: 91, frame: CGRect(x: 1381, y: 0, width: 131, height: 38), isOnScreen: true), // Clock
        ]
        #expect(ControlGuard.diagnoseVisibility(controls: controls, windows: windows,
                                                displayBounds: notched14, notchRightX: 848) == .ok)
    }

    @Test func realNotchCrowdingNearNotchEdgeIsStillDetected() {
        let notched14 = CGRect(x: 0, y: 0, width: 1512, height: 982)
        for iconX in [CGFloat(830), CGFloat(853)] {
            let windows = [
                RawBarWindow(windowID: controls.alwaysHiddenSeparator, frame: CGRect(x: -4164, y: 0, width: 5016, height: 38), isOnScreen: false),
                RawBarWindow(windowID: controls.hiddenSeparator, frame: CGRect(x: iconX - 1, y: 0, width: 1, height: 38), isOnScreen: false),
                RawBarWindow(windowID: controls.icon, frame: CGRect(x: iconX, y: 0, width: 38, height: 38), isOnScreen: false),
                RawBarWindow(windowID: 1, frame: CGRect(x: iconX + 38, y: 0, width: 38, height: 38), isOnScreen: true),
                RawBarWindow(windowID: 2, frame: CGRect(x: iconX + 76, y: 0, width: 38, height: 38), isOnScreen: true),
                RawBarWindow(windowID: 3, frame: CGRect(x: iconX + 114, y: 0, width: 319, height: 38), isOnScreen: true),
                RawBarWindow(windowID: 90, frame: CGRect(x: 1339, y: 0, width: 42, height: 38), isOnScreen: true),
                RawBarWindow(windowID: 91, frame: CGRect(x: 1381, y: 0, width: 131, height: 38), isOnScreen: true),
            ]
            let diag = ControlGuard.diagnoseVisibility(controls: controls, windows: windows,
                                                       displayBounds: notched14, notchRightX: 848)
            guard case .obscuredBehindNotch(let passWidth, let nextWidth) = diag else {
                Issue.record("Expected obscuredBehindNotch for iconX=\(iconX), got \(diag)")
                return
            }
            #expect(passWidth == 38)
            #expect(nextWidth == 38)
        }
    }
}
