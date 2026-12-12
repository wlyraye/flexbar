import CoreGraphics
import Foundation
import Testing
@testable import FlexBarKit

@Suite struct StateMachineAndSnapshotTests {
    @Test func stateMachineEnforcesInlineOnlyToggleAndEditingYield() {
        var sm = BarStateMachine()
        #expect(sm.expansion == .collapsed)
        #expect(sm.allowsBackgroundArrangement)

        #expect(sm.toggleInline() == .expanded)
        #expect(sm.allowsBackgroundArrangement == false)
        #expect(sm.toggleInline() == .collapsed)

        sm.beginEditing()
        #expect(sm.expansion == .expandedAll)
        #expect(sm.decideIconClick(settingsWindowKey: true) == .ignoreBecauseSettingsIsFocused)
        #expect(sm.decideIconClick(settingsWindowKey: false) == .yieldBackgroundEditorAndToggle)

        sm.endEditing()
        #expect(sm.expansion == .collapsed)
        #expect(sm.decideIconClick(settingsWindowKey: false) == .proceedNormally)
    }

    @Test func userPresenceRequiresAllReasonsEndedOrIconConfirm() {
        var presence = UserPresenceState()
        #expect(presence.isAway == false)
        let locked = presence.begin(.screenLocked)
        #expect(locked)
        let slept = presence.begin(.displayAsleep)
        #expect(slept == false)
        let woke = presence.end(.displayAsleep)
        #expect(woke == false)
        #expect(presence.isAway == true)
        let confirmed = presence.confirmPresent()
        #expect(confirmed)
        #expect(presence.isAway == false)
    }

    @Test func replicaClickTrackerSynthesizesOnlyUndeliveredClicks() {
        var tracker = ReplicaClickTracker()
        let replicas: [CGDirectDisplayID: CGRect] = [2: CGRect(x: 3300, y: 0, width: 30, height: 30)]
        let inside = CGPoint(x: 3315, y: 15)

        // Delivered click cancels synthesis.
        _ = tracker.handleGlobalMouseDown(at: inside, timestamp: 10.0,
                                          isRightClick: false, optionHeld: false, replicaIcons: replicas)
        tracker.handleDeliveredLocalMouseDown(timestamp: 10.01)
        #expect(tracker.handleGlobalMouseUp(at: inside, timestamp: 10.1, isRightClick: false) == nil)

        // Undelivered click returns pending on matching mouseUp inside rect and ignores late duplicate action.
        _ = tracker.handleGlobalMouseDown(at: inside, timestamp: 20.0,
                                          isRightClick: false, optionHeld: false, replicaIcons: replicas)
        let synth = tracker.handleGlobalMouseUp(at: inside, timestamp: 20.1, isRightClick: false)
        #expect(synth?.displayID == 2)
        #expect(tracker.shouldIgnoreLateAction(eventTimestamp: 20.2) == true)
        #expect(tracker.shouldIgnoreLateAction(eventTimestamp: 20.2) == false)
    }

    @Test func replicaClickTrackerRejectsOffTargetAndMismatchedButtonMouseUp() {
        var tracker = ReplicaClickTracker()
        let replicas: [CGDirectDisplayID: CGRect] = [2: CGRect(x: 3300, y: 0, width: 30, height: 30)]
        let inside = CGPoint(x: 3315, y: 15)
        let outside = CGPoint(x: 3400, y: 80)

        // Pressing on replica and releasing elsewhere must NOT trigger a click.
        _ = tracker.handleGlobalMouseDown(at: inside, timestamp: 30.0,
                                          isRightClick: false, optionHeld: false, replicaIcons: replicas)
        #expect(tracker.handleGlobalMouseUp(at: outside, timestamp: 30.1, isRightClick: false) == nil)
        #expect(tracker.pending == nil)

        // Pressing left button and releasing right button must NOT trigger or consume the pending left click.
        _ = tracker.handleGlobalMouseDown(at: inside, timestamp: 40.0,
                                          isRightClick: false, optionHeld: false, replicaIcons: replicas)
        #expect(tracker.handleGlobalMouseUp(at: inside, timestamp: 40.05, isRightClick: true) == nil)
        let matched = tracker.handleGlobalMouseUp(at: inside, timestamp: 40.1, isRightClick: false)
        #expect(matched?.displayID == 2)
    }

    @MainActor
    @Test func iconSnapshotterGenerationGuardBlocksPostClearWritesAndPrunesStale() throws {
        let ctx = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 1, y: 1, width: 6, height: 6))
        let img = try #require(ctx.makeImage())
        let captured = IconSnapshotter.makeCapturedIcon(from: img, size: CGSize(width: 24, height: 24))

        let snapshotter = IconSnapshotter()
        let genBeforeClear = snapshotter.currentGeneration
        #expect(snapshotter.storeSnapshot(captured, for: 10, expectedGeneration: genBeforeClear) == true)
        #expect(snapshotter.storeSnapshot(captured, for: 20, expectedGeneration: genBeforeClear) == true)

        // Pruning drops absent items while preserving live ones.
        snapshotter.pruneSnapshots(keeping: [10])
        #expect(snapshotter.snapshots.keys.sorted() == [10])

        // clear() bumps generation so an in-flight capture from an earlier generation cannot repopulate snapshots.
        snapshotter.clear()
        #expect(snapshotter.snapshots.isEmpty)
        #expect(snapshotter.currentGeneration != genBeforeClear)
        #expect(snapshotter.storeSnapshot(captured, for: 10, expectedGeneration: genBeforeClear) == false)
        #expect(snapshotter.snapshots.isEmpty)
    }

    @MainActor
    @Test func iconPreviewCacheServesStableIdentityAcrossSessionsAndRelaunch() async throws {
        let ctx = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 1, y: 1, width: 6, height: 6))
        let img = try #require(ctx.makeImage())
        let captured = IconSnapshotter.makeCapturedIcon(from: img, size: CGSize(width: 32, height: 33))

        let liveItem = BarItem(windowID: 10, frame: CGRect(x: 1200, y: 0, width: 32, height: 33),
                               bundleID: "com.example.app", identityKey: "desc:Example")
        let key = try #require(IconSnapshotter.cacheKey(for: liveItem))
        #expect(IconSnapshotter.cacheKey(for: BarItem(windowID: 11, frame: .zero)) == nil)

        let snapshotter = IconSnapshotter()
        #expect(snapshotter.storeSnapshot(captured, for: 10, cacheKey: key,
                                          expectedGeneration: snapshotter.currentGeneration))

        // Closing Layout drops window-keyed captures, but the identity cache still serves the same icon instantly,
        // even when the app relaunched and its status item got a brand new window ID.
        snapshotter.clear()
        #expect(snapshotter.snapshots.isEmpty)
        let relaunched = BarItem(windowID: 999, frame: CGRect(x: 1180, y: 0, width: 34, height: 33),
                                 bundleID: "com.example.app", identityKey: "desc:Example")
        #expect(snapshotter.snapshot(for: relaunched) != nil)

        // Size-incompatible live icons fall back until a fresh capture arrives.
        let resized = BarItem(windowID: 999, frame: CGRect(x: 1180, y: 0, width: 90, height: 33),
                              bundleID: "com.example.app", identityKey: "desc:Example")
        #expect(snapshotter.snapshot(for: resized) == nil)
        #expect(snapshotter.needsCapture(items: [relaunched]))
        var squeezed = relaunched
        squeezed.frame.size.width = 1
        squeezed.isOnScreen = false
        #expect(snapshotter.snapshot(for: squeezed)?.size == captured.size)
        #expect(!snapshotter.needsCapture(items: [squeezed]))
        squeezed.isOnScreen = true
        #expect(snapshotter.needsCapture(items: [squeezed]))

        // Purging (Screen Recording unavailable) drops every preview.
        snapshotter.purgeAll()
        #expect(snapshotter.snapshot(for: relaunched) == nil)
        #expect(snapshotter.cachedByIdentity.isEmpty)

        // Disk round trip keeps fresh entries and drops expired ones.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlexBarIconCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        IconSnapshotter.writeCache([
            .init(key: key, image: img, size: CGSize(width: 32, height: 33), capturedAt: now),
            .init(key: "com.old\u{1F}desc:Old", image: img, size: CGSize(width: 20, height: 33),
                  capturedAt: now.addingTimeInterval(-IconSnapshotter.cacheMaxAge - 60)),
        ], to: dir)
        let reloaded = IconSnapshotter.readCache(from: dir, now: now)
        #expect(reloaded.map(\.key) == [key])
        #expect(reloaded.first?.size == CGSize(width: 32, height: 33))

        let fresh = IconSnapshotter(cacheDirectory: dir)
        await fresh.loadCacheIfNeeded()
        #expect(fresh.snapshot(for: relaunched) != nil)

        // A crash during a previous write may have left a second copy in the staging directory.
        let staging = IconSnapshotter.stagingDirectory(for: dir)
        try FileManager.default.copyItem(at: dir, to: staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        let beforeRevocation = fresh.currentGeneration
        fresh.purgeAll()
        #expect(fresh.snapshot(for: relaunched) == nil)
        #expect(!fresh.storeSnapshot(captured, for: 999, cacheKey: key, expectedGeneration: beforeRevocation))
        let afterRevocation = IconSnapshotter(cacheDirectory: dir)
        await afterRevocation.loadCacheIfNeeded() // serialized behind the purge
        #expect(afterRevocation.cachedByIdentity.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    private func previewImage(width: Int = 24, paintedWidth: Int = 24) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: paintedWidth, height: 24))
        return try #require(ctx.makeImage())
    }

    @MainActor
    @Test func partialStripRetriesOnlyMissingAndOffscreenIcons() async throws {
        let previews = IconSnapshotter()
        let display = CGRect(x: -1200, y: 60, width: 1200, height: 800)
        let first = BarItem(windowID: 1, frame: CGRect(x: -100, y: 60, width: 24, height: 24))
        let second = BarItem(windowID: 2, frame: first.frame.offsetBy(dx: 24, dy: 0))
        let hidden = BarItem(windowID: 3, frame: first.frame.offsetBy(dx: -1200, dy: 0), isOnScreen: false,
                             bundleID: "example", identityKey: "id:widget")
        let clipped = BarItem(windowID: 4, frame: first.frame.offsetBy(dx: -1112, dy: 0))
        let items = [first, second, hidden, clipped]
        let frames = Dictionary(uniqueKeysWithValues: items.map { ($0.windowID, $0.frame) })
        let strip = try previewImage(width: 48, paintedWidth: 24)
        let icon = try previewImage()
        var individual: [CGWindowID] = []
        await previews.captureBatch(items, frames: frames, bounds: display, scale: 1, access: { true }) { ids, rect in
            #expect(ids == [1, 2])
            #expect(rect == CGRect(x: 1100, y: 0, width: 48, height: 24))
            return strip
        } captureWindow: { id, _ in
            individual.append(id)
            return icon
        }
        #expect(individual == [2, 3, 4])
        #expect(previews.snapshots.count == 4)
        previews.clear()
        #expect(previews.snapshot(for: hidden)?.templateImage != nil)
        #expect(!previews.needsCapture(items: [hidden]))
        var onNotchedScreen = hidden
        onNotchedScreen.frame.size.height = 33
        #expect(previews.snapshot(for: onNotchedScreen) != nil)
        onNotchedScreen.isOnScreen = true
        #expect(previews.needsCapture(items: [onNotchedScreen]))
    }

    @MainActor
    @Test func stripErrorStillCapturesWindowsAndBacksOffOnlyMissingPreviews() async throws {
        let previews = IconSnapshotter()
        let display = CGRect(x: 0, y: 0, width: 900, height: 600)
        let visible = BarItem(windowID: 1, frame: CGRect(x: 800, y: 0, width: 24, height: 24))
        let squeezed = BarItem(windowID: 2, frame: .zero, isOnScreen: false)
        let missing = BarItem(windowID: 3, frame: visible.frame.offsetBy(dx: -1000, dy: 0), isOnScreen: false)
        let omitted = BarItem(windowID: 4, frame: missing.frame.offsetBy(dx: -24, dy: 0), isOnScreen: false)
        let offscreen = [squeezed, missing, omitted]
        let frames = [1: visible.frame, 2: missing.frame, 3: missing.frame] as [CGWindowID: CGRect]
        let icon = try previewImage()
        let empty = try previewImage(paintedWidth: 0)
        var stripCount = 0
        await previews.captureBatch([visible] + offscreen, frames: frames, bounds: display, scale: 1, access: { true }) { _, _ in
            stripCount += 1
            throw CocoaError(.fileReadUnknown)
        } captureWindow: { id, size in
            #expect(size == CGSize(width: 24, height: 24))
            return id == 3 ? empty : icon
        }
        #expect(stripCount == 1)
        #expect(previews.snapshots.keys.sorted() == [1, 2])
        #expect(previews.captureTargets(offscreen).isEmpty)
        // Unchanged off-screen misses do not poll endlessly every 5s, unless forced or revealed on screen.
        #expect(previews.captureTargets(offscreen, now: .now + .seconds(6)).isEmpty)
        #expect(previews.captureTargets(offscreen, force: true) == [missing, omitted])
        var revealed = missing
        revealed.isOnScreen = true
        revealed.frame = visible.frame
        #expect(previews.needsCapture(items: [revealed]))

        // On-screen blank windows retry with 5s backoff up to maxOnScreenMissRetries, then stop polling endlessly.
        let blankOnScreen = BarItem(windowID: 5, frame: CGRect(x: 760, y: 0, width: 24, height: 24))
        let blankFrames = [5: blankOnScreen.frame] as [CGWindowID: CGRect]
        for attempt in 0...IconSnapshotter.maxOnScreenMissRetries {
            await previews.captureBatch([blankOnScreen], frames: blankFrames, bounds: display, scale: 1, access: { true }) { _, _ in
                empty
            } captureWindow: { _, _ in
                empty
            }
            #expect(previews.captureTargets([blankOnScreen]).isEmpty)
            let dueAfterBackoff = previews.captureTargets([blankOnScreen], now: .now + .seconds(6))
            if attempt < IconSnapshotter.maxOnScreenMissRetries {
                #expect(dueAfterBackoff == [blankOnScreen])
            } else {
                #expect(dueAfterBackoff.isEmpty)
            }
        }
        #expect(previews.captureTargets([blankOnScreen], force: true) == [blankOnScreen])
    }

    @MainActor
    @Test func lateWindowCaptureCannotPublishAfterTabChangeOrPermissionLoss() async throws {
        let icon = try previewImage()
        let hidden = BarItem(windowID: 1, frame: CGRect(x: -100, y: 0, width: 24, height: 24),
                             isOnScreen: false, bundleID: "example", identityKey: "id:widget")
        let other = BarItem(windowID: 2, frame: hidden.frame.offsetBy(dx: -24, dy: 0), isOnScreen: false)
        for revoke in [true, false] {
            let previews = IconSnapshotter()
            var granted = true
            var requests = 0
            await previews.captureBatch([hidden, other], frames: [1: hidden.frame, 2: other.frame],
                                        bounds: .zero, scale: 1, access: { granted }) { _, _ in
                Issue.record("Off-screen items cannot use a display strip")
                return nil
            } captureWindow: { _, _ in
                requests += 1
                if revoke { granted = false } else { previews.cancelInFlight() }
                return icon
            }
            #expect(requests == 1)
            #expect(previews.snapshots.isEmpty)
            #expect(previews.cachedByIdentity.isEmpty)
        }
    }

    @MainActor
    @Test func reusedWindowIDCannotShowAnotherOwnersIcon() throws {
        let previews = IconSnapshotter()
        let first = BarItem(windowID: 1, frame: CGRect(x: -90, y: 0, width: 24, height: 24), isOnScreen: false,
                            bundleID: "first", identityKey: "idx:0")
        var replacement = first
        replacement.bundleID = "second"
        let icon = IconSnapshotter.makeCapturedIcon(from: try previewImage(), size: first.frame.size)
        previews.storeSnapshot(icon, for: first.windowID, cacheKey: IconSnapshotter.cacheKey(for: first),
                               expectedGeneration: previews.currentGeneration)
        #expect(previews.snapshot(for: first) != nil)
        #expect(previews.snapshot(for: replacement) == nil)
        #expect(previews.needsCapture(items: [replacement]))
    }

    @Test func appLanguageParsesAndRoundTripsPersistentDomainOverride() {
        #expect(AppLanguage.from(appleLanguages: nil) == .system)
        #expect(AppLanguage.from(appleLanguages: []) == .system)
        #expect(AppLanguage.from(appleLanguages: ["en"]) == .english)
        #expect(AppLanguage.from(appleLanguages: ["en-US"]) == .english)
        #expect(AppLanguage.from(appleLanguages: ["zh-Hans"]) == .simplifiedChinese)
        #expect(AppLanguage.from(appleLanguages: ["zh-Hans-CN"]) == .simplifiedChinese)
        #expect(AppLanguage.from(appleLanguages: ["ja"]) == .system)

        let suite = "FlexBarKitTests.Language.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AppLanguage.current(in: defaults, domainName: suite) == .system)

        AppLanguage.simplifiedChinese.apply(to: defaults)
        #expect(AppLanguage.current(in: defaults, domainName: suite) == .simplifiedChinese)

        AppLanguage.english.apply(to: defaults)
        #expect(AppLanguage.current(in: defaults, domainName: suite) == .english)

        AppLanguage.system.apply(to: defaults)
        #expect(AppLanguage.current(in: defaults, domainName: suite) == .system)
    }

    @Test func detachedCropCopiesSubrectWithoutRetainingParentStrip() throws {
        let stripW = 400, stripH = 44
        let ctx = try #require(CGContext(
            data: nil, width: stripW, height: stripH, bitsPerComponent: 8, bytesPerRow: stripW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 100, y: 4, width: 32, height: 36))

        var cropped: CGImage?
        weak var weakStrip: AnyObject?
        do {
            let strip = try #require(ctx.makeImage())
            weakStrip = strip
            // CoreGraphics Y in cropping(to:) is top-left pixel coordinates.
            cropped = IconSnapshotter.detachedCrop(of: strip, to: CGRect(x: 100, y: 4, width: 32, height: 36))
        }
        let result = try #require(cropped)
        #expect(result.width == 32)
        #expect(result.height == 36)
        #expect(IconSnapshotter.hasVisiblePixels(result))
        #expect(weakStrip == nil)
    }

    @Test func iconSnapshotterClassifiesGlyphToneStyleMaskAndCapturedIcon() throws {
        func canvas(_ draw: (CGContext) -> Void) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            draw(ctx)
            return try #require(ctx.makeImage())
        }

        func fill(_ ctx: CGContext, _ rect: CGRect, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) {
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: a))
            ctx.fill(rect)
        }

        func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
            let pixels = try #require(GlyphPixels.rgba(image))
            let i = (y * image.width + x) * 4
            return Array(pixels[i..<(i + 4)])
        }

        let clear = try canvas { _ in }
        let white = try canvas { fill($0, CGRect(x: 2, y: 2, width: 8, height: 8), 1, 1, 1) }
        let black = try canvas { fill($0, CGRect(x: 2, y: 2, width: 8, height: 8), 0, 0, 0) }
        let slightTint = try canvas { fill($0, CGRect(x: 2, y: 2, width: 8, height: 8), 0.92, 0.95, 1.0) }
        let colorful = try canvas { ctx in
            fill(ctx, CGRect(x: 2, y: 2, width: 8, height: 4), 0.1, 0.45, 0.95)
            fill(ctx, CGRect(x: 2, y: 6, width: 8, height: 4), 0.95, 0.3, 0.2)
        }
        let tinyDot = try canvas { ctx in
            fill(ctx, CGRect(x: 2, y: 2, width: 8, height: 8), 1, 1, 1)
            fill(ctx, CGRect(x: 5, y: 5, width: 1, height: 1), 1, 0.2, 0.2)
        }
        let whiteOutlineGreenFill = try canvas { ctx in
            fill(ctx, CGRect(x: 2, y: 2, width: 8, height: 8), 1, 1, 1)
            fill(ctx, CGRect(x: 4, y: 4, width: 4, height: 4), 0.1, 0.85, 0.25)
        }
        let blackOutlineRedFill = try canvas { ctx in
            fill(ctx, CGRect(x: 2, y: 2, width: 8, height: 8), 0, 0, 0)
            fill(ctx, CGRect(x: 4, y: 4, width: 4, height: 4), 0.95, 0.15, 0.15)
        }

        #expect(IconSnapshotter.hasVisiblePixels(clear) == false)
        #expect(IconSnapshotter.hasVisiblePixels(white) == true)

        #expect(GlyphTone.of(clear) == .light)
        #expect(GlyphTone.of(white) == .light)
        #expect(GlyphTone.of(black) == .dark)

        #expect(GlyphStyle.of(white) == .monochrome(.light))
        #expect(GlyphStyle.of(black) == .monochrome(.dark))
        #expect(GlyphStyle.of(slightTint) == .monochrome(.light))
        #expect(GlyphStyle.of(tinyDot) == .monochrome(.light))
        #expect(GlyphStyle.of(colorful) == .colored(plate: nil))
        #expect(GlyphStyle.of(whiteOutlineGreenFill) == .colored(plate: .light))
        #expect(GlyphStyle.of(blackOutlineRedFill) == .colored(plate: .dark))

        // Two-tone monochrome badge (dark number on white rounded pill) preserves inner cutout in template mask.
        let badge = try canvas { ctx in
            fill(ctx, CGRect(x: 2, y: 2, width: 8, height: 8), 1, 1, 1)
            fill(ctx, CGRect(x: 5, y: 5, width: 2, height: 2), 0, 0, 0)
        }
        let mask = try #require(GlyphMask.make(from: badge, tone: .light))
        #expect(try pixel(mask, 0, 0)[3] == 0)
        #expect(try pixel(mask, 3, 3)[3] == 255)
        #expect(try pixel(mask, 5, 5)[3] == 0)

        let monoCaptured = IconSnapshotter.makeCapturedIcon(from: white, size: CGSize(width: 24, height: 24))
        #expect(monoCaptured.templateImage != nil)
        #expect(monoCaptured.plateTone == nil)

        let platedCaptured = IconSnapshotter.makeCapturedIcon(from: whiteOutlineGreenFill, size: CGSize(width: 24, height: 24))
        #expect(platedCaptured.templateImage == nil)
        #expect(platedCaptured.plateTone == .light)
    }

    @Test func osSupportAndRelaunchTargetRoundTrip() {
        #expect(OSSupport.evaluate(version: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)) == .supported)
        #expect(OSSupport.evaluate(version: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) == .unsupported)
        #expect(OSSupport.evaluate(version: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0), simulateUnsupported: true) == .unsupported)

        let suite = "FlexBarKitTests.Relaunch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_000_000)
        RelaunchTarget.save(.settings(tab: "layout"), now: now, defaults: defaults)
        #expect(RelaunchTarget.consume(now: now.addingTimeInterval(5), defaults: defaults) == .settings(tab: "layout"))
        #expect(RelaunchTarget.consume(now: now.addingTimeInterval(6), defaults: defaults) == nil)
    }
}
