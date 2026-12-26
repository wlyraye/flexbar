import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Identifying Accessibility attributes read from a single menu bar extra.
public struct AXItemAttributes: Equatable, Sendable {
    public var identifier: String?
    public var description: String?
    public var help: String?

    public init(identifier: String? = nil, description: String? = nil, help: String? = nil) {
        self.identifier = identifier
        self.description = description
        self.help = help
    }
}

/// Snapshot of a running app's menu bar extra retrieved through Accessibility.
public struct AXExtraItem: Equatable, Sendable {
    public var bundleID: String
    public var pid: pid_t
    public var frame: CGRect
    public var description: String?
    public var title: String?
    public var identifier: String?
    public var identityKey: String
    public var numberedIdentityKey: String?

    public init(bundleID: String, pid: pid_t, frame: CGRect, description: String? = nil, title: String? = nil,
                identifier: String? = nil, identityKey: String, numberedIdentityKey: String? = nil) {
        self.bundleID = bundleID
        self.pid = pid
        self.frame = frame
        self.description = description
        self.title = title
        self.identifier = identifier
        self.identityKey = identityKey
        self.numberedIdentityKey = numberedIdentityKey
    }
}

/// Recognizes macOS trailing system items (Clock and Control Center) that cannot be moved or hidden.
public enum SystemFixedItems {
    public static let controlCenterBundleID = "com.apple.controlcenter"
    public static let clockIdentifier = "com.apple.menuextra.clock"
    public static let controlCenterIdentifier = "com.apple.menuextra.controlcenter"
    private static let fixedIdentifiers: Set<String> = [clockIdentifier, controlCenterIdentifier]

    public static func isFixed(bundleID: String?, axIdentifier: String?, windowTitle: String,
                               inTrailingSlots: Bool) -> Bool {
        guard bundleID == controlCenterBundleID || bundleID == nil else { return false }
        if let axIdentifier, !axIdentifier.isEmpty {
            return fixedIdentifiers.contains(axIdentifier)
        }
        if !windowTitle.isEmpty {
            return windowTitle == "Clock" || windowTitle.hasPrefix("BentoBox")
        }
        return inTrailingSlots
    }

    /// The two rightmost on-screen non-FlexBar windows, used as a conservative fallback when ownership is unresolved.
    public static func trailingSlotIDs(in windows: [RawBarWindow], excluding excluded: Set<CGWindowID> = [])
        -> Set<CGWindowID> {
        let eligible = windows.filter { $0.isOnScreen && $0.frame.width > 0 && !excluded.contains($0.windowID) }
        return Set(eligible.sorted { $0.frame.maxX > $1.frame.maxX }.prefix(2).map(\.windowID))
    }
}

/// Builds stable cross-launch identity keys from an app's Accessibility extras, normalizing live numbers (e.g. speeds,
/// temperatures, battery percentages) to `<n>` so dynamic readouts keep a single identity.
public enum IdentityKeyBuilder {
    public static let numberPlaceholder = "<n>"
    private static let signs: Set<Character> = ["-", "+", "\u{2212}"]
    private static let separators: Set<Character> = [".", ",", ":", "'", "\u{2019}", "\u{00A0}", "\u{202F}", "\u{2009}"]

    public static func keys(for children: [AXItemAttributes]) -> [String] {
        buildKeys(for: children, normalizeNumbers: true)
    }

    public static func numberedKeys(for children: [AXItemAttributes]) -> [String] {
        buildKeys(for: children, normalizeNumbers: false)
    }

    private static func buildKeys(for children: [AXItemAttributes], normalizeNumbers: Bool) -> [String] {
        let identifiers = children.map { clean($0.identifier) }
        let idCounts = Dictionary(identifiers.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)

        func encodedText(_ raw: String?) -> String? {
            guard let value = clean(raw) else { return nil }
            let processed = normalizeNumbers ? normalizingNumbers(value) : value
            return escape(processed)
        }

        let bases: [String?] = children.indices.map { i in
            if let id = identifiers[i], idCounts[id] == 1 { return nil }
            if let desc = encodedText(children[i].description) { return "desc:" + desc }
            if let help = encodedText(children[i].help) { return "help:" + help }
            return nil
        }
        let baseCounts = Dictionary(bases.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        var occurrences: [String: Int] = [:]

        return children.indices.map { i in
            if let id = identifiers[i], idCounts[id] == 1 { return "id:" + id }
            guard let base = bases[i] else { return "idx:\(i)" }
            guard baseCounts[base, default: 0] > 1 else { return base }
            let index = occurrences[base, default: 0]
            occurrences[base] = index + 1
            return "\(base)#\(index)"
        }
    }

    public static func normalizingNumbers(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0

        func isDecimalDigit(_ pos: Int) -> Bool {
            guard pos < chars.count, chars[pos].unicodeScalars.count == 1,
                  let scalar = chars[pos].unicodeScalars.first else { return false }
            return scalar.properties.numericType == .decimal
        }

        while i < chars.count {
            var digitStart = i
            if signs.contains(chars[i]), isDecimalDigit(i + 1),
               i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber) {
                digitStart = i + 1
            }
            guard isDecimalDigit(digitStart) else {
                out.append(chars[i])
                i += 1
                continue
            }
            i = digitStart
            while isDecimalDigit(i) { i += 1 }
            while i < chars.count, separators.contains(chars[i]), isDecimalDigit(i + 1) {
                i += 1
                while isDecimalDigit(i) { i += 1 }
            }
            out += numberPlaceholder
        }
        return out
    }

    public static func numberNormalizedEncoding(of key: String) -> String? {
        guard key.hasPrefix("desc:") || key.hasPrefix("help:") else { return nil }
        var suffixStart = key.endIndex
        var escaping = false
        for idx in key.indices {
            if escaping {
                escaping = false
            } else if key[idx] == "\\" {
                escaping = true
            } else if key[idx] == "#" {
                suffixStart = idx
            }
        }
        let normalized = normalizingNumbers(String(key[..<suffixStart])) + key[suffixStart...]
        return normalized == key ? nil : normalized
    }

    public static func unescapedEncoding(of key: String) -> String? {
        guard key.hasPrefix("desc:") || key.hasPrefix("help:"), key.contains("\\") else { return nil }
        var out = ""
        var escaping = false
        for ch in key {
            if escaping {
                out.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        return out == key ? nil : out
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "#", with: "\\#")
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Reads menu bar extras of running apps on a background thread and matches them to scanned CGWindowIDs.
public enum AccessibilityReader {
    public struct TargetApp: Hashable, Sendable {
        public let pid: pid_t
        public let bundleID: String

        public init(pid: pid_t, bundleID: String) {
            self.pid = pid
            self.bundleID = bundleID
        }
    }

    /// Per-element AX timeout prevents a hung app from stalling ownership resolution.
    public static let messagingTimeout: Float = 0.25
    /// Horizontal center tolerance when matching AX frames to CGWindowList frames.
    public static let matchTolerance: CGFloat = 6
    /// Maximum drift between pre- and post-AX snapshots for a window to count as stationary.
    public static let consensusDriftTolerance: CGFloat = 2

    @MainActor
    public static func runningApps() -> [TargetApp] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfBundle = Bundle.main.bundleIdentifier ?? BarControlNames.appBundleID
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.processIdentifier != selfPID,
                  let bundleID = app.bundleIdentifier,
                  bundleID != selfBundle,
                  bundleID != BarControlNames.appBundleID else { return nil }
            return TargetApp(pid: app.processIdentifier, bundleID: bundleID)
        }
    }

    @MainActor
    public static func readAllInBackground() async -> [AXExtraItem] {
        guard AXIsProcessTrusted() else { return [] }
        let apps = runningApps()
        return await Task.detached(priority: .userInitiated) {
            readAll(apps)
        }.value
    }

    public static func readAll(_ apps: [TargetApp]) -> [AXExtraItem] {
        guard AXIsProcessTrusted() else { return [] }
        var items: [AXExtraItem] = []

        for app in apps {
            let appElement = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
            guard let extrasBar: AXUIElement = copyAttribute(appElement, kAXExtrasMenuBarAttribute) else { continue }
            AXUIElementSetMessagingTimeout(extrasBar, messagingTimeout)
            guard let children: [AXUIElement] = copyAttribute(extrasBar, kAXChildrenAttribute) else { continue }

            let raw = children.map { child -> (frame: CGRect?, desc: String?, title: String?, attrs: AXItemAttributes) in
                AXUIElementSetMessagingTimeout(child, messagingTimeout)
                let desc: String? = copyAttribute(child, kAXDescriptionAttribute)
                let title: String? = copyAttribute(child, kAXTitleAttribute)
                let attrs = AXItemAttributes(
                    identifier: copyAttribute(child, kAXIdentifierAttribute),
                    description: desc,
                    help: copyAttribute(child, kAXHelpAttribute)
                )
                return (frame(of: child), desc, title, attrs)
            }

            let keys = IdentityKeyBuilder.keys(for: raw.map(\.attrs))
            let numbered = IdentityKeyBuilder.numberedKeys(for: raw.map(\.attrs))
            for idx in raw.indices {
                guard let rect = raw[idx].frame else { continue }
                let desc = (raw[idx].desc?.isEmpty ?? true) ? raw[idx].title : raw[idx].desc
                let key = keys[idx]
                let numKey = numbered[idx] == key ? nil : numbered[idx]
                items.append(AXExtraItem(
                    bundleID: app.bundleID,
                    pid: app.pid,
                    frame: rect,
                    description: desc,
                    title: raw[idx].title,
                    identifier: raw[idx].attrs.identifier,
                    identityKey: key,
                    numberedIdentityKey: numKey
                ))
            }
        }
        return items
    }

    /// Keeps AX extras whose vertical center lies in the active display's menu bar row (including pushed-out negative X).
    public static func filterToMenuBarRow(_ items: [AXExtraItem], display: DisplayGeometry) -> [AXExtraItem] {
        let top = display.frame.minY
        let bottom = top + (display.menuBarHeight > 0 ? display.menuBarHeight : 44)
        return items.filter { item in
            let midY = item.frame.midY
            return midY >= top - 2 && midY <= bottom + 2
        }
    }

    /// Matches stationary windows (consistent between pre- and post-AX snapshots) to AX extras via 1D order-preserving
    /// DP that maximizes match cardinality first and minimizes total midX distance second.
    public static func match(before: [RawBarWindow], after: [RawBarWindow], axItems: [AXExtraItem],
                             excluding excluded: Set<CGWindowID> = []) -> [CGWindowID: AXExtraItem] {
        let afterByID = Dictionary(after.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        let stationary = before
            .filter { pre in
                guard !excluded.contains(pre.windowID), pre.frame.width > 0,
                      let post = afterByID[pre.windowID], post.frame.width > 0 else { return false }
                return abs(pre.frame.midX - post.frame.midX) <= consensusDriftTolerance
                    && abs(pre.frame.width - post.frame.width) <= consensusDriftTolerance
            }
            .sorted { ($0.frame.midX, $0.windowID) < ($1.frame.midX, $1.windowID) }
        let validAX = axItems
            .filter { $0.frame.width > 0 && $0.frame.height > 0 }
            .sorted { $0.frame.midX < $1.frame.midX }
        let n = stationary.count
        let m = validAX.count
        guard n > 0, m > 0 else { return [:] }

        struct Cell {
            var count = 0
            var dist: CGFloat = 0
            var choice: UInt8 = 0 // 1 = skip win, 2 = skip ax, 3 = match
        }
        func isBetter(_ a: (Int, CGFloat), than b: (Int, CGFloat)) -> Bool {
            a.0 > b.0 || (a.0 == b.0 && a.1 < b.1)
        }

        var dp = Array(repeating: Array(repeating: Cell(), count: m + 1), count: n + 1)
        for i in 1...n {
            for j in 1...m {
                var best = Cell(count: dp[i - 1][j].count, dist: dp[i - 1][j].dist, choice: 1)
                let skipAX = (dp[i][j - 1].count, dp[i][j - 1].dist)
                if isBetter(skipAX, than: (best.count, best.dist)) {
                    best = Cell(count: skipAX.0, dist: skipAX.1, choice: 2)
                }
                let dist = abs(stationary[i - 1].frame.midX - validAX[j - 1].frame.midX)
                if dist <= matchTolerance {
                    let paired = (dp[i - 1][j - 1].count + 1, dp[i - 1][j - 1].dist + dist)
                    if isBetter(paired, than: (best.count, best.dist)) {
                        best = Cell(count: paired.0, dist: paired.1, choice: 3)
                    }
                }
                dp[i][j] = best
            }
        }

        var matchedWindows: [CGWindowID: AXExtraItem] = [:]
        var i = n, j = m
        while i > 0 && j > 0 {
            switch dp[i][j].choice {
            case 3:
                matchedWindows[stationary[i - 1].windowID] = validAX[j - 1]
                i -= 1
                j -= 1
            case 1:
                i -= 1
            default:
                j -= 1
            }
        }
        return matchedWindows
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let posVal: AXValue = copyAttribute(element, kAXPositionAttribute),
              let sizeVal: AXValue = copyAttribute(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &origin), AXValueGetValue(sizeVal, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
