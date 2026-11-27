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

/// In-memory captured preview of a menu bar item (lives only while Settings → Layout is open).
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

/// Lightweight, on-demand icon snapshotter for Settings → Layout.
///
/// Captures only while the Layout editor is open, keeps results purely in memory (zero disk cache, zero background
/// timers), and falls back cleanly when Screen Recording is not granted.
@MainActor
@Observable
public final class IconSnapshotter {
    public private(set) var snapshots: [CGWindowID: CapturedIcon] = [:]
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}

    var currentGeneration: UInt64 { generation }

    public func clear() {
        generation &+= 1
        snapshots.removeAll()
    }

    @discardableResult
    func storeSnapshot(_ icon: CapturedIcon, for windowID: CGWindowID, expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        snapshots[windowID] = icon
        return true
    }

    func pruneSnapshots(keeping liveIDs: Set<CGWindowID>) {
        guard !snapshots.isEmpty else { return }
        let pruned = snapshots.filter { liveIDs.contains($0.key) }
        if pruned.count != snapshots.count {
            snapshots = pruned
        }
    }

    public func captureOnDemand(items: [BarItem], displayID: CGDirectDisplayID) async {
        let captureGeneration = generation
        let liveIDs = Set(items.map(\.windowID))
        pruneSnapshots(keeping: liveIDs)

        guard CGPreflightScreenCaptureAccess() else { return }
        let visibleTargets = items.filter { $0.isOnScreen && $0.frame.width > 0 && $0.frame.height > 0 }
        guard !visibleTargets.isEmpty else { return }

        let scale = NSScreen.screens.first { $0.displayID == displayID }?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard generation == captureGeneration else { return }
            let scWindows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            let bounds = CGDisplayBounds(displayID)

            // Fast path: capture one transparent strip covering all targets and crop each icon.
            if let display = content.displays.first(where: { $0.displayID == displayID }),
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
                              let cropped = strip.cropping(to: cropRect),
                              Self.hasVisiblePixels(cropped) else { continue }
                        _ = storeSnapshot(Self.makeCapturedIcon(from: cropped, size: item.frame.size),
                                          for: item.windowID, expectedGeneration: captureGeneration)
                    }
                    return
                }
            }

            // Fallback: capture individual windows if strip capture could not form a filter.
            for item in visibleTargets {
                guard generation == captureGeneration else { return }
                guard let scWin = scWindows[item.windowID] else { continue }
                let config = SCStreamConfiguration()
                config.width = max(1, Int((item.frame.width * scale).rounded()))
                config.height = max(1, Int((item.frame.height * scale).rounded()))
                config.showsCursor = false
                config.backgroundColor = .clear
                config.ignoreShadowsDisplay = true
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   Self.hasVisiblePixels(img) {
                    guard storeSnapshot(Self.makeCapturedIcon(from: img, size: item.frame.size),
                                        for: item.windowID, expectedGeneration: captureGeneration) else { return }
                }
            }
        } catch {
            Log.snapshot.error("on-demand icon snapshot failed: \(error, privacy: .public)")
        }
    }

    // MARK: - Pure geometry & pixel helpers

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
