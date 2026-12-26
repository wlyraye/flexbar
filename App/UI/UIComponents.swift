import AppKit
import FlexBarKit
import SwiftUI

// MARK: - Settings Tabs & Pane Sizing

/// Standard macOS toolbar tabs for the FlexBar Settings window.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case layout
    case behavior
    case about

    var id: Self { self }

    static func from(_ rawValue: String) -> SettingsTab {
        if rawValue == "general" { return .behavior }
        return SettingsTab(rawValue: rawValue) ?? .layout
    }

    var title: String {
        switch self {
        case .layout: String(localized: "Layout", comment: "Settings tab")
        case .behavior: String(localized: "Behavior", comment: "Settings tab")
        case .about: String(localized: "About", comment: "Settings tab")
        }
    }

    var symbol: String {
        switch self {
        case .layout: "square.grid.3x1.below.line.grid.1x2"
        case .behavior: "slider.horizontal.3"
        case .about: "info.circle"
        }
    }
}

/// Reports the content height of one settings tab to its container so the window smoothly fits each tab.
@MainActor
final class SettingsHeightReporter {
    private(set) var height: CGFloat?
    var onChange: ((CGFloat) -> Void)?

    func report(_ newHeight: CGFloat) {
        guard newHeight > 0, newHeight != height else { return }
        height = newHeight
        onChange?(newHeight)
    }
}

/// Root wrapper for one settings tab: fixes width to 640 pt and reports natural vertical height to the window.
struct SettingsPane<Content: View>: View {
    static var width: CGFloat { 640 }

    let reporter: SettingsHeightReporter
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(width: Self.width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reporter.report($0) }
    }
}

// MARK: - Shared Window & Form Components

/// `NSVisualEffectView` blurred backdrop for SwiftUI views when needed.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView(frame: .zero)
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}

/// Circular SF Symbol badge (colored gradient with a white glyph).
struct SymbolBadge: View {
    static let size: CGFloat = 28

    let symbol: String
    let tint: Color
    var diameter: CGFloat = Self.size

    var body: some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: (diameter * 13 / 28).rounded(), weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(tint.gradient, in: .circle)
            .accessibilityHidden(true)
    }
}

/// Soft tinted rounded-square icon badge used on leading rows in Settings cards.
struct TintedIconBadge: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: (size * 13 / 28).rounded(), weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(tint.opacity(0.18), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }
}

/// A row inside a settings card: optional leading badge, title (and optional explanation below it) on the left, control on the right.
struct SettingRow<Accessory: View>: View {
    var symbol: String?
    var tint: Color = .accentColor
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let symbol {
                TintedIconBadge(symbol: symbol, tint: tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            accessory
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Section container matching Layout's visual language: translucent gray window backdrop with a crisp white glass card.
struct SettingsCard<Content: View>: View {
    static var cornerRadius: CGFloat { 16 }

    var title: LocalizedStringKey?
    var symbol: String?
    var symbolTint: Color = .secondary
    var footer: LocalizedStringKey?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                HStack(spacing: 7) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(symbolTint)
                            .frame(width: 18)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.leading, 3)
            }

            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                Color.clear
                    .glassEffect(.regular, in: .rect(cornerRadius: Self.cornerRadius))
            }
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.065), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
        }
    }
}

/// Small inline error or informational notice inside a form row.
struct InlineNotice: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"
    var tint: Color = .red

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.subheadline)
        .foregroundStyle(tint)
        .transition(.opacity)
    }
}

/// Shared localized notice copy when running on an unsupported macOS version.
enum UnsupportedOSCopy {
    static var title: String {
        String(localized: "This version of macOS isn’t supported yet")
    }

    static var detail: String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return String(localized: "FlexBar can’t hide icons on macOS \(major). An update is on the way.")
    }
}

/// Grouped-form notice row for unsupported macOS versions.
struct UnsupportedOSNotice: View {
    var body: some View {
        HStack(spacing: 12) {
            SymbolBadge(symbol: "exclamationmark.triangle.fill", tint: .orange, diameter: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(UnsupportedOSCopy.title)
                    .font(.headline)
                Text(UnsupportedOSCopy.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Item Appearance & Glyphs

extension BarItem {
    /// Resolved or window-title-inferred bundle identifier (some frameworks put their bundle ID in `kCGWindowName`).
    var effectiveBundleID: String? {
        if let bundleID { return bundleID }
        return ItemFallbackAppearance.looksLikeBundleIdentifier(windowTitle) ? windowTitle : nil
    }

    @MainActor var runningOwner: NSRunningApplication? {
        if let pid, let app = NSRunningApplication(processIdentifier: pid),
           bundleID == nil || app.bundleIdentifier == bundleID {
            return app
        }
        if let inferred = effectiveBundleID {
            return NSRunningApplication.runningApplications(withBundleIdentifier: inferred).first
        }
        return nil
    }

    @MainActor var resolvedName: String? {
        let owner = runningOwner?.localizedName ?? effectiveBundleID.flatMap { AppIconCache.shared.displayName(for: $0) }
        return ItemFallbackAppearance.name(for: self, applicationName: owner)
    }

    @MainActor var displayName: String {
        resolvedName ?? String(localized: "Menu Bar Item")
    }

    /// VoiceOver label: app name followed by the item's own description when distinct.
    @MainActor var accessibilityName: String {
        let name = displayName
        guard let detail = axDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
              !detail.isEmpty, detail != name else { return name }
        return String(
            localized: "\(name) — \(detail)",
            comment: "VoiceOver label of a menu bar icon: the app name, then the icon's own description"
        )
    }
}

/// Lightweight in-memory cache of app icons and localized display names for fallback Layout tiles.
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private static let nameFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private var icons: [String: NSImage] = [:]
    private var names: [String: String] = [:]
    private var nameWidths: [String: CGFloat] = [:]

    func icon(for item: BarItem) -> NSImage? {
        guard let bundleID = item.effectiveBundleID else { return item.runningOwner?.icon }
        if let cached = icons[bundleID] { return cached }
        if let icon = item.runningOwner?.icon {
            icons[bundleID] = icon
            return icon
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleID] = icon
        return icon
    }

    func displayName(for bundleID: String) -> String? {
        if let cached = names[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: #"\.app$"#, with: "", options: .regularExpression)
        names[bundleID] = name
        return name
    }

    func measuredNameWidth(for name: String) -> CGFloat {
        if let cached = nameWidths[name] { return cached }
        let measured = ceil((name as NSString).size(withAttributes: [.font: Self.nameFont]).width)
        nameWidths[name] = measured
        return measured
    }

    func clear() {
        icons.removeAll()
        names.removeAll()
        nameWidths.removeAll()
    }
}

/// A Layout tile always has a real capture, a known system module, an app icon or an identifiable name.
struct ItemGlyph: View {
    enum Source {
        case capture(CapturedIcon)
        case system(String)
        case application(NSImage)
        case name(String)

        @MainActor init?(item: BarItem, captured: CapturedIcon?, allowGenericFallback: Bool = false) {
            if let captured {
                self = .capture(captured)
            } else if let symbol = ItemFallbackAppearance.symbol(for: item) {
                self = .system(symbol)
            } else if let icon = AppIconCache.shared.icon(for: item) {
                self = .application(icon)
            } else if let name = item.resolvedName {
                self = .name(name)
            } else if allowGenericFallback {
                self = .name(item.displayName)
            } else {
                return nil
            }
        }
    }

    let source: Source
    let itemWidth: CGFloat
    let label: String?

    var body: some View {
        switch source {
        case .capture(let icon):
            Image(decorative: icon.templateImage ?? icon.image, scale: 1)
                .renderingMode(icon.templateImage == nil ? .original : .template)
                .resizable()
                .interpolation(.high)
                .foregroundStyle(.primary)
                .frame(width: icon.size.width, height: icon.size.height)
        case .name(let name):
            Text(verbatim: name)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)
        case .system, .application:
            if let label, itemWidth >= ItemFallbackAppearance.minLabelWidth {
                HStack(spacing: 3) {
                    fallbackIcon(size: 15)
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 4)
            } else if let label {
                VStack(spacing: 1) {
                    fallbackIcon(size: 14)
                    Text(label)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 2)
            } else {
                fallbackIcon(size: 20)
            }
        }
    }

    @ViewBuilder
    private func fallbackIcon(size: CGFloat) -> some View {
        switch source {
        case .system(let symbol):
            Image(systemName: symbol)
                .font(.system(size: size * 0.8, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
        case .application(let appIcon):
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        case .name, .capture:
            EmptyView()
        }
    }
}

/// Measures fallback label widths so text tiles aren't unnecessarily clipped before live captures arrive.
enum FallbackLabelMetrics {
    @MainActor static func nameTileWidth(for item: BarItem, name: String) -> CGFloat {
        let own = max(item.frame.width, 16)
        return max(own, min(180, AppIconCache.shared.measuredNameWidth(for: name) + 20))
    }

    static func tileWidth(for item: BarItem, label: String?) -> CGFloat {
        let itemWidth = item.frame.width
        guard let label else { return itemWidth }
        let font = NSFont.systemFont(
            ofSize: ItemFallbackAppearance.labelFontSize(itemWidth: itemWidth),
            weight: .medium
        )
        let text = ceil((label as NSString).size(withAttributes: [.font: font]).width) + 1
        return ItemFallbackAppearance.tileWidth(itemWidth: itemWidth, labelTextWidth: text)
    }
}

extension GlyphTone {
    /// Backing plate color for colored icons with near-pure-white or near-pure-black outlines.
    var plateColor: Color {
        switch self {
        case .light: Color.black.opacity(0.55)
        case .dark: Color.white.opacity(0.7)
        }
    }
}
