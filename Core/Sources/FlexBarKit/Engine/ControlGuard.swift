import CoreGraphics
import Foundation

/// Protects FlexBar's three status items (`AH < H < Icon`) across launches, runtime moves, and notch crowding.
public enum ControlGuard {
    public enum RepairStep: Equatable, Sendable {
        case ok
        case move(CGWindowID, to: MoveTarget)
    }

    public enum VisibilityDiagnosis: Equatable, Sendable {
        case ok
        case pushedOffScreenLeft(unsafeSeparators: Set<CGWindowID>)
        case obscuredBehindNotch(passWidth: CGFloat, nextItemWidth: CGFloat?)
    }

    public static let maxRescueAttempts = 5

    /// Ensures persisted Preferred Positions satisfy `icon < hidden < alwaysHidden` (smaller = further right).
    public static func sanitizedPreferredPositions(icon: Double, hidden: Double, alwaysHidden: Double)
        -> (icon: Double, hidden: Double, alwaysHidden: Double)? {
        let valid = icon.isFinite && hidden.isFinite && alwaysHidden.isFinite
            && icon >= 0 && hidden >= 0 && alwaysHidden >= 0
        if valid && icon < hidden && hidden < alwaysHidden { return nil }

        var newIcon = icon.isFinite ? max(0, icon) : 0
        var newHidden = hidden.isFinite ? max(0, hidden) : 1
        var newAH = alwaysHidden.isFinite ? max(0, alwaysHidden) : 10_000

        if newIcon >= newHidden {
            if newHidden >= 1 {
                newIcon = newHidden - 1
            } else {
                newIcon = 0
                newHidden = 1
            }
        }
        if newAH <= newHidden {
            newAH = max(newHidden + 1, 10_000)
        }
        return (newIcon, newHidden, newAH)
    }

    /// Sanitizes and tightens `hidden` to `icon + 1` at launch so Hidden items cannot wedge between `H` and `Icon`.
    public static func launchPreferredPositions(icon: Double, hidden: Double, alwaysHidden: Double)
        -> (icon: Double, hidden: Double, alwaysHidden: Double)? {
        let base = sanitizedPreferredPositions(icon: icon, hidden: hidden, alwaysHidden: alwaysHidden)
            ?? (icon: icon, hidden: hidden, alwaysHidden: alwaysHidden)
        let tightHidden = min(base.hidden, base.icon + 1)
        let tightAH = base.alwaysHidden > tightHidden ? base.alwaysHidden : max(tightHidden + 1, 10_000)
        if base.icon == icon && tightHidden == hidden && tightAH == alwaysHidden {
            return nil
        }
        return (base.icon, tightHidden, tightAH)
    }

    /// Next single move needed to restore `AH < H < Icon` (any permutation converges in at most 2 moves).
    public static func nextRepairStep(controls: BarControlIDs, windows: [RawBarWindow],
                                      displayBounds: CGRect) -> RepairStep {
        let byID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let ah = byID[controls.alwaysHiddenSeparator],
              let h = byID[controls.hiddenSeparator],
              let icon = byID[controls.icon] else { return .ok }
        guard ![ah, h, icon].contains(where: { isObscured($0, displayBounds: displayBounds) }) else { return .ok }
        if ah.frame.minX < h.frame.minX && h.frame.minX < icon.frame.minX { return .ok }
        if icon.frame.minX < h.frame.minX || icon.frame.minX < ah.frame.minX {
            let rightmost = h.frame.minX >= ah.frame.minX ? controls.hiddenSeparator : controls.alwaysHiddenSeparator
            return .move(controls.icon, to: .rightOf(rightmost))
        }
        return .move(controls.hiddenSeparator, to: .rightOf(controls.alwaysHiddenSeparator))
    }

    public static func nextRepairStep(controls: BarControlIDs, items: [BarItem],
                                      displayBounds: CGRect) -> RepairStep {
        let raw = items.map { RawBarWindow(windowID: $0.windowID, frame: $0.frame, title: $0.windowTitle, isOnScreen: $0.isOnScreen) }
        return nextRepairStep(controls: controls, windows: raw, displayBounds: displayBounds)
    }

    /// Separators sitting right of `FlexBarIcon` that would push the icon off screen if expanded to push-out width.
    public static func unsafeSeparatorsToPushOut(controls: BarControlIDs, windows: [RawBarWindow],
                                                 displayBounds: CGRect) -> Set<CGWindowID> {
        let byID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let icon = byID[controls.icon], !isObscured(icon, displayBounds: displayBounds) else { return [] }
        var unsafe: Set<CGWindowID> = []
        for id in [controls.hiddenSeparator, controls.alwaysHiddenSeparator] {
            guard let sep = byID[id], !isObscured(sep, displayBounds: displayBounds) else { continue }
            if icon.frame.minX < sep.frame.minX { unsafe.insert(id) }
        }
        return unsafe
    }

    /// Diagnoses whether `FlexBarIcon` is off screen due to an inverted separator or crowded behind the notch.
    public static func diagnoseVisibility(controls: BarControlIDs, windows: [RawBarWindow],
                                          displayBounds: CGRect,
                                          notchRightX: CGFloat? = nil) -> VisibilityDiagnosis {
        let byID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        guard let icon = byID[controls.icon], !icon.isOnScreen else { return .ok }

        if icon.frame.maxX <= displayBounds.minX {
            var unsafe: Set<CGWindowID> = []
            for id in [controls.hiddenSeparator, controls.alwaysHiddenSeparator] {
                guard let sep = byID[id], !isObscured(sep, displayBounds: displayBounds) else { continue }
                if icon.frame.minX < sep.frame.minX { unsafe.insert(id) }
            }
            return .pushedOffScreenLeft(unsafeSeparators: unsafe)
        }

        // Distinguish an obscured icon on a live bar from full-screen / auto-hidden menu bars.
        guard icon.frame.minY >= displayBounds.minY - 2,
              icon.frame.minX < displayBounds.maxX,
              windows.contains(where: { $0.isOnScreen }) else { return .ok }

        let trailing = SystemFixedItems.trailingSlotIDs(in: windows, excluding: controls.all)
        let rightItems = windows
            .filter {
                !controls.all.contains($0.windowID)
                    && !trailing.contains($0.windowID)
                    && $0.frame.width > 0
                    && $0.frame.minX >= icon.frame.minX
            }
            .sorted { ($0.frame.minX, $0.windowID) < ($1.frame.minX, $1.windowID) }

        if rightItems.isEmpty {
            let inverted = Set([controls.hiddenSeparator, controls.alwaysHiddenSeparator].filter { id in
                guard let sep = byID[id], sep.isOnScreen else { return false }
                return sep.frame.minX > icon.frame.minX
            })
            return inverted.isEmpty ? .ok : .pushedOffScreenLeft(unsafeSeparators: inverted)
        }

        // On a notched display, status items to the right of the notch can only be obscured when crowded up against it.
        if let notchRightX {
            let notchSlack = max(icon.frame.width, 40)
            guard icon.frame.minX <= notchRightX + notchSlack else { return .ok }
        }

        let neededWidth = max(icon.frame.width, 1)
        var passWidth: CGFloat = 0
        var visibleWidth: CGFloat = 0
        var nextWidth: CGFloat?
        for (idx, item) in rightItems.enumerated() {
            passWidth += item.frame.width
            if item.isOnScreen {
                visibleWidth += item.frame.width
                if visibleWidth >= neededWidth {
                    if idx + 1 < rightItems.count { nextWidth = rightItems[idx + 1].frame.width }
                    break
                }
            }
        }
        // If no non-trailing item to the right is actually on screen, the menu bar is auto-hidden or transitioning.
        guard visibleWidth > 0 else { return .ok }
        return .obscuredBehindNotch(passWidth: passWidth, nextItemWidth: nextWidth)
    }

    public static func diagnoseVisibility(controls: BarControlIDs, items: [BarItem],
                                          displayBounds: CGRect,
                                          notchRightX: CGFloat? = nil) -> VisibilityDiagnosis {
        let raw = items.map { RawBarWindow(windowID: $0.windowID, frame: $0.frame, title: $0.windowTitle, isOnScreen: $0.isOnScreen) }
        return diagnoseVisibility(controls: controls, windows: raw, displayBounds: displayBounds, notchRightX: notchRightX)
    }

    /// Computes minimal rightward shift of `(icon, hidden, alwaysHidden)` to rescue an icon from behind the notch.
    public static func rescuePreferredPositions(currentIcon: Double, currentHidden: Double,
                                                currentAlwaysHidden: Double, passWidth: CGFloat,
                                                nextItemWidth: CGFloat?, attempt: Int)
        -> (icon: Double, hidden: Double, alwaysHidden: Double)? {
        let safeIcon = currentIcon.isFinite ? max(0, currentIcon) : 0
        let safeHidden = currentHidden.isFinite ? max(0, currentHidden) : safeIcon + 1
        let safeAH = currentAlwaysHidden.isFinite ? max(0, currentAlwaysHidden) : 10_000
        let base = min(safeIcon, safeHidden)
        guard base > 0 else { return nil }

        let newIcon: Double
        if attempt >= maxRescueAttempts - 1 {
            newIcon = 0
        } else {
            let margin = min(max(2.0, Double(nextItemWidth ?? 20) / 2.0), 10.0)
            let step = max(Double(passWidth), 24.0) + margin
            let scale = Double(1 << max(0, min(attempt, 4)))
            newIcon = max(0, (base - step * scale).rounded(.down))
        }
        let newHidden = newIcon + 1
        let newAH = safeAH > newHidden ? safeAH : max(newHidden + 1, 10_000)
        return (newIcon, newHidden, newAH)
    }

    public static func isObscured(_ window: RawBarWindow, displayBounds: CGRect) -> Bool {
        !window.isOnScreen && window.frame.minX >= displayBounds.minX
    }

    public static func isObscured(_ item: BarItem, displayBounds: CGRect) -> Bool {
        !item.isOnScreen && item.frame.minX >= displayBounds.minX
    }
}
