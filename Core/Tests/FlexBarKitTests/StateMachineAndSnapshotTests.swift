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
