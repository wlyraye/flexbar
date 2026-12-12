import AppKit
import FlexBarKit
import SwiftUI
import UniformTypeIdentifiers

/// Layout tab: three macOS 26 glass section bands showing crisp live captures (or smart fallback icons) of menu bar
/// items, with smooth drag-and-drop and live insertion markers wired to `BarCoordinator`.
struct LayoutBoardView: View {
    let coordinator: BarCoordinator
    @State private var drag = LayoutDragState()

    private static let placeholderHeight: CGFloat = 420

    // A window without pixels or ownership stays in the scan and capture queue during the initial pass; once that
    // pass settles, any still-unidentified item falls back to a localized generic tile so it remains draggable.
    private var glyphs: [CGWindowID: ItemGlyph.Source] {
        let captureEnabled = coordinator.permissions.capabilities.canCapturePreviews
        let allowGeneric = coordinator.hasCompletedInitialEditorPass
        var result: [CGWindowID: ItemGlyph.Source] = [:]
        for section in BarSection.editorOrder {
            for item in coordinator.displayLayout[section, default: []] {
                let captured = captureEnabled ? coordinator.snapshotter.snapshot(for: item) : nil
                result[item.windowID] = ItemGlyph.Source(
                    item: item, captured: captured, allowGenericFallback: allowGeneric
                )
            }
        }
        return result
    }

    private var showsScreenRecordingHint: Bool {
        coordinator.permissions.capabilities.canManageItems
            && !coordinator.permissions.capabilities.canCapturePreviews
            && !coordinator.preferences.screenRecordingHintDismissed
    }

    var body: some View {
        if !coordinator.isSupportedOS {
            UnsupportedOSPlaceholder()
        } else {
            ZStack(alignment: .bottom) {
                Group {
                    switch coordinator.editorPhase {
                    case .needsPermission:
                        PermissionPlaceholder(
                            accessibilityGranted: coordinator.permissions.accessibilityGranted,
                            canCapturePreviews: coordinator.permissions.capabilities.canCapturePreviews,
                            grant: { coordinator.permissions.requestAccessibility() }
                        )
                    case .loading:
                        ProgressView()
                            .controlSize(.large)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .noWindows:
                        EditorPlaceholder(
                            symbol: "menubar.dock.rectangle.badge.record",
                            title: "No Menu Bar Icons Found",
                            message: "The system didn’t return any menu bar icons.\nFlexBar will retry automatically. If this keeps happening, try relaunching FlexBar."
                        ) {
                            RetryHint(isRetrying: coordinator.isEditorRetrying)
                        }
                    case .controlsMissing:
                        EditorPlaceholder(
                            symbol: "rectangle.split.3x1",
                            title: "Can’t Find FlexBar’s Separator",
                            message: "FlexBar’s separator isn’t in the menu bar.\nFlexBar will retry automatically. If this keeps happening, try relaunching FlexBar."
                        ) {
                            RetryHint(isRetrying: coordinator.isEditorRetrying)
                        }
                    case .ready:
                        editorContent
                    }
                }
                .frame(minHeight: coordinator.editorPhase == .ready ? nil : Self.placeholderHeight)
                .transition(.blurReplace)

                if let message = coordinator.editorErrorMessage {
                    ErrorToast(message: message)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: coordinator.editorPhase)
            .animation(.bouncy, value: coordinator.editorErrorMessage)
            .transaction { if !coordinator.state.isEditingLayout { $0.disablesAnimations = true } }
        }
    }

    private var editorContent: some View {
        let sources = glyphs
        let orderedItems = BarSection.editorOrder.flatMap { coordinator.displayLayout[$0, default: []] }
        let labels = ItemFallbackAppearance.labels(for: orderedItems)
        return VStack(alignment: .leading, spacing: 18) {
            Label {
                Text("Drag icons to rearrange them. The menu bar updates to match.")
            } icon: {
                Image(systemName: "hand.draw")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.leading, 2)

            ForEach(BarSection.editorOrder, id: \.self) { section in
                let all = coordinator.displayLayout[section, default: []]
                let items = all.filter { sources[$0.windowID] != nil }
                SectionBand(
                    section: section,
                    items: items,
                    sources: sources,
                    coordinator: coordinator,
                    fallbackLabels: labels,
                    drag: $drag,
                    onDrop: { [generation = coordinator.editorGeneration] id, index in
                        let slot = LayoutPlanner.layoutIndex(for: index, moving: id, displayed: items, all: all)
                        coordinator.enqueueDrop(windowID: id, to: section, at: slot, generation: generation)
                    }
                )
            }

            footer(offscreen: coordinator.obscuredIDs.intersection(sources.keys).count)
                .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private func footer(offscreen: Int) -> some View {
        VStack(spacing: 8) {
            if showsScreenRecordingHint {
                ScreenRecordingNotice(
                    needsRelaunch: coordinator.permissions.needsRelaunchForScreenRecording,
                    grant: { coordinator.permissions.requestScreenRecording() },
                    openSettings: { coordinator.permissions.openSettings(.screenRecording) },
                    relaunch: {
                        RelaunchTarget.save(.settings(tab: SettingsTab.layout.rawValue))
                        AppRelauncher.relaunch()
                    },
                    dismiss: { coordinator.preferences.screenRecordingHintDismissed = true }
                )
                .transition(.opacity)
            }
            if offscreen > 0 {
                Label {
                    Text("\(offscreen) icons don’t fit in the menu bar right now, but can still be dragged here.")
                } icon: {
                    Image(systemName: "eye.trianglebadge.exclamationmark")
                }
                .transition(.opacity)
            }
            Label {
                Text("You can also ⌘-drag icons right in the menu bar. Icons with a lock are fixed by the system.")
            } icon: {
                Image(systemName: "lightbulb")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .center)
        .opacity(coordinator.editorErrorMessage == nil ? 1 : 0)
        .animation(.snappy, value: offscreen)
        .animation(.snappy, value: showsScreenRecordingHint)
    }
}

// MARK: - Drag State & Section Metadata

private struct LayoutDragState: Equatable {
    var draggingID: CGWindowID?
    var targetSection: BarSection?
    /// Insertion index in the list after removing the dragged item.
    var hoverIndex: Int?
}

extension BarSection {
    static let editorOrder: [BarSection] = [.visible, .hidden, .alwaysHidden]

    var editorTitle: String {
        switch self {
        case .visible: String(localized: "Visible", comment: "Menu bar section")
        case .hidden: String(localized: "Hidden", comment: "Menu bar section")
        case .alwaysHidden: String(localized: "Always Hidden", comment: "Menu bar section")
        }
    }

    var editorSymbol: String {
        switch self {
        case .visible: "eye"
        case .hidden: "eye.slash"
        case .alwaysHidden: "lock"
        }
    }

    var editorSymbolTint: Color {
        switch self {
        case .visible: .blue
        case .hidden: .indigo
        case .alwaysHidden: .secondary
        }
    }

    var editorExplanation: String {
        switch self {
        case .visible: String(localized: "Always shown in the menu bar")
        case .hidden: String(localized: "Shown when you click the FlexBar icon")
        case .alwaysHidden: String(localized: "Only arranged here; never shown by clicking the FlexBar icon")
        }
    }
}

// MARK: - Section Band

private struct BandScroll: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 0
    var viewport: CGFloat = 0

    var hasMoreBefore: Bool { offset > 1 }
    var hasMoreAfter: Bool { viewport > 0 && offset + viewport < content - 1 }
}

private struct SectionBand: View {
    static let height: CGFloat = 58
    static let cornerRadius: CGFloat = 16
    static let contentInset: CGFloat = 12
    static let tileSpacing: CGFloat = 6
    static let overflowFade: CGFloat = 36

    let section: BarSection
    let items: [BarItem]
    let sources: [CGWindowID: ItemGlyph.Source]
    let coordinator: BarCoordinator
    let fallbackLabels: [CGWindowID: String]
    @Binding var drag: LayoutDragState
    let onDrop: @MainActor (CGWindowID, Int) -> Void

    @State private var tileFrameMemory: TileFrameMemory
    @State private var viewportWidth: CGFloat = 0
    @State private var scroll = BandScroll()
    @State private var scrollPosition = ScrollPosition(edge: .leading)
    @State private var userScrolled = false

    private var tileFrames: [CGWindowID: CGRect] { tileFrameMemory.frames }
    private var isTargeted: Bool { drag.targetSection == section }

    init(section: BarSection, items: [BarItem], sources: [CGWindowID: ItemGlyph.Source], coordinator: BarCoordinator,
         fallbackLabels: [CGWindowID: String], drag: Binding<LayoutDragState>,
         onDrop: @escaping @MainActor (CGWindowID, Int) -> Void) {
        self.section = section
        self.items = items
        self.sources = sources
        self.coordinator = coordinator
        self.fallbackLabels = fallbackLabels
        _drag = drag
        self.onDrop = onDrop
        _tileFrameMemory = State(initialValue: TileFrameMemory(ids: Set(items.map(\.windowID))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            band
        }
        .onChange(of: items.map(\.windowID), initial: true) { _, ids in
            tileFrameMemory.retain(Set(ids))
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: section.editorSymbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(section.editorSymbolTint)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(section.editorTitle)
                .font(.subheadline.weight(.semibold))
            Text("\(items.count)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.065), in: .capsule)
                .contentTransition(.numericText())
            Spacer(minLength: 8)
            Text(section.editorExplanation)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 3)
        .animation(.snappy, value: items.count)
    }

    private var band: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Self.tileSpacing) {
                ForEach(items) { item in
                    if let source = sources[item.windowID] {
                        ItemTile(
                            item: item,
                            section: section,
                            source: source,
                            fallbackLabel: fallbackLabels[item.windowID],
                            isPending: coordinator.pendingDropIDs.contains(item.windowID),
                            isObscured: coordinator.obscuredIDs.contains(item.windowID),
                            isDragSource: drag.draggingID == item.windowID && drag.targetSection != nil,
                            onDragStart: { drag = LayoutDragState(draggingID: item.windowID) }
                        )
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(section)) } action: {
                            tileFrameMemory.record($0, for: item.windowID)
                        }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
            }
            .padding(.horizontal, Self.contentInset)
            .frame(minWidth: viewportWidth, minHeight: Self.height, alignment: .leading)
            .overlay(alignment: .topLeading) { insertionMarker }
            .overlay {
                if items.isEmpty {
                    Label("Drop icons here", systemImage: "arrow.down.to.line.compact")
                        .font(.callout)
                        .foregroundStyle(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .contentShape(.rect)
            .coordinateSpace(.named(section))
            .onDrop(of: [.text], delegate: SectionDropDelegate(
                section: section,
                items: items,
                tileFrames: tileFrames,
                drag: $drag,
                onDrop: onDrop
            ))
            .animation(.snappy, value: items.map(\.windowID))
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollPosition($scrollPosition)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .onScrollGeometryChange(for: BandScroll.self) { geometry in
            BandScroll(
                offset: geometry.contentOffset.x,
                content: geometry.contentSize.width,
                viewport: geometry.containerSize.width
            )
        } action: { _, new in
            scroll = new
            if new.offset <= 1 {
                userScrolled = false
            } else if !userScrolled {
                scrollPosition.scrollTo(edge: .leading)
            }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { userScrolled = true }
        }
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: scroll.hasMoreBefore ? Self.overflowFade : Self.contentInset - 2)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: scroll.hasMoreAfter ? Self.overflowFade : Self.contentInset - 2)
            }
            .animation(.snappy(duration: 0.2), value: scroll.hasMoreBefore)
            .animation(.snappy(duration: 0.2), value: scroll.hasMoreAfter)
        }
        .overlay(alignment: .leading) {
            if scroll.hasMoreBefore { pagingArrow(forward: false).transition(.opacity) }
        }
        .overlay(alignment: .trailing) {
            if scroll.hasMoreAfter { pagingArrow(forward: true).transition(.opacity) }
        }
        .animation(.snappy(duration: 0.2), value: scroll.hasMoreBefore)
        .animation(.snappy(duration: 0.2), value: scroll.hasMoreAfter)
        .frame(height: Self.height)
        // Draw glass in background instead of wrapping content: on macOS 26 views inside `.glassEffect` do not receive drops.
        .background {
            Color.clear
                .glassEffect(
                    isTargeted ? .regular.tint(Color.accentColor.opacity(0.14)) : .regular,
                    in: .rect(cornerRadius: Self.cornerRadius)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.primary.opacity(0.065),
                    lineWidth: isTargeted ? 2 : 0.5
                )
                .allowsHitTesting(false)
        }
        .animation(.snappy(duration: 0.2), value: isTargeted)
    }

    private func pagingArrow(forward: Bool) -> some View {
        Button {
            let step = max(scroll.viewport * 0.7, 80)
            let target = forward ? scroll.offset + step : scroll.offset - step
            userScrolled = true
            withAnimation(.snappy) {
                scrollPosition.scrollTo(x: min(max(0, target), max(0, scroll.content - scroll.viewport)))
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(.thinMaterial, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 3)
        .help(forward ? String(localized: "Show more icons") : String(localized: "Show earlier icons"))
        .accessibilityLabel(forward ? "Show more icons" : "Show earlier icons")
    }

    @ViewBuilder
    private var insertionMarker: some View {
        if isTargeted, !items.isEmpty, let index = drag.hoverIndex, let x = markerX(for: index) {
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 2, height: 36)
                .shadow(color: Color.accentColor.opacity(0.9), radius: 3)
                .shadow(color: Color.accentColor.opacity(0.6), radius: 8)
                .offset(x: x - 1, y: (Self.height - 36) / 2)
                .allowsHitTesting(false)
                .transition(.opacity)
                .animation(.snappy(duration: 0.18), value: x)
        }
    }

    private func markerX(for index: Int) -> CGFloat? {
        if let current = items.firstIndex(where: { $0.windowID == drag.draggingID }), current == index { return nil }
        let others = items.filter { $0.windowID != drag.draggingID }.compactMap { tileFrames[$0.windowID] }
        guard !others.isEmpty else { return nil }
        let gap = Self.tileSpacing / 2
        if index <= 0 { return others[0].minX - gap }
        if index >= others.count { return others[others.count - 1].maxX + gap }
        return (others[index - 1].maxX + others[index].minX) / 2
    }
}

// MARK: - Drop Delegate

private struct SectionDropDelegate: DropDelegate {
    let section: BarSection
    let items: [BarItem]
    let tileFrames: [CGWindowID: CGRect]
    @Binding var drag: LayoutDragState
    let onDrop: @MainActor (CGWindowID, Int) -> Void

    private func index(at location: CGPoint) -> Int {
        let draggedIndex = items.firstIndex { $0.windowID == drag.draggingID }
        let mids = items.map { tileFrames[$0.windowID]?.midX ?? 0 }
        let raw = LayoutPlanner.insertionIndex(dropX: location.x, tileMidXs: mids, draggedIndex: draggedIndex)
        let others = items.filter { $0.windowID != drag.draggingID }
        let limit = (others.lastIndex(where: \.isMovable) ?? -1) + 1
        return min(raw, limit)
    }

    func validateDrop(info: DropInfo) -> Bool {
        drag.draggingID != nil && info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        guard drag.draggingID != nil else { return }
        drag.targetSection = section
        drag.hoverIndex = index(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard drag.draggingID != nil else { return DropProposal(operation: .move) }
        let index = index(at: info.location)
        if drag.targetSection != section { drag.targetSection = section }
        if drag.hoverIndex != index { drag.hoverIndex = index }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        guard drag.targetSection == section else { return }
        drag.targetSection = nil
        drag.hoverIndex = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let expected = drag.draggingID, let provider = info.itemProviders(for: [.text]).first
        else { return false }
        let targetIndex = index(at: info.location)
        drag = LayoutDragState()
        let onDrop = onDrop
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let string = object as? NSString, CGWindowID(string as String) == expected else { return }
            Task { @MainActor in onDrop(expected, targetIndex) }
        }
        return true
    }
}

// MARK: - Icon Tiles

private struct ItemTile: View {
    static let height: CGFloat = 32
    static let cornerRadius: CGFloat = 10

    let item: BarItem
    let section: BarSection
    let source: ItemGlyph.Source
    let fallbackLabel: String?
    let isPending: Bool
    let isObscured: Bool
    let isDragSource: Bool
    let onDragStart: () -> Void

    @State private var isHovering = false

    private var name: String { item.displayName }
    private var captured: CapturedIcon? {
        if case .capture(let icon) = source { return icon }
        return nil
    }

    private var width: CGFloat {
        let own = max(item.frame.width, 16)
        if let captured { return max(own, captured.size.width) + 8 }
        if case .name(let name) = source {
            return FallbackLabelMetrics.nameTileWidth(for: item, name: name)
        }
        return max(own, FallbackLabelMetrics.tileWidth(for: item, label: fallbackLabel)) + 8
    }

    var body: some View {
        if item.isMovable && !isPending {
            tile.onDrag {
                onDragStart()
                return NSItemProvider(object: String(item.windowID) as NSString)
            } preview: {
                face.frame(width: width, height: Self.height)
            }
        } else {
            tile
        }
    }

    private var tile: some View {
        face
            .frame(width: width, height: Self.height)
            .overlay(alignment: .topTrailing) { badge }
            .overlay {
                if isPending {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity)
                }
            }
            .opacity(opacity)
            .scaleEffect(isHovering && item.isMovable && !isPending ? 1.08 : 1)
            .shadow(color: .black.opacity(isHovering ? 0.22 : 0.1), radius: isHovering ? 6 : 2, y: isHovering ? 3 : 1)
            .onHover { isHovering = $0 }
            .animation(.snappy(duration: 0.18), value: isHovering)
            .animation(.snappy, value: isPending)
            .animation(.snappy(duration: 0.2), value: isDragSource)
            .help(helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(item.accessibilityName)
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(item.isMovable ? String(localized: "Drag to move it to another position or section.") : "")
    }

    private var face: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return ItemGlyph(source: source, itemWidth: item.frame.width, label: fallbackLabel)
            .frame(width: width, height: Self.height)
            .background(background, in: shape)
            .animation(.easeOut(duration: 0.15), value: captured != nil)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
    }

    private var background: Color {
        guard let plate = captured?.plateTone else { return Color.primary.opacity(0.07) }
        return plate.plateColor
    }

    @ViewBuilder
    private var badge: some View {
        if !item.isMovable {
            TileBadge(symbol: "lock.fill", tint: .gray)
        } else if isObscured {
            TileBadge(symbol: "eye.trianglebadge.exclamationmark", tint: .gray)
        }
    }

    private var opacity: Double {
        if !item.isMovable { return 0.5 }
        if isDragSource { return 0.3 }
        if isPending { return 0.6 }
        return 1
    }

    private var accessibilityValue: String {
        let sectionTitle = section.editorTitle
        let detail: String? = if isPending {
            String(localized: "moving", comment: "VoiceOver: state of an icon in the layout editor")
        } else if !item.isMovable {
            String(localized: "fixed by the system", comment: "VoiceOver: state of an icon in the layout editor")
        } else if isObscured {
            String(localized: "doesn’t fit in the menu bar", comment: "VoiceOver: state of an icon in the layout editor")
        } else {
            nil
        }
        guard let detail else { return sectionTitle }
        return String(
            localized: "\(sectionTitle), \(detail)",
            comment: "VoiceOver value of an icon in the layout editor: its section, then its state"
        )
    }

    private var helpText: String {
        if !item.isMovable {
            return String(localized: "\(name) (fixed by the system; can’t be moved)", comment: "Tile tooltip")
        }
        if isObscured {
            return String(localized: "\(name) (doesn’t fit in the menu bar)", comment: "Tile tooltip")
        }
        return name
    }
}

private struct TileBadge: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 14, height: 14)
            .background(tint.gradient, in: .circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
            .offset(x: 4, y: -4)
            .accessibilityHidden(true)
    }
}

// MARK: - Placeholders, Hints & Toast

private struct RetryHint: View {
    let isRetrying: Bool

    var body: some View {
        Label {
            Text("Retrying automatically…")
        } icon: {
            Group {
                if isRetrying {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .frame(width: 14, height: 14)
            .transition(.opacity)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: .capsule)
        .animation(.snappy(duration: 0.2), value: isRetrying)
        .accessibilityElement(children: .combine)
    }
}

private struct EditorPlaceholder<Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
                .padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: 400)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }
}

private struct UnsupportedOSPlaceholder: View {
    private static let height: CGFloat = 300

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(UnsupportedOSCopy.title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(UnsupportedOSCopy.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(28)
        .frame(maxWidth: 400)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .frame(maxWidth: .infinity, minHeight: Self.height)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .accessibilityElement(children: .combine)
    }
}

private struct PermissionPlaceholder: View {
    let accessibilityGranted: Bool
    let canCapturePreviews: Bool
    let grant: () -> Void

    var body: some View {
        EditorPlaceholder(
            symbol: "lock.shield",
            title: "Accessibility Required",
            message: "FlexBar needs the Accessibility permission to read and move icons. Screen Recording is optional: it shows real images of the icons."
        ) {
            VStack(spacing: 16) {
                HStack(spacing: 18) {
                    status("Accessibility", granted: accessibilityGranted)
                    status("Screen Recording (optional)", granted: canCapturePreviews)
                }
                Button("Grant Access", action: grant)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .animation(.snappy, value: accessibilityGranted)
        .animation(.snappy, value: canCapturePreviews)
    }

    private func status(_ title: LocalizedStringKey, granted: Bool) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
        }
        .font(.callout.weight(.medium))
    }
}

private struct ScreenRecordingNotice: View {
    let needsRelaunch: Bool
    let grant: () -> Void
    let openSettings: () -> Void
    let relaunch: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if needsRelaunch {
                Label {
                    Text("Turn on FlexBar in System Settings, then relaunch.")
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
                Button("Open System Settings", action: openSettings)
                    .buttonStyle(.link)
                    .foregroundStyle(.tint)
                Button("Relaunch", action: relaunch)
                    .buttonStyle(.link)
                    .foregroundStyle(.tint)
            } else {
                Button(action: grant) {
                    Label {
                        Text("Grant Screen Recording to see real icons")
                    } icon: {
                        Image(systemName: "rectangle.dashed.badge.record")
                    }
                }
                .buttonStyle(.link)
                .accessibilityHint("Opens System Settings")
            }
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Don’t show again"))
            .accessibilityLabel("Don’t show again")
        }
    }
}

private struct ErrorToast: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .font(.callout.weight(.medium))
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .glassEffect(.regular.tint(.red.opacity(0.3)), in: .capsule)
            .accessibilityAddTraits(.isStaticText)
    }
}
