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
}
