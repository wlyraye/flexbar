import AppKit
import CoreGraphics

/// Menu bar geometry for a single display in CG global coordinates (top-left origin).
public struct DisplayGeometry: Hashable, Sendable {
    public var id: CGDirectDisplayID
    public var frame: CGRect
    /// Menu bar thickness in points (`0` when auto-hidden and height cannot be determined).
    public var menuBarHeight: CGFloat
    /// Right edge (in CG global X) of a hardware notch on notched displays, or `nil` when there is no notch.
    public var notchRightX: CGFloat?

    public init(id: CGDirectDisplayID, frame: CGRect, menuBarHeight: CGFloat, notchRightX: CGFloat? = nil) {
        self.id = id
        self.frame = frame
        self.menuBarHeight = menuBarHeight
        self.notchRightX = notchRightX
    }
}

/// Display signature used to filter out non-menu-bar screen notifications (such as Dock resizing).
public struct DisplaySignature: Equatable, Sendable {
    public struct Entry: Equatable, Hashable, Sendable {
        public var id: CGDirectDisplayID
        public var frame: CGRect
        public var menuBarHeight: CGFloat
        public var scale: CGFloat

        public init(id: CGDirectDisplayID, frame: CGRect, menuBarHeight: CGFloat, scale: CGFloat) {
            self.id = id
            self.frame = frame
            self.menuBarHeight = menuBarHeight
            self.scale = scale
        }
    }

    public let entries: [Entry]

    public init(_ entries: [Entry]) {
        self.entries = entries.sorted { $0.id < $1.id }
    }

    @MainActor
    public static func current() -> DisplaySignature {
        let screens = NSScreen.screens
        let primaryMaxY = Coordinates.primaryScreenMaxY(screens: screens)
        let entries = screens.compactMap { screen -> Entry? in
            guard let id = screen.displayID else { return nil }
            let cgFrame = Coordinates.cgRect(fromAppKit: screen.frame, primaryScreenMaxY: primaryMaxY)
            let barHeight = Coordinates.menuBarHeight(
                screenMaxY: screen.frame.maxY,
                visibleMaxY: screen.visibleFrame.maxY,
                fallback: NSStatusBar.system.thickness
            )
            return Entry(id: id, frame: cgFrame, menuBarHeight: barHeight, scale: screen.backingScaleFactor)
        }
        return DisplaySignature(entries)
    }
}

/// Conversions between AppKit (bottom-left origin) and CoreGraphics (top-left origin) global coordinates.
public enum Coordinates {
    @MainActor
    public static func primaryScreenMaxY(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        screens.first { $0.frame.origin == .zero }?.frame.maxY ?? screens.first?.frame.maxY ?? 0
    }

    public static func cgRect(fromAppKit rect: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x, y: primaryScreenMaxY - rect.maxY, width: rect.width, height: rect.height)
    }

    @MainActor
    public static func cgRect(fromAppKit rect: CGRect) -> CGRect {
        cgRect(fromAppKit: rect, primaryScreenMaxY: primaryScreenMaxY())
    }

    public static func appKitRect(fromCG rect: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x, y: primaryScreenMaxY - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func cgPoint(fromAppKit point: CGPoint, primaryScreenMaxY: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenMaxY - point.y)
    }

    @MainActor
    public static func cgPoint(fromAppKit point: CGPoint) -> CGPoint {
        cgPoint(fromAppKit: point, primaryScreenMaxY: primaryScreenMaxY())
    }

    /// Computes menu bar height from AppKit frame vs visibleFrame, falling back when auto-hide collapses the inset.
    public static func menuBarHeight(screenMaxY: CGFloat, visibleMaxY: CGFloat, fallback: CGFloat) -> CGFloat {
        let inset = max(0, screenMaxY - visibleMaxY)
        return inset > 0 ? inset : max(0, fallback)
    }

    /// Returns the right X edge of a display's hardware notch when both auxiliary top areas are present and separated.
    public static func notchRightX(auxiliaryTopLeft: CGRect?, auxiliaryTopRight: CGRect?) -> CGFloat? {
        guard let left = auxiliaryTopLeft, let right = auxiliaryTopRight,
              left.width > 0, right.width > 0, right.minX > left.maxX else {
            return nil
        }
        return right.minX
    }

    /// Computes the minimum separator length guaranteed to push every left-hand item off screen (`x < minX`) across
    /// all connected screen widths, avoiding oversized `10_000 pt` `IOSurface` replicant allocations on macOS 26.
    public static func pushOutLength(screenWidths: [CGFloat]) -> CGFloat {
        let widest = screenWidths.filter { $0.isFinite && $0 > 0 }.max() ?? 1512
        return min(max(1200, ceil(widest) + 64), 10_000)
    }

    @MainActor
    public static func currentPushOutLength(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        pushOutLength(screenWidths: screens.map(\.frame.width))
    }

    @MainActor
    public static func currentDisplays() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        let primaryMaxY = primaryScreenMaxY(screens: screens)
        return screens.compactMap { screen in
            guard let id = screen.displayID else { return nil }
            let cgFrame = cgRect(fromAppKit: screen.frame, primaryScreenMaxY: primaryMaxY)
            // Keep 0 when auto-hidden so DisplayResolver skips strict height filtering.
            let barHeight = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
            let notchRight = notchRightX(
                auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
                auxiliaryTopRight: screen.auxiliaryTopRightArea
            )
            return DisplayGeometry(id: id, frame: cgFrame, menuBarHeight: barHeight, notchRightX: notchRight)
        }
    }
}

public extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
            CGDirectDisplayID($0.uint32Value)
        }
    }
}

/// Keeps a window's top-left corner where the user last had it across closes, reopens, and relaunches
/// (the Settings window, whose height follows the selected tab). AppKit coordinates (bottom-left origin).
public enum WindowTopLeft {
    /// Returns the frame for a window of `size` whose top-left corner goes to `topLeft`, kept within the visible frame
    /// of the screen that contains `topLeft`. Returns `nil` when no screen contains it so the caller can center instead.
    public static func frame(size: CGSize, topLeft: CGPoint, visibleFrames: [CGRect]) -> CGRect? {
        guard let screen = visibleFrames.first(where: { contains($0, topLeft) }) else { return nil }
        var origin = CGPoint(x: topLeft.x, y: topLeft.y - size.height)
        origin.x = min(max(origin.x, screen.minX), max(screen.minX, screen.maxX - size.width))
        origin.y = max(min(origin.y, screen.maxY - size.height), screen.minY)
        return CGRect(origin: origin, size: size)
    }

    /// A top-left corner on a screen's top or left edge counts as on it.
    private static func contains(_ rect: CGRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x < rect.maxX && point.y > rect.minY && point.y <= rect.maxY
    }

    /// Stored as `"x,y"`.
    public static func encode(_ point: CGPoint) -> String {
        "\(Double(point.x)),\(Double(point.y))"
    }

    public static func decode(_ string: String?) -> CGPoint? {
        guard let parts = string?.split(separator: ","), parts.count == 2,
              let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }
}
