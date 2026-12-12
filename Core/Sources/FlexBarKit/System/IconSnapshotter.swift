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

    /// Best available preview for `item`: this run's capture of the live window, else a persistent cached preview of
    /// the same identity with a compatible size.
    public func snapshot(for item: BarItem) -> CapturedIcon? {
        if let fresh = snapshots[item.windowID] { return fresh }
        guard let key = Self.cacheKey(for: item), let cached = cachedByIdentity[key],
              Self.isCompatible(cached: cached.size, live: item.frame.size) else { return nil }
        return cached
    }

    public nonisolated static func isCompatible(cached: CGSize, live: CGSize) -> Bool {
        guard live.width > 0, live.height > 0 else { return true }
        return abs(cached.width - live.width) <= widthTolerance && abs(cached.height - live.height) <= heightTolerance
    }

    /// Whether visible `items` need a capture: some lack a fresh capture of their current size, or the last full pass is stale.
    public func needsCapture(items: [BarItem]) -> Bool {
        if let last = lastFullCapture, ContinuousClock.now - last >= Self.fullRefreshInterval { return true }
        if lastFullCapture == nil { return true }
        return items.contains { item in
            guard item.isOnScreen, item.frame.width > 0, item.frame.height > 0 else { return false }
            guard let fresh = snapshots[item.windowID] else { return true }
            return abs(fresh.size.width - item.frame.width) > 1 || abs(fresh.size.height - item.frame.height) > 1
        }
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
        snapshots[windowID] = icon
        if let cacheKey {
            cachedByIdentity[cacheKey] = icon
            capturedAt[cacheKey] = Date()
        }
        return true
    }

    func pruneSnapshots(keeping liveIDs: Set<CGWindowID>) {
        guard !snapshots.isEmpty else { return }
        let pruned = snapshots.filter { liveIDs.contains($0.key) }
        if pruned.count != snapshots.count {
            snapshots = pruned
        }
    }

    // MARK: Capture

    public func captureOnDemand(items: [BarItem], displayID: CGDirectDisplayID) async {
        let captureGeneration = generation
        let liveIDs = Set(items.map(\.windowID))
        pruneSnapshots(keeping: liveIDs)

        guard CGPreflightScreenCaptureAccess() else {
            purgeAll()
            return
        }
        let visibleTargets = items.filter { $0.isOnScreen && $0.frame.width > 0 && $0.frame.height > 0 }
        let offscreenUncached = items.filter {
            !$0.isOnScreen && $0.frame.width > 0 && $0.frame.height > 0 && snapshot(for: $0) == nil
        }
        guard !visibleTargets.isEmpty || !offscreenUncached.isEmpty else { return }

        let scale = NSScreen.screens.first { $0.displayID == displayID }?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0

        var stored = 0
        defer {
            if (stored > 0 || !visibleTargets.isEmpty), generation == captureGeneration {
                lastFullCapture = ContinuousClock.now
            }
            if stored > 0, generation == captureGeneration {
                persistCache()
            }
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard generation == captureGeneration else { return }
            let scWindows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            let bounds = CGDisplayBounds(displayID)
            var remainingPerWindow = offscreenUncached

            // Fast path: capture one transparent strip covering all on-screen targets and crop each icon.
            var capturedStrip = false
            if !visibleTargets.isEmpty,
               let display = content.displays.first(where: { $0.displayID == displayID }),
               let rect = Self.stripRect(covering: visibleTargets.map(\.frame), displayBounds: bounds) {
                let included = visibleTargets.compactMap { scWindows[$0.windowID] }
                if !included.isEmpty {
                    let config = SCStreamConfiguration()
                    config.sourceRect = rect
                    config.width = max(1, Int((rect.width * scale).rounded()))
                    config.height = max(1, Int((rect.height * scale).rounded()))
                    config.showsCursor = false
                    config.backgroundColor = .clear
                    config.ignoreShadowsDisplay = true
                    let filter = SCContentFilter(display: display, including: included)
                    let strip = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    guard generation == captureGeneration else { return }
                    let origin = CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY)
                    let imgSize = CGSize(width: strip.width, height: strip.height)

                    for item in visibleTargets {
                        guard let cropRect = Self.pixelCropRect(of: item.frame, stripOrigin: origin,
                                                                scale: scale, stripPixelSize: imgSize),
                              let cropped = Self.detachedCrop(of: strip, to: cropRect),
                              Self.hasVisiblePixels(cropped) else { continue }
                        if storeSnapshot(Self.makeCapturedIcon(from: cropped, size: item.frame.size),
                                         for: item.windowID, cacheKey: Self.cacheKey(for: item),
                                         expectedGeneration: captureGeneration) {
                            stored += 1
                        }
                    }
                    capturedStrip = true
                }
            }
            if !capturedStrip {
                remainingPerWindow = visibleTargets + offscreenUncached
            }

            // Per-window capture: fallback when strip capture couldn't form a filter, plus best-effort backing-buffer
            // capture for squeezed-out off-screen items that don't yet have a cached preview.
            for item in remainingPerWindow {
                guard generation == captureGeneration else { return }
                guard let scWin = scWindows[item.windowID] else { continue }
                let config = SCStreamConfiguration()
                config.width = max(1, Int((item.frame.width * scale).rounded()))
                config.height = max(1, Int((item.frame.height * scale).rounded()))
                config.showsCursor = false
                config.backgroundColor = .clear
                config.ignoreShadowsDisplay = true
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                if let rawImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   let img = Self.detachedCopy(of: rawImg),
                   Self.hasVisiblePixels(img) {
                    guard storeSnapshot(Self.makeCapturedIcon(from: img, size: item.frame.size),
                                        for: item.windowID, cacheKey: Self.cacheKey(for: item),
                                        expectedGeneration: captureGeneration) else { return }
                    stored += 1
                }
            }
        } catch {
            Log.snapshot.error("on-demand icon snapshot failed: \(error, privacy: .public)")
        }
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
            .sorted { $0.capturedAt > $1.capturedAt }
            .prefix(Self.cacheMaxEntries)
        let snapshot = Array(entries)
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
        return index.compactMap { entry in
            guard now.timeIntervalSince(entry.capturedAt) <= cacheMaxAge,
                  entry.width > 0, entry.height > 0,
                  !entry.file.contains("/"),
                  let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(entry.file) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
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
