import AppKit
import CoreGraphics
import Foundation
import Observation
import ScreenCaptureKit

/// Brightness polarity of a menu bar glyph capture: light (white) or dark (black).
public enum GlyphTone: String, Equatable, Codable, Sendable {
    case light
    case dark

    /// Average luminance of pixels with alpha > 0.5; > 0.5 is `.light`. Defaults to `.light` when transparent.
    public static func of(_ image: CGImage) -> GlyphTone {
        GlyphPixels(image)?.tone ?? .light
    }
}

/// How a captured menu bar icon should be displayed on macOS 26 adaptive glass.
///
/// Monochrome glyphs become template masks (`GlyphMask`) tinted with `.primary` so they always adapt to the glass
/// behind them. Colored icons render as-is, and only receive a contrasting backing plate when their outline is near
/// pure white or near pure black (e.g. a white battery outline with a green fill).
public enum GlyphStyle: Equatable, Codable, Sendable {
    case monochrome(GlyphTone)
    case colored(plate: GlyphTone?)

    /// Opaque pixels whose chroma (`max - min` after unpremultiplying) exceeds this count as colored.
    static let chromaThreshold = 0.25
    /// Fraction of opaque pixels that must be colored for the icon to count as colored.
    static let coloredFraction = 0.04
    /// Fraction of outline pixels that must be near-pure-white or near-pure-black to warrant a backing plate.
    static let plateEdgeFraction = 0.6

    public static func of(_ image: CGImage) -> GlyphStyle {
        guard let pixels = GlyphPixels(image), pixels.opaque > 0 else { return .monochrome(.light) }
        let opaque = Double(pixels.opaque)
        guard Double(pixels.colored) > coloredFraction * opaque else { return .monochrome(pixels.tone) }
        let edge = Double(max(pixels.edge, 1))
        if Double(pixels.edgeWhite) >= plateEdgeFraction * edge { return .colored(plate: .light) }
        if Double(pixels.edgeBlack) >= plateEdgeFraction * edge { return .colored(plate: .dark) }
        return .colored(plate: nil)
    }
}

/// Converts a monochrome glyph capture into a white alpha-mask template image for SwiftUI's `.renderingMode(.template)`.
///
/// Coverage is weighted by luminance (brighter for `.light`, darker for `.dark`) and normalized against the strongest
/// opaque pixel so two-tone opaque badges (e.g. dark text on a white rounded badge) preserve inner detail instead of
/// collapsing into a solid rectangle, while retaining anti-aliased edge alpha.
public enum GlyphMask {
    public static func make(from image: CGImage, tone: GlyphTone) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, var pixels = GlyphPixels.rgba(image) else { return nil }

        func luminance(_ idx: Int) -> Double {
            let a = Double(pixels[idx + 3])
            guard a > 0 else { return 0 }
            return GlyphPixels.luminance(pixels[idx], pixels[idx + 1], pixels[idx + 2]) / a
        }

        var reference = tone == .light ? 0.0 : 1.0
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] > 127 {
            reference = tone == .light ? max(reference, luminance(i)) : min(reference, luminance(i))
        }
        let span = tone == .light ? reference : 1 - reference
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[i + 3]) / 255
            let l = luminance(i)
            let coverage = tone == .light ? l : 1 - l
            let weight = span > 0.05 ? min(1, coverage / span) : 1
            let m = UInt8((a * weight * 255).rounded())
            pixels[i] = m
            pixels[i + 1] = m
            pixels[i + 2] = m
            pixels[i + 3] = m
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )?.makeImage()
        }
    }
}

/// Single-pass pixel statistics for `GlyphTone` and `GlyphStyle` classification (counts pixels with alpha > 0.5).
struct GlyphPixels {
    var opaque = 0
    var luminance = 0.0
    var colored = 0
    /// Opaque pixels touching at least one transparent pixel or image edge.
    var edge = 0
    var edgeWhite = 0
    var edgeBlack = 0

    var tone: GlyphTone { opaque > 0 && luminance / Double(opaque) <= 0.5 ? .dark : .light }

    init?(_ image: CGImage) {
        guard let pixels = Self.rgba(image) else { return nil }
        let width = image.width, height = image.height
        func isOpaque(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < width && y < height && pixels[(y * width + x) * 4 + 3] > 127
        }
        for y in 0..<height {
            for x in 0..<width where isOpaque(x, y) {
                let i = (y * width + x) * 4
                let a = Double(pixels[i + 3])
                let r = pixels[i], g = pixels[i + 1], b = pixels[i + 2]
                let l = Self.luminance(r, g, b) / a
                let isColored = Double(max(r, g, b) - min(r, g, b)) / a > GlyphStyle.chromaThreshold
                opaque += 1
                luminance += l
                if isColored { colored += 1 }
                if !isOpaque(x - 1, y) || !isOpaque(x + 1, y) || !isOpaque(x, y - 1) || !isOpaque(x, y + 1) {
                    edge += 1
                    if !isColored, l > 0.8 { edgeWhite += 1 }
                    if !isColored, l < 0.2 { edgeBlack += 1 }
                }
            }
        }
    }

    static func luminance(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
        0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
    }

    static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }
}

/// Captured preview of a menu bar item, shown in Settings → Layout (cached across sessions by stable identity).
public struct CapturedIcon: Sendable {
    public var image: CGImage
    /// Template mask for monochrome glyphs so SwiftUI tints them with `.primary` on adaptive glass; `nil` for colored icons.
    public var templateImage: CGImage?
    public var size: CGSize
    public var style: GlyphStyle

    /// Backing plate tone needed for contrast behind colored icons with pure white/black outlines, or `nil` when none is needed.
    public var plateTone: GlyphTone? {
        switch style {
        case .monochrome: nil
        case .colored(let plate): plate
        }
    }

    public init(image: CGImage, size: CGSize, style: GlyphStyle, templateImage: CGImage? = nil) {
        self.image = image
        self.size = size
        self.style = style
        self.templateImage = templateImage
    }
}

/// On-demand icon snapshotter for Settings → Layout with a persistent preview cache.
///
/// Screen captures happen only while the Layout editor is open (never during normal menu bar use). Each capture is
/// stored twice: per live window ID for the current session, and per stable `ItemIdentity` in a small PNG cache under
/// `~/Library/Caches`, so the next time Layout opens (even after relaunching FlexBar) real icons appear instantly while
/// a quiet background capture refreshes them. The cache is purged when Screen Recording access is not available.
@MainActor
@Observable
public final class IconSnapshotter {
    /// Fresh captures from the current run, keyed by live window ID.
    public private(set) var snapshots: [CGWindowID: CapturedIcon] = [:]
    /// Persistent previews keyed by stable identity (`bundleID` + AX key); survive Settings close and relaunch.
    public private(set) var cachedByIdentity: [String: CapturedIcon] = [:]

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var capturedAt: [String: Date] = [:]
    @ObservationIgnored private var lastFullCapture: ContinuousClock.Instant?
    @ObservationIgnored private var missed: [CGWindowID: MissedPreview] = [:]
    @ObservationIgnored private var snapshotKeys: [CGWindowID: String] = [:]

    private struct MissedPreview {
        let size: CGSize
        let onScreen: Bool
        let attempts: Int
        let retryAfter: ContinuousClock.Instant
    }
    /// Maximum timed 5-second retries for an unchanged on-screen window that returned blank pixels.
    nonisolated static let maxOnScreenMissRetries = 2
    @ObservationIgnored private let cacheDirectory: URL?
    @ObservationIgnored private var hasLoadedCache = false
    @ObservationIgnored private var isDiskCachePurged = false
    @ObservationIgnored private var purgeCount: UInt64 = 0

    /// Cached entries not refreshed for this long are dropped on load.
    nonisolated static let cacheMaxAge: TimeInterval = 30 * 24 * 3600
    /// Upper bound on persisted previews.
    nonisolated static let cacheMaxEntries = 160
    /// Interval after which an open Layout editor re-captures every visible icon (keeps clock / battery current).
    public nonisolated static let fullRefreshInterval: Duration = .seconds(30)
    /// Cached previews are reused only when the live icon has roughly the same size.
    nonisolated static let widthTolerance: CGFloat = 24
    nonisolated static let heightTolerance: CGFloat = 2

    private nonisolated static let indexFileName = "index.json"
    private nonisolated static let ioQueue = DispatchQueue(label: "com.aououou.FlexBar.icon-cache", qos: .utility)

    public nonisolated static var defaultCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.aououou.FlexBar", isDirectory: true)
            .appendingPathComponent("IconPreviews", isDirectory: true)
    }

    /// - Parameter cacheDirectory: Where persistent previews live; `nil` keeps the cache in memory only (tests).
    public init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
    }

    var currentGeneration: UInt64 { generation }

    // MARK: Lookup

    public nonisolated static func cacheKey(for item: BarItem) -> String? {
        guard let identity = item.identity else { return nil }
        return "\(identity.bundleID)\u{1F}\(identity.key)"
    }

    /// Use the live capture first, then the last known glyph for the same bundle and AX identity.
    public func snapshot(for item: BarItem) -> CapturedIcon? {
        if let fresh = liveSnapshot(for: item) { return fresh }
        guard let key = Self.cacheKey(for: item), let cached = cachedByIdentity[key] else { return nil }
        // Squeezed windows can report a sliver of their original width. Only compare sizes when
        // the item is visible again and a fresh capture can replace an incompatible preview.
        guard !item.isOnScreen || Self.isCompatible(cached: cached.size, live: item.frame.size) else { return nil }
        return cached
    }

    public nonisolated static func isCompatible(cached: CGSize, live: CGSize) -> Bool {
        guard live.width > 0, live.height > 0 else { return true }
        return abs(cached.width - live.width) <= widthTolerance && abs(cached.height - live.height) <= heightTolerance
    }

    private func liveSnapshot(for item: BarItem) -> CapturedIcon? {
        if let key = Self.cacheKey(for: item), let previous = snapshotKeys[item.windowID], key != previous {
            return nil
        }
        return snapshots[item.windowID]
    }

    private func fullRefreshDue(at now: ContinuousClock.Instant) -> Bool {
        guard let lastFullCapture else { return true }
        return now - lastFullCapture >= Self.fullRefreshInterval
    }

    /// Retry missed windows independently. Off-screen misses wait until they become visible, resize, or are forced;
    /// on-screen misses back off and cap timed retries so empty windows do not poll ScreenCaptureKit forever.
    func captureTargets(_ items: [BarItem], force: Bool = false, now: ContinuousClock.Instant = .now) -> [BarItem] {
        let full = force || fullRefreshDue(at: now)
        return items.filter { item in
            let id = item.windowID
            let isOffScreen = !item.isOnScreen || item.frame.isEmpty
            if !force, let miss = missed[id], miss.onScreen == item.isOnScreen, miss.size == item.frame.size {
                if isOffScreen { return false }
                if miss.attempts > Self.maxOnScreenMissRetries || now < miss.retryAfter { return false }
            }
            if isOffScreen { return snapshot(for: item) == nil }
            guard !full, let fresh = liveSnapshot(for: item) else { return true }
            return abs(fresh.size.width - item.frame.width) > 1 || abs(fresh.size.height - item.frame.height) > 1
        }
    }

    public func needsCapture(items: [BarItem]) -> Bool {
        !captureTargets(items).isEmpty
    }

    // MARK: Lifecycle

    /// Cancels in-flight captures (their results are discarded) without dropping any cached preview.
    public func cancelInFlight() {
        generation &+= 1
    }

    /// Drops this run's window-keyed captures and cancels in-flight captures; persistent previews are kept.
    public func clear() {
        generation &+= 1
        snapshots.removeAll()
        snapshotKeys.removeAll()
        missed.removeAll()
        lastFullCapture = nil
    }

    /// Drops every preview, in memory and on disk (used when Screen Recording access is not available).
    public func purgeAll() {
        clear()
        purgeCount &+= 1
        hasLoadedCache = true
        cachedByIdentity.removeAll()
        capturedAt.removeAll()
        guard let dir = cacheDirectory, !isDiskCachePurged else { return }
        isDiskCachePurged = true
        Self.ioQueue.async {
            for url in [dir, Self.stagingDirectory(for: dir)] {
                do { try FileManager.default.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile { continue }
                catch { Log.snapshot.error("could not remove icon previews: \(error, privacy: .private)") }
            }
        }
    }

    /// Loads persisted previews once (decoded off the main thread); live captures taken meanwhile always win.
    public func loadCacheIfNeeded() async {
        guard !hasLoadedCache else { return }
        hasLoadedCache = true
        guard let dir = cacheDirectory else { return }
        let beforeLoad = purgeCount
        let loaded = await withCheckedContinuation { (cont: CheckedContinuation<[PersistedPreview], Never>) in
            Self.ioQueue.async { cont.resume(returning: Self.readCache(from: dir)) }
        }
        // A purge (Screen Recording unavailable) while the cache was loading wins over the stale disk contents.
        guard purgeCount == beforeLoad else { return }
        for entry in loaded where cachedByIdentity[entry.key] == nil {
            cachedByIdentity[entry.key] = Self.makeCapturedIcon(from: entry.image, size: entry.size)
            capturedAt[entry.key] = entry.capturedAt
        }
    }

    @discardableResult
    func storeSnapshot(_ icon: CapturedIcon, for windowID: CGWindowID, cacheKey: String? = nil,
                       expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        missed[windowID] = nil
        snapshotKeys[windowID] = cacheKey
        snapshots[windowID] = icon
        if let cacheKey {
            cachedByIdentity[cacheKey] = icon
            capturedAt[cacheKey] = Date()
        }
        return true
    }

    func pruneSnapshots(keeping liveIDs: Set<CGWindowID>) {
        missed = missed.filter { liveIDs.contains($0.key) }
        snapshotKeys = snapshotKeys.filter { liveIDs.contains($0.key) }
        guard !snapshots.isEmpty else { return }
        let pruned = snapshots.filter { liveIDs.contains($0.key) }
        if pruned.count != snapshots.count {
            snapshots = pruned
        }
    }

    // MARK: Capture

    public func captureOnDemand(items: [BarItem], displayID: CGDirectDisplayID, force: Bool = true) async {
        guard !Task.isCancelled else { return }
        pruneSnapshots(keeping: Set(items.map(\.windowID)))
        let now = ContinuousClock.now
        let full = force || fullRefreshDue(at: now)
        let targets = captureTargets(items, force: force, now: now)
        guard !targets.isEmpty else { return }

        // A newer edit or display change supersedes older geometry, including an in-flight strip.
        cancelInFlight()
        let pass = generation
        guard canContinue(pass, access: CGPreflightScreenCaptureAccess) else { return }
        let scale = NSScreen.screens.first { $0.displayID == displayID }?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let bounds = CGDisplayBounds(displayID)
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        } catch {
            guard canContinue(pass, access: CGPreflightScreenCaptureAccess) else { return }
            recordMisses(targets)
            Log.snapshot.error("could not enumerate menu bar windows: \(error, privacy: .private)")
            return
        }
        guard canContinue(pass, access: CGPreflightScreenCaptureAccess) else { return }
        let windows = Dictionary(
            content.windows.filter { $0.windowLayer == WindowListParser.statusWindowLayer }.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let display = content.displays.first { $0.displayID == displayID }
        await captureBatch(targets, frames: windows.mapValues(\.frame), bounds: bounds, scale: scale,
                           access: CGPreflightScreenCaptureAccess) { ids, rect in
            guard let display else { return nil }
            let included = ids.compactMap { windows[$0] }
            guard !included.isEmpty else { return nil }
            let config = Self.configuration(size: rect.size, scale: scale)
            config.sourceRect = rect
            let filter = SCContentFilter(display: display, including: included)
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } captureWindow: { id, size in
            guard let window = windows[id] else { return nil }
            let config = Self.configuration(size: size, scale: scale)
            let filter = SCContentFilter(desktopIndependentWindow: window)
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        if full, generation == pass, !Task.isCancelled { lastFullCapture = .now }
    }

    private static func configuration(size: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.showsCursor = false
        config.backgroundColor = .clear
        config.ignoreShadowsDisplay = true
        config.ignoreShadowsSingleWindow = true
        return config
    }

    private func canContinue(_ pass: UInt64, access: () -> Bool) -> Bool {
        guard pass == generation, !Task.isCancelled else { return false }
        guard access() else {
            purgeAll()
            return false
        }
        return true
    }

    private func recordMisses(_ items: [BarItem]) {
        let retryAfter = ContinuousClock.now + .seconds(5)
        for item in items {
            let previous = missed[item.windowID]
            let sameState = previous?.onScreen == item.isOnScreen && previous?.size == item.frame.size
            let attempts = sameState ? (previous?.attempts ?? 0) + 1 : 1
            missed[item.windowID] = MissedPreview(
                size: item.frame.size, onScreen: item.isOnScreen, attempts: attempts, retryAfter: retryAfter
            )
        }
    }

    /// Keep ScreenCaptureKit behind two operations so failures, permission changes and partial strips are testable
    /// without triggering real capture. Only full-size, matching windows may be cropped from a shared strip.
    func captureBatch(_ targets: [BarItem], frames: [CGWindowID: CGRect], bounds: CGRect, scale: CGFloat,
                      access: () -> Bool,
                      captureStrip: ([CGWindowID], CGRect) async throws -> CGImage?,
                      captureWindow: (CGWindowID, CGSize) async throws -> CGImage?) async {
        let pass = generation
        guard canContinue(pass, access: access) else { return }
        var captured = Set<CGWindowID>()
        func accept(_ image: CGImage?, for item: BarItem, size: CGSize) {
            guard let image, Self.hasVisiblePixels(image) else { return }
            if storeSnapshot(Self.makeCapturedIcon(from: image, size: size), for: item.windowID,
                             cacheKey: Self.cacheKey(for: item), expectedGeneration: pass) {
                captured.insert(item.windowID)
            }
        }

        let visible = targets.filter { item in
            item.isOnScreen && !item.frame.isEmpty && bounds.contains(item.frame)
                && frames[item.windowID] == item.frame
        }
        if let rect = Self.stripRect(covering: visible.map(\.frame), displayBounds: bounds),
           let strip = try? await captureStrip(visible.map(\.windowID), rect) {
            guard canContinue(pass, access: access) else { return }
            let origin = CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY)
            let pixels = CGSize(width: strip.width, height: strip.height)
            for item in visible {
                guard let crop = Self.pixelCropRect(of: item.frame, stripOrigin: origin, scale: scale,
                                                    stripPixelSize: pixels),
                      crop.width == (item.frame.width * scale).rounded(),
                      crop.height == (item.frame.height * scale).rounded() else { continue }
                accept(Self.detachedCrop(of: strip, to: crop), for: item, size: item.frame.size)
            }
        }

        // A strip can throw, be missing one glyph, or contain transparent pixels for a crowded item.
        // Request only the remaining windows, including off-screen backing buffers at their last usable size.
        for item in targets where !captured.contains(item.windowID) {
            guard let frame = frames[item.windowID] else { continue }
            let size = item.frame.isEmpty ? frame.size : item.frame.size
            guard size.width > 0, size.height > 0 else { continue }
            guard canContinue(pass, access: access) else { return }
            let raw = try? await captureWindow(item.windowID, size)
            guard canContinue(pass, access: access) else { return }
            accept(raw.flatMap(Self.detachedCopy), for: item, size: size)
        }
        guard canContinue(pass, access: access) else { return }
        recordMisses(targets.filter { !captured.contains($0.windowID) })
        if !captured.isEmpty { persistCache() }
    }

    // MARK: Persistence

    struct PersistedPreview: Sendable {
        var key: String
        var image: CGImage
        var size: CGSize
        var capturedAt: Date
    }

    private struct IndexEntry: Codable {
        var key: String
        var file: String
        var width: Double
        var height: Double
        var capturedAt: Date
    }

    private func persistCache() {
        guard let dir = cacheDirectory else { return }
        let now = Date()
        let entries = cachedByIdentity
            .map { key, icon in
                PersistedPreview(key: key, image: icon.image, size: icon.size, capturedAt: capturedAt[key] ?? now)
            }
            .filter { now.timeIntervalSince($0.capturedAt) <= Self.cacheMaxAge }
            .sorted { $0.capturedAt > $1.capturedAt }
            .prefix(Self.cacheMaxEntries)
        let snapshot = Array(entries)
        if snapshot.count < cachedByIdentity.count {
            let retained = Set(snapshot.map(\.key))
            cachedByIdentity = cachedByIdentity.filter { retained.contains($0.key) }
            capturedAt = capturedAt.filter { retained.contains($0.key) }
        }
        isDiskCachePurged = false
        Self.ioQueue.async {
            Self.writeCache(snapshot, to: dir)
        }
    }

    nonisolated static func stagingDirectory(for dir: URL) -> URL {
        dir.deletingLastPathComponent()
            .appendingPathComponent(dir.lastPathComponent + ".staging", isDirectory: true)
    }

    nonisolated static func writeCache(_ entries: [PersistedPreview], to dir: URL) {
        let fm = FileManager.default
        let staging = stagingDirectory(for: dir)
        do {
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            var index: [IndexEntry] = []
            for (offset, entry) in entries.enumerated() {
                let file = "\(offset).png"
                guard let dest = CGImageDestinationCreateWithURL(
                    staging.appendingPathComponent(file) as CFURL, "public.png" as CFString, 1, nil
                ) else { continue }
                CGImageDestinationAddImage(dest, entry.image, nil)
                guard CGImageDestinationFinalize(dest) else { continue }
                index.append(IndexEntry(key: entry.key, file: file, width: entry.size.width,
                                        height: entry.size.height, capturedAt: entry.capturedAt))
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(index).write(to: staging.appendingPathComponent(indexFileName), options: .atomic)
            try? fm.removeItem(at: dir)
            try fm.moveItem(at: staging, to: dir)
        } catch {
            try? fm.removeItem(at: staging)
            Log.snapshot.error("icon preview cache write failed: \(error, privacy: .public)")
        }
    }

    nonisolated static func readCache(from dir: URL, now: Date = Date()) -> [PersistedPreview] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(indexFileName)),
              let index = try? decoder.decode([IndexEntry].self, from: data) else { return [] }
        return index.prefix(cacheMaxEntries).compactMap { entry in
            guard now.timeIntervalSince(entry.capturedAt) <= cacheMaxAge,
                  entry.width > 0, entry.height > 0,
                  !entry.file.contains("/"),
                  let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(entry.file) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  hasVisiblePixels(image) else { return nil }
            return PersistedPreview(key: entry.key, image: image,
                                    size: CGSize(width: entry.width, height: entry.height),
                                    capturedAt: entry.capturedAt)
        }
    }

    // MARK: - Pure geometry & pixel helpers

    /// Copies a cropped sub-rect into an independent CPU bitmap so `SCScreenshotManager`'s wide `IOSurface` strip is
    /// never retained by cached `CapturedIcon` entries.
    public nonisolated static func detachedCrop(of image: CGImage, to rect: CGRect) -> CGImage? {
        guard let sub = image.cropping(to: rect) else { return nil }
        return detachedCopy(of: sub)
    }

    public nonisolated static func detachedCopy(of image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    public nonisolated static func makeCapturedIcon(from image: CGImage, size: CGSize) -> CapturedIcon {
        let style = GlyphStyle.of(image)
        let template: CGImage?
        if case .monochrome(let tone) = style {
            template = GlyphMask.make(from: image, tone: tone)
        } else {
            template = nil
        }
        return CapturedIcon(image: image, size: size, style: style, templateImage: template)
    }

    public nonisolated static func stripRect(covering frames: [CGRect], displayBounds: CGRect) -> CGRect? {
        let onDisplay = frames.compactMap { frame -> CGRect? in
            let clipped = frame.intersection(displayBounds)
            return clipped.isEmpty ? nil : clipped
        }
        guard let first = onDisplay.first else { return nil }
        let union = onDisplay.dropFirst().reduce(first) { $0.union($1) }
        return CGRect(
            x: union.minX - displayBounds.minX,
            y: union.minY - displayBounds.minY,
            width: union.width,
            height: union.height
        )
    }

    public nonisolated static func pixelCropRect(of frame: CGRect, stripOrigin: CGPoint,
                                                 scale: CGFloat, stripPixelSize: CGSize) -> CGRect? {
        let x = ((frame.minX - stripOrigin.x) * scale).rounded()
        let y = ((frame.minY - stripOrigin.y) * scale).rounded()
        let w = (frame.width * scale).rounded()
        let h = (frame.height * scale).rounded()
        let rect = CGRect(x: x, y: y, width: w, height: h)
            .intersection(CGRect(origin: .zero, size: stripPixelSize))
        return rect.isEmpty ? nil : rect
    }

    public nonisolated static func hasVisiblePixels(_ image: CGImage) -> Bool {
        guard let pixels = GlyphPixels.rgba(image) else { return false }
        var idx = 3
        while idx < pixels.count {
            if pixels[idx] > 4 { return true }
            idx += 4
        }
        return false
    }
}
