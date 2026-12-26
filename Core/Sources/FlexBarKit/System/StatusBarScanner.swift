import AppKit
import CoreGraphics
import Foundation
import Observation

@_silgen_name("CGSMainConnectionID")
private func flexBarScannerCGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace")
private func flexBarScannerCGSGetActiveSpace(_ connection: Int32) -> UInt64
@_silgen_name("CGSCopyManagedDisplaySpaces")
private func flexBarScannerCGSCopyManagedDisplaySpaces(_ connection: Int32) -> CFArray?
@_silgen_name("CGSCopySpacesForWindows")
private func flexBarScannerCGSCopySpacesForWindows(_ connection: Int32, _ mask: Int32, _ windowIDs: CFArray) -> CFArray?

/// Filters layer-25 status bar windows to the active Space(s) across connected displays so inactive full-screen or
/// background Space `Replicant` status windows created by macOS 26 ControlCenter never pollute scans.
enum ActiveSpaceFilter {
    /// `kCGSAllSpacesMask` (regular + fullscreen + system spaces).
    private static let allSpacesMask: Int32 = 0x7

    static func currentActiveSpaceIDs() -> Set<UInt64> {
        let conn = flexBarScannerCGSMainConnectionID()
        var active: Set<UInt64> = []
        if let displays = flexBarScannerCGSCopyManagedDisplaySpaces(conn) as? [[String: Any]] {
            for display in displays {
                if let current = display["Current Space"] as? [String: Any],
                   let id = (current["id64"] as? NSNumber)?.uint64Value,
                   id > 0 {
                    active.insert(id)
                }
            }
        }
        let focused = flexBarScannerCGSGetActiveSpace(conn)
        if focused > 0 {
            active.insert(focused)
        }
        return active
    }

    static func filterToActiveSpaces(_ windows: [RawBarWindow]) -> [RawBarWindow] {
        guard !windows.isEmpty else { return [] }
        let activeSpaces = currentActiveSpaceIDs()
        guard !activeSpaces.isEmpty else { return windows }

        let conn = flexBarScannerCGSMainConnectionID()
        let queried: [(window: RawBarWindow, spaces: [UInt64]?)] = windows.map { win in
            let ids = [NSNumber(value: win.windowID)] as CFArray
            guard let raw = flexBarScannerCGSCopySpacesForWindows(conn, allSpacesMask, ids) as? [NSNumber] else {
                return (win, nil)
            }
            return (win, raw.map(\.uint64Value))
        }

        // Fail open only if WindowServer fails to report spaces for every window (e.g. synthetic unit-test IDs).
        // On macOS 26.2, real active-Space status items (including pushed-out negative-X Hidden/AlwaysHidden items)
        // report `spaces = [activeSpaceID]`, whereas detached inactive full-screen Replicants report `spaces = []`.
        let spaceReportingOperational = queried.contains { entry in
            guard let spaces = entry.spaces else { return false }
            return !spaces.isEmpty
        }
        guard spaceReportingOperational else { return windows }

        return queried.compactMap { entry in
            guard let spaces = entry.spaces else { return entry.window }
            guard spaces.contains(where: { activeSpaces.contains($0) }) else {
                return nil
            }
            var verified = entry.window
            verified.isVerifiedOnActiveSpace = true
            return verified
        }
    }
}

/// Raw layer-25 status bar window entry parsed from `CGWindowListCopyWindowInfo`.
public struct RawBarWindow: Equatable, Hashable, Sendable {
    public var windowID: CGWindowID
    public var frame: CGRect
    public var title: String
    public var isOnScreen: Bool
    /// `true` when WindowServer (`CGSCopySpacesForWindows`) confirmed this window belongs to an active Space.
    public var isVerifiedOnActiveSpace: Bool

    public init(windowID: CGWindowID, frame: CGRect, title: String = "", isOnScreen: Bool = true,
                isVerifiedOnActiveSpace: Bool = false) {
        self.windowID = windowID
        self.frame = frame
        self.title = title
        self.isOnScreen = isOnScreen
        self.isVerifiedOnActiveSpace = isVerifiedOnActiveSpace
    }
}

/// Output of resolving multi-display status bar windows down to the active menu bar.
public struct DisplayScanResult: Equatable, Sendable {
    public var display: DisplayGeometry
    public var windows: [RawBarWindow]
    public var replicaIcons: [CGDirectDisplayID: CGRect]
    public var unresolvedCount: Int

    public init(display: DisplayGeometry, windows: [RawBarWindow],
                replicaIcons: [CGDirectDisplayID: CGRect] = [:], unresolvedCount: Int = 0) {
        self.display = display
        self.windows = windows
        self.replicaIcons = replicaIcons
        self.unresolvedCount = unresolvedCount
    }
}

/// Parses macOS 26 status bar windows (layer 25), resolves active-display real windows vs. secondary-display replicas,
/// locates FlexBar's own three controls, and filters stale zero-width windows of quit apps.
public enum WindowListParser {
    public static let statusWindowLayer = 25
    public static let controlTolerance: CGFloat = 2
    public static let replicaTolerance: CGFloat = 1
    public static let heightTolerance: CGFloat = 2
    public static let maxOffsetDrift: CGFloat = 256
    private static let zeroLengthReplicaWidth: CGFloat = 16

    public static func allStatusWindows() -> [RawBarWindow] {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] else { return [] }
        return ActiveSpaceFilter.filterToActiveSpaces(parse(list))
    }

    public static func windows(withIDs ids: Set<CGWindowID>) -> [RawBarWindow] {
        guard !ids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
              as? [[CFString: Any]] else { return [] }
        return parse(list).filter { ids.contains($0.windowID) }
    }

    public static func parse(_ entries: [[CFString: Any]]) -> [RawBarWindow] {
        entries.compactMap { entry in
            guard let layer = entry[kCGWindowLayer] as? Int, layer == statusWindowLayer,
                  let number = entry[kCGWindowNumber] as? UInt32,
                  let boundsDict = entry[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            let title = entry[kCGWindowName] as? String ?? ""
            let onScreen = (entry[kCGWindowIsOnscreen] as? Bool) ?? false
            return RawBarWindow(windowID: CGWindowID(number), frame: frame, title: title, isOnScreen: onScreen)
        }
    }

    /// Drops lingering 0-width off-screen windows left behind after third-party apps quit.
    public static func dropStaleQuitWindows(_ windows: [RawBarWindow], ownedIDs: Set<CGWindowID>) -> [RawBarWindow] {
        windows.filter { win in
            !(win.frame.width == 0 && !win.isOnScreen && !ownedIDs.contains(win.windowID))
        }
    }

    /// Locates FlexBar's three status item window IDs by frame (±2 pt, matching `minY`, closest `midX`) with title
    /// priority and distinct-ID enforcement so adjacent 1 pt `.zero` separators never collide.
    public static func locateControls(in items: [BarItem], frames: BarControlFrames) -> BarControlIDs? {
        let raw = items.map {
            RawBarWindow(windowID: $0.windowID, frame: $0.frame, title: $0.windowTitle, isOnScreen: $0.isOnScreen)
        }
        return locateControls(in: raw, frames: frames)
    }

    /// Locates FlexBar's three status item window IDs directly from raw status windows.
    public static func locateControls(in windows: [RawBarWindow], frames: BarControlFrames) -> BarControlIDs? {
        var used: Set<CGWindowID> = []
        guard let icon = findControl(in: windows, id: frames.iconID, frame: frames.icon,
                                     title: BarControlNames.icon, excluding: used) else {
            return nil
        }
        used.insert(icon)
        guard let hidden = findControl(in: windows, id: frames.hiddenID, frame: frames.hidden,
                                       title: BarControlNames.hiddenSeparator, excluding: used) else {
            return nil
        }
        used.insert(hidden)
        guard let ah = findControl(in: windows, id: frames.alwaysHiddenID, frame: frames.alwaysHidden,
                                   title: BarControlNames.alwaysHiddenSeparator, excluding: used) else {
            return nil
        }
        used.insert(ah)
        let overflow: CGWindowID? = (frames.overflow != nil || frames.overflowID != nil)
            ? findControl(in: windows, id: frames.overflowID, frame: frames.overflow,
                          title: BarControlNames.overflowSeparator, excluding: used)
            : nil
        return BarControlIDs(icon: icon, hiddenSeparator: hidden, alwaysHiddenSeparator: ah, overflowSeparator: overflow)
    }

    /// Locates whichever of FlexBar's control windows exist in `windows` (handles notice-only mode and partial setup).
    public static func locateKnownControlIDs(in windows: [RawBarWindow], frames: BarControlFrames) -> Set<CGWindowID> {
        var used: Set<CGWindowID> = []
        if let icon = findControl(in: windows, id: frames.iconID, frame: frames.icon,
                                  title: BarControlNames.icon, excluding: used) {
            used.insert(icon)
        }
        if let hidden = findControl(in: windows, id: frames.hiddenID, frame: frames.hidden,
                                    title: BarControlNames.hiddenSeparator, excluding: used) {
            used.insert(hidden)
        }
        if let ah = findControl(in: windows, id: frames.alwaysHiddenID, frame: frames.alwaysHidden,
                                title: BarControlNames.alwaysHiddenSeparator, excluding: used) {
            used.insert(ah)
        }
        if frames.overflow != nil || frames.overflowID != nil,
           let overflow = findControl(in: windows, id: frames.overflowID, frame: frames.overflow,
                                      title: BarControlNames.overflowSeparator, excluding: used) {
            used.insert(overflow)
        }
        return used
    }

    private static let allControlTitles: Set<String> = [
        BarControlNames.icon,
        BarControlNames.hiddenSeparator,
        BarControlNames.alwaysHiddenSeparator,
        BarControlNames.overflowSeparator,
    ]

    private static func findControl(in windows: [RawBarWindow], id expectedID: CGWindowID? = nil,
                                    frame: CGRect?, title: String,
                                    excluding used: Set<CGWindowID>) -> CGWindowID? {
        if let expectedID, expectedID > 0, !used.contains(expectedID),
           windows.contains(where: { $0.windowID == expectedID }) {
            return expectedID
        }
        let otherTitles = allControlTitles.subtracting([title])
        if let frame {
            let matches = windows.filter { win in
                !used.contains(win.windowID)
                    && !otherTitles.contains(win.title)
                    && abs(win.frame.minY - frame.minY) < 1
                    && abs(win.frame.midX - frame.midX) <= controlTolerance
                    && abs(win.frame.width - frame.width) <= controlTolerance
            }
            if let best = matches.min(by: { a, b in
                let aTitle = a.title == title ? 0 : 1
                let bTitle = b.title == title ? 0 : 1
                if aTitle != bTitle { return aTitle < bTitle }
                let aMidDist = abs(a.frame.midX - frame.midX)
                let bMidDist = abs(b.frame.midX - frame.midX)
                if aMidDist != bMidDist { return aMidDist < bMidDist }
                let aWidthDist = abs(a.frame.width - frame.width)
                let bWidthDist = abs(b.frame.width - frame.width)
                if aWidthDist != bWidthDist { return aWidthDist < bWidthDist }
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                return a.windowID > b.windowID
            }) {
                return best.windowID
            }
        }
        return windows.filter { !used.contains($0.windowID) && $0.title == title }
            .max(by: { ($0.isOnScreen ? 1 : 0, $0.windowID) < ($1.isOnScreen ? 1 : 0, $1.windowID) })?.windowID
    }

    // MARK: - Multi-display active menu bar resolution

    public static func resolveActiveDisplay(windows all: [RawBarWindow], displays: [DisplayGeometry],
                                            mainDisplayID: CGDirectDisplayID,
                                            controls: BarControlFrames?) -> DisplayScanResult? {
        guard !displays.isEmpty else { return nil }
        let located = locateRealIcon(in: all, displays: displays, id: controls?.iconID, frame: controls?.icon)
        let active = located?.display ?? displays.first { $0.id == mainDisplayID } ?? displays[0]
        let row = rowWindows(all, on: active)
        let iconWindow = located.flatMap { hit in row.first { $0.windowID == hit.window.windowID } }
        let peers = displays.filter { $0.id != active.id && sameRowAndHeight($0, active) }

        var replicaIcons: [CGDirectDisplayID: CGRect] = [:]
        var resolved = row
        var unresolved = 0

        if !peers.isEmpty {
            let hidden = matchControl(in: row, frame: controls?.hidden, title: BarControlNames.hiddenSeparator)
            let ah = matchControl(in: row, frame: controls?.alwaysHidden, title: BarControlNames.alwaysHiddenSeparator)
            var realSet: Set<CGWindowID> = []
            var replicaSet: Set<CGWindowID> = []

            for peer in peers {
                guard let segs = segmentOffsets(in: row, active: active, peer: peer,
                                                icon: iconWindow, hidden: hidden, alwaysHidden: ah) else { continue }
                if let repIcon = segs.replicaIcon { replicaIcons[peer.id] = repIcon.frame }
                let pairs = pairRealAndReplicas(in: row, segments: segs)
                realSet.formUnion(pairs.real)
                replicaSet.formUnion(pairs.replica)
            }
            realSet.subtract(replicaSet)
            let propagated = propagateAdjacency(in: row, real: realSet, replica: replicaSet)

            resolved = row.filter { win in
                if propagated.real.contains(win.windowID) { return true }
                if propagated.replica.contains(win.windowID) { return false }
                if win.frame.width >= 1 { unresolved += 1 }
                // Only on-screen windows inside a peer display can be peer menu bar items; pushed-out negative-X
                // windows from the active bar have `isOnScreen == false` even if a second monitor sits to the left.
                guard win.isOnScreen else { return true }
                let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
                return !peers.contains { $0.frame.contains(center) }
            }
        }

        if let iconWindow {
            for display in displays where display.id != active.id && replicaIcons[display.id] == nil {
                let peerRow = rowWindows(all, on: display).filter { $0.windowID != iconWindow.windowID }
                let expected = display.frame.maxX - active.frame.maxX
                if let rep = findReplicaIcon(of: iconWindow, in: peerRow, expectedOffset: expected, hidden: nil) {
                    replicaIcons[display.id] = rep.frame
                }
            }
        }

        let knownControls = controls.map { locateKnownControlIDs(in: resolved, frames: $0) } ?? []
        resolved = deduplicateOverlappingSlots(resolved, knownControls: knownControls)
        resolved = dropOffscreenReplicantsOnLiveBar(
            resolved, active: active, iconWindow: iconWindow, knownControls: knownControls
        )

        let sorted = resolved.sorted { ($0.frame.minX, $0.windowID) < ($1.frame.minX, $1.windowID) }
        return DisplayScanResult(display: active, windows: sorted, replicaIcons: replicaIcons, unresolvedCount: unresolved)
    }

    /// Defense-in-depth: on-screen menu bar status items on one active Space occupy disjoint horizontal slots.
    /// When an unverified `isOnScreen == false` window overlaps an `isOnScreen == true` window by at least 50% of the
    /// narrower width (e.g. an inactive-Space Replicant twin when WindowServer space lists are unavailable), keep the
    /// live on-screen window and drop the ghost. Never drop off-screen windows against other off-screen windows or
    /// drop windows verified by WindowServer on the active Space, since macOS clamps squeezed-out items together.
    private static func deduplicateOverlappingSlots(_ windows: [RawBarWindow],
                                                    knownControls: Set<CGWindowID>) -> [RawBarWindow] {
        guard windows.count > 1 else { return windows }
        var kept: [RawBarWindow] = []
        let zeroWidth = windows.filter { $0.frame.width <= 0 }
        let prioritized = windows
            .filter { $0.frame.width > 0 }
            .sorted { a, b in
                let aCtrl = knownControls.contains(a.windowID) ? 1 : 0
                let bCtrl = knownControls.contains(b.windowID) ? 1 : 0
                if aCtrl != bCtrl { return aCtrl > bCtrl }
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                let aTitled = !a.title.isEmpty ? 1 : 0
                let bTitled = !b.title.isEmpty ? 1 : 0
                if aTitled != bTitled { return aTitled > bTitled }
                // Persistent real status items have smaller windowIDs than Space-switch Replicants.
                return a.windowID < b.windowID
            }

        for candidate in prioritized {
            if knownControls.contains(candidate.windowID) || candidate.isVerifiedOnActiveSpace {
                kept.append(candidate)
                continue
            }
            let overlapsLiveKept = !candidate.isOnScreen && kept.contains { existing in
                guard existing.isOnScreen else { return false }
                let overlap = min(candidate.frame.maxX, existing.frame.maxX) - max(candidate.frame.minX, existing.frame.minX)
                let minWidth = min(candidate.frame.width, existing.frame.width)
                return minWidth > 0 && overlap >= minWidth * 0.5
            }
            if !overlapsLiveKept {
                kept.append(candidate)
            }
        }
        return kept + zeroWidth
    }

    /// Defense-in-depth fallback when WindowServer Space membership wasn't verified: when `FlexBarIcon` is visibly on
    /// screen, unverified `isOnScreen == false` windows sitting strictly in the Visible section (right of `FlexBarIcon`
    /// and right of the notch) are shifted inactive-Space ghosts and must be dropped. Windows to the left of
    /// `FlexBarIcon` (Hidden / Always Hidden) or verified on the active Space are never dropped, because macOS marks
    /// real items `isOnScreen = false` whenever they collide with the notch keep-out margin or app menus.
    private static func dropOffscreenReplicantsOnLiveBar(_ windows: [RawBarWindow],
                                                         active: DisplayGeometry,
                                                         iconWindow: RawBarWindow?,
                                                         knownControls: Set<CGWindowID>) -> [RawBarWindow] {
        guard windows.contains(where: \.isOnScreen) else { return windows }
        let liveRightFloor: CGFloat?
        if let iconWindow, iconWindow.isOnScreen {
            if let notchRightX = active.notchRightX {
                liveRightFloor = max(notchRightX, iconWindow.frame.maxX)
            } else {
                liveRightFloor = iconWindow.frame.maxX
            }
        } else {
            liveRightFloor = nil
        }
        guard let floor = liveRightFloor else { return windows }
        return windows.filter { win in
            if knownControls.contains(win.windowID)
                || win.isVerifiedOnActiveSpace
                || win.isOnScreen
                || win.frame.width <= 0 {
                return true
            }
            let inLiveVisibleZone = win.frame.minX >= floor - 1 && win.frame.maxX <= active.frame.maxX + 1
            return !inLiveVisibleZone
        }
    }

    private struct SegmentOffsets {
        var right: CGFloat
        var middle: CGFloat
        var left: CGFloat
        var hiddenMaxX: CGFloat?
        var alwaysHiddenMaxX: CGFloat?
        var replicaIcon: RawBarWindow?
        var fixedPairs: [(real: CGWindowID, replica: CGWindowID)] = []

        func offset(for win: RawBarWindow) -> CGFloat {
            if let hiddenMaxX, win.frame.minX >= hiddenMaxX - 0.5 { return right }
            if hiddenMaxX == nil { return right }
            if let alwaysHiddenMaxX, win.frame.minX >= alwaysHiddenMaxX - 0.5 { return middle }
            return alwaysHiddenMaxX == nil ? middle : left
        }
    }

    private static func rowWindows(_ windows: [RawBarWindow], on display: DisplayGeometry) -> [RawBarWindow] {
        windows.filter {
            abs($0.frame.minY - display.frame.minY) < 1
                && (display.menuBarHeight <= 0 || abs($0.frame.height - display.menuBarHeight) <= heightTolerance)
        }
    }

    private static func sameRowAndHeight(_ a: DisplayGeometry, _ b: DisplayGeometry) -> Bool {
        guard abs(a.frame.minY - b.frame.minY) < 1 else { return false }
        return a.menuBarHeight <= 0 || b.menuBarHeight <= 0 || abs(a.menuBarHeight - b.menuBarHeight) <= heightTolerance
    }

    private static func frameMatches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.midX - b.midX) <= controlTolerance
            && abs(a.width - b.width) <= controlTolerance
            && abs(a.minY - b.minY) < 1
    }

    private static func rank(_ win: RawBarWindow, title: String) -> (Int, Int, CGWindowID) {
        (win.title == title ? 1 : 0, win.isOnScreen ? 1 : 0, win.windowID)
    }

    private static func locateRealIcon(in all: [RawBarWindow], displays: [DisplayGeometry],
                                       id expectedID: CGWindowID? = nil,
                                       frame: CGRect?) -> (window: RawBarWindow, display: DisplayGeometry)? {
        if let expectedID, expectedID > 0,
           let exact = all.first(where: { $0.windowID == expectedID }),
           let display = displays.first(where: {
               abs(exact.frame.minY - $0.frame.minY) < 1
                   && exact.frame.midX >= $0.frame.minX && exact.frame.midX < $0.frame.maxX
           }) {
            return (exact, display)
        }
        let title = BarControlNames.icon
        var candidates = frame.map { target in all.filter { frameMatches($0.frame, target) } } ?? []
        if candidates.isEmpty { candidates = all.filter { $0.title == title } }
        let ranked = candidates.sorted { rank($0, title: title) > rank($1, title: title) }
        for win in ranked {
            if let display = displays.first(where: {
                abs(win.frame.minY - $0.frame.minY) < 1
                    && win.frame.midX >= $0.frame.minX && win.frame.midX < $0.frame.maxX
            }) {
                return (win, display)
            }
        }
        return nil
    }

    private static func matchControl(in row: [RawBarWindow], frame: CGRect?, title: String) -> RawBarWindow? {
        if let frame, let hit = row.filter({ frameMatches($0.frame, frame) })
            .max(by: { rank($0, title: title) < rank($1, title: title) }) {
            return hit
        }
        return row.filter { $0.title == title }.max(by: { rank($0, title: title) < rank($1, title: title) })
    }

    private static func segmentOffsets(in row: [RawBarWindow], active: DisplayGeometry, peer: DisplayGeometry,
                                       icon: RawBarWindow?, hidden: RawBarWindow?,
                                       alwaysHidden: RawBarWindow?) -> SegmentOffsets? {
        let expected = peer.frame.maxX - active.frame.maxX
        var segs: SegmentOffsets
        if let icon, let rep = findReplicaIcon(of: icon, in: row, expectedOffset: expected, hidden: hidden) {
            let delta = rep.frame.minX - icon.frame.minX
            segs = SegmentOffsets(right: delta, middle: delta, left: delta, replicaIcon: rep,
                                  fixedPairs: [(icon.windowID, rep.windowID)])
        } else if let mode = modalOffset(in: row, expected: expected) {
            segs = SegmentOffsets(right: mode, middle: mode, left: mode)
        } else {
            return nil
        }

        let used1 = Set(segs.fixedPairs.flatMap { [$0.real, $0.replica] })
        if let hidden {
            segs.hiddenMaxX = hidden.frame.maxX
            if let rep = findSeparatorReplica(of: hidden, offset: segs.right, in: row, excluding: used1) {
                segs.middle = rep.frame.minX - hidden.frame.minX
                segs.fixedPairs.append((hidden.windowID, rep.windowID))
            }
            segs.left = segs.middle
        }

        if let alwaysHidden, hidden != nil {
            segs.alwaysHiddenMaxX = alwaysHidden.frame.maxX
            let used2 = Set(segs.fixedPairs.flatMap { [$0.real, $0.replica] })
            if let rep = findSeparatorReplica(of: alwaysHidden, offset: segs.middle, in: row, excluding: used2) {
                segs.left = rep.frame.minX - alwaysHidden.frame.minX
                segs.fixedPairs.append((alwaysHidden.windowID, rep.windowID))
            }
        }
        return segs
    }

    private static func findReplicaIcon(of icon: RawBarWindow, in row: [RawBarWindow],
                                        expectedOffset: CGFloat, hidden: RawBarWindow?) -> RawBarWindow? {
        let hiddenAbuts = hidden.map { abs($0.frame.maxX - icon.frame.minX) <= replicaTolerance } ?? false
        let candidates = row.filter {
            $0.windowID != icon.windowID
                && abs($0.frame.width - icon.frame.width) <= replicaTolerance
                && abs(($0.frame.minX - icon.frame.minX) - expectedOffset) <= maxOffsetDrift
        }
        func hasLeftNeighbour(_ win: RawBarWindow) -> Bool {
            row.contains { $0.windowID != win.windowID && abs($0.frame.maxX - win.frame.minX) <= replicaTolerance }
        }
        return candidates.min { a, b in
            let penA = (hiddenAbuts && !hasLeftNeighbour(a)) ? 1 : 0
            let penB = (hiddenAbuts && !hasLeftNeighbour(b)) ? 1 : 0
            if penA != penB { return penA < penB }
            return abs((a.frame.minX - icon.frame.minX) - expectedOffset)
                < abs((b.frame.minX - icon.frame.minX) - expectedOffset)
        }
    }

    private static func findSeparatorReplica(of sep: RawBarWindow, offset: CGFloat, in row: [RawBarWindow],
                                             excluding used: Set<CGWindowID>) -> RawBarWindow? {
        let candidates = row.filter {
            $0.windowID != sep.windowID && !used.contains($0.windowID)
                && abs($0.frame.maxX - (sep.frame.maxX + offset)) <= replicaTolerance
        }
        if let exact = candidates.first(where: { abs($0.frame.width - sep.frame.width) <= replicaTolerance }) {
            return exact
        }
        if let zero = candidates.first(where: { abs($0.frame.width - zeroLengthReplicaWidth) <= replicaTolerance }) {
            return zero
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func modalOffset(in row: [RawBarWindow], expected: CGFloat) -> CGFloat? {
        var deltas: [CGFloat] = []
        for a in row where a.frame.width >= 1 {
            for b in row where b.windowID != a.windowID && abs(b.frame.width - a.frame.width) <= replicaTolerance {
                let d = b.frame.minX - a.frame.minX
                if abs(d - expected) <= maxOffsetDrift { deltas.append(d) }
            }
        }
        var best: (delta: CGFloat, count: Int)?
        for d in Set(deltas) {
            let count = deltas.filter { abs($0 - d) <= replicaTolerance }.count
            guard count >= 2 else { continue }
            if let current = best {
                if count > current.count || (count == current.count && abs(d - expected) < abs(current.delta - expected)) {
                    best = (d, count)
                }
            } else {
                best = (d, count)
            }
        }
        return best?.delta
    }

    private static func pairRealAndReplicas(in row: [RawBarWindow], segments: SegmentOffsets)
        -> (real: Set<CGWindowID>, replica: Set<CGWindowID>) {
        var real: Set<CGWindowID> = []
        var replica: Set<CGWindowID> = []
        var fixed: Set<CGWindowID> = []
        for pair in segments.fixedPairs {
            real.insert(pair.real)
            replica.insert(pair.replica)
            fixed.insert(pair.real)
            fixed.insert(pair.replica)
        }

        let remaining = row.filter { $0.frame.width >= 1 && !fixed.contains($0.windowID) }
        var successor: [CGWindowID: CGWindowID] = [:]
        var hasPredecessor: Set<CGWindowID> = []
        for win in remaining {
            let targetX = win.frame.minX + segments.offset(for: win)
            if let match = remaining.first(where: {
                $0.windowID != win.windowID
                    && abs($0.frame.minX - targetX) <= replicaTolerance
                    && abs($0.frame.width - win.frame.width) <= replicaTolerance
            }) {
                successor[win.windowID] = match.windowID
                hasPredecessor.insert(match.windowID)
            }
        }

        var visited: Set<CGWindowID> = []
        let chainHeads = remaining.filter { !hasPredecessor.contains($0.windowID) && successor[$0.windowID] != nil }
        for head in chainHeads {
            var current: CGWindowID? = head.windowID
            var isReal = true
            while let id = current, visited.insert(id).inserted {
                if isReal { real.insert(id) } else { replica.insert(id) }
                current = successor[id]
                isReal.toggle()
            }
        }
        return (real, replica)
    }

    private static func propagateAdjacency(in row: [RawBarWindow], real: Set<CGWindowID>,
                                           replica: Set<CGWindowID>)
        -> (real: Set<CGWindowID>, replica: Set<CGWindowID>) {
        var realSet = real
        var replicaSet = replica
        let nonZero = row.filter { $0.frame.width >= 1 }
        var changed = true
        while changed {
            changed = false
            for win in nonZero where !realSet.contains(win.windowID) && !replicaSet.contains(win.windowID) {
                let neighbours = nonZero.filter {
                    $0.windowID != win.windowID
                        && (abs($0.frame.maxX - win.frame.minX) <= replicaTolerance
                            || abs(win.frame.maxX - $0.frame.minX) <= replicaTolerance)
                }
                let touchesReal = neighbours.contains { realSet.contains($0.windowID) }
                let touchesReplica = neighbours.contains { replicaSet.contains($0.windowID) }
                if touchesReal && !touchesReplica {
                    realSet.insert(win.windowID)
                    changed = true
                } else if touchesReplica && !touchesReal {
                    replicaSet.insert(win.windowID)
                    changed = true
                }
            }
        }
        return (realSet, replicaSet)
    }
}

/// Scans the active macOS 26 menu bar, caching AX ownership across scans and coalescing concurrent refreshes.
@MainActor
@Observable
public final class StatusBarScanner {
    public private(set) var items: [BarItem] = []
    public private(set) var activeDisplay: DisplayGeometry?
    public private(set) var replicaIconFrames: [CGDirectDisplayID: CGRect] = [:]
    public private(set) var lastScanError: String?

    @ObservationIgnored public var controlFrames: () -> BarControlFrames? = { nil }
    @ObservationIgnored public var ownWindowIDs: () -> Set<CGWindowID> = { [] }
    @ObservationIgnored public var onScanCompleted: ((Bool) -> Void)?

    @ObservationIgnored private var ownershipCache: [CGWindowID: AXExtraItem] = [:]
    @ObservationIgnored private var lastUnresolvedAttempt: [CGWindowID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var pendingScan = false
    @ObservationIgnored private var pendingForceOwnership = false
    @ObservationIgnored private var activeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var nextPassWaiters: [CheckedContinuation<Void, Never>] = []

    private static let unresolvedRetryInterval: Duration = .seconds(5)
    private static let maxUnresolvedRetries = 3

    public init() {}

    /// Runs a full scan (coalescing concurrent callers into a single serialized loop) and resumes every caller only
    /// after the scan pass covering its request (including any `forceOwnershipRead`) has completed.
    public func refresh(forceOwnershipRead: Bool = false) async {
        if isScanning {
            pendingScan = true
            if forceOwnershipRead { pendingForceOwnership = true }
            await withCheckedContinuation { nextPassWaiters.append($0) }
            return
        }

        isScanning = true
        var force = forceOwnershipRead
        while true {
            let changed = await performSingleScan(forceOwnershipRead: force)

            let finishedWaiters = activeWaiters
            activeWaiters.removeAll()
            for cont in finishedWaiters { cont.resume() }

            if changed {
                onScanCompleted?(true)
            }

            if pendingScan {
                pendingScan = false
                force = pendingForceOwnership
                pendingForceOwnership = false
                activeWaiters = nextPassWaiters
                nextPassWaiters.removeAll()
                continue
            }

            isScanning = false
            return
        }
    }

    /// Synchronous, non-blocking read of current window frames using cached AX ownership (ideal for quit-time flush).
    public func quickSnapshot() -> (items: [BarItem], display: DisplayGeometry?) {
        let displays = Coordinates.currentDisplays()
        let raw = WindowListParser.allStatusWindows()
        let frames = controlFrames()
        guard let resolved = WindowListParser.resolveActiveDisplay(
            windows: raw, displays: displays, mainDisplayID: CGMainDisplayID(), controls: frames
        ) else {
            return ([], nil)
        }
        let own = resolveOwnWindowIDs(in: resolved.windows, frames: frames)
        let assembled = assembleItems(from: resolved.windows, own: own)
        return (assembled, resolved.display)
    }

    public func clearOwnershipCache() {
        ownershipCache.removeAll()
        lastUnresolvedAttempt.removeAll()
        retryCount = 0
    }

    private func resolveOwnWindowIDs(in windows: [RawBarWindow], frames: BarControlFrames?) -> Set<CGWindowID> {
        var ids = ownWindowIDs()
        if let frames {
            ids.formUnion(WindowListParser.locateKnownControlIDs(in: windows, frames: frames))
        }
        for win in windows where BarControlNames.isOwnWindowTitle(win.title) {
            ids.insert(win.windowID)
        }
        return ids
    }

    private func performSingleScan(forceOwnershipRead: Bool) async -> Bool {
        let displays = Coordinates.currentDisplays()
        let beforeAll = WindowListParser.allStatusWindows()
        let beforeFrames = controlFrames()
        guard let beforeRes = WindowListParser.resolveActiveDisplay(
            windows: beforeAll, displays: displays, mainDisplayID: CGMainDisplayID(), controls: beforeFrames
        ) else {
            lastScanError = "No active display found"
            return false
        }

        pruneExitedProcesses()
        var own = resolveOwnWindowIDs(in: beforeRes.windows, frames: beforeFrames)
        let now = ContinuousClock.now
        let needsAX = forceOwnershipRead || shouldReadAX(for: beforeRes.windows, own: own, now: now)

        var activeRes = beforeRes
        if needsAX && AXIsProcessTrusted() {
            let axAll = await AccessibilityReader.readAllInBackground()
            let afterAll = WindowListParser.allStatusWindows()
            let afterFrames = controlFrames()
            if let afterRes = WindowListParser.resolveActiveDisplay(
                windows: afterAll, displays: displays, mainDisplayID: CGMainDisplayID(), controls: afterFrames
            ) {
                activeRes = afterRes
                own = resolveOwnWindowIDs(in: afterRes.windows, frames: afterFrames)
                let rowAX = AccessibilityReader.filterToMenuBarRow(axAll, display: afterRes.display)
                let matched = AccessibilityReader.match(
                    before: beforeRes.windows, after: afterRes.windows, axItems: rowAX, excluding: own
                )
                for (id, info) in matched {
                    ownershipCache[id] = info
                    lastUnresolvedAttempt.removeValue(forKey: id)
                }
                let liveIDs = Set(afterRes.windows.map(\.windowID))
                for id in liveIDs where !own.contains(id) && ownershipCache[id] == nil {
                    lastUnresolvedAttempt[id] = now
                }
            }
        }

        let cleaned = WindowListParser.dropStaleQuitWindows(activeRes.windows, ownedIDs: Set(ownershipCache.keys).union(own))
        let newItems = assembleItems(from: cleaned, own: own)

        activeDisplay = activeRes.display
        replicaIconFrames = activeRes.replicaIcons
        lastScanError = newItems.isEmpty ? "No menu bar windows reported" : nil
        let itemsChanged = (newItems != items)
        if itemsChanged {
            items = newItems
        }

        let unresolvedCount = newItems.filter { $0.bundleID == nil && !own.contains($0.windowID) && $0.frame.width > 0 }.count
        if unresolvedCount == 0 {
            retryCount = 0
        } else if retryCount < Self.maxUnresolvedRetries && AXIsProcessTrusted() {
            retryCount += 1
            let delay: Duration = retryCount == 1 ? .milliseconds(800) : .seconds(5)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                await self?.refresh()
            }
        }
        return itemsChanged
    }

    private func shouldReadAX(for windows: [RawBarWindow], own: Set<CGWindowID>, now: ContinuousClock.Instant) -> Bool {
        for win in windows where win.frame.width > 0 && !own.contains(win.windowID) {
            if ownershipCache[win.windowID] != nil { continue }
            if let last = lastUnresolvedAttempt[win.windowID], now - last < Self.unresolvedRetryInterval {
                continue
            }
            return true
        }
        return false
    }

    private func pruneExitedProcesses() {
        let runningPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        ownershipCache = ownershipCache.filter { runningPIDs.contains($0.value.pid) }
    }

    private func assembleItems(from windows: [RawBarWindow], own: Set<CGWindowID>) -> [BarItem] {
        let selfBundle = Bundle.main.bundleIdentifier ?? "com.aououou.FlexBar"
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let trailing = SystemFixedItems.trailingSlotIDs(in: windows, excluding: own)

        return windows.map { win in
            if own.contains(win.windowID) {
                return BarItem(windowID: win.windowID, frame: win.frame, windowTitle: win.title,
                               isOnScreen: win.isOnScreen, bundleID: selfBundle, pid: selfPID, isMovable: false)
            }
            let ax = ownershipCache[win.windowID]
            let isFixed = SystemFixedItems.isFixed(
                bundleID: ax?.bundleID,
                axIdentifier: ax?.identifier,
                windowTitle: win.title,
                inTrailingSlots: trailing.contains(win.windowID)
            )
            return BarItem(
                windowID: win.windowID,
                frame: win.frame,
                windowTitle: win.title,
                isOnScreen: win.isOnScreen,
                bundleID: ax?.bundleID,
                pid: ax?.pid,
                axDescription: ax?.description,
                axTitle: ax?.title,
                axIdentifier: ax?.identifier,
                identityKey: ax?.identityKey,
                numberedIdentityKey: ax?.numberedIdentityKey,
                isMovable: !isFixed
            )
        }
    }
}
